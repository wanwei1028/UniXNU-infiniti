#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Compact log regression cases, no attached phone or Apple archive needed."""
import json
from pathlib import Path
import runpy
import unittest

lib = runpy.run_path(str(Path(__file__).with_name("summarize-xMetal-compositor.py")))
summarize, check = lib["summarize"], lib["check"]


def row(time, message, actor="backboardd", pid=62):
    return f"2026-12-15 {time} E  {actor}[{pid}:aa] {message}"


class Compositor(unittest.TestCase):
    def test_settings(self):
        samples = [row("09:05:15.066","com.apple.Preferences is no longer foreground","Preferences"),
                   row("09:05:15.124","xMetal shared texture access failed (0xe00002c2)"),
                   row("09:05:15.407","xMetal shared texture access failed","ReportCrashService"),
                   row("09:06:15.001","xMetal shared texture access failed",pid=404)]
        result = summarize(samples)
        self.assertEqual([r["ms_after_settings_exit"] for r in result["texture_exceptions"]], [58.0, None])
        self.assertEqual(result["observations"]["compositor_pid_change"],1)
        self.assertEqual(check(result),1)

    def test_driver_and_compositor_are_separate(self):
        samples = [row("09:20:49.329","[com.apple.ControlCenter:UserInterface] Begin presentation: "
                       "animated=YES, interactive=YES, currentState=dismissed","SpringBoard"),
                   row("09:20:49.414","[com.apple.ControlCenter:UserInterface] Begin presentation: "
                       "animated=YES, interactive=NO, currentState=presenting","SpringBoard"),
                   row("09:20:49.686","xMetal draw rejected primitive=0 vertices=251 instances=1 reason=primitive"),
                   row("09:20:49.733","xMetal command failed stage=encode work=draw-capture")]
        samples.extend(row(f"09:20:49.{i}", "MTLCommandBuffer A840 command buffer failed (IOKit 0xe00002c2)")
                       for i in range(734,984))
        result = summarize(samples)
        self.assertEqual(result["command_errors"][0]["count"],250)
        self.assertEqual(result["observations"]["driver_command_error"],1)
        self.assertEqual(result["point_rejections"][0]["ms_after_control_open"],357.0)
        self.assertEqual(check(result),1)

    def test_rejection_not_hidden_by_recovery(self):
        for event in ("xMetal CPU texture rejected reason=caller-claim", "xMetal IOSurface binding=rejected",
                      "Unable to create MTLTexture for destination IOSurface",
                      "Failed to allocate MTLTexture from IOSurface 0x6. Row bytes (5088) not 64 aligned.",
                      "DTScreenshotRequestService: Screenshot failed: Code=1002", "Failed to allocate 128x64 surface texture.",
                      "RenderBox no drawable", "xMetal pipeline rejected line=633"):
            self.assertEqual(check(summarize([row("09:00:00.001",event)])),1,event)

    def test_coverage(self):
        self.assertEqual(check(summarize([])),2)
        samples = [row("09:20:50.001","xMetal scanout gen=3"),
                   row("09:20:51.000","com.apple.Preferences is no longer foreground","Preferences"),
                   row("09:20:52.001","[com.apple.ControlCenter:UserInterface] Begin presentation: "
                       "currentState=dismissed","SpringBoard")]
        self.assertEqual(check(summarize(samples[:2])),2)
        self.assertEqual(check(summarize(samples)),0)

    def test_control_takes_focus(self):
        samples = [row("09:00:00.001","xMetal scanout gen=1"),
                   row("09:00:02.008","com.apple.Preferences is no longer foreground","Preferences"),
                   row("09:00:02.000","[com.apple.ControlCenter:UserInterface] Begin presentation: "
                       "currentState=dismissed","SpringBoard")]
        result = summarize(samples)
        self.assertEqual(len(result["settings_control_overlap"]),1)
        self.assertFalse(result["settings_exit"])
        self.assertEqual(check(result),2)
        samples.extend([row("09:00:04.100","com.apple.Preferences is no longer foreground","SpringBoard"),
                        row("09:00:03.000","com.apple.Preferences is no longer foreground","Preferences")])
        result = summarize(samples)
        self.assertEqual(len(result["settings_background"]),2)
        self.assertEqual(result["settings_springboard_match"],result["settings_exit"])
        self.assertEqual(check(result),0)

    def test_display_edges(self):
        events = [row("09:00:00.010","Display wake detected"),
                  row("09:00:01.123","Display sleep detected"),
                  row("09:00:01.124","Display sleep detected"),
                  row("09:00:02.456","Display wake detected"),
                  row("09:00:02.458","Display wake detected"),
                  row("09:00:03.100","Display sleep detected")]
        result = summarize(reversed(events))
        self.assertEqual(result["display_cycles"],[dict(sleep="2026-12-15 09:00:01.123",
                                                        wake="2026-12-15 09:00:02.456")])

    def test_icons_and_vector(self):
        samples = [row("09:00:03.001",event,"iconservicesagent") for event in (
            "Generating image for PRIVATE-MARKER",
            "Flattened representation is seemingly a fully transparent image: PRIVATE-MARKER",
            "Central pixel is still transparent even with retry.",
            "Failed to generate flatten representation for icon stack PRIVATE-MARKER")]
        result = summarize(samples)
        self.assertEqual(result["observations"],dict(icon_flatten_failure=1,icon_transparent_after_retry=1))
        self.assertEqual(result["notes"],dict(icon_transparent_initial=1,icon_generation=1))
        self.assertNotIn("PRIVATE-MARKER",json.dumps(result))
        self.assertEqual(check(result),1)
        for event in ("xMetal texture failed measured=0", "xMetal surface refused reason=purgeable",
                      "xMetal vector rejected prepared=1"):
            self.assertEqual(check(summarize([row("09:00:03.001",event)])),1)
        result = summarize([row("09:00:00.001","xMetal vector barrier op=2"),
                            row("09:00:00.002","xMetal IOSurface purge rc=4")])
        self.assertEqual(result["notes"],dict(vector_barrier=1,surface_purge_probe=1))
        self.assertFalse(result["observations"])

    def test_icon_order(self):
        def trace(sequence, phases, pid=147):
            return [row("09:00:00.500",f"xMetal icon n={n} seq={sequence} phase={phase} ok=1",
                        "iconservicesagent",pid) for n, phase in enumerate(phases.split(),1)]

        events = trace(1,"prepare writeback scheduled completed")
        events += trace(2,"prepare scheduled retire completed")
        events += trace(1,"prepare retire scheduled completed",198)
        events += trace(3,"prepare completed")
        result = summarize(reversed(events+events))
        self.assertEqual(result["icon_callbacks"],dict(staged=1,no_writeback=2,incomplete=1))
        self.assertFalse(result["observations"])
        late = trace(1,"prepare scheduled writeback completed")
        late += [row("09:00:02.100","xMetal icon n=10 seq=2 phase=writeback ok=0","iconservicesagent")]
        result = summarize(late)
        self.assertEqual(result["observations"],dict(icon_command_failure=1,icon_callback_order_failure=1))
        self.assertEqual(check(result),1)

    def test_no_message_payload(self):
        result = summarize([row("09:00:00.001","xMetal CPU texture rejected reason=PRIVATE-MARKER")])
        self.assertNotIn("PRIVATE-MARKER",json.dumps(result))


if __name__ == "__main__":
    unittest.main()
