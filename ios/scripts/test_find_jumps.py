import importlib.util
from pathlib import Path
import tempfile
import unittest

import numpy as np
from PIL import Image


def load_find_jumps():
    import sys

    script_path = Path(__file__).resolve().parent / "find-jumps.py"
    spec = importlib.util.spec_from_file_location("find_jumps", script_path)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


fj = load_find_jumps()


def make_textured_transcript(h: int = 478, w: int = 220) -> np.ndarray:
    """Create a synthetic dark-mode transcript frame with horizontal text-like lines."""
    img = np.full((h, w), 16.0, dtype=np.float32)
    rng = np.random.default_rng(42)
    for row_y in range(60, 370, 14):
        line_w = int(rng.integers(80, 180))
        img[row_y : row_y + 4, 20 : 20 + line_w] = rng.uniform(150.0, 220.0, size=(4, line_w))
    return img


class FindJumpsTests(unittest.TestCase):
    def test_phase_correlation_estimates_vertical_scroll(self):
        base = make_textured_transcript()
        shifted = fj.shift_image_2d(base, dy=-6.0, dx=0.0)
        dy, dx, conf = fj.estimate_shift_phase_corr(base[52:380, 10:210], shifted[52:380, 10:210])
        self.assertGreater(conf, 0.2)
        self.assertAlmostEqual(dy, -6.0, delta=0.6)
        self.assertAlmostEqual(dx, 0.0, delta=0.5)

    def test_smooth_scrolling_produces_no_false_positives(self):
        # Create a tall canvas and scroll smoothly at -4 px/frame for 20 frames
        tall = make_textured_transcript(h=900, w=220)
        frames = []
        for i in range(20):
            y0 = 100 + i * 4
            frame = tall[y0 : y0 + 478, :].copy()
            # Keep stationary header and composer
            frame[:48, :] = 20.0
            frame[410:, :] = 24.0
            frames.append(frame)
        luma = np.stack(frames, axis=0)
        jumps = fj.analyze_luma_frames(luma, src_w=440, src_h=956)
        self.assertEqual(jumps, [])

    def test_smooth_fade_in_produces_no_false_positives(self):
        # 12-frame (0.2s) linear fade-in of a new paragraph block
        base = make_textured_transcript()
        target = base.copy()
        target[220:280, 20:200] = 210.0
        frames = [base.copy() for _ in range(4)]
        for step in range(1, 13):
            alpha = step / 12.0
            frames.append(base * (1.0 - alpha) + target * alpha)
        for _ in range(4):
            frames.append(target.copy())
        luma = np.stack(frames, axis=0)
        jumps = fj.analyze_luma_frames(luma, src_w=440, src_h=956)
        self.assertEqual(jumps, [])

    def test_detects_one_frame_pop_in_and_pop_out(self):
        base = make_textured_transcript()
        popped = base.copy()
        # Add a high-contrast textured card in one frame at frame 6 (1-based)
        popped[200:260, 20:190] = 215.0
        popped[210:250:8, 30:180] = 30.0

        frames = [base.copy() for _ in range(5)] + [popped.copy() for _ in range(6)] + [base.copy() for _ in range(5)]
        luma = np.stack(frames, axis=0)
        jumps = fj.analyze_luma_frames(luma, src_w=440, src_h=956)
        kinds = [(j.frame, j.kind) for j in jumps]
        self.assertIn((6, "pop-in"), kinds)
        self.assertIn((12, "pop-out"), kinds)

    def test_detects_one_frame_flash(self):
        base = make_textured_transcript()
        flash = base.copy()
        flash[180:250, 20:200] = 230.0
        frames = [base.copy() for _ in range(5)] + [flash] + [base.copy() for _ in range(6)]
        luma = np.stack(frames, axis=0)
        jumps = fj.analyze_luma_frames(luma, src_w=440, src_h=956)
        self.assertTrue(any(j.kind == "flash" and j.frame == 6 for j in jumps), f"got {jumps}")

    def test_detects_one_frame_scroll_position_step(self):
        tall = make_textured_transcript(h=900, w=220)
        before = tall[100:578, :].copy()
        after = tall[118:596, :].copy()  # 18 px jump in 1 frame while otherwise still
        frames = [before.copy() for _ in range(5)] + [after.copy() for _ in range(6)]
        luma = np.stack(frames, axis=0)
        jumps = fj.analyze_luma_frames(luma, src_w=440, src_h=956)
        self.assertTrue(any(j.kind == "position-step" and j.frame == 6 for j in jumps), f"got {jumps}")

    def test_contact_sheet_never_exceeds_1280_px(self):
        base = make_textured_transcript()
        popped = base.copy()
        popped[200:260, 20:190] = 220.0
        frames = [base.copy() for _ in range(5)] + [popped.copy() for _ in range(5)]
        luma = np.stack(frames, axis=0)
        rgb = np.stack([luma, luma, luma], axis=-1).astype(np.uint8)
        jumps = fj.analyze_luma_frames(luma, src_w=1320, src_h=2868)
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "sheet.jpg"
            fj.render_contact_sheet(rgb, jumps * 8, out, max_pairs=8, max_long_edge=1280)
            with Image.open(out) as im:
                self.assertLessEqual(max(im.size), 1280)


if __name__ == "__main__":
    unittest.main()
