#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Compare complete, independently measured OnePlus 15 windows offline."""
import argparse
from datetime import datetime, timezone
from fractions import Fraction
from hashlib import sha256
import json
from pathlib import Path
from statistics import median
from uuid import uuid4

from capture import (BASELINES, CANDIDATE, CLOCKS, Invalid, LANES, MAX_LINE, MODES,
                     ROUNDS, SCENES, TEMPERATURES, decode, parse, require)

N_WINDOWS = len(SCENES) * len(LANES) * ROUNDS
HISTORIC = "NativeAdrenoMetal"
MEMORY_SCENES = ("composite", "partial-redraw")
LIMITS = {"cpu_mean_ns": 25, "gpu_p95_ns": 10, "energy_nJ": 15,
          "cold_pso_p95_ns": 20, "cached_pso_p95_ns": 30}
GUARDS = ("cpu_p95_ns", "gpu_p99_ns", "gbif_total_B")
MAX_REGRESSION_PCT = 3
SCOPE = "Offline checks of Wave 1 and PSO latency only. No hardware attestation or release approval."


def public_numbers(row):
    return {k: round(float(v), 6) for k, v in row.items()}


def window_summary(w):
    return dict(scene=w.scene, lane=w.lane, round=w.number, capture_sha256=w.capture,
                driver_sha256=w.driver, window_ns=[w.start, w.end], frames=w.count,
                metrics=public_numbers(w.metric), clocks=public_numbers(w.freq),
                temp_range_mc=dict(zip(TEMPERATURES, zip(w.cold, w.hot))),
                checks=w.checks, failures=w.failures)


def validate_matrix(windows, clock_drift_pm, thermal_spread_mc):
    require(len(windows) == N_WINDOWS, f"expected {N_WINDOWS} windows, got {len(windows)}")
    require(len({w.fixture for w in windows}) == 1, "mixed fixtures and physical sources")
    require(len({w.platform for w in windows}) == 1,
            "device, OS, platform, display, meter or AXI port count changed")
    require(len({w.capture for w in windows}) == N_WINDOWS, "duplicate raw capture")
    lookup = {(w.scene, w.lane, w.number): w for w in windows}
    require(len(lookup) == N_WINDOWS, "duplicate scene/lane/round")
    ordered = sorted(windows, key=lambda w: w.start)
    require(all(a.end <= b.start for a, b in zip(ordered, ordered[1:])),
            "overlapping measurement windows")
    baselines = set()
    for lane in LANES:
        builds = {w.driver for w in windows if w.lane == lane}
        require(len(builds) == 1, f"{lane} driver changed between measurements")
        if lane in BASELINES:
            baselines.update(builds)
        else:
            require(builds.isdisjoint(baselines), f"{lane} reused a baseline driver")
    require(len(baselines) == len(BASELINES), "baselines must identify different binaries")
    require(len({w.workload[0] for w in windows}) == len(SCENES),
            "distinct workloads require distinct input hashes")
    for scene in SCENES:
        group = [w for w in windows if w.scene == scene]
        require(len({w.workload for w in group}) == 1,
                f"{scene} workload, warm-up, frame count, PSO suite or reference changed")
        # A historical baseline is never fabricated or scheduled by this tool.
        # Its five distinct windows stay outside the crossed live experiment.
        old = [lookup[scene, HISTORIC, i] for i in range(1, ROUNDS + 1)]
        require(all(a.end <= b.start for a, b in zip(old, old[1:]))
                and old[-1].end <= min(w.start for w in group if w.lane != HISTORIC),
                f"{scene} archive order inconsistent")
        last = 0
        for number in range(1, ROUNDS + 1):
            live = [w for w in group if w.lane != HISTORIC and w.number == number]
            require(last <= min(w.start for w in live), f"{scene} rounds are not interleaved")
            last = max(w.end for w in live)
        for lane in BASELINES:
            if lane != HISTORIC:
                orders = {lookup[scene, lane, n].start < lookup[scene, CANDIDATE, n].start
                          for n in range(1, ROUNDS + 1)}
                require(len(orders) == 2, f"{scene} fixed order against {lane}")
        # Frequency observations use both CPU domains and the GPU. Never
        # normalize away an advantage from running at a higher frequency.
        for k in CLOCKS:
            values = [w.freq[k] for w in group]
            require(1000 * (max(values) - min(values)) <= clock_drift_pm * min(values),
                    f"{scene} {k} exceeds {clock_drift_pm} per mille frequency spread")
        for i, k in enumerate(TEMPERATURES):
            span = max(w.hot[i] for w in group) - min(w.cold[i] for w in group)
            require(span <= thermal_spread_mc, f"{scene} {k} thermal spread {span} mC")
    return lookup


