# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Validate one independently measured A840 window. No device or driver access."""
from dataclasses import dataclass
from fractions import Fraction
import json
import re

SCHEMA = "xmetal-a840-window-v1"
SCENES = ("gradient", "composite", "partial-redraw")
BASELINES = ("NativeMetal", "NativeAdrenoMetal", "xMetal-v1")
MODES = ("sysmem", "gmem", "gmem-ubwc6")
LANES = BASELINES + MODES
CANDIDATE = "gmem-ubwc6"
ROUNDS = 5
MIN_FRAMES = 1000
WIDTH, HEIGHT = 1272, 2772
OUTPUT_PIXELS = 2 * WIDTH * HEIGHT  # RGBA + BGRA, before source and padding checks.
MAX_U64 = (1 << 64) - 1
MAX_LINE = 16 * 1024 * 1024
AON_HZ = 19_200_000
GBIF_EVENTS = [34, 35, 46, 47, 112, 113, 124, 125]
CLOCKS = ("cpu_e_khz", "cpu_p_khz", "gpu_khz")
TEMPERATURES = ("cpu_e_mc", "cpu_p_mc", "gpu_mc")
HEALTH = ("faults", "resets", "timeouts", "hangs", "replays", "lost_records", "throttles")


class Invalid(ValueError):
    """A window is incomplete, internally inconsistent or incomparable."""


def require(test, message):
    if not test:
        raise Invalid(message)


def exact(item, fields, name):
    require(type(item) is dict, f"{name} must be an object")
    missing = set(fields) - item.keys()
    extra = item.keys() - set(fields)
    require(not missing and not extra, f"{name} missing {sorted(missing)}, unknown {sorted(extra)}")


def uint(n, label, low=0, high=MAX_U64):
    # bool subclasses int. True must never pass as a duration or a counter.
    require(type(n) is int and low <= n <= high, f"{label} must be an integer in [{low},{high}]")
    return n


def vector(a, label, size=None, low=0, high=MAX_U64):
    require(type(a) is list and (size is None or len(a) == size), f"bad {label} size")
    for n in a:
        uint(n, label, low, high)
    return a


def sha(value, name):
    require(type(value) is str and re.fullmatch("[a-f0-9]{64}", value)
            and value != "0" * 64, f"invalid {name}")
    return value


def pairs(items):
    result = {}
    for k, v in items:
        require(k not in result, f"duplicate JSON field {k[:100]}")
        result[k] = v
    return result


def no_real(_):
    raise Invalid("use integer measurements only")


def decode(raw):
    require(0 < len(raw) <= MAX_LINE, "empty or oversized JSONL record")
    try:
        return json.loads(raw.decode("utf-8"), object_pairs_hook=pairs,
                          parse_float=no_real, parse_constant=no_real)
    except (ValueError, RecursionError) as error:
        raise Invalid(str(error)[:256]) from error


