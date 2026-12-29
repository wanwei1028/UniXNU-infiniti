#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Synthetic parser and gate tests. No test fixture can receive a device verdict."""
import argparse
from dataclasses import replace
from datetime import datetime, timezone
from hashlib import sha256
from pathlib import Path
import json
import subprocess
import sys
import unittest
from unittest.mock import patch
from uuid import uuid4

import compare
import readback
from capture import (BASELINES, CANDIDATE, GBIF_EVENTS, HEALTH, Invalid, MODES, SCENES, SCHEMA,
                     decode, parse, percentile)


def digest(value):
    return sha256(value.encode()).hexdigest()


def sample(scene="composite", lane=CANDIDATE, number=1, serial=1):
    """Integer fixtures put every lower-is-better metric exactly on its limit."""
    candidate = lane == CANDIDATE
    start = serial * 11_000_000_000
    window = [start, start + 10_000_000_000]
    n = 1000
    ticks = 17280 if candidate else 19200
    beats = 800_000 if candidate else 1_000_000
    base = 1 << 35
    return dict(
        schema=SCHEMA, origin="synthetic", scene=scene, lane=lane, round=number,
        capture_sha256=digest(str(serial)), device_sha256=digest("fixture"), os_build="24A446",
        platform_sha256=digest("platform"), driver_sha256=digest("candidate" if lane in MODES else lane),
        workload_sha256=digest(scene), chip="0x44050a31", width_px=1272, height_px=2772,
        refresh_millihz=120_000, brightness_millinits=100_000, window_ns=window,
        warmup_frames=120, cpu_encode_ns=[750_000 if candidate else 1_000_000] * n,
        gpu=dict(source="a840-frame-post-bv", ticks_hz=19_200_000,
                 interval_ticks=[[base + i*160_000, base + i*160_000 + ticks] for i in range(n)]),
        pso=dict(suite_sha256=digest("PSO"), cold_ns=[8000 if candidate else 10000] * 20,
                 cached_ns=[700 if candidate else 1000] * 20),
        clock=dict(source="measured-clock-tsens",
                   samples=[[i*100_000_000, 1_500_000, 2_000_000, 800_000, 41000, 40500, 39900]
                            for i in range(101)]),
        gbif=dict(source="a840-gbif", window_ns=list(window), events=list(GBIF_EVENTS),
                  start_beats=[base] * 8, end_beats=[base + beats] * 8, generation=[8, 8],
                  exclusive=True, foreign_submissions=0,
                  calibration=dict(generation=8, bytes_per_beat=32, known_bytes=[3200, 3200],
                                   measured_beats=[100, 100])),
        energy=dict(source="external-meter", scope="device", meter_sha256=digest("meter"),
                    window_ns=list(window), start_uj=base, end_uj=base + (85_000 if candidate else 100_000)),
        pixels=dict(checked=2*1272*2772, mismatched=0, expected_sha256=digest("reference"),
                    actual_sha256=digest("reference"), guard_errors=0, source_errors=0),
        status=dict.fromkeys(HEALTH, 0) | dict(completed_frames=n, peak_in_flight=3,
                                               ib2_batches=n, repeated_upload_pages=0 if lane in MODES else 256))


def stream():
    serial = 0
    for scene in SCENES:
        for n in range(1, 6):
            serial += 1
            yield sample(scene, compare.HISTORIC, n, serial)
    for scene in SCENES:
        live = [lane for lane in BASELINES + MODES if lane != compare.HISTORIC]
        for n in range(1, 6):
            for lane in live if n % 2 else reversed(live):
                serial += 1
                yield sample(scene, lane, n, serial)


def altered(row, path, value):
    keys = path.split(".")
    owner = row
    for key in keys[:-1]:
        owner = owner[int(key) if key.isdigit() else key]
    final = keys[-1]
    owner[int(final) if final.isdigit() else final] = value
    return row


