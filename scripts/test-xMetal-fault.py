#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Exercise fault correlation with compact log fragments, no device access."""
from pathlib import Path
import runpy
import unittest

summarize = runpy.run_path(str(Path(__file__).with_name("summarize-xMetal-fault.py")))["summarize"]
FAULT = "[ 124.561598]: Infiniti GPU fault: stall=1370 selector=4 status=0 fences=0:0(0)"
JOB = ("Infiniti GPU job: fence=1370 pid=62 asid=5 queue=44 ctx=2 rb=0x80:0x90 rp_in=1 "
       "ibs=2 bytes=1088 br_index=1 br_bytes=1024 child_delta=0x13c0 us=124000000")
PROCESS = "22:48:01.542 E backboardd[62:9e2] (xMetal) "
TRACE = PROCESS + "xMetal fault IB fence=1370 segment=2/3 total=2"
FIRST = " 0=12+1 e0 b64 c0+0 m0 0x0 t0x0 a0 s0 r0 f0 x0"
DRAW = " 1=13+68 e4 b1024 c5056+8080 m3 1272x2772 t1272x1392 a2 s2 r3 f1 x1f"


class FaultCorrelation(unittest.TestCase):
    def test_history_missing(self):
        user = PROCESS + "xMetal session stopped line=1239 status=e00002d8 last=1370 pending=1"
        old = summarize([FAULT], [user])
        self.assertEqual(old["stall"], 1370)
        self.assertEqual(old["pending"], [{"last": 1370, "pid": 62, "process": "backboardd"}])
        self.assertEqual(old["jobs"], [])
        self.assertFalse(summarize([], [])["fault_reported"])

    def test_segments(self):
        for trace in ([TRACE + DRAW, TRACE + FIRST], [TRACE + FIRST + DRAW] * 2):
            result = summarize([FAULT, JOB], trace)["jobs"][0]
            self.assertEqual(result["segment"], 2)
            self.assertEqual(result["render_child"], "same_offset")
            ib = result["root"]
            self.assertEqual((ib["first"], ib["count"], ib["flags"]), (13, 68, 31))
            self.assertEqual((ib["mode"], ib["engine"]), ("gmem_compressed", "draw"))

    def test_separate_fences_and_processes(self):
        user = TRACE + FIRST + DRAW
        for stale in (user.replace("[62:", "[63:"), user.replace("1370", "1371"), TRACE + FIRST):
            out = summarize([JOB], [stale])["jobs"][0]
            self.assertEqual(out["correlation"], "missing_trace")
        more = JOB.replace("1370", "1371").replace("pid=62", "pid=144")
        jobs = summarize([FAULT, JOB, more], [user])["jobs"]
        self.assertIn("root", jobs[0])
        self.assertNotIn("root", jobs[1])

    def test_invalid_or_conflicting(self):
        for stale in (DRAW[:-1].rsplit(" x", 1)[0], DRAW.replace("13+", "14+"),
                      DRAW.replace("b1024", "b2048"), DRAW.replace("e4", "e9")):
            self.assertNotIn("root", summarize([JOB], [TRACE + FIRST + stale])["jobs"][0])
        for index in (-2, -1, 2):
            job = JOB.replace("index=1", f"index={index}")
            self.assertNotIn("root", summarize([job], [TRACE + FIRST + DRAW])["jobs"][0])
        for other in (JOB.replace("pid=62", "pid=63"), FAULT.replace("1370", "1400")):
            with self.assertRaises(ValueError):
                summarize([FAULT, JOB, other], [])

    def test_child_is_advisory(self):
        for delta, label in (("0xffffffff", "unavailable"), ("0", "other_offset")):
            job = JOB.replace("0x13c0", delta)
            self.assertEqual(summarize([job], [TRACE + FIRST + DRAW])["jobs"][0]["render_child"], label)


if __name__ == "__main__":
    unittest.main()
