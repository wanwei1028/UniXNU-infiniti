#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Offline wait timing tests. No device data is required."""

import json
import runpy
from pathlib import Path

mod = runpy.run_path(str(Path(__file__).with_name("summarize-xMetal-waits.py")))
analyze, PHASES = mod["analyze"], mod["PHASES"]


def line(data, name="backboardd[40]"):
    return (json.dumps(["2026-12-15T10:54:01.004+00:00", f"{name} : {data}"]) + "\n").encode()


def stats(value):
    return "/".join([str(value)] * 6)


def main():
    common = "gen=1 seq=120 n=120 path=encoded_cs"
    start = "xMetal scanout timing " + common
    wait = "xMetal scanout wait " + common
    timing = line(
        f"{start} client_us={stats(100)} commit_us={stats(1)} wait_us={stats(80)} other_us={stats(19)}"
    )
    values = "".join(f" {k}_us=10/10" for k in PHASES)
    parts = line(wait + " valid=120" + values)
    partial = line(wait + " valid=118 missing=2")
    z = analyze([timing, parts])
    assert z["counts"] == {"complete": 1}
    assert all(v == 10 for v in z["by_path"]["encoded_cs"]["avg_of_group_means_us"].values())
    assert z == analyze([parts, timing])
    assert analyze([timing])["counts"] == {"timing_without_parts": 1}
    assert analyze([parts])["counts"] == {"parts_without_timing": 1}
    assert analyze([parts, timing, parts])["diagnostics"] == {"duplicate_parts": 1}
    assert analyze([parts, partial, timing])["counts"] == {"conflict": 1}
    assert analyze([timing, partial])["counts"] == {"incomplete": 1}
    assert not analyze([partial, timing])["by_path"]
    assert analyze([timing, partial])["groups"][0]["missing"] == 2
    assert (
        analyze([timing, partial.replace(b"valid=118 missing=2", b"valid=0 missing=120")])["groups"][0][
            "missing"
        ]
        == 120
    )
    assert analyze([timing, parts.replace(b"encoded_cs", b"mixed")])["counts"] == {"inconsistent": 1}
    for a, b in [(b"10/10", b"10/81"), (b"10/10", b"11/10"), (b"10/10", b"1/1")]:
        assert analyze([timing, parts.replace(a, b, 1)])["counts"] == {"inconsistent": 1}
    for bad in [
        partial.replace(b"missing=2", b"missing=1"),
        parts.replace(b"valid=120", b"valid=119"),
        partial.replace(b"118", b"120"),
        parts.replace(b"10/10", b"4294967296/0"),
        line(wait + " valid=120"),
    ]:
        assert analyze([timing, bad])["diagnostics"] == {"bad_parts": 1}
    assert analyze([parts[:91] + b"\n"])["diagnostics"] == {"bad_encoding": 1}
    assert analyze([parts[:-1]])["diagnostics"] == {"truncated": 1}
    assert not analyze([parts.replace(b"backboardd", b"other")])["counts"]
    print(
        "PASS valid, incomplete, reordered, unmatched, duplicate, malformed, conflicting and out-of-range wait groups"
    )
    other = parts.replace(b"backboardd[40]", b"backboardd[42]")
    assert analyze([timing, other])["counts"] == {"timing_without_parts": 1, "parts_without_timing": 1}
    assert analyze([timing, parts.replace(b"10:54", b"10:56")])["counts"] == {"clock_gap": 1}

    def compact(b):
        return b"2026-12-15 10:54:01.004 " + json.loads(b)[1].encode() + b"\n"

    assert analyze([compact(parts), compact(timing)])["groups"] == z["groups"]
    try:
        analyze([parts, compact(timing)])
    except ValueError as err:
        assert "Mixed clocks" in str(err)
    else:
        raise AssertionError("mixed clocks accepted")
    assert "backboardd" not in json.dumps(z)
    print("PASS mixed-clock rejection, cross-process isolation, timestamp skew, compact/JSONL parity")


if __name__ == "__main__":
    main()
