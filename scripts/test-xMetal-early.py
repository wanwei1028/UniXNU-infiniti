#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Synthetic queue counters. No kernel, relay or paired device required."""

import json
from pathlib import Path
import runpy
import unittest

analyze = runpy.run_path(str(Path(__file__).with_name("summarize-xMetal-early.py")))["analyze"]


def record(swaps, early=None, relay=False):
    extra = "" if early is None else " early=" + early
    data = f"Infiniti GPU: ready=1 fault=0 calls=25 gop={swaps}{extra} marks=0"
    if relay:
        data = json.dumps(["2026-12-15T11:30:00+00:00", "kernel.development[0] <Notice>: " + data])
    return (data + "\n").encode()


class EarlyTests(unittest.TestCase):
    def test_drained(self):
        for relay in (True, False):
            report = analyze([record("10/9/0/0", "10/0", relay), record("20/20/0/0", "20/0", relay)])
            self.assertTrue(report["clean"])
            self.assertEqual(report["delta"]["completed"], 11)
            self.assertEqual(report["delta"]["early"], 10)
            self.assertNotIn("calls=", json.dumps(report))

    def test_old_no_progress_and_disabled(self):
        self.assertIsNone(analyze([record("11/11/0/0")])["observed"])
        self.assertFalse(analyze([record("11/11/0/0", "0/0")])["observed"])
        one = record("1/1/0/0", "1/0")
        self.assertFalse(analyze([one, one])["clean"])
        self.assertFalse(analyze([])["clean"])

    def test_error_or_pending(self):
        first = record("0/0/0/0", "0/0")
        for swaps, early in (
            ("2/1/1/0", "2/1"),
            ("2/1/0/1", "2/0"),
            ("2/1/0/0", "2/0"),
            ("2/2/0/0", "2/1"),
            ("2/2/0/0", "3/0"),
            ("2/2/0/0", "0/0"),
        ):
            self.assertFalse(analyze([first, record(swaps, early)])["clean"])
        last = record("2/2/0/0", "2/0")
        for damaged in (
            last[:-1],
            last.replace(b"fault=0", b"fault=1"),
            last.replace(b"early=2", b"early=18446744073709551616"),
        ):
            self.assertFalse(analyze([first, damaged, last])["clean"])

    def test_input_separation(self):
        start = record("1/1/0/0", "1/0")
        for other in (record("0/0/0/0", "0/0"), record("2/2/0/0"), record("2/2/0/0", "2/0", True)):
            with self.assertRaises(ValueError):
                analyze([start, other])


if __name__ == "__main__":
    unittest.main()
