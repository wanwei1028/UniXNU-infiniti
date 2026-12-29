#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Join a single boot's XMT1 journal by recovery epoch, ring and surface producer fence."""
import argparse
import json
from pathlib import Path


def read_frames(lines):
    jobs, frames, requests = {}, [], set()
    sequence = {"J": 0, "D": 0}
    for line in lines:
        if "XMT1 " not in line:
            continue
        kind, *values = line.split("XMT1 ", 1)[1].split()
        if kind not in sequence or len(values) != (12 if kind == "J" else 13):
            raise ValueError("unknown or truncated timeline row")
        seq, *v = map(int, values)
        if seq != sequence[kind] or any(x < 0 or x >= 1 << 64 for x in v):
            raise ValueError("missing, invalid or interleaved boot records")
        sequence[kind] += 1
        if kind == "J":
            epoch, ring, fence, queue, submit, start, end, retire, stamps, replay, age = v
            if max(epoch, ring, fence, stamps, replay, age) >= 1 << 32:
                raise ValueError("out-of-range job field")
            key = epoch, ring, fence
            if key in jobs or ring > 1 or not fence:
                raise ValueError("ambiguous producer identity")
            jobs[key] = v[3:]
        else:
            # Frame stores a 64-bit request, then six uint32_t fields.
            if max(v[1:7]) >= 1 << 32:
                raise ValueError("out-of-range display field")
            if not v[0] or v[0] in requests:
                raise ValueError("missing or repeated display request")
            requests.add(v[0])
            frames.append(v)
    if not frames:
        raise ValueError("no display observations")
    good, bad = [], []
    for request, epoch, producer, r0, r1, target, marks, query, surface, glob, flip, latch in frames:
        def reject(why):
            bad.append(dict(request=request, reason=why, flags=marks))
        if marks & (0xF00 | 0x11) or marks & ~0x1F7F:
            reject("fault, timeout, recovery or global fallback")
            continue
        # The two pending bits describe the first surface query. Bit 5
        # records early release on a surface fence before global completion.
        if (bool(marks & 2) != bool(r0) or bool(marks & 4) != bool(r1)
                or bool(marks & 32) != (bool(marks & 64) and not glob)):
            reject("inconsistent surface fence observation")
            continue
        if not producer or not target or r1 or r0 not in (0, producer) or ((target-producer) & 0xffffffff) >= 256:
            reject("unknown or ambiguous surface writer")
            continue
        job = jobs.get((epoch, 0, producer))
        if not job:
            reject("missing retirement")
            continue
        queue, submit, start, end, retire, stamps, replay, age = job
        if replay or age >= 64 or stamps != 31 or not 0 < start < end:
            reject("invalid or recycled CP stamps")
            continue
        if not (0 < submit <= query <= surface <= flip <= latch and submit <= retire
                and (not glob or query <= glob <= flip) and (marks & 64 or glob)):
            reject("invalid clock order or missing fence observation")
            continue
        # CP AON is independent of mach_absolute_time. No absolute subtraction
        # between clocks. Retirement work may run after display sees the fence.
        good.append(dict(request=request, queue=queue, ring=0, epoch=epoch, fence=producer,
                         submit_us=submit, cp_start_ticks=start, cp_end_ticks=end,
                         cp_ns=((end-start)*625+6)//12, retire_us=retire,
                         query_us=query, surface_ready_us=surface, global_ready_us=glob or None,
                         flip_us=flip, latch_us=latch, latch_source="vsync" if marks & 4096 else "poll",
                         submit_to_display_us=latch-submit, flip_to_latch_us=latch-flip))
    return dict(jobs=len(jobs), frames=good, excluded=bad)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("boot_log", type=Path)
    with parser.parse_args().boot_log.open(errors="replace") as src:
        print(json.dumps(read_frames(src), indent=2))
