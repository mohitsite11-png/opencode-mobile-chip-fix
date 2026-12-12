#!/usr/bin/env python3
"""Unit and integration tests for `scripts/record_moment_lib.py`."""

from __future__ import annotations

import math
import subprocess
import tempfile
import unittest
from pathlib import Path

import scripts.record_moment_lib as rml


class RecordMomentLibTests(unittest.TestCase):
    def test_vsync_phase_offset_centers_active_frames_in_cfr_buckets(self):
        anchor = 2.0
        fps = 60
        # Simulate 60Hz frames sitting dangerously close to bucket boundary (fraction 0.98 / 0.02).
        pts = [
            anchor + (k + (0.99 if k % 2 == 0 else 0.01)) / fps
            for k in range(-5, 90)
        ]
        shift = rml.compute_vsync_phase_offset(pts, anchor, fps=fps)
        shifted_fracs = [((t - anchor + shift) * fps) % 1.0 for t in pts[10:80]]
        for frac in shifted_fracs:
            self.assertTrue(0.40 <= frac <= 0.60, f"Expected centered phase ~0.5, got {frac}")

    def test_resolve_moment_windows_scales_virtual_sub_moments_and_keeps_viewer_preroll(self):
        syncs = [4.0]
        ends = [12.0]
        scenario_moments = {
            "arrival": {"startSec": 0.0, "endSec": 0.8},
            "line-wrap": {"startSec": 0.25, "endSec": 1.05},
        }
        wins_1x = rml.resolve_moment_windows(
            syncs=syncs,
            ends=ends,
            duration_sec=14.0,
            speed=1.0,
            pre_sec=0.15,
            requested_moments=["arrival", "line-wrap"],
            scenario_moments=scenario_moments,
            default_name="stream-text",
        )
        wins_slow = rml.resolve_moment_windows(
            syncs=syncs,
            ends=ends,
            duration_sec=14.0,
            speed=0.25,
            pre_sec=0.15,
            requested_moments=["arrival", "line-wrap"],
            scenario_moments=scenario_moments,
            default_name="stream-text",
        )
        self.assertEqual([w["name"] for w in wins_1x], ["arrival", "line-wrap"])
        self.assertAlmostEqual(wins_1x[0]["lead"], 0.15)
        self.assertAlmostEqual(wins_slow[0]["lead"], 0.15)
        # Active keep scales 4x at 0.25x speed.
        self.assertAlmostEqual(wins_1x[0]["keep"], 0.8)
        self.assertAlmostEqual(wins_slow[0]["keep"], 3.2)
        # Sub-moment start offset scales 4x at 0.25x speed (4.0 + 0.25 / 0.25 = 5.0).
        self.assertAlmostEqual(wins_1x[1]["anchor"], 4.25)
        self.assertAlmostEqual(wins_slow[1]["anchor"], 5.0)

    def test_trim_idle_bounds_removes_trailing_waiting(self):
        # 9 lead frames, 40 active frames, 90 dead trailing frames.
        yavgs = [0.0] * 9 + [0.45] * 40 + [0.001] * 90
        start, end = rml.trim_idle_bounds(yavgs, fps=60, lead_frames=9, tail_hold_frames=12)
        self.assertEqual(start, 0)
        self.assertEqual(end, 9 + 40 + 12)

    def test_resolve_crop_box_produces_even_bounds(self):
        self.assertIsNone(rml.resolve_crop_box("full", 1320, 2868))
        box = rml.resolve_crop_box("transcript-tail", 1320, 2868)
        self.assertIsNotNone(box)
        x, y, w, h = box  # type: ignore[misc]
        self.assertEqual((x % 2, y % 2, w % 2, h % 2), (0, 0, 0, 0))
        self.assertEqual(w, 1320)
        self.assertTrue(1100 <= y <= 1300)
        self.assertTrue(1400 <= h <= 1600)

    def test_synthetic_recording_pipeline_produces_exact_cfr_and_strips_idle(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            raw_mov = tmp_dir / "raw.mov"
            # Generate a 2.4s 360x640 video with:
            # - magenta flash in status bar (0.26*W, 0.016*H) at t=0.40..0.50s
            # - moving white bar from t=0.42..1.10s
            # - green flash in status bar at t=1.20..1.30s
            # - dead static tail from t=1.30..2.40s
            w, h = 360, 640
            mx, my = int(w * 0.26), int(h * 0.016)
            mw, mh = max(4, int(w * 0.07)), max(4, int(h * 0.016))
            filter_complex = (
                f"[0:v]drawbox=x={mx}:y={my}:w={mw}:h={mh}:color=0xFF00FF:t=fill:enable='between(t,0.40,0.50)',"
                f"drawbox=x={mx}:y={my}:w={mw}:h={mh}:color=0x00FF00:t=fill:enable='between(t,1.20,1.30)'[bg];"
                f"[bg][1:v]overlay=x=40:y='160+220*clip((t-0.42)/0.68,0,1)':enable='gte(t,0.42)'[vout]"
            )
            subprocess.run(
                [
                    "ffmpeg",
                    "-nostdin",
                    "-hide_banner",
                    "-loglevel",
                    "error",
                    "-y",
                    "-f",
                    "lavfi",
                    "-i",
                    f"color=c=0x14161c:s={w}x{h}:r=60:d=2.4",
                    "-f",
                    "lavfi",
                    "-i",
                    "color=c=white:s=280x60:r=60:d=2.4",
                    "-filter_complex",
                    filter_complex,
                    "-map",
                    "[vout]",
                    "-c:v",
                    "h264_videotoolbox",
                    "-q:v",
                    "80",
                    "-pix_fmt",
                    "yuv420p",
                    str(raw_mov),
                ],
                check=True,
            )
            detected = rml.detect_markers(raw_mov)
            self.assertEqual(len(detected["syncs"]), 1)
            self.assertEqual(len(detected["ends"]), 1)
            self.assertAlmostEqual(detected["syncs"][0], 0.40, delta=0.04)
            self.assertAlmostEqual(detected["ends"][0], 1.20, delta=0.04)

            out_mp4 = tmp_dir / "trimmed.mp4"
            phase = rml.compute_vsync_phase_offset(detected["pts"], detected["syncs"][0], fps=60)
            metrics = rml.render_trimmed_clip(
                raw_mov=raw_mov,
                out_mp4=out_mp4,
                anchor=detected["syncs"][0],
                lead=0.15,
                keep=1.60,
                phase_offset=phase,
                fps=60,
                speed=0.25,
                auto_trim_idle=True,
            )
            self.assertTrue(metrics["cfrExact"], metrics)
            self.assertEqual(metrics["dtsBackwards"], 0)
            self.assertAlmostEqual(metrics["ptsDeltaMedianMs"], 16.67, delta=0.2)
            # Auto-trim should have cut the 1.60s keep down to ~0.90s (0.70s motion + 0.30s hold).
            self.assertLess(metrics["durationSec"], 1.35)
            self.assertGreater(metrics["activeMotionFrames"], 25)

            strip_png = tmp_dir / "strip.png"
            strip_info = rml.render_frame_strip(out_mp4, strip_png)
            self.assertTrue(strip_info["nonBlank"])


if __name__ == "__main__":
    unittest.main()
