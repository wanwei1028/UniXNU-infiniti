#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Extract CP intervals and CPU submit-to-retirement latency from an isolated NativeGpuTrace capture."""
import argparse
import json
from pathlib import Path
from struct import Struct

HEADER = Struct("<4I2Q")
ROW = Struct("<2Q2I12Q")
MASK = (1 << 32) - 1
MAX_RECORDS = 65536 + 4096


def stats(samples):
    ordered = sorted(samples)
    return {"p" + str(p): ordered[(len(ordered) * p + 99) // 100 - 1] for p in (50, 95, 99)}


def extract(data, pid, queue, first=1):
    if not 0 < pid <= MASK or not 0 <= queue < 1 << 64 or len(data) < HEADER.size:
        raise ValueError("missing trace identity or header")
    magic, version, size, count, issued, dropped = HEADER.unpack_from(data)
    if (magic != 0x31545047 or version != 1 or size != ROW.size or dropped
            or not 1 <= first <= issued <= 65536 or not issued <= count <= issued + 4096
            or count > MAX_RECORDS or len(data) != HEADER.size + count * size):
        raise ValueError("incomplete or incompatible trace")
    records = {}
    for record in ROW.iter_unpack(memoryview(data)[HEADER.size:]):
        seq = record[0]
        if not 1 <= seq <= issued or (seq in records and record != records[seq]):
            raise ValueError("corrupt sequence")
        # The store prepends a second copy of selected metadata.
        if seq in records and record[2] not in (1, 3, 63, 65, 66, 70):
            raise ValueError("duplicate work record")
        records[seq] = record
    if len(records) != issued:
        raise ValueError("trace starts mid-run or has gaps")
    pending, cp_ns, kernel_us = {}, [], []
    latest, completed, peak, foreign = {}, {}, 0, 0
    for seq, us, event, owner, *v in sorted(records.values()):
        if seq < first:
            continue
        if event in (65, 66, 70):
            raise ValueError("GPU recovery, resource error or rejected job")
        if event not in (10, 11):
            continue
        fence, q, ring = v[:3]
        if not 0 < fence <= MASK or ring not in (0, 1):
            raise ValueError("invalid KMD fence or ring")
        if event == 10:
            if ring in latest and not 0 < ((fence - latest[ring]) & MASK) <= MASK // 2:
                raise ValueError("ambiguous modular sequence")
            latest[ring] = fence
        if owner != pid or q != queue:
            foreign += int(event == 10)
            continue
        key = (fence, ring)
        if event == 10:
            if key in pending or not 0 < v[8] <= us:
                raise ValueError("invalid submission")
            pending[key] = v[8], us
            peak = max(peak, len(pending))
            continue
        if key not in pending:
            raise ValueError("retirement without matching submit")
        issued_us, recorded_us = pending.pop(key)
        if us < recorded_us or v[3] != issued_us or ((latest[ring] - fence) & MASK) >= 64:
            raise ValueError("stale, mismatched or reused CP slot")
        start, end, status, replays = v[4:8]
        if (status != 31 or replays or not start or start < completed.get(ring, 0)
                or not 0 < end - start < 60 * 19200000):
            raise ValueError("no qualified CP interval")
        completed[ring] = end
        cp_ns.append(((end - start) * 625 + 6) // 12)
        kernel_us.append(us - issued_us)
    if pending or not cp_ns:
        raise ValueError("pending or missing target jobs")
    return {"jobs": len(cp_ns), "peak_pending": peak, "other_submissions": foreign,
            "cp_interval_ns": stats(cp_ns), "kernel_to_retirement_us": stats(kernel_us)}


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("capture", type=Path)
    ap.add_argument("--pid", required=True, type=int)
    ap.add_argument("--queue", required=True, type=int)
    ap.add_argument("--first-sequence", type=int, default=1, help="TraceCapture::firstSequence()")
    args = ap.parse_args()
    with args.capture.open("rb") as f:
        buf = f.read(HEADER.size + MAX_RECORDS * ROW.size + 1)
    try:
        print(json.dumps(extract(buf, args.pid, args.queue, args.first_sequence), sort_keys=True))
    except ValueError as error:
        ap.error(str(error))
