#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Join the CPU phases of xMetal's direct scanout wait to each 120-frame timing group.

Read only scanout timing messages, never emit raw records. No hardware time,
app rate, or panel FPS is inferred. Each rank is for a single 120-frame group.
"""

import argparse
import json
import re
from collections import Counter
from pathlib import Path
from datetime import datetime, timezone

# Keep this analyzer independent of kernel counters and the vote analyzer.
# Accept one compact log or the paired host JSONL stream per invocation.
BACKBOARD = re.compile(r"\bbackboardd(?:\([^)]*\))?\[(\d+)(?::[a-f0-9]+)?\] ")
STAGES = ("client_us", "commit_us", "wait_us", "other_us")
STATS = ("mean", "p50", "p90", "p95", "p99", "max")
TIMING = re.compile(
    r"xMetal scanout timing gen=(\d+) seq=(\d+) n=120 path="
    r"(encoded_cs|opaque_cs|convert_fs|opaque_fs|mixed)"
    + "".join(" " + stage + r"=(\d{1,10}(?:/\d{1,10}){5})" for stage in STAGES)
    + "$"
)


def stages(match):
    rows = {}
    for name, item in zip(STAGES, match.groups()[3:]):
        values = list(map(int, item.split("/")))
        if values[1:] != sorted(values[1:]) or values[0] > values[-1] or values[-1] >= 2**32:
            raise ValueError
        rows[name] = dict(zip(STATS, values))
    # Mean of sums differs from sum of three floored means by at most 2.
    parts = [rows[key] for key in STAGES[1:]]
    if rows["client_us"]["mean"] - sum(s["mean"] for s in parts) not in range(3):
        raise ValueError
    if any(s[k] > rows["client_us"][k] for s in parts for k in STATS):
        raise ValueError
    return rows


def decode(raw):
    if raw.startswith(b"["):
        pair = json.loads(raw)
        if not isinstance(pair, list) or len(pair) != 2 or not all(isinstance(v, str) for v in pair):
            raise ValueError
        now = datetime.fromisoformat(pair[0])
        if now.tzinfo is None:
            raise ValueError
        return "host_receipt", now, pair[1].rstrip()
    stamp, _, body = raw[11:].partition(b" ")
    if not body or raw[10:11] != b" ":
        raise ValueError
    # Offset only normalizes compact timestamps for the shared window parser.
    now = datetime.fromisoformat((raw[:11] + stamp).decode()).replace(tzinfo=timezone.utc)
    return "compact", now, body.decode("utf-8", "replace").rstrip()


PCT = ((60, "p50"), (108, "p90"), (114, "p95"), (119, "p99"), (120, "max"))


def frame_limits(row):
    # Bound each unknown sample with its neighboring order statistics.
    # Floor division in the driver discards at most 119 us from the sum.
    lower = [0] * 120
    upper = [row["max"]] * 120
    for k, name in PCT:
        lower[k - 1 :] = [row[name]] * (121 - k)
    for k, name in reversed(PCT):
        upper[:k] = [row[name]] * k
    total = 120 * row["mean"]
    if sum(lower) > total + 119 or sum(upper) < total:
        raise ValueError("infeasible order statistics")


PHASES = ("dispatch", "lock", "prepare", "submit", "order", "fence", "retire", "notify")
ROWS = (b"xMetal scanout timing ", b"xMetal scanout wait ")
WAIT = re.compile(
    r"xMetal scanout wait gen=(\d{1,20}) seq=(\d{1,20}) n=120 path="
    r"(encoded_cs|opaque_cs|convert_fs|opaque_fs|mixed) valid=(\d{1,3})"
    r"(?: missing=(\d{1,3})|"
    + "".join(" " + field + r"_us=(\d{1,10})/(\d{1,10})" for field in PHASES)
    + ")$"
)


def accept_parts(m):
    if not m:
        raise ValueError("bad format")
    valid = int(m[4])
    if m[5] is not None:
        if valid >= 120 or 120 - valid != int(m[5]):
            raise ValueError("bad count")
        return valid, None
    if valid != 120:
        raise ValueError("partial group showing stats")
    values = list(map(int, m.groups()[5:]))
    if max(values) >= 2**32:
        raise ValueError("overflow")
    return valid, {k: [values[2 * i], values[2 * i + 1]] for i, k in enumerate(PHASES)}


def agree(stage, parts):
    # Mean of a sum of eight integer columns exceeds the sum of their
    # individually floored means by at most seven microseconds.
    wait = stage["wait_us"]
    delta = wait["mean"] - sum(mean for mean, _ in parts.values())
    if not 0 <= delta < len(PHASES):
        return False
    for mean, p95 in parts.values():
        if mean > wait["mean"] or p95 > wait["p95"]:
            return False
        # p95 is element 114 (one-based) in the sorted list of 120.
        # Seven elements must be >= p95, and at most six are greater.
        if not 7 * p95 <= 120 * mean + 119 or 120 * mean > 114 * p95 + 6 * wait["max"]:
            return False
    return True


def analyze(lines):
    records = [{}, {}]
    excluded = set()
    diag = Counter()
    kind = None
    for line in lines:
        if not any(tag in line for tag in ROWS):
            continue
        if not line.endswith(b"\n") or len(line) > 1024 * 1024:
            diag["truncated"] += 1
            continue
        try:
            source, dt, msg = decode(line)
        except (ValueError, OverflowError):
            diag["bad_encoding"] += 1
            continue
        process = BACKBOARD.search(msg)
        if not process:
            continue
        if source != kind and kind is not None:
            raise ValueError("Mixed clocks or capture types")
        kind = source
        split = int("xMetal scanout wait " in msg)
        category = "parts" if split else "timing"
        try:
            if split:
                m = WAIT.search(msg)
                row = accept_parts(m)
            else:
                m = TIMING.search(msg)
                if not m:
                    raise ValueError
                row = stages(m)
                for stage in row.values():
                    frame_limits(stage)
            key = int(m[1]), int(m[2]), int(process[1])
            if max(key) >= 2**64:
                raise ValueError
        except (ValueError, OverflowError):
            diag["bad_" + category] += 1
            continue
        table = records[split]
        if key in table:
            if table[key][1:] != (m[3], row):
                excluded.add(key)
                diag["conflict_" + category] += 1
            else:
                diag["duplicate_" + category] += 1
            continue
        table[key] = dt.astimezone(timezone.utc), m[3], row

    timings, parts = records
    groups, count = [], Counter()
    # Pair within one compositor process, never across a relaunch.
    for key in sorted(set(timings) | set(parts)):
        if key in excluded:
            count["conflict"] += 1
            continue
        if key not in timings:
            count["parts_without_timing"] += 1
            continue
        if key not in parts:
            count["timing_without_parts"] += 1
            continue
        stamp, path, stage = timings[key]
        arrival, other, (valid, phases) = parts[key]
        if abs((stamp - arrival).total_seconds()) > 1:
            count["clock_gap"] += 1
            continue
        if path != other or (phases and not agree(stage, phases)):
            count["inconsistent"] += 1
            continue
        entry = dict(
            generation=key[0],
            sequence=key[1],
            time=stamp.isoformat(timespec="milliseconds"),
            path=path,
            client_mean_us=stage["client_us"]["mean"],
            wait_mean_us=stage["wait_us"]["mean"],
            wait_p95_us=stage["wait_us"]["p95"],
            valid=valid,
        )
        if phases:
            count["complete"] += 1
            entry["cpu_phase_mean_p95_us"] = phases
        else:
            count["incomplete"] += 1
            entry["missing"] = 120 - valid
        groups.append(entry)
    groups.sort(key=lambda g: g["time"])
    means = {}
    for path in sorted({g["path"] for g in groups}):
        full = [g for g in groups if g["path"] == path and g["valid"] == 120]
        if full:
            means[path] = dict(
                complete_groups=len(full),
                frames=120 * len(full),
                avg_of_group_means_us={
                    k: round(sum(g["cpu_phase_mean_p95_us"][k][0] for g in full) / len(full), 3)
                    for k in PHASES
                },
            )
    return dict(
        clock=kind,
        timing_rows=len(timings),
        parts_rows=len(parts),
        counts=dict(count),
        diagnostics=dict(diag),
        by_path=means,
        groups=groups,
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", type=Path)
    parser.add_argument(
        "--require-full",
        action="store_true",
        help="Require at least one full pair and no damaged, unmatched or partial records.",
    )
    args = parser.parse_args()
    with args.log.open("rb") as source:
        try:
            result = analyze(source)
        except ValueError as exc:
            parser.error(str(exc))
    print(json.dumps(result, indent=2))
    if args.require_full and (
        set(result["counts"]) != {"complete"}
        or any(not k.startswith("duplicate_") for k in result["diagnostics"])
    ):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
