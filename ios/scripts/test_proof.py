#!/usr/bin/env python3
"""Unit and synthetic integration tests for `scripts/proof` and `scripts/proof_lib.py`."""

from __future__ import annotations

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

from scripts import proof_lib as pl
from scripts import record_moment_lib as rml


class ProofLibTests(unittest.TestCase):
    def test_resolve_target_scenarios_and_links(self):
        r1 = pl.resolve_target("drawer-search")
        self.assertEqual(r1.test, "LabCompareTests/testDrawerSearch")
        self.assertEqual(r1.slug, "drawer-search")

        r2 = pl.resolve_target("stream-text")
        self.assertEqual(r2.test, "LabCompareTests/testScenario")
        self.assertEqual(r2.scenario, "stream-text")

        r3 = pl.resolve_target("OpenCodeUITests/DrawerDemoTests/testDrawerWalkthrough")
        self.assertEqual(r3.test, "DrawerDemoTests/testDrawerWalkthrough")
        self.assertEqual(r3.slug, "drawer-walkthrough")

        r4 = pl.resolve_target("http://127.0.0.1:4110/?checkpoint=background-work&drawer=1")
        self.assertEqual(r4.test, "LabCompareTests/testLabLink")
        self.assertIn("LAB_COMPARE_CHECKPOINT=background-work", r4.extra_env)
        self.assertIn("LAB_COMPARE_DRAWER=1", r4.extra_env)

        r5 = pl.resolve_target("lab://drawer-search?experiments=launch-bloom")
        self.assertEqual(r5.test, "LabCompareTests/testDrawerSearch")
        self.assertIn("LAB_COMPARE_EXPERIMENTS=launch-bloom", r5.extra_env)

        with self.assertRaises(ValueError):
            pl.resolve_target("https://example.com/lab/stream-text")
        with self.assertRaises(ValueError):
            pl.resolve_target("http://127.0.0.1:4110/?checkpoint=intro;rm+-rf+/")

    def test_redact_login_param(self):
        self.assertEqual(
            pl.redact_login_param("https://problems.kitlangton.com/?open=OC-456&login=lc_secret123"),
            "https://problems.kitlangton.com/?open=OC-456",
        )
        self.assertEqual(
            pl.redact_login_param("https://problems.kitlangton.com/media/abc.mp4?login=lc_secret123"),
            "https://problems.kitlangton.com/media/abc.mp4",
        )

    def test_normalize_slow_scale(self):
        self.assertIsNone(pl.normalize_slow_scale(None))
        self.assertAlmostEqual(pl.normalize_slow_scale("0.25") or 0.0, 0.25)
        self.assertAlmostEqual(pl.normalize_slow_scale("4") or 0.0, 0.25)
        with self.assertRaises(ValueError):
            pl.normalize_slow_scale("1.2")

    def test_check_safe_path_rejects_private_and_scrawl_files(self):
        pl.check_safe_path("/tmp/opencode/proof/drawer-search.mp4")
        for forbidden in (
            "/Users/kit/scrawl/bundle-123/frame.png",
            "/tmp/ScreenRecording_10-18-2026.mp4",
            "/repo/.board.local.json",
            "/tmp/opencode/relay.json",
            "/Users/kit/Pictures/Photos Library.photoslibrary/x.mov",
        ):
            with self.assertRaises(ValueError, msg=forbidden):
                pl.check_safe_path(forbidden)

        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            secret = tmp_dir / "relay.json"
            secret.write_text("{}", encoding="utf-8")
            symlink_path = tmp_dir / "innocent.mp4"
            symlink_path.symlink_to(secret)
            with self.assertRaises(ValueError):
                pl.check_safe_path(symlink_path)

    def test_compute_lockstep_trim_ranges_strips_idle_and_keeps_sync(self):
        # Two sync points at f=25 and f=100 in a 200-frame clip.
        # Motion in [25..45] and [100..125]; dead waiting in [46..99] and [126..199].
        y_b = [0.0] * 200
        y_a = [0.0] * 200
        for f in range(25, 46):
            y_b[f] = 0.4
        for f in range(100, 126):
            y_a[f] = 0.5
        ranges, remapped = pl.compute_lockstep_trim_ranges(
            yavg_before=y_b,
            yavg_after=y_a,
            marker_frames=[25, 100],
            fps=60,
            trim_mode="auto",
            pre_sec=0.35,
        )
        kept = sum(e - s for s, e in ranges)
        self.assertLess(kept, 130, f"Expected idle frames trimmed, got {ranges} ({kept} frames)")
        self.assertEqual(len(remapped), 2)
        self.assertEqual(remapped[0], 21)  # 0.35s * 60fps = 21-frame pre-roll before first sync point

    def test_verify_clip_quality_and_trim_pair(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            before_mp4 = tmp_dir / "demo-before.mp4"
            after_mp4 = tmp_dir / "demo-after.mp4"
            compare_mp4 = tmp_dir / "demo.mp4"
            sync_json = tmp_dir / "demo-sync.json"

            # Render synthetic 60fps High profile moving clips (before, after, side-by-side)
            for idx, (out_p, w) in enumerate([(before_mp4, 360), (after_mp4, 360), (compare_mp4, 720)]):
                shift = 120 + idx * 30
                vf = (
                    f"[0:v][1:v]overlay=x=20:y='80+{shift}*clip((t-0.15)/0.45,0,1)'"
                    + (f"[left];[left][1:v]overlay=x={w//2 + 20}:y='80+{shift}*clip((t-0.15)/0.45,0,1)'" if w == 720 else "")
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
                        f"color=c=0x14161c:s={w}x640:r=60:d=1.8",
                        "-f",
                        "lavfi",
                        "-i",
                        "color=c=0xe8ecf4:s=240x56:r=60:d=1.8",
                        "-filter_complex",
                        vf,
                        "-c:v",
                        "h264_videotoolbox",
                        "-profile:v",
                        "high",
                        "-q:v",
                        "82",
                        "-pix_fmt",
                        "yuv420p",
                        "-r",
                        "60",
                        "-fps_mode",
                        "cfr",
                        "-movflags",
                        "+faststart",
                        "-an",
                        str(out_p),
                    ],
                    check=True,
                )

            sync_json.write_text(
                json.dumps(
                    {
                        "fps": 60,
                        "before": {"markerFrames": [9], "markersInHolds": []},
                        "after": {"markerFrames": [9], "markersInHolds": []},
                        "markerOffsetFrames": [0],
                    }
                ),
                encoding="utf-8",
            )

            # Verify trim_mode="none" preserves all frames without dropping the last frame
            none_info = pl.trim_and_polish_pair(
                compare_mp4=compare_mp4,
                before_mp4=before_mp4,
                after_mp4=after_mp4,
                sync_json_path=sync_json,
                trim_mode="none",
            )
            self.assertEqual(none_info["originalFrames"], 108)
            self.assertEqual(none_info["keptFrames"], 108)

            trim_info = pl.trim_and_polish_pair(
                compare_mp4=compare_mp4,
                before_mp4=before_mp4,
                after_mp4=after_mp4,
                sync_json_path=sync_json,
                trim_mode="auto",
                pre_sec=0.15,
            )
            self.assertEqual(trim_info["originalFrames"], 108)
            self.assertLess(trim_info["keptFrames"], trim_info["originalFrames"])

            q_comp = pl.verify_clip_quality(compare_mp4, is_side_by_side=True)
            q_bef = pl.verify_clip_quality(before_mp4, is_side_by_side=False)
            q_aft = pl.verify_clip_quality(after_mp4, is_side_by_side=False)
            self.assertEqual(q_comp["nbFrames"], q_bef["nbFrames"])
            self.assertEqual(q_bef["nbFrames"], q_aft["nbFrames"])

            strip_png = tmp_dir / "demo-strip.png"
            strip_info = rml.render_frame_strip(compare_mp4, strip_png)
            self.assertTrue(strip_info["nonBlank"])

            # Verify frozen clip fails quality check ("frames actually differ")
            frozen_mp4 = tmp_dir / "frozen.mp4"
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
                    "color=c=0x14161c:s=360x640:r=60:d=1.0",
                    "-vf",
                    "drawbox=x=20:y=80:w=200:h=50:color=white:t=fill",
                    "-c:v",
                    "h264_videotoolbox",
                    "-profile:v",
                    "high",
                    "-q:v",
                    "82",
                    "-pix_fmt",
                    "yuv420p",
                    "-r",
                    "60",
                    "-fps_mode",
                    "cfr",
                    "-movflags",
                    "+faststart",
                    str(frozen_mp4),
                ],
                check=True,
            )
            with self.assertRaisesRegex(ValueError, "frames do not differ"):
                pl.verify_clip_quality(frozen_mp4)

    def test_parse_upload_media_url(self):
        out = "Attached to OC-456: [after · video · round 1] drawer-search — /media/abc123.mp4\n"
        self.assertEqual(pl.parse_upload_media_url(out), "/media/abc123.mp4")

    def test_output_never_contains_login_token_and_review_extras_truncated(self):
        import io
        from contextlib import redirect_stdout
        from unittest.mock import MagicMock, patch
        import importlib.machinery
        import importlib.util

        calls: list[list[str]] = []

        def fake_run(cmd, *args, **kwargs):
            cmd_list = [str(c) for c in cmd]
            calls.append(cmd_list)
            res = MagicMock()
            res.returncode = 0
            res.stderr = ""
            if "whoami" in cmd_list:
                res.stdout = "Kit on https://problems.kitlangton.com?login=lc_should_never_leak\n"
            elif "upload" in cmd_list:
                res.stdout = "Attached to OC-456: [after · video] demo — /media/demo123.mp4\n"
            elif "link" in cmd_list:
                target = cmd_list[-1]
                res.stdout = f"https://problems.kitlangton.com/?open={target}&login=lc_secret_token_999\n"
            elif "review_get" in cmd_list:
                res.stdout = "R-12 [Changes] Demo review\n"
            elif "review_update" in cmd_list:
                res.stdout = "Updated R-12.\n"
            else:
                res.stdout = ""
            return res

        with tempfile.TemporaryDirectory() as tmp:
            clip = Path(tmp) / "demo.mp4"
            clip.write_bytes(b"0" * 2048)
            with patch("scripts.proof_lib.subprocess.run", side_effect=fake_run):
                up = pl.board_upload_file(clip, feature="OC-456", role="after", title="Demo clip")
                self.assertEqual(up["link"], "https://problems.kitlangton.com/media/demo123.mp4")
                self.assertNotIn("login=", up["link"])
                # Confirm `board.ts link` was never called for `/media/...`
                self.assertFalse(any("link" in c for c in calls))

                feat_link = pl.board_link("OC-456")
                self.assertEqual(feat_link, "https://problems.kitlangton.com/?open=OC-456")
                self.assertNotIn("login=", feat_link)

                media_direct = pl.board_link("/media/xyz.mp4")
                self.assertEqual(media_direct, "https://problems.kitlangton.com/media/xyz.mp4")
                self.assertNotIn("login=", media_direct)

                long_title = "A" * 95
                pl.board_attach_to_review(
                    review_id="R-12",
                    as_agent="TestAgent",
                    split_url="/media/s.mp4",
                    before_url="/media/b.mp4",
                    after_url="/media/a.mp4",
                    extras=[{"title": long_title, "url": "/media/e.mp4"}],
                )
                update_call = next(c for c in calls if "review_update" in c)
                payload = json.loads(update_call[-1])
                self.assertEqual(len(payload["extras"][0]["title"]), 60)
                self.assertIn("reply", payload)
                self.assertTrue(payload["reply"])

            # Also verify scripts/proof main() stdout and manifest never contain `login=`
            loader = importlib.machinery.SourceFileLoader("proof_cli", str(pl.ROOT / "scripts" / "proof"))
            spec = importlib.util.spec_from_loader("proof_cli", loader)
            assert spec and spec.loader
            proof_cli = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(proof_cli)

            fake_paths = {
                "compare": clip,
                "before": clip,
                "after": clip,
                "sync_json": Path(tmp) / "demo-sync.json",
                "sync_png": Path(tmp) / "demo-sync.png",
            }
            fake_paths["sync_json"].write_text("{}", encoding="utf-8")
            fake_paths["sync_png"].write_bytes(b"png")
            fake_q = {
                "file": "demo.mp4",
                "width": 720,
                "height": 640,
                "codec": "h264",
                "profile": "High",
                "pixFmt": "yuv420p",
                "fps": 60,
                "cfrExact": True,
                "durationSec": 1.5,
                "nbFrames": 90,
                "activeMotionFrames": 40,
                "maxFrameDiff": 5.0,
                "lumaMean": 30.0,
                "lumaDynamicRange": 200.0,
                "bitrateKbps": 2000.0,
                "sizeBytes": 100000,
            }
            buf = io.StringIO()
            with (
                patch.object(proof_cli, "_run_lab_compare", return_value=fake_paths),
                patch("scripts.proof_lib.trim_and_polish_pair", return_value={"mode": "auto", "originalFrames": 90, "keptFrames": 60, "keptRanges": [[0, 60]], "trimmedMarkerFrames": [9]}),
                patch("scripts.record_moment_lib.render_frame_strip", return_value={"file": str(clip), "nonBlank": True}),
                patch("scripts.proof_lib.verify_clip_quality", return_value=fake_q),
                patch("scripts.proof_lib.subprocess.run", side_effect=fake_run),
                redirect_stdout(buf),
            ):
                rc = proof_cli.main(["drawer-search", "--feature", "OC-456", "--review", "R-12", "--as", "TestAgent", "--out", tmp])
            self.assertEqual(rc, 0)
            stdout_text = buf.getvalue()
            manifest_text = (Path(tmp) / "drawer-search-proof.json").read_text(encoding="utf-8")
            self.assertNotIn("login=", stdout_text)
            self.assertNotIn("lc_", stdout_text)
            self.assertNotIn("login=", manifest_text)
            self.assertNotIn("lc_", manifest_text)
            # Jump check runs by default and records `jumps` in the proof manifest.
            manifest_obj = json.loads(manifest_text)
            self.assertIsNotNone(manifest_obj["passes"][0]["jumps"])

            # Verify `--fail-on-jumps` aborts when `after` introduces new high-severity jumps.
            with (
                patch.object(proof_cli, "_run_lab_compare", return_value=fake_paths),
                patch("scripts.proof_lib.trim_and_polish_pair", return_value={"mode": "auto", "originalFrames": 90, "keptFrames": 60, "keptRanges": [[0, 60]], "trimmedMarkerFrames": [9]}),
                patch("scripts.record_moment_lib.render_frame_strip", return_value={"file": str(clip), "nonBlank": True}),
                patch("scripts.proof_lib.verify_clip_quality", return_value=fake_q),
                patch("scripts.proof_lib.run_jump_check", return_value={"summary": "before: 0 jumps -> after: 1 jump [high]", "newHighCount": 1}),
            ):
                with self.assertRaisesRegex(SystemExit, "JUMP REGRESSION"):
                    proof_cli.main(["drawer-search", "--no-upload", "--fail-on-jumps", "--out", tmp])


if __name__ == "__main__":
    unittest.main()