def percentile(samples, p):
    # Nearest rank without interpolation. Every percentile is an actual observation.
    return sorted(samples)[(len(samples) * p + 99) // 100 - 1]


def clocks(record, duration):
    exact(record, ("source", "samples"), "clock")
    require(record["source"] == "measured-clock-tsens", "clock requests are not observations")
    rows = record["samples"]
    require(type(rows) is list and len(rows) >= 2, "missing clock samples")
    totals = [0] * len(CLOCKS)
    cold, hot = [150_000] * 3, [-50_000] * 3
    prev = None
    for row in rows:
        require(type(row) is list and len(row) == 7, "expected clock sample [dt_ns,E,P,G,Te,Tp,Tg]")
        at = uint(row[0], "sample offset", 0, duration)
        if prev is None:
            require(at == 0, "clock coverage starts late")
        else:
            dt = at - prev[0]
            require(0 < dt <= 100_000_000, "missing or out-of-order clock samples")
            for i in range(3):
                totals[i] += dt * prev[i + 1]
        for i in range(3):
            uint(row[i + 1], CLOCKS[i], 1, 10_000_000)
            temp = uint(row[i + 4], TEMPERATURES[i], -50_000, 150_000)
            cold[i], hot[i] = min(cold[i], temp), max(hot[i], temp)
        prev = row
    require(prev[0] == duration, "clock coverage ends early")
    return dict(zip(CLOCKS, (Fraction(t, duration) for t in totals))), cold, hot


def bounds(record, window, name):
    require(vector(record["window_ns"], name + " window", 2, 1) == window,
            f"unaligned {name} window")


def traffic(g, window):
    exact(g, ("source", "window_ns", "events", "start_beats", "end_beats", "generation",
              "exclusive", "foreign_submissions", "calibration"), "gbif")
    bounds(g, window, "GBIF")
    require(g["source"] == "a840-gbif" and g["exclusive"] is True
            and uint(g["foreign_submissions"], "foreign submissions") == 0,
            "GBIF must contain only the measured workload")
    events = vector(g["events"], "events")
    require(events in (GBIF_EVENTS[:4], GBIF_EVENTS), "invalid GBIF selectors")
    start = vector(g["start_beats"], "start_beats", len(events))
    end = vector(g["end_beats"], "end_beats", len(events))
    generation = vector(g["generation"], "generation", 2, 1)
    cal = g["calibration"]
    exact(cal, ("generation", "bytes_per_beat", "known_bytes", "measured_beats"), "calibration")
    require(generation[0] == generation[1] == uint(cal["generation"], "calibration generation", 1),
            "GBIF generation changed since calibration")
    require(uint(cal["bytes_per_beat"], "bytes_per_beat") == 32, "unqualified GBIF beat width")
    known = vector(cal["known_bytes"], "reference read/write", 2, 1)
    measured = vector(cal["measured_beats"], "reference beats", 2, 1, MAX_U64 // 32)
    for byte_count, beats in zip(known, measured):
        require(100 * abs(32 * beats - byte_count) <= 5 * byte_count, "GBIF calibration error >5%")
    reads = writes = 0
    for event, a, b in zip(events, start, end):
        require(b >= a, "GBIF counter reset or wrapped")
        if event in (34, 35, 112, 113):
            reads += 32 * (b - a)
        else:
            writes += 32 * (b - a)
    require(0 < reads + writes <= MAX_U64, "empty or overflowing GBIF window")
    return reads, writes, len(events) // 2


def energy(e, window):
    exact(e, ("source", "scope", "meter_sha256", "window_ns", "start_uj", "end_uj"), "energy")
    bounds(e, window, "energy")
    require(e["source"] in ("external-meter", "calibrated-rail")
            and e["scope"] in ("device", "soc", "gpu"), "unqualified energy source")
    meter = sha(e["meter_sha256"], "meter calibration")
    delta = uint(e["end_uj"], "end_uj") - uint(e["start_uj"], "start_uj")
    require(delta > 0, "missing energy or meter reset")
    return delta, (e["source"], e["scope"], meter)


def gpu_samples(gpu, count, duration):
    exact(gpu, ("source", "ticks_hz", "interval_ticks"), "gpu")
    require(gpu["source"] == "a840-frame-post-bv" and uint(gpu["ticks_hz"], "GPU clock") == AON_HZ,
            "GPU frame requires an AON interval ending after all BR/BV work")
    rows = gpu["interval_ticks"]
    require(type(rows) is list and len(rows) == count, "missing GPU frames")
    deltas = []
    prev_a = prev_b = 0
    for row in rows:
        a, b = vector(row, "GPU interval", 2, 1)
        require(prev_a < a < b and prev_b < b and b - a < AON_HZ * 60,
                "stale or unordered GPU frame interval")
        deltas.append(b - a)
        prev_a, prev_b = a, b
    require((prev_b - rows[0][0]) * 1_000_000_000 <= duration * AON_HZ,
            "GPU trace exceeds the metered window")
    return deltas


@dataclass(frozen=True)
class Window:
    fixture: bool
    scene: str
    lane: str
    number: int
    start: int
    end: int
    capture: str
    driver: str
    platform: tuple
    workload: tuple
    count: int
    metric: dict
    freq: dict
    cold: list
    hot: list
    checks: dict
    failures: list


def parse(data, *, fixture=False):
    fields = """schema origin scene lane round capture_sha256 device_sha256 os_build
                platform_sha256 driver_sha256 workload_sha256 chip width_px height_px
                refresh_millihz brightness_millinits window_ns warmup_frames
                cpu_encode_ns gpu pso clock gbif energy pixels status""".split()
    exact(data, fields, "window")
    d = data
    require(d["schema"] == SCHEMA and d["chip"] == "0x44050a31", "wrong schema or A840 chip ID")
    scene, lane = d["scene"], d["lane"]
    require(scene in SCENES and lane in LANES, "unknown scene or lane")
    expected_origin = "archived-device" if lane == "NativeAdrenoMetal" else "device"
    if fixture:
        expected_origin = "synthetic"
    require(d["origin"] == expected_origin, f"expected origin {expected_origin}")
    n = uint(d["round"], "round", 1, ROUNDS)
    for k in ("device_sha256", "platform_sha256", "driver_sha256", "workload_sha256", "capture_sha256"):
        sha(d[k], k)
    require(type(d["os_build"]) is str and re.fullmatch(r"24[A-Z][0-9]{1,7}[a-z]?", d["os_build"]),
            "missing iOS 27 build ID")
    width = uint(d["width_px"], "width", 1, 16384)
    height = uint(d["height_px"], "height", 1, 16384)
    hz = uint(d["refresh_millihz"], "refresh_millihz", 1)
    require(hz == 120_000 and (width, height) == (WIDTH, HEIGHT), "expected 1272x2772 at 120 Hz")
    brightness = uint(d["brightness_millinits"], "brightness", 1)
    interval = vector(d["window_ns"], "window_ns", 2, 1)
    start, end = interval
    duration = end - start
    require(duration > 0, "empty or reversed window")
    warmup = uint(d["warmup_frames"], "warmup_frames", 1)
    cpu = vector(d["cpu_encode_ns"], "cpu_encode_ns", low=1, high=duration)
    count = len(cpu)
    require(count >= MIN_FRAMES, f"need at least {MIN_FRAMES} measured frames after warm-up")
    samples = gpu_samples(d["gpu"], count, duration)
    pso = d["pso"]
    exact(pso, ("suite_sha256", "cold_ns", "cached_ns"), "pso")
    cold = vector(pso["cold_ns"], "cold PSO samples", low=1)
    cached = vector(pso["cached_ns"], "cached PSO samples", len(cold), 1)
    require(len(cold) >= 20, "need at least 20 cold/cached PSO pairs")
    freq, low, high = clocks(d["clock"], duration)
    reads, writes, ports = traffic(d["gbif"], interval)
    uj, meter = energy(d["energy"], interval)
    metric = dict(cpu_mean_ns=Fraction(sum(cpu), count), cpu_p95_ns=percentile(cpu, 95),
                  gpu_p95_ns=Fraction(percentile(samples, 95) * 625, 12),
                  gpu_p99_ns=Fraction(percentile(samples, 99) * 625, 12),
                  gbif_read_B=Fraction(reads, count), gbif_write_B=Fraction(writes, count),
                  gbif_total_B=Fraction(reads + writes, count), energy_nJ=Fraction(uj * 1000, count),
                  cold_pso_p95_ns=percentile(cold, 95), cached_pso_p95_ns=percentile(cached, 95))
    p = d["pixels"]
    exact(p, ("checked", "mismatched", "expected_sha256", "actual_sha256",
              "guard_errors", "source_errors"), "pixels")
    checked = uint(p["checked"], "pixels checked", OUTPUT_PIXELS)
    require(checked % OUTPUT_PIXELS == 0, "both RGBA and BGRA outputs must be complete")
    mismatch = uint(p["mismatched"], "pixels mismatched", 0, checked)
    expected = sha(p["expected_sha256"], "expected pixels")
    actual = sha(p["actual_sha256"], "actual pixels")
    guard = uint(p["guard_errors"], "guard errors")
    source_errors = uint(p["source_errors"], "source errors")
    s = d["status"]
    exact(s, (*HEALTH, "completed_frames", "peak_in_flight", "ib2_batches", "repeated_upload_pages"), "status")
    for k, value in s.items():
        uint(value, k)
    failures = [k for k in HEALTH if s[k]]
    if mismatch or guard or source_errors or expected != actual:
        failures.append("integer_pixels")
    if s["completed_frames"] != count or not 1 <= s["peak_in_flight"] <= count:
        failures.append("incomplete_frames")
    if lane in MODES:
        if s["repeated_upload_pages"]:
            failures.append("repeated_upload_pages")
        if not 2 <= s["peak_in_flight"] <= 3 or not s["ib2_batches"]:
            failures.append("ib2_pipeline")
    platform = (d["device_sha256"], d["os_build"], d["platform_sha256"], width, height,
                hz, brightness, meter, ports)
    workload = (d["workload_sha256"], warmup, count, sha(pso["suite_sha256"], "PSO suite"),
                len(cold), checked, expected)
    checks = dict(s, pixels_checked=checked, pixel_errors=mismatch, guard_errors=guard, source_errors=source_errors,
                  pixel_hash_match=expected == actual)
    return Window(fixture, scene, lane, n, start, end, d["capture_sha256"], d["driver_sha256"], platform,
                  workload, count, metric, freq, low, high, checks, failures)