def evaluate(windows, clock_drift_pm=30, thermal_spread_mc=2000):
    lookup = validate_matrix(windows, clock_drift_pm, thermal_spread_mc)
    comparisons = []
    failures = [f"{w.scene}/{w.lane}/{w.number}: {reason}" for w in windows for reason in w.failures]
    for scene in SCENES:
        limits = dict.fromkeys(GUARDS, -MAX_REGRESSION_PCT)
        limits.update(LIMITS)
        if scene in MEMORY_SCENES:
            limits["gbif_total_B"] = 20
        for baseline in BASELINES:
            for metric, minimum in limits.items():
                # Keep the paired ratios exact, even at a decision boundary.
                reductions = []
                for n in range(1, ROUNDS + 1):
                    old = lookup[scene, baseline, n].metric[metric]
                    new = lookup[scene, CANDIDATE, n].metric[metric]
                    reductions.append(100 * (1 - Fraction(new, old)))
                typical = median(reductions)
                bad = [i for i, r in enumerate(reductions, 1) if r < -MAX_REGRESSION_PCT]
                ok = typical >= minimum and not bad
                if not ok:
                    failures.append(f"{scene}/{baseline}/{metric}")
                comparisons.append(dict(scene=scene, baseline=baseline, metric=metric,
                                        required_reduction_pct=minimum,
                                        median_reduction_pct=round(float(typical), 6),
                                        round_reduction_pct=[round(float(v), 6) for v in reductions],
                                        regression_rounds=bad, met=ok))
    first = windows[0]
    platform = dict(zip(("device_sha256", "os_build", "platform_sha256", "width_px", "height_px",
                         "refresh_millihz", "brightness_millinits", "meter", "axi_ports"), first.platform))
    workloads = {s: dict(zip(("workload_sha256", "warmup_frames", "frames", "pso_suite_sha256",
                               "pso_pairs", "checked_pixels", "reference_sha256"),
                              lookup[s, CANDIDATE, 1].workload)) for s in SCENES}
    return dict(verdict="fixture" if first.fixture else "fail" if failures else "pass",
                scope=SCOPE, candidate=CANDIDATE, modes=MODES, baselines=BASELINES,
                source="synthetic" if first.fixture else "operator-supplied device captures",
                platform=platform, workloads=workloads, max_regression_pct=MAX_REGRESSION_PCT,
                max_clock_drift_permille=clock_drift_pm, max_temperature_spread_mc=thermal_spread_mc,
                windows=[window_summary(w) for w in windows], comparisons=comparisons, failures=failures)


def compare(path, out, clock_drift_pm=30, thermal_spread_mc=2000):
    now = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S.%fZ")
    folder = out / f"{now}-{uuid4().hex[:10]}"
    folder.mkdir(parents=True, exist_ok=False)
    target = folder / "report.json"
    digest, parsed, complete = sha256(), [], False
    try:
        with path.open("rb") as source:
            for line in range(1, N_WINDOWS + 2):
                raw = source.readline(MAX_LINE + 1)
                if not raw:
                    complete = True
                    break
                digest.update(raw)
                require(line <= N_WINDOWS, "unexpected extra window")
                try:
                    parsed.append(parse(decode(raw)))
                except Invalid as error:
                    raise Invalid(f"line {line}: {error}") from error
        result = evaluate(parsed, clock_drift_pm, thermal_spread_mc)
    except (Invalid, OSError) as error:
        result = dict(verdict="invalid", scope=SCOPE, error=str(error))
    result.update(utc=now, parsed_windows=len(parsed), input_complete=complete,
                  **{("input_sha256" if complete else "read_prefix_sha256"): digest.hexdigest()})
    result["tool_sha256"] = {name: sha256(Path(__file__).with_name(name).read_bytes()).hexdigest()
                             for name in ("capture.py", "compare.py")}
    target.write_text(json.dumps(result, indent=2, sort_keys=True, allow_nan=False) + "\n")
    return target, result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("windows", type=Path, help="one JSON object per measurement window")
    parser.add_argument("--out", type=Path, required=True, help="parent of per-invocation report folders")
    parser.add_argument("--clock-drift-permille", type=int, default=30)
    parser.add_argument("--thermal-spread-mc", type=int, default=2000)
    args = parser.parse_args()
    if not 0 <= args.clock_drift_permille <= 1000 or not 0 <= args.thermal_spread_mc <= 10000:
        parser.error("invalid clock or thermal tolerance")
    target, result = compare(args.windows, args.out, args.clock_drift_permille, args.thermal_spread_mc)
    print(json.dumps(dict(verdict=result["verdict"], parsed_windows=result["parsed_windows"],
                          report=str(target), error=result.get("error"),
                          failed_checks=len(result.get("failures", []))), sort_keys=True))
    return {"pass": 0, "fail": 1, "invalid": 2}[result["verdict"]]


if __name__ == "__main__":
    raise SystemExit(main())
