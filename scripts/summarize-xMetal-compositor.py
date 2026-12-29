#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Classify a single PLK110 unified-log export. Never infer pixels or FPS.

Input is either a .logarchive or a compact UTC export with the same predicate.
Never concatenate overlapping exports, the live relay, or crash-report copies.
--check is a negative check on this slice, not device acceptance.
"""
import argparse
import collections
import datetime as dt
import json
from pathlib import Path
import re
import subprocess
import sys


PROCESSES = ("backboardd", "SpringBoard", "Preferences", "iconservicesagent",
             "MercuryPosterExtension", "ControlCenter", "DTServiceHub")
TOKENS = ("xMetal", "MTLCommandBuffer", "A840 command buffer failed", "no drawable",
          "Failed to allocate", "Unable to create MTLTexture", "DTScreenshotRequestService",
          "Could not make MTLTexture referencing MTLBuffer", "is no longer foreground",
          "Begin presentation:", "RenderBox precondition failure", "Display sleep detected",
          "Display wake detected", "Central pixel is still transparent", "Failed to generate flatten",
          "Flattened representation is seemingly a fully transparent image", "Generating image for")
PREDICATE = ('process IN {' + ','.join(map(json.dumps, PROCESSES)) + '} AND (' +
             ' OR '.join('eventMessage CONTAINS[c] ' + json.dumps(s) for s in TOKENS) + ')')
ROW = re.compile(r"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{3,6})\s+\w+\s+([\w.-]+)\[(\d+):[^]]*\]\s+(.*)")
CA_ERROR = re.compile(r"A840 command buffer failed \(IOKit (0x[0-9a-fA-F]+)\)")
POINTS = re.compile(r"xMetal draw rejected primitive=0 vertices=(\d+) .*reason=primitive")
ICON_STAGE = re.compile(r"xMetal icon n=(\d{1,4}) seq=(\d{1,2}) phase="
                        r"(prepare|scheduled|writeback|retire|completed) ok=([01])\b")
HARD = {
    "command_error": "A840 command buffer failed",
    "driver_command_error": "xMetal command failed stage=",
    "pipeline_rejection": "xMetal pipeline rejected",
    "draw_rejection": "xMetal draw rejected",
    "cpu_texture_rejection": "xMetal CPU texture rejected",
    "texture_exception": "xMetal shared texture access failed",
    "surface_rejection": "binding=rejected",
    "surface_refusal": "xMetal surface refused reason=",
    "texture_failure": "xMetal texture failed measured=",
    "vector_rejection": "xMetal vector rejected ",
    "destination_texture_failure": "Unable to create MTLTexture for destination IOSurface",
    "texture_from_buffer_failure": "Could not make MTLTexture referencing MTLBuffer",
    "row_alignment_failure": "Failed to allocate MTLTexture from IOSurface",
    "screen_capture_failure": "DTScreenshotRequestService: Screenshot failed",
    "no_drawable": "no drawable",
}
NOTES = {
    "linear_rejection": "xMetal linear texture rejected",
    "archive_rejection": "Invalid or incompatible xMetal binary archive",
    "scanout_sample": "xMetal scanout gen=",
    "vector_barrier": "xMetal vector barrier ",
    "surface_purge_probe": "xMetal IOSurface purge ",
    "gpu_initialization": "xMetal A840 accelerator",
}


def icon_order(samples, counters):
    """Inspect only ordered driver markers. Missing stages stay inconclusive."""
    summary = collections.Counter()
    for events in samples.values():
        if any(not ok for _, _, ok in events):
            counters["icon_command_failure"] += 1
            continue
        order = [name for _, name, _ in sorted(events)]
        if len(order) != 4 or set(order) not in (
                {"prepare", "writeback", "scheduled", "completed"},
                {"prepare", "retire", "scheduled", "completed"}):
            summary["incomplete"] += 1
            continue
        # Direct submission may retire before the scheduled callback runs.
        # Only staged output requires the CPU copy to precede that callback.
        if (order[0] != "prepare" or order[-1] != "completed" or
                ("writeback" in order and order[1] != "writeback")):
            counters["icon_callback_order_failure"] += 1
        else:
            summary["staged" if "writeback" in order else "no_writeback"] += 1
    return dict(summary)


def summarize(lines):
    counters = collections.Counter()
    notes = collections.Counter()
    seen = collections.defaultdict(set)
    errors = {}
    points = []
    crashes = []
    backgrounds = []
    springboard_backgrounds = []
    display = set()
    stages = collections.defaultdict(set)
    presentations = []
    first = last = None
    for line in lines:
        match = ROW.match(line)
        if not match:
            continue
        when, process, raw_pid, message = match.groups()
        if process not in PROCESSES:
            continue
        pid = int(raw_pid)
        if 'xMetal ' in message:
            seen[process].add(pid)
        first = min(first, when) if first else when
        last = max(last, when) if last else when
        if "com.apple.Preferences is no longer foreground" in message:
            if process == "Preferences":
                backgrounds.append(when)
            elif process == "SpringBoard":
                springboard_backgrounds.append(when)
        if process == "backboardd":
            for signal in ("sleep", "wake"):
                if f"Display {signal} detected" in message:
                    display.add((when, signal))
        if process == "iconservicesagent":
            stage = ICON_STAGE.search(message)
            if stage and 1 <= int(stage[2]) <= 32:
                stages[pid, int(stage[2])].add((int(stage[1]), stage[3], stage[4] == "1"))
            if "Failed to generate flatten representation for icon stack" in message:
                counters["icon_flatten_failure"] += 1
            if "Central pixel is still transparent" in message:
                counters["icon_transparent_after_retry"] += 1
            if "Flattened representation is seemingly a fully transparent image" in message:
                notes["icon_transparent_initial"] += 1
            if "Generating image for" in message:
                notes["icon_generation"] += 1
        if (process == "SpringBoard" and "ControlCenter:UserInterface]" in message and
                "Begin presentation:" in message and "currentState=dismissed" in message):
            presentations.append(when)
        if process == "backboardd" and "xMetal shared texture access failed" in message:
            crashes.append({"time": when, "pid": pid})
        if re.search(r"Failed to allocate \d+x\d+ surface texture", message):
            counters["surface_allocation_failure"] += 1
        if "RenderBox precondition failure" in message:
            notes["renderbox_precondition"] += 1
        for key, token in HARD.items():
            if token in message:
                counters[key] += 1
        for key, token in NOTES.items():
            if token in message:
                notes[key] += 1
        err = CA_ERROR.search(message)
        if err:
            code = err[1].lower()
            group = errors.setdefault((process,pid,code), dict(process=process, pid=pid, code=code,
                                                               count=0, first=when, last=when))
            group["count"] += 1
            group["first"] = min(group["first"],when)
            group["last"] = max(group["last"],when)
        point = POINTS.search(message)
        if point:
            points.append(dict(time=when, pid=pid, vertices=int(point[1])))
    def correlate(events, anchors, key, maximum_ms):
        for event in events:
            ts = dt.datetime.fromisoformat(event["time"])
            elapsed = ((ts-dt.datetime.fromisoformat(s)).total_seconds() * 1000 for s in anchors)
            delta = min((x for x in elapsed if 0 <= x <= maximum_ms), default=None)
            event[key] = round(delta, 3) if delta is not None else None
    # Control Center can briefly take focus over Settings. Keep raw events
    # and report simultaneous presentations separately, even out of order.
    # Neither an app nor a SpringBoard focus update proves Home was visible.
    def overlaps_control(t):
        instant = dt.datetime.fromisoformat(t)
        return any(abs((instant-dt.datetime.fromisoformat(p)).total_seconds()) <= 0.25 for p in presentations)

    control_overlap = [t for t in backgrounds if overlaps_control(t)]
    app_exits = [t for t in backgrounds if t not in control_overlap]
    matched_exits = []
    remaining = sorted(springboard_backgrounds)
    for ts in sorted(app_exits):
        instant = dt.datetime.fromisoformat(ts)
        match = next((t for t in remaining if
                      0 <= (dt.datetime.fromisoformat(t)-instant).total_seconds() <= 2), None)
        if match:
            matched_exits.append(ts)
            remaining.remove(match)
    # Several backboardd subsystems report the same edge. A startup wake
    # without an observed sleep is not a tested cycle or a successful unlock.
    cycles = []
    slept_at = None
    for when, signal in sorted(display):
        if signal == "sleep" and slept_at is None:
            slept_at = when
        elif signal == "wake" and slept_at and when > slept_at:
            cycles.append(dict(sleep=slept_at, wake=when))
            slept_at = None
    correlate(crashes,app_exits,"ms_after_settings_exit",2000)
    correlate(points,presentations,"ms_after_control_open",5000)
    restarted = any(len(seen[name]) > 1 for name in ("backboardd", "SpringBoard"))
    if restarted:
        counters["compositor_pid_change"] = 1
    icon_callbacks = icon_order(stages, counters)
    # Multiple log domains can describe one failure. Deliberately no sum.
    return dict(first=first, last=last, observations=dict(counters), notes=dict(notes),
                pids={k:sorted(v) for k,v in seen.items() if v},
                command_errors=list(errors.values()), control_open=presentations, settings_exit=app_exits,
                settings_background=backgrounds, settings_control_overlap=control_overlap,
                settings_springboard_match=matched_exits, display_cycles=cycles, icon_callbacks=icon_callbacks,
                point_rejections=points, texture_exceptions=crashes)


def check(result):
    if result["observations"]:
        return 1
    if (not result["settings_exit"] or not result["control_open"] or
            not result["notes"].get("scanout_sample") or not result["pids"].get("backboardd")):
        return 2
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source",type=Path)
    parser.add_argument("--check",action="store_true",help="exit 1 on faults or 2 on missing coverage")
    args = parser.parse_args()
    if args.source.is_dir():
        if args.source.suffix != ".logarchive":
            parser.error("expected a single .logarchive")
        proc = subprocess.run(["/usr/bin/log","show","--archive",str(args.source.resolve()),
                               "--style","compact","--timezone","utc","--info","--debug",
                               "--predicate",PREDICATE], stdout=subprocess.PIPE, check=True,
                              encoding="utf-8",errors="replace")
        result = summarize(proc.stdout.splitlines())
    else:
        with args.source.open(errors="replace") as stream:
            result = summarize(stream)
    json.dump(result,sys.stdout,indent=2,sort_keys=True)
    print()
    if args.check:
        return check(result)
    return 0


if __name__ == "__main__":
    sys.exit(main())
