#!/usr/bin/env python3
"""Decode tile decisions and independently verify retired XMCUT1 thresholds in unified logs."""
import argparse
import json
import re
import sys

FIELDS = ("width height format draws reads load grid_x grid_y tile_pixels gmem_bytes "
          "coverage low high cutoff sys_ticks gmem_ticks source gmem sample").split()
PATTERN = re.compile(
    r"XMTILE1 size=(\d+)x(\d+) format=(\d+) draws=(\d+) reads=(\d+) load=(\d+) "
    r"grid=(\d+)x(\d+) pixels=(\d+) gmemBytes=(\d+) q256=(\d+) low=(\d+) high=(\d+) "
    r"cut=(\d+) sysTicks=(\d+) gmemTicks=(\d+) source=([0-3]) gmem=([01]) sample=([01])\s*$"
)
SOURCES = ("planner", "trial", "exact", "interpolated")


VSC_PATTERN = re.compile(
    r"XMVSC1 grid=(\d+)x(\d+) draws=(\d+) low=(\d+) high=(\d+) cut=(\d+) "
    r"directTicks=(\d+) binnedTicks=(\d+) source=([0-3]) binned=([01]) sample=([01])\s*$"
)
VSC_FIELDS = "grid_x grid_y draws low high cutoff direct_ticks binned_ticks source binned sample".split()
CUT_PATTERN = re.compile(
    r"XMCUT1 vsc=([01]) size=(\d+)x(\d+) stride=(\d+) format=(\d+) group=(\d+) reads=(\d+) load=(\d+) "
    r"grid=(\d+)x(\d+) pixels=(\d+) gmemBytes=(\d+) pitch=(\d+)/(\d+) low=(\d+) high=(\d+) "
    r"cut=(\d+) ticks=(\d+)/(\d+)/(\d+)/(\d+) age=(\d+)\s*$"
)
CUT_FIELDS = ("vsc width height stride format group reads load grid_x grid_y tile_pixels gmem_bytes "
              "draw_pitch primitive_pitch low high cutoff low_0 low_1 high_0 high_1 oldest_visits").split()