class Checks(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.windows = [parse(row, fixture=True) for row in stream()]
        cls.at = next(i for i, w in enumerate(cls.windows)
                      if w.scene == "composite" and w.lane == CANDIDATE and w.number == 1)

    def matrix(self, **updates):
        rows = list(self.windows)
        rows[self.at] = replace(rows[self.at], **updates)
        return rows

    def test_boundaries(self):
        result = compare.evaluate(self.windows)
        self.assertEqual(result["verdict"], "fixture")
        self.assertEqual(result["failures"], [])
        self.assertEqual(len(result["comparisons"]), 72)
        row = result["windows"][self.at]
        self.assertEqual(row["metrics"]["gbif_read_B"], 102400)
        self.assertEqual(row["metrics"]["gbif_write_B"], 102400)
        self.assertEqual(row["metrics"]["energy_nJ"], 85000)
        self.assertEqual(row["metrics"]["gpu_p95_ns"], 900000)
        self.assertEqual(percentile([1] * 950 + [2] * 50, 95), 1)
        self.assertEqual(percentile([1] * 949 + [2] * 51, 95), 2)
        for gate in result["comparisons"]:
            if gate["required_reduction_pct"] > 0:
                self.assertEqual(gate["median_reduction_pct"], gate["required_reduction_pct"])

    def test_no_rounding_to_pass(self):
        for key in (*compare.LIMITS, "gbif_total_B"):
            with self.subTest(key=key):
                rows = []
                for w in self.windows:
                    if w.scene == "composite" and w.lane == CANDIDATE and w.number >= 3:
                        w = replace(w, metric=dict(w.metric, **{key: w.metric[key] + 1}))
                    rows.append(w)
                result = compare.evaluate(rows)
                self.assertEqual(set(result["failures"]), {f"composite/{b}/{key}" for b in BASELINES})

    def test_one_regression_cannot_hide_behind_median(self):
        metric = dict(self.windows[self.at].metric, cpu_p95_ns=1_030_000)
        self.assertFalse(compare.evaluate(self.matrix(metric=metric))["failures"])
        metric["cpu_p95_ns"] += 1
        result = compare.evaluate(self.matrix(metric=metric))
        self.assertEqual(len(result["failures"]), 3)
        for gate in result["comparisons"]:
            if not gate["met"]:
                self.assertEqual(gate["regression_rounds"], [1])

    def test_qualified_two_port(self):
        row = sample()
        g = row["gbif"]
        for k in ("events", "start_beats", "end_beats"):
            g[k] = g[k][:4]
        g["calibration"]["measured_beats"] = [95, 105]
        w = parse(row, fixture=True)
        self.assertEqual(w.metric["gbif_total_B"], 102400)
        self.assertEqual(w.platform[-1], 2)

    def test_structural_rejections(self):
        for raw in (b'{"k":1,"k":2}', b'1.0', b'NaN', b'Infinity', b'{}{}', b'\xff', b''):
            with self.subTest(raw=raw), self.assertRaises(Invalid):
                decode(raw)
        with self.assertRaises(Invalid):
            parse(sample())
        for key in sample():
            data = sample()
            del data[key]
            with self.subTest(missing=key), self.assertRaises(Invalid):
                parse(data, fixture=True)
        for key, wrong in (
                ("chip", "other"), ("schema", 1), ("width_px", 64), ("refresh_millihz", 60_000),
                ("origin", "model"), ("scene", "noop"), ("round", True), ("lane", "unknown"),
                ("warmup_frames", 0), ("cpu_encode_ns", [5]*999), ("cpu_encode_ns.600", 0),
                ("gpu.source", "cp-pre-bv"), ("gpu.source", "cpu-submit-retire"), ("gpu.ticks_hz", 1000),
                ("gpu.interval_ticks.0", [2, 1]), ("gpu.interval_ticks.999.1", 1 << 50),
                ("gpu.interval_ticks.12", [5, 8]), ("gpu.interval_ticks", [[1, 2]]),
                ("pso.cold_ns", []), ("pso.cached_ns.10", False), ("pso.suite_sha256", ""),
                ("clock.source", "requested"), ("clock.samples.2.0", 300_000_000),
                ("clock.samples.100.0", 9_990_000_000), ("clock.samples.0.0", 1),
                ("clock.samples.0.1", 0), ("clock.samples.1.3", -1),
                ("gbif.foreign_submissions", 1), ("gbif.generation.0", 7),
                ("gbif.calibration.generation", 7), ("gbif.events.4", 0), ("gbif.end_beats.6", 1),
                ("gbif.end_beats.6", 1 << 65), ("gbif.end_beats", [1 << 35]*8),
                ("gbif.calibration.measured_beats.0", 106), ("gbif.calibration.bytes_per_beat", 16),
                ("gbif.exclusive", 1), ("gbif.window_ns.0", 1), ("gbif.source", "predicted"),
                ("energy.source", "modeled"), ("energy.end_uj", 1), ("energy.window_ns.1", 2),
                ("energy.meter_sha256", "0" * 64), ("pixels.checked", 1),
                ("pixels.checked", 1272*2772),
                ("pixels.actual_sha256", None), ("status.timeouts", -1), ("status.timeouts", None)):
            with self.subTest(key=key, value=str(wrong)[:30]), self.assertRaises(Invalid):
                parse(altered(sample(), key, wrong), fixture=True)

    def test_correctness_and_stability_gates(self):
        for key, value in ([(f"status.{key}", 1) for key in HEALTH] + [
                ("pixels.mismatched", 1), ("pixels.guard_errors", 1), ("pixels.source_errors", 1),
                ("pixels.actual_sha256", digest("incorrect")), ("status.repeated_upload_pages", 1),
                ("status.completed_frames", 999), ("status.ib2_batches", 0),
                ("status.peak_in_flight", 1), ("status.peak_in_flight", 4)]):
            with self.subTest(key=key):
                w = parse(altered(sample(), key, value), fixture=True)
                result = compare.evaluate(self.matrix(failures=w.failures))
                self.assertTrue(result["failures"])

    def test_matrix_rejections(self):
        w = self.windows[self.at]
        other = self.windows[0]
        for name, updates in (
                ("duplicate capture", dict(capture=other.capture)), ("different phone", dict(platform=("b",))),
                ("mixed provenance", dict(fixture=False)), ("different input", dict(workload=("x",))),
                ("overlap", dict(start=other.start)), ("different driver", dict(driver=other.driver)),
                ("sustained clock shift", dict(freq=dict(w.freq, gpu_khz=824001))),
                ("overheated", dict(hot=[43001, 40500, 39900]))):
            with self.subTest(name=name), self.assertRaises(Invalid):
                compare.evaluate(self.matrix(**updates))
        self.assertFalse(compare.evaluate(self.matrix(freq=dict(w.freq, gpu_khz=824000)))["failures"])
        for matrix in (self.windows[:-1], self.windows + [w], self.matrix(number=2)):
            with self.assertRaises(Invalid):
                compare.evaluate(matrix)

    def test_order(self):
        for scene in SCENES:
            windows = list(self.windows)
            for i, w in enumerate(windows):
                if w.scene == scene and w.lane == CANDIDATE and w.number % 2 == 0:
                    before = next(k for k, x in enumerate(windows)
                                  if x.scene == scene and x.lane == "NativeMetal" and x.number == w.number)
                    older = windows[before]
                    windows[before] = replace(older, start=w.start, end=w.end)
                    windows[i] = replace(w, start=older.start, end=older.end)
            with self.assertRaisesRegex(Invalid, "fixed order"):
                compare.evaluate(windows)

    def test_archive(self):
        with destination() as out:
            source = out / "synthetic.jsonl"
            with source.open("w") as f:
                for row in stream():
                    f.write(json.dumps(row, separators=(",", ":")) + "\n")
            # Only this test may route synthetic records into the gate evaluator.
            with patch.object(compare, "parse", lambda d: parse(d, fixture=True)):
                report, result = compare.compare(source, out)
            self.assertTrue(report.is_file())
            self.assertEqual(result["verdict"], "fixture")
            self.assertEqual(result["source"], "synthetic")
            self.assertEqual(result["input_sha256"], sha256(source.read_bytes()).hexdigest())
            self.assertEqual(result["parsed_windows"], 90)
            self.assertEqual(json.loads(report.read_text())["failures"], [])
            for _ in range(2):
                p = subprocess.run([sys.executable, "-B", compare.__file__, source, "--out", out],
                                   capture_output=True, timeout=30)
                self.assertEqual(p.returncode, 2)
                refusal = json.loads(p.stdout)
                self.assertEqual(refusal["verdict"], "invalid")
                self.assertIn("expected origin", refusal["error"])
            self.assertEqual(len(list(out.glob("*/report.json"))), 3)
            bad, result = compare.compare(out / "does-not-exist", out)
            self.assertTrue(bad.exists())
            self.assertEqual(result["verdict"], "invalid")

    def test_readback_transcripts(self):
        for first, paths in (("xMetal registryID=0x1", MODES),
                             ("Apple reference on Apple M1 Pro", ("Apple shared", "Apple private"))):
            lines = [first]
            for path in paths:
                for scene, draws in zip(SCENES, (1, 4, 1)):
                    lines.append(f"PASS {path} {scene} {draws} draws, 7051968 output pixels + source + guards")
            raw = ("\n".join(lines) + "\n").encode()
            parsed = readback.inspect(raw, 0)
            self.assertEqual(parsed["cases"], len(paths) * len(SCENES))
            for bad in (raw.replace(b"4 draws", b"1 draws"), raw[:-12], b"\xff", b"",
                        raw.replace(b"source", b"failed"), raw + raw, raw.replace(b"PASS", b"FAIL")):
                with self.assertRaises(Invalid):
                    readback.inspect(bad, 0)
            with self.assertRaises(Invalid):
                readback.inspect(raw, 6)
        with self.assertRaisesRegex(Invalid, "registryID"):
            readback.inspect(b"xMetal registryID=0x0\n", 0)


def destination():
    from contextlib import nullcontext
    from tempfile import TemporaryDirectory
    if OUTPUT is not None:
        return nullcontext(OUTPUT)
    from contextlib import contextmanager

    @contextmanager
    def scratch():
        with TemporaryDirectory() as tmp:
            yield Path(tmp)
    return scratch()


OUTPUT = None
if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S.%fZ")
    OUTPUT = args.out / f"selftest-{stamp}-{uuid4().hex[:8]}"
    OUTPUT.mkdir(parents=True, exist_ok=False)
    with (OUTPUT / "test.log").open("w") as log:
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(Checks)
        result = unittest.TextTestRunner(stream=log, verbosity=2).run(suite)
    print((OUTPUT / "test.log").read_text(), end="")
    print("Synthetic validation only:", OUTPUT)
    raise SystemExit(0 if result.wasSuccessful() else 1)
