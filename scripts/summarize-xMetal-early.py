#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Check early-retire execution in a single Infiniti kernel log or USB relay.

Counters refer to swap offers, not physical panel refreshes or application FPS.
Use a final idle window for --require-clean. A live sample can be in flight.
"""

import argparse
import json
from pathlib import Path
import re

MARKER = b"Infiniti GPU: ready="
ROW = re.compile(
    r"Infiniti GPU: ready=([01]) fault=([01]) .*? gop=(\d{1,20})/(\d{1,20})/"
    r"(\d{1,20})/(\d{1,20})(?: early=(\d{1,20})/(\d{1,20}))? marks="
)
KERNEL = re.compile(r"\bkernel(?:\.development)?\[0(?::[a-f0-9]+)?\] ")
COUNTERS = ("offered", "completed", "failed", "abandoned", "early", "early_failed")


def analyze(stream):
    samples = unhealthy = malformed = 0
    first = last = source = None
    for line in stream:
        if MARKER not in line:
            continue
        if len(line) > (1 << 20) or not line.endswith(b"\n"):
            malformed += 1
            continue
        try:
            if line.startswith(b'["'):
                pair = json.loads(line)
                if (
                    not isinstance(pair, list)
                    or len(pair) != 2
                    or not all(isinstance(x, str) for x in pair)
                ):
                    raise ValueError
                msg = pair[1]
                if not KERNEL.search(msg):
                    continue
                kind = "relay"
            else:
                msg = line.decode("utf-8", "replace")
                kind = "kernel"
            m = ROW.search(msg)
            if not m:
                raise ValueError
            row = tuple(int(v) for v in m.groups()[2:] if v is not None)
            if any(v >= 1 << 64 for v in row):
                raise ValueError
        except (ValueError, OverflowError, RecursionError):
            malformed += 1
            continue
        if source and kind != source:
            raise ValueError("Mixed capture types")
        if last and (len(row) != len(last) or any(a < b for a, b in zip(row, last))):
            raise ValueError("Mixed versions, reversed counters or multiple boots")
        source = kind
        samples += 1
        unhealthy += int(m[1] != "1" or m[2] != "0")
        if first is None:
            first = row
        last = row

    report = dict(
        samples=samples, unhealthy=unhealthy, malformed=malformed, source=source, observed=None, clean=False
    )
    if not last:
        return report
    delta = dict(zip(COUNTERS, (b - a for a, b in zip(first, last))))
    report.update(last=dict(zip(COUNTERS, last)), delta=delta)
    if len(last) == len(COUNTERS):
        offered, completed, failed, abandoned, early, late = last
        report["observed"] = early > 0
        report["clean"] = bool(
            not (malformed or unhealthy or failed or abandoned or late)
            and samples > 1
            and delta["early"] > 0
            and delta["completed"] > 0
            and 0 < early <= completed == offered
        )
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", type=Path)
    parser.add_argument(
        "--require-clean",
        action="store_true",
        help="Require advancing early retirements, drained offers and zero errors.",
    )
    args = parser.parse_args()
    try:
        with args.log.open("rb") as stream:
            report = analyze(stream)
    except (ValueError, OSError) as exc:
        parser.error(str(exc))
    print(json.dumps(report, indent=2))
    if args.require_clean and not report["clean"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