def crossing(line):
    match = CUT_PATTERN.search(line)
    if not match:
        raise ValueError("incomplete retired threshold")
    row = dict(zip(CUT_FIELDS, map(int, match.groups())))
    vsc = row.pop("vsc")
    group = row.pop("group")
    if max(row.values()) > 0xffffffff or group > 0xffffffff or row["oldest_visits"] > 2048:
        raise ValueError("stale or out-of-range evidence")
    if not all(row[k] for k in ("width", "height", "stride", "tile_pixels", "gmem_bytes", "grid_x", "grid_y")):
        raise ValueError("empty geometry")
    if vsc:
        if row["grid_x"]*row["grid_y"] < 3 or not min(row["draw_pitch"], row["primitive_pitch"]) or group > 64*256:
            raise ValueError("ineligible VSC layout")
        row["coverage_per_draw"] = group/256 or None
    else:
        if row["draw_pitch"] or row["primitive_pitch"] or not group:
            raise ValueError("invalid GMEM group")
        row["draws"] = group
    lo, hi, cut = (row[k] for k in ("low", "high", "cutoff"))
    if not 0 < lo < cut < hi <= 64*256:
        raise ValueError("invalid calibration interval")
    l0, l1, h0, h1 = (row.pop(k) for k in ("low_0", "low_1", "high_0", "high_1"))
    if min(l0, l1, h0, h1) <= 0 or max(l0, l1, h0, h1) > 1920000:
        raise ValueError("invalid CP interval")
    if l0*10 >= l1*9 or h1*10 >= h0*9:
        raise ValueError("endpoints do not establish a crossover")
    a, b = l1-l0, h0-h1
    if cut != lo+((hi-lo)*a+(a+b)//2)//(a+b):
        raise ValueError("cutoff disagrees with retired costs")
    modes = ("direct", "binned") if vsc else ("sys", "gmem")
    for side, costs in (("low", (l0, l1)), ("high", (h0, h1))):
        row[side+"_ticks"] = dict(zip(modes, costs))
        row[side+"_mean_ns"] = dict(zip(modes, ((t*625+6)//12 for t in costs)))
    row["source"] = "retired"
    row["threshold_unit"] = "draws" if vsc else "frame_coverage"
    row["guard"] = (hi-lo+9)//10
    if not vsc:
        for k in ("low", "high", "cutoff", "guard"):
            row[k] /= 256
    return row


RET_PATTERN = re.compile(
    r"XMRET1 vsc=([01]) size=(\d+)x(\d+) format=(\d+) grid=(\d+)x(\d+) draws=(\d+) "
    r"q256=(\d+) mode=([01]) ticks=(\d+) means=(\d+)/(\d+) valid=([0-3])/([0-3])\s*$"
)
RET_FIELDS = "vsc width height format grid_x grid_y draws q256 selected ticks mean0 mean1 valid0 valid1".split()


def retired(line):
    match = RET_PATTERN.search(line)
    if not match:
        raise ValueError("incomplete retired measurement")
    r = dict(zip(RET_FIELDS, map(int, match.groups())))
    if max(r.values()) > 0xffffffff or not all(r[k] for k in ("width","height","draws","grid_x","grid_y")):
        raise ValueError("out-of-range geometry")
    vsc = r.pop("vsc")
    if vsc and (r["grid_x"]*r["grid_y"] < 3 or r["draws"] > 64*256):
        raise ValueError("ineligible VSC measurement")
    if r["q256"] > 64*256 or not 0 < r["ticks"] <= 1920000:
        raise ValueError("invalid coverage or CP ticks")
    modes = ("direct", "VSC") if vsc else ("SYSMEM", "GMEM")
    which = r.pop("selected")
    r["mode"] = modes[which]
    r["valid"] = {}
    r["mean_ticks"] = {}
    for i, mode in enumerate(modes):
        valid, mean = r.pop(f"valid{i}"), r.pop(f"mean{i}")
        if bool(valid) != bool(mean) or mean > 1920000 or (which == i and
                (not valid or (valid == 1 and mean != r["ticks"]))):
            raise ValueError("inconsistent measurement history")
        r["valid"][mode] = valid
        r["mean_ticks"][mode] = mean or None
    r["source"] = "measurement"
    r["threshold_unit"] = "draws" if vsc else "frame_coverage"
    r["coverage_per_draw" if vsc else "coverage"] = r.pop("q256")/256 or None
    r["elapsed_ns"] = (r["ticks"]*625+6)//12
    return r


def messages(line):
    """Recognize os_log NDJSON and the USB collector's JSONL before parsing."""
    if not line.lstrip().startswith("{"):
        return [line]
    item = json.loads(line)
    if not isinstance(item, dict):
        raise ValueError("expected a log object")
    msg = item.get("eventMessage", item.get("msg", ""))
    if not isinstance(msg, str):
        raise ValueError("invalid log message")
    return msg.splitlines()


GATES = "disabled scanout query no_shader side_effects tile_only area attachments multisample memoryless store nonlinear exact_height fixed single budget no_alternative no_coverage eligible".split()


def eligibility(line):
    match = re.search(r"XMGATE1 groups=(\d+) counts=([0-9/]+)\s*$", line)
    if not match:
        raise ValueError("incomplete eligibility snapshot")
    n = int(match[1])
    counts = list(map(int, match[2].split("/")))
    if not 0 < n < (1 << 64) or n & (n - 1) or len(counts) != len(GATES) or sum(counts) != n:
        raise ValueError("inconsistent eligibility snapshot")
    return dict(groups=n, counts=dict(zip(GATES, counts)), source="eligibility", threshold_unit="groups")


def decision(line):
    if "XMGATE1 " in line:
        return eligibility(line)
    if "XMRET1 " in line:
        return retired(line)
    if "XMCUT1 " in line:
        return crossing(line)
    visibility = "XMVSC1 " in line
    match = (VSC_PATTERN if visibility else PATTERN).search(line)
    if not match:
        raise ValueError("incomplete tile record")
    row = dict(zip(VSC_FIELDS if visibility else FIELDS, map(int, match.groups())))
    modes = ("direct", "binned") if visibility else ("sys", "gmem")
    if not row["draws"] or row["grid_x"]*row["grid_y"] < (3 if visibility else 1):
        raise ValueError("invalid grid or draw count")
    if not visibility and not all(row[k] for k in ("width", "height", "tile_pixels", "gmem_bytes")):
        raise ValueError("empty tile dimensions")
    lo, hi, cut = (row[k] for k in ("low", "high", "cutoff"))
    q = row["draws" if visibility else "coverage"]
    if max(q, hi) > 64*256 or ((lo or hi or cut) and not 0 < lo < cut < hi):
        raise ValueError("invalid threshold interval")
    row["source"] = SOURCES[row["source"]]
    selected = row.pop(modes[1])
    if row["source"] == "interpolated" and (not lo < q < hi or
            abs(q-cut) < (hi-lo+9)//10 or selected != (q > cut)):
        raise ValueError("invalid interpolation")
    if row["source"] == "exact" and not all(row[key+"_ticks"] for key in modes):
        raise ValueError("missing timing")
    for key in (("low", "high", "cutoff") if visibility else ("low", "high", "cutoff", "coverage")):
        row[key] = (row[key] if visibility else row[key]/256) or None
    for mode in modes:
        ticks = row[mode+"_ticks"]
        if ticks > 1920000:
            raise ValueError("invalid CP interval")
        row[mode+"_mean_ns"] = (ticks*625+6)//12 if ticks else None
    row["mode"] = (("direct", "VSC") if visibility else ("SYSMEM", "GMEM"))[selected]
    row["threshold_unit"] = "draws" if visibility else "frame_coverage"
    row["sample"] = bool(row["sample"])
    return row


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", nargs="?", type=argparse.FileType(), default=sys.stdin)
    parser.add_argument("--thresholds-only", action="store_true",
                        help="require a complete four-cost XMCUT1 record, ignoring selection hints")
    parser.add_argument("--axis", choices=("coverage","draws"),
                        help="require records for GMEM coverage or VSC draw count")
    args = parser.parse_args()
    tags = ("XMCUT1 ",) if args.thresholds_only else ("XMTILE1 ", "XMVSC1 ", "XMCUT1 ", "XMRET1 ", "XMGATE1 ")
    seen = 0
    for n, line in enumerate(args.log, 1):
        if not any(tag in line for tag in tags):
            continue
        try:
            for part in messages(line):
                if not any(tag in part for tag in tags):
                    continue
                row = decision(part)
                if args.axis and row["threshold_unit"] != ("draws" if args.axis=="draws" else "frame_coverage"):
                    continue
                print(json.dumps(row))
                seen += 1
        except ValueError as exc:
            parser.error(f"line {n} {exc}")
    if not seen:
        parser.error("missing retired thresholds" if args.thresholds_only else "missing tile records")
