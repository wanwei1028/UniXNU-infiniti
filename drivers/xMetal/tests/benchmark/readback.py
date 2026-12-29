#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Check a saved GradientReadback --verify[-system]-modes transcript, never a timing input."""
import argparse
from datetime import datetime, timezone
from hashlib import sha256
import json
from pathlib import Path
import re
from uuid import uuid4

from capture import Invalid, MODES, OUTPUT_PIXELS, SCENES, require


def inspect(raw, status):
    require(type(status) is int and status == 0, "readback did not exit successfully")
    require(0 < len(raw) <= 16_384, "empty or oversized readback transcript")
    try:
        lines = raw.decode("utf-8").splitlines()
    except UnicodeDecodeError as error:
        raise Invalid("expected UTF-8 stdout") from error
    registry = re.fullmatch(r"xMetal registryID=0x([a-fA-F0-9]{1,16})", lines[0])
    if registry:
        require(int(registry[1], 16) > 0, "missing registryID")
        source, paths = "xMetal transcript", MODES
    else:
        require(re.fullmatch(r"Apple reference on .+", lines[0]), "unrecognized readback header")
        source, paths = "Apple reference transcript", ("Apple shared", "Apple private")
    expected = []
    for mode in paths:
        for scene in SCENES:
            draws = 4 if scene == "composite" else 1
            expected.append(f"PASS {mode} {scene} {draws} draws, {OUTPUT_PIXELS} output pixels + source + guards")
    require(lines[1:] == expected, "missing, duplicate, altered or failed readback case")
    return dict(verdict="complete-transcript", source=source, cases=len(expected),
                output_pixels=OUTPUT_PIXELS * len(expected), checked_source_and_guards=True,
                transcript_sha256=sha256(raw).hexdigest())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stdout", type=Path)
    parser.add_argument("--exit-status", type=int, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    try:
        with args.stdout.open("rb") as f:
            report = inspect(f.read(16385), args.exit_status)
    except (Invalid, OSError) as error:
        report = dict(verdict="invalid", error=str(error))
    report.update(exit_status=args.exit_status, scope="Transcript only. No GPU timing or device attestation.")
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S.%fZ")
    path = args.out / f"readback-{stamp}-{uuid4().hex[:10]}.json"
    args.out.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    print(json.dumps(dict(report, report=str(path)), sort_keys=True))
    return 0 if report["verdict"] == "complete-transcript" else 2


if __name__ == "__main__":
    raise SystemExit(main())
