#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Join one PLK110 kernel log and the same boot's compact xMetal log.

Report only recorded facts. An IB address can recur across VMs, an IB can
contain many draws and the CP may have prefetched another packet already.
"""
import argparse
import json
from pathlib import Path
import re


JOB = re.compile(
    r"Infiniti GPU job: fence=(\d+) pid=(-?\d+) asid=(\d+) queue=(\d+) ctx=(\d+) "
    r"rb=\w+:\w+ rp_in=([01]) ibs=(\d+) bytes=(\d+) br_index=(-?\d+) "
    r"br_bytes=(\d+) child_delta=(0x[\da-fA-F]+|0) us=(\d+)$")
PID = re.compile(r"([\w.-]+)\[(\d+)(?::[\da-fA-F]+)?\]")
HEADER = re.compile(r"xMetal fault IB fence=(\d+) segment=(\d+)/(\d+) total=(\d+)")
IB = re.compile(
    r" (\d+)=(\d+)\+(\d+) e(\d+) b(\d+) c(\d+)\+(\d+) m(\d+) (\d+)x(\d+) t(\d+)x(\d+) "
    r"a(\d+) s(\d+) r([\da-f]+) f([\da-f]+) x([\da-f]+)")
FIELDS = ("index", "first", "count", "engine", "bytes", "child_offset", "child_bytes",
          "mode", "width", "height", "tile_width", "tile_height", "colors", "samples",
          "read", "fetch", "flags")
ENGINES = ("blit", "buffers", "textures", "texture_to_buffer", "draw", "a2d", "timestamp")
MODES = ("unspecified", "sysmem", "gmem", "gmem_compressed")


def decode(line, start):
    result = []
    while start < len(line):
        m = IB.match(line, start)
        if not m or len(result) == 8:
            return []
        row = dict(zip(FIELDS, (int(v, 16 if i >= 14 else 10) for i, v in enumerate(m.groups()))))
        if (row["engine"] >= len(ENGINES) or row["mode"] >= len(MODES)
                or not row["count"] or not row["bytes"] or row["bytes"] % 4):
            return []
        row["engine"] = ENGINES[row["engine"]]
        row["mode"] = MODES[row["mode"]]
        result.append(row)
        start = m.end()
    return result


def correlate(job, lines):
    fence, pid, asid, queue, ctx, rp_in, count, total, index, length, delta, us = job
    out = dict(fence=fence, pid=pid, asid=asid, queue=queue, context=ctx, rp_in=bool(rp_in),
               ibs=count, br_index=index, submitted_us=us)
    if pid <= 0 or not 0 <= index < count <= 128:
        return dict(out, correlation="no_unique_root")
    records = {}
    identity = None
    for raw in lines:
        line = raw.rstrip()
        h = HEADER.search(line)
        if not h or int(h[1]) != fence:
            continue
        who = PID.search(line, 0, h.start())
        if not who or int(who[2]) != pid:
            continue
        _, seg, nseg, n = map(int, h.groups())
        key = (who[1], seg, nseg)
        entries = decode(line, h.end())
        if n != count or not 1 <= seg <= nseg or identity not in (None, key) or not entries:
            return dict(out, correlation="inconsistent_trace")
        identity = key
        for row in entries:
            k = row["index"]
            if k >= n or (k in records and records[k] != row):
                return dict(out, correlation="inconsistent_trace")
            records[k] = row
    if len(records) != count:
        return dict(out, correlation="missing_trace", recorded=len(records))
    if (sum(r["bytes"] for r in records.values()) != total or records[index]["bytes"] != length
            or any(records[i]["first"] + records[i]["count"] != records[i+1]["first"]
                   for i in range(count - 1))):
        return dict(out, correlation="inconsistent_trace")
    name, segment, segments = identity
    root = records[index]
    child = "unavailable"
    if root["child_bytes"] and delta != 0xffffffff:
        child = "same_offset" if delta == root["child_offset"] else "other_offset"
    return dict(out, process=name, segment=segment, segments=segments, correlation="root_metadata",
                root=root, render_child=child)


def summarize(kernel, userspace):
    faults = set()
    jobs = {}
    for raw in kernel:
        if m := re.search(r"Infiniti GPU fault: stall=(\d+)\b", raw):
            faults.add(int(m[1]))
        if m := JOB.search(raw.rstrip()):
            row = tuple(int(v, 0) for v in m.groups())
            if row[0] in jobs and jobs[row[0]] != row:
                raise ValueError("conflicting job history, provide logs from one boot")
            jobs[row[0]] = row
    if len(faults) > 1:
        raise ValueError("multiple stalls, select one snapshot")
    stall = next(iter(faults), 0) or None
    traces, pending = [], set()
    for line in userspace:
        if "xMetal fault IB " in line:
            traces.append(line)
        if m := re.search(r"xMetal session stopped .*last=(\d+) pending=(\d+)", line):
            who = PID.search(line, 0, m.start())
            if who and int(m[2]):
                pending.add((int(m[1]), int(who[2]), who[1]))
    return dict(fault_reported=bool(faults), stall=stall,
                pending=[dict(last=f, pid=p, process=n) for f, p, n in sorted(pending)],
                jobs=[correlate(jobs[n], traces) for n in sorted(jobs)])


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("kernel", type=Path)
    cli.add_argument("compact", type=Path, help="log show --style compact for the same boot")
    args = cli.parse_args()
    try:
        with args.kernel.open(errors="replace") as k, args.compact.open(errors="replace") as u:
            print(json.dumps(summarize(k, u), indent=2))
    except (OSError, ValueError) as exc:
        cli.error(str(exc))
