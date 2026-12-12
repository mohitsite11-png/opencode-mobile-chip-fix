#!/usr/bin/env python3
"""
find-jumps.py — Detect non-smooth animation jumps, pop-ins, pop-outs, and flashes
in iOS screen recordings or simulator captures (60 fps).

Pipeline:
1. Decode video frames at 60 fps downscaled to a fixed analysis grid via ffmpeg.
2. Estimate per-frame vertical scroll shift (dy) and horizontal drawer shift (dx)
   on the transcript/list region using windowed 2D FFT phase correlation with
   parabolic sub-pixel refinement.
3. Compensate frame t-1 by the estimated shift before computing frame residuals,
   so smooth scrolling and panning cancel out.
4. Detect local temporal discontinuities across a 5-frame window (t-2..t+2):
   - pop-in / pop-out: a region that is static before or after, changes abruptly
     within 1-2 frames without a multi-frame fade, and persists.
   - flash: a region that appears/changes abruptly and reverts within 1-3 frames.
   - position-step: a sudden 1-frame displacement spike (global scroll snap or
     local element jumping to a new position without intermediate frames).
5. Suppress smooth motion (continuous scrolling, keyboard rise/fall, streaming
   text fade-ins, small orb/cursor animations, glass shimmer).
6. Output a ranked list (text + optional JSON) and a downscaled contact sheet
   (<= 1280 px on the long edge) of the top flagged frame pairs.
"""

from __future__ import annotations

import argparse
from dataclasses import asdict, dataclass
import json
import math
from pathlib import Path
import subprocess
import sys
from typing import List, Optional, Tuple

import numpy as np
from PIL import Image, ImageDraw, ImageFont


@dataclass
class JumpCandidate:
    rank: int
    kind: str  # "pop-in" | "pop-out" | "flash" | "position-step"
    frame: int  # 1-based frame index where the jump lands
    prev_frame: int
    timestamp_s: float
    timestamp_str: str
    score: float
    severity: str  # "high" | "medium" | "low"
    bbox_norm: Tuple[float, float, float, float]  # (x, y, w, h) in 0..1
    bbox_px: Tuple[int, int, int, int]  # (x, y, w, h) in source video pixels
    area_pct: float
    peak_diff: float
    temporal_spike: float
    scroll_dy_px: float
    detail: str


def probe_video(path: Path) -> Tuple[int, int, float, int]:
    """Return (width, height, fps, nb_frames) for a video file."""
    cmd = [
        "ffprobe",
        "-v",
        "error",
        "-select_streams",
        "v:0",
        "-show_entries",
        "stream=width,height,r_frame_rate,nb_frames:format=duration",
        "-of",
        "json",
        str(path),
    ]
    out = subprocess.check_output(cmd, text=True)
    info = json.loads(out)
    stream = (info.get("streams") or [{}])[0]
    width = int(stream.get("width") or 440)
    height = int(stream.get("height") or 956)
    fps = 60.0
    rate = stream.get("r_frame_rate", "60/1")
    if "/" in str(rate):
        num, den = str(rate).split("/", 1)
        if float(den) > 0 and float(num) / float(den) <= 240:
            fps = float(num) / float(den)
    duration = float((info.get("format") or {}).get("duration") or 0.0)
    nb_frames = int(stream.get("nb_frames") or max(1, round(duration * fps)))
    return width, height, fps, nb_frames


def load_video_frames(
    path: Path, analysis_w: int = 220, analysis_h: int = 478, fps: float = 60.0
) -> np.ndarray:
    """Decode video at constant `fps` into (N, H, W, 3) uint8 RGB array."""
    cmd = [
        "ffmpeg",
        "-v",
        "error",
        "-fflags",
        "+igndts",
        "-i",
        str(path),
        "-vf",
        f"fps={fps:.2f},scale={analysis_w}:{analysis_h}:flags=area",
        "-f",
        "rawvideo",
        "-pix_fmt",
        "rgb24",
        "-",
    ]
    raw = subprocess.check_output(cmd)
    frame_bytes = analysis_w * analysis_h * 3
    n = len(raw) // frame_bytes
    if n == 0:
        return np.zeros((0, analysis_h, analysis_w, 3), dtype=np.uint8)
    arr = np.frombuffer(raw[: n * frame_bytes], dtype=np.uint8)
    return arr.reshape((n, analysis_h, analysis_w, 3))


def rgb_to_luma(frames_rgb: np.ndarray) -> np.ndarray:
    """Convert (N, H, W, 3) uint8 to (N, H, W) float32 luminance in 0..255."""
    r = frames_rgb[..., 0].astype(np.float32)
    g = frames_rgb[..., 1].astype(np.float32)
    b = frames_rgb[..., 2].astype(np.float32)
    return 0.299 * r + 0.587 * g + 0.114 * b


def estimate_shift_phase_corr(
    prev_region: np.ndarray, curr_region: np.ndarray, max_shift_y: int = 48, max_shift_x: int = 36
) -> Tuple[float, float, float]:
    """
    Estimate (dy, dx, confidence) between two 2D float32 arrays using windowed FFT
    phase correlation on vertical/horizontal gradients.
    Positive dy means content moved DOWN on screen (image shifted +y).
    """
    h, w = prev_region.shape
    if h < 16 or w < 16:
        return 0.0, 0.0, 0.0

    # Emphasize edges so flat backgrounds don't bias phase correlation at (0, 0).
    gy1 = np.diff(prev_region, axis=0, prepend=prev_region[:1, :])
    gy2 = np.diff(curr_region, axis=0, prepend=curr_region[:1, :])
    gx1 = np.diff(prev_region, axis=1, prepend=prev_region[:, :1])
    gx2 = np.diff(curr_region, axis=1, prepend=curr_region[:, :1])
    a = gy1 + 0.5 * gx1
    b = gy2 + 0.5 * gx2

    energy_a = float(np.std(a))
    energy_b = float(np.std(b))
    if energy_a < 1.0 or energy_b < 1.0:
        return 0.0, 0.0, 0.0

    win_y = np.hanning(h).astype(np.float32)[:, None]
    win_x = np.hanning(w).astype(np.float32)[None, :]
    window = win_y * win_x

    fa = np.fft.rfft2((a - a.mean()) * window)
    fb = np.fft.rfft2((b - b.mean()) * window)
    cross = fb * np.conj(fa)
    denom = np.abs(cross)
    cross = np.where(denom > 1e-6, cross / denom, 0.0)
    corr = np.fft.irfft2(cross, s=(h, w))
    corr = np.fft.fftshift(corr)

    cy, cx = h // 2, w // 2
    y_lo = max(1, cy - max_shift_y)
    y_hi = min(h - 1, cy + max_shift_y + 1)
    x_lo = max(1, cx - max_shift_x)
    x_hi = min(w - 1, cx + max_shift_x + 1)
    sub = corr[y_lo:y_hi, x_lo:x_hi]
    if sub.size == 0:
        return 0.0, 0.0, 0.0

    iy, ix = np.unravel_index(int(np.argmax(sub)), sub.shape)
    py = y_lo + iy
    px = x_lo + ix
    peak = float(corr[py, px])

    # Parabolic sub-pixel interpolation around (py, px)
    sub_y = 0.0
    if 0 < py < h - 1:
        c_m = float(corr[py - 1, px])
        c_0 = float(corr[py, px])
        c_p = float(corr[py + 1, px])
        denom_y = c_m - 2.0 * c_0 + c_p
        if abs(denom_y) > 1e-6:
            sub_y = 0.5 * (c_m - c_p) / denom_y
            sub_y = max(-0.75, min(0.75, sub_y))

    sub_x = 0.0
    if 0 < px < w - 1:
        c_m = float(corr[py, px - 1])
        c_0 = float(corr[py, px])
        c_p = float(corr[py, px + 1])
        denom_x = c_m - 2.0 * c_0 + c_p
        if abs(denom_x) > 1e-6:
            sub_x = 0.5 * (c_m - c_p) / denom_x
            sub_x = max(-0.75, min(0.75, sub_x))

    dy = float(py - cy) + sub_y
    dx = float(px - cx) + sub_x
    return dy, dx, peak


def shift_image_2d(img: np.ndarray, dy: float, dx: float = 0.0) -> np.ndarray:
    """Bilinearly shift a 2D float32 image by (dy, dx) pixels, clamping borders."""
    if abs(dy) < 0.05 and abs(dx) < 0.05:
        return img
    h, w = img.shape
    ys = np.clip(np.arange(h, dtype=np.float32) - dy, 0.0, h - 1.001)
    xs = np.clip(np.arange(w, dtype=np.float32) - dx, 0.0, w - 1.001)
    y0 = np.floor(ys).astype(np.int32)
    x0 = np.floor(xs).astype(np.int32)
    wy = (ys - y0)[:, None]
    wx = (xs - x0)[None, :]
    y1 = np.minimum(y0 + 1, h - 1)
    x1 = np.minimum(x0 + 1, w - 1)

    Ia = img[y0[:, None], x0[None, :]]
    Ib = img[y0[:, None], x1[None, :]]
    Ic = img[y1[:, None], x0[None, :]]
    Id = img[y1[:, None], x1[None, :]]
    return (
        Ia * (1.0 - wy) * (1.0 - wx)
        + Ib * (1.0 - wy) * wx
        + Ic * wy * (1.0 - wx)
        + Id * wy * wx
    )


def format_timestamp(seconds: float) -> str:
    mins = int(seconds // 60)
    secs = seconds - mins * 60
    return f"{mins:02d}:{secs:05.2f}"


def connected_components_bbox(mask: np.ndarray) -> List[Tuple[int, int, int, int, int]]:
    """
    Find 8-connected components in a 2D boolean grid.
    Returns list of (r0, c0, r1, c1, count) where r1, c1 are exclusive.
    """
    rows, cols = mask.shape
    visited = np.zeros_like(mask, dtype=bool)
    comps: List[Tuple[int, int, int, int, int]] = []
    for r in range(rows):
        for c in range(cols):
            if not mask[r, c] or visited[r, c]:
                continue
            stack = [(r, c)]
            visited[r, c] = True
            r_min = r_max = r
            c_min = c_max = c
            count = 0
            while stack:
                cr, cc = stack.pop()
                count += 1
                r_min = min(r_min, cr)
                r_max = max(r_max, cr)
                c_min = min(c_min, cc)
                c_max = max(c_max, cc)
                for dr in (-1, 0, 1):
                    for dc in (-1, 0, 1):
                        nr, nc = cr + dr, cc + dc
                        if 0 <= nr < rows and 0 <= nc < cols and mask[nr, nc] and not visited[nr, nc]:
                            visited[nr, nc] = True
                            stack.append((nr, nc))
            comps.append((r_min, c_min, r_max + 1, c_max + 1, count))
    return comps


def analyze_luma_frames(
    luma: np.ndarray,
    src_w: int,
    src_h: int,
    fps: float = 60.0,
    max_results: int = 25,
    min_score: float = 18.0,
) -> List[JumpCandidate]:
    """
    Core jump detector operating on (N, H, W) float32 luminance frames.
    Separated from ffmpeg decoding so unit tests can feed synthetic frame sequences directly.
    """
    n_frames, h, w = luma.shape
    if n_frames < 6:
        return []

    # Safe vertical band excluding status bar / Dynamic Island (top 5%) and home indicator (bottom 3%)
    y_top = max(2, int(round(0.05 * h)))
    y_bot = min(h - 2, int(round(0.97 * h)))
    tx_top = int(round(0.11 * h))
    tx_bot = int(round(0.80 * h))
    tx_left = int(round(0.04 * w))
    tx_right = int(round(0.96 * w))

    # Grid dimensions: 22 vertical x 10 horizontal blocks over [y_top:y_bot, 0:w]
    grid_rows, grid_cols = 22, 10
    roi_h = y_bot - y_top
    bh = max(1, roi_h // grid_rows)
    bw = max(1, w // grid_cols)
    eff_h = grid_rows * bh
    eff_w = grid_cols * bw

    dys = np.zeros(n_frames - 1, dtype=np.float32)
    dxs = np.zeros(n_frames - 1, dtype=np.float32)
    confs = np.zeros(n_frames - 1, dtype=np.float32)
    comp_diffs = np.zeros((n_frames - 1, eff_h, eff_w), dtype=np.float32)
    raw_diffs = np.zeros((n_frames - 1, eff_h, eff_w), dtype=np.float32)
    signed_diffs = np.zeros((n_frames - 1, eff_h, eff_w), dtype=np.float32)

    for i in range(n_frames - 1):
        prev_f = luma[i]
        curr_f = luma[i + 1]
        dy, dx, conf = estimate_shift_phase_corr(
            prev_f[tx_top:tx_bot, tx_left:tx_right],
            curr_f[tx_top:tx_bot, tx_left:tx_right],
        )
        # Only trust shift if phase correlation confidence is meaningful
        if conf < 0.08:
            dy, dx = 0.0, 0.0
        dys[i] = dy
        dxs[i] = dx
        confs[i] = conf

        prev_roi = prev_f[y_top : y_top + eff_h, :eff_w]
        curr_roi = curr_f[y_top : y_top + eff_h, :eff_w]
        raw_d = curr_roi - prev_roi
        raw_diffs[i] = np.abs(raw_d)

        if abs(dy) >= 0.25 or abs(dx) >= 0.25:
            warped_prev = shift_image_2d(prev_f, dy, dx)[y_top : y_top + eff_h, :eff_w]
            comp_d = curr_roi - warped_prev
            # Take pixelwise minimum of raw and scroll-compensated diff so stationary chrome
            # (header/composer) isn't artificially dirtied by transcript scroll compensation.
            comp_diffs[i] = np.minimum(np.abs(raw_d), np.abs(comp_d))
            signed_diffs[i] = np.where(np.abs(comp_d) < np.abs(raw_d), comp_d, raw_d)
        else:
            comp_diffs[i] = np.abs(raw_d)
            signed_diffs[i] = raw_d

    # Block-average diffs: (N-1, grid_rows, grid_cols)
    b_comp = comp_diffs.reshape(n_frames - 1, grid_rows, bh, grid_cols, bw).mean(axis=(2, 4))
    b_raw = raw_diffs.reshape(n_frames - 1, grid_rows, bh, grid_cols, bw).mean(axis=(2, 4))
    b_signed = signed_diffs.reshape(n_frames - 1, grid_rows, bh, grid_cols, bw).mean(axis=(2, 4))

    # Edge energy per block per frame to distinguish pop-in (edges appear) vs pop-out (edges vanish)
    gy = np.abs(np.diff(luma[:, y_top : y_top + eff_h, :eff_w], axis=1, prepend=luma[:, y_top : y_top + 1, :eff_w]))
    gx = np.abs(np.diff(luma[:, y_top : y_top + eff_h, :eff_w], axis=2, prepend=luma[:, y_top : y_top + eff_h, :1]))
    b_edge = (gy + gx).reshape(n_frames, grid_rows, bh, grid_cols, bw).mean(axis=(2, 4))

    raw_candidates: List[JumpCandidate] = []

    for i in range(2, n_frames - 3):
        prev_frame_1b = i + 1  # 1-based index of luma[i]
        frame_idx = i + 2      # 1-based index of luma[i + 1] where the step lands
        t_sec = (i + 1) / fps

        # Check 1: Global scroll / position step discontinuity in dy
        dy_prev = float(dys[i - 1])
        dy_curr = float(dys[i])
        dy_next = float(dys[i + 1])
        neighbor_dy = max(abs(dy_prev), abs(dy_next))
        # A real scroll jump has a large 1-frame shift while neighboring frames are nearly still
        # or moving in the opposite direction.
        is_scroll_Ongoing = (
            abs(dy_prev) > 0.8
            and abs(dy_next) > 0.8
            and (dy_prev * dy_curr > 0 or dy_curr * dy_next > 0)
        )
        if (
            abs(dy_curr) >= 4.0
            and abs(dy_curr) > 2.8 * (neighbor_dy + 0.5)
            and not is_scroll_Ongoing
        ):
            score = float(abs(dy_curr) * 2.5)
            if score >= min_score:
                raw_candidates.append(
                    JumpCandidate(
                        rank=0,
                        kind="position-step",
                        frame=frame_idx,
                        prev_frame=prev_frame_1b,
                        timestamp_s=round(t_sec, 3),
                        timestamp_str=format_timestamp(t_sec),
                        score=round(score, 1),
                        severity="high" if score >= 45 else ("medium" if score >= 28 else "low"),
                        bbox_norm=(0.04, 0.11, 0.92, 0.69),
                        bbox_px=(
                            int(0.04 * src_w),
                            int(0.11 * src_h),
                            int(0.92 * src_w),
                            int(0.69 * src_h),
                        ),
                        area_pct=63.0,
                        peak_diff=round(float(b_raw[i].max()), 1),
                        temporal_spike=round(abs(dy_curr) / (neighbor_dy + 0.5), 2),
                        scroll_dy_px=round(float(dy_curr * (src_h / h)), 1),
                        detail=f"Transcript shifted {dy_curr * (src_h / h):+.1f} px in 1 frame (neighbors {dy_prev * (src_h / h):+.1f}, {dy_next * (src_h / h):+.1f} px)",
                    )
                )

        # If steady scrolling or drawer sliding is active, suppress residual edge noise
        scrolling_now = (
            (abs(dy_curr) > 0.8 and (abs(dy_prev) > 0.6 or abs(dy_next) > 0.6))
            or (abs(dxs[i]) > 0.8 and (abs(dxs[i - 1]) > 0.6 or abs(dxs[i + 1]) > 0.6))
        )
        if scrolling_now and abs(dy_curr - dy_prev) < 3.5:
            continue

        cur = b_comp[i]
        pre = np.maximum(b_comp[i - 1], b_comp[i - 2])
        post = np.maximum(b_comp[i + 1], b_comp[i + 2])
        neigh_max = np.maximum(pre, post)
        neigh_min = np.minimum(b_comp[i - 1], b_comp[i + 1])

        # Temporal spike ratio per block:
        # - Isolated 1-frame step: cur >> max(pre, post)
        # - Sharp onset/offset step (e.g. element pops in at start/end of transition):
        #   cur >> min(prev, next) AND cur > 1.8 * max(prev, next)
        spike_sym = cur / (neigh_max + 2.5)
        spike_asym = cur / (neigh_min + 1.8)

        # Persistence across [i-1 .. i+2] (3 frames apart) vs 1-2 frame flash reversion
        roi_before = luma[i, y_top : y_top + eff_h, :eff_w]
        roi_after1 = luma[i + 2, y_top : y_top + eff_h, :eff_w]
        roi_after2 = luma[min(n_frames - 1, i + 3), y_top : y_top + eff_h, :eff_w]
        persist1 = np.abs(roi_after1 - roi_before).reshape(grid_rows, bh, grid_cols, bw).mean(axis=(1, 3))
        persist2 = np.abs(roi_after2 - roi_before).reshape(grid_rows, bh, grid_cols, bw).mean(axis=(1, 3))
        persist = np.minimum(persist1, persist2)

        # A 1-2 frame flash has high diff at i (onset) and i+1 (reversion), while i-1 and i+2 are quiet
        # and luma[i+2] returns near luma[i] (persist is small).
        flash_outside = np.maximum(b_comp[i - 1], b_comp[i + 2])
        flash_spike = np.minimum(cur, b_comp[i + 1]) / (flash_outside + 2.5)
        flash_mask = (cur >= 11.0) & (flash_spike >= 2.2) & (persist < 0.45 * cur)

        # A block is discontinuous if its scroll-compensated diff is high and temporally sharp
        hot_mask = (
            ((cur >= 11.0) & ((spike_sym >= 2.2) | ((spike_asym >= 6.0) & (spike_sym >= 1.55) & (cur >= 18.0))))
            | flash_mask
        )
        if not np.any(hot_mask):
            continue

        comps = connected_components_bbox(hot_mask)
        for r0, c0, r1, c1, count in comps:
            comp_mask = np.zeros_like(hot_mask)
            comp_mask[r0:r1, c0:c1] = hot_mask[r0:r1, c0:c1]
            peak_d = float(cur[comp_mask].max())
            mean_d = float(cur[comp_mask].mean())
            max_sym = float(np.maximum(spike_sym, flash_spike)[comp_mask].max())
            max_asym = float(spike_asym[comp_mask].max())
            mean_persist = float(persist[comp_mask].mean())

            # Filter tiny 1-block shimmers unless huge contrast
            if count < 2 and peak_d < 32.0:
                continue
            # Filter horizontal scrubber thumb stepping along the bottom row (2..5 blocks on row >= 12)
            # unless it affects a wider band (>= 8 blocks or height >= 3 rows).
            comp_h = r1 - r0
            comp_w = c1 - c0
            if count <= 6 and comp_h <= 2 and r0 >= 11 and max_sym < 12.0:
                continue

            # Filter continuous vertical sheet/keyboard translation:
            # During a smooth vertical slide, adjacent vertical rows also had strong motion in frame i-1 and i+1
            r_pad0 = max(0, r0 - 2)
            r_pad1 = min(grid_rows, r1 + 2)
            band_prev = float(b_comp[i - 1, r_pad0:r_pad1, c0:c1].max())
            band_next = float(b_comp[i + 1, r_pad0:r_pad1, c0:c1].max())
            if band_prev > 0.62 * peak_d and band_next > 0.62 * peak_d and max_sym < 3.0:
                continue

            # Classify kind:
            # 1. Flash: strong change at frame i that reverts within 1-2 frames (persist << mean_d)
            next_reversion = float(b_comp[i + 1, comp_mask].mean())
            if mean_persist < 0.45 * mean_d and next_reversion > 0.45 * mean_d:
                kind = "flash"
            else:
                # Compare edge energy before vs after to distinguish pop-in vs pop-out vs position-step
                edge_before = float(b_edge[i, comp_mask].mean())
                edge_after = float(b_edge[i + 1, comp_mask].mean())
                signed_vals = b_signed[i, comp_mask]
                has_pos = bool(np.any(signed_vals > 8.0))
                has_neg = bool(np.any(signed_vals < -8.0))
                if edge_after > edge_before * 1.18 + 1.5:
                    kind = "pop-in"
                elif edge_before > edge_after * 1.18 + 1.5:
                    kind = "pop-out"
                elif has_pos and has_neg and comp_h >= 2:
                    kind = "position-step"
                else:
                    kind = "pop-in" if float(signed_vals.mean()) >= 0 else "pop-out"

            area_pct = round(100.0 * count / float(grid_rows * grid_cols), 1)
            eff_spike = max(max_sym, min(max_asym * 0.35, 18.0))
            score = float(peak_d * 0.55 + mean_d * 0.35 + min(eff_spike, 20.0) * 1.8 + min(area_pct, 35.0) * 0.9)
            if score < min_score:
                continue

            # Bounding box in normalized (0..1) and source pixel coordinates
            y0_norm = (y_top + r0 * bh) / float(h)
            y1_norm = (y_top + r1 * bh) / float(h)
            x0_norm = (c0 * bw) / float(w)
            x1_norm = (c1 * bw) / float(w)
            bx = int(round(x0_norm * src_w))
            by = int(round(y0_norm * src_h))
            bw_px = int(round((x1_norm - x0_norm) * src_w))
            bh_px = int(round((y1_norm - y0_norm) * src_h))

            severity = "high" if score >= 55.0 else ("medium" if score >= 32.0 else "low")
            detail = (
                f"{kind} over {area_pct:.1f}% area ({comp_w}x{comp_h} blocks), "
                f"peak diff {peak_d:.1f}, spike {max_sym:.1f}x"
            )
            raw_candidates.append(
                JumpCandidate(
                    rank=0,
                    kind=kind,
                    frame=frame_idx,
                    prev_frame=prev_frame_1b,
                    timestamp_s=round(t_sec, 3),
                    timestamp_str=format_timestamp(t_sec),
                    score=round(score, 1),
                    severity=severity,
                    bbox_norm=(
                        round(x0_norm, 3),
                        round(y0_norm, 3),
                        round(x1_norm - x0_norm, 3),
                        round(y1_norm - y0_norm, 3),
                    ),
                    bbox_px=(bx, by, bw_px, bh_px),
                    area_pct=area_pct,
                    peak_diff=round(peak_d, 1),
                    temporal_spike=round(max_sym, 2),
                    scroll_dy_px=round(float(dy_curr * (src_h / h)), 1),
                    detail=detail,
                )
            )

    # Non-maximum suppression within +/- 4 frames (67 ms) for overlapping/nearby events
    raw_candidates.sort(key=lambda c: c.score, reverse=True)
    kept: List[JumpCandidate] = []
    for cand in raw_candidates:
        if any(abs(cand.frame - existing.frame) <= 4 for existing in kept):
            continue
        kept.append(cand)
        if len(kept) >= max_results:
            break

    # Assign final ranks sorted by score descending
    for idx, cand in enumerate(kept, start=1):
        cand.rank = idx
    return kept


def render_contact_sheet(
    frames_rgb: np.ndarray,
    candidates: List[JumpCandidate],
    out_path: Path,
    max_pairs: int = 12,
    max_long_edge: int = 1280,
) -> None:
    """
    Render a contact sheet of the top flagged (before, after, diff) frame triplets,
    downscaled so the long edge is never greater than `max_long_edge` (1280 px).
    """
    shown = candidates[:max_pairs]
    if not shown or len(frames_rgb) == 0:
        img = Image.new("RGB", (640, 120), (24, 24, 28))
        draw = ImageDraw.Draw(img)
        draw.text((20, 48), "No animation jumps detected.", fill=(220, 220, 225))
        out_path.parent.mkdir(parents=True, exist_ok=True)
        img.save(out_path, quality=85)
        return

    _, fh, fw, _ = frames_rgb.shape
    cols = 2 if len(shown) > 4 else 1
    rows = math.ceil(len(shown) / cols)
    pad = 12
    header_h = 34
    cell_w = fw * 3 + pad * 2
    cell_h = fh + header_h + pad
    sheet_w = cols * cell_w + (cols + 1) * pad
    sheet_h = rows * cell_h + (rows + 1) * pad

    sheet = Image.new("RGB", (sheet_w, sheet_h), (18, 18, 22))
    draw = ImageDraw.Draw(sheet)
    font = ImageFont.load_default()

    for idx, cand in enumerate(shown):
        r = idx // cols
        c = idx % cols
        ox = pad + c * (cell_w + pad)
        oy = pad + r * (cell_h + pad)

        f_prev_idx = max(0, min(len(frames_rgb) - 1, cand.prev_frame - 1))
        f_curr_idx = max(0, min(len(frames_rgb) - 1, cand.frame - 1))
        prev_arr = frames_rgb[f_prev_idx]
        curr_arr = frames_rgb[f_curr_idx]
        diff_arr = np.clip(np.abs(curr_arr.astype(np.int16) - prev_arr.astype(np.int16)) * 3, 0, 255).astype(np.uint8)

        label = (
            f"#{cand.rank} [{cand.severity.upper()}] {cand.kind} @ {cand.timestamp_str} "
            f"(f{cand.prev_frame}->f{cand.frame}) score={cand.score:.1f} spike={cand.temporal_spike:.1f}x"
        )
        draw.text((ox + 4, oy + 8), label, fill=(240, 240, 245), font=font)

        bx = int(round(cand.bbox_norm[0] * fw))
        by = int(round(cand.bbox_norm[1] * fh))
        bw_px = max(6, int(round(cand.bbox_norm[2] * fw)))
        bh_px = max(6, int(round(cand.bbox_norm[3] * fh)))

        for ti, arr in enumerate((prev_arr, curr_arr, diff_arr)):
            tile = Image.fromarray(arr)
            tdraw = ImageDraw.Draw(tile)
            color = (255, 80, 80) if ti == 2 else (255, 210, 60)
            tdraw.rectangle([bx, by, bx + bw_px, by + bh_px], outline=color, width=2)
            sheet.paste(tile, (ox + ti * (fw + pad // 2), oy + header_h))

    # Enforce <= max_long_edge (1280 px per AGENTS.md)
    long_edge = max(sheet.width, sheet.height)
    if long_edge > max_long_edge:
        scale = max_long_edge / float(long_edge)
        new_size = (max(1, int(round(sheet.width * scale))), max(1, int(round(sheet.height * scale))))
        sheet = sheet.resize(new_size, Image.Resampling.LANCZOS)

    out_path.parent.mkdir(parents=True, exist_ok=True)
    sheet.save(out_path, quality=85)


def analyze_video(
    video_path: Path,
    sheet_path: Optional[Path] = None,
    json_path: Optional[Path] = None,
    max_results: int = 25,
    min_score: float = 18.0,
) -> List[JumpCandidate]:
    src_w, src_h, fps, _ = probe_video(video_path)
    # Maintain aspect ratio with height ~478 px
    analysis_h = 478
    analysis_w = max(120, int(round(analysis_h * (src_w / float(src_h)))) // 2 * 2)
    frames_rgb = load_video_frames(video_path, analysis_w=analysis_w, analysis_h=analysis_h, fps=60.0)
    luma = rgb_to_luma(frames_rgb)
    candidates = analyze_luma_frames(
        luma, src_w=src_w, src_h=src_h, fps=60.0, max_results=max_results, min_score=min_score
    )
    if sheet_path is not None:
        render_contact_sheet(frames_rgb, candidates, sheet_path)
    if json_path is not None:
        json_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "video": str(video_path),
            "source_width": src_w,
            "source_height": src_h,
            "fps": 60.0,
            "frames_analyzed": int(len(frames_rgb)),
            "duration_s": round(len(frames_rgb) / 60.0, 3),
            "jumps": [asdict(c) for c in candidates],
        }
        json_path.write_text(json.dumps(payload, indent=2) + "\n")
    return candidates


def format_report(video_path: Path, n_frames: int, candidates: List[JumpCandidate]) -> str:
    duration = n_frames / 60.0
    lines = [
        f"Video: {video_path} ({n_frames} frames @ 60 fps, {duration:.2f} s)",
        f"Flagged jumps: {len(candidates)}",
        "",
    ]
    if not candidates:
        lines.append("  (none)")
        return "\n".join(lines) + "\n"
    lines.append(
        f"{'Rank':>4}  {'Time':>8}  {'Frames':>13}  {'Sev':<6}  {'Kind':<13}  {'Score':>5}  {'Area':>5}  {'BBox (px)':<21}  Detail"
    )
    lines.append("-" * 116)
    for c in candidates:
        bx, by, bw, bh = c.bbox_px
        bbox_s = f"{bx},{by} {bw}x{bh}"
        f_pair = f"f{c.prev_frame}->f{c.frame}"
        lines.append(
            f"#{c.rank:<3d}  {c.timestamp_str:>8}  {f_pair:>13}  {c.severity:<6}  {c.kind:<13}  "
            f"{c.score:5.1f}  {c.area_pct:4.1f}%  {bbox_s:<21}  {c.detail}"
        )
    return "\n".join(lines) + "\n"


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Find pop-ins, pop-outs, flashes, and position jumps in a 60 fps iOS recording."
    )
    parser.add_argument("video", type=Path, help="Input .mp4 / .mov screen recording")
    parser.add_argument("--sheet", type=Path, default=None, help="Output contact sheet image (.jpg/.png, <=1280px)")
    parser.add_argument("--json", type=Path, default=None, help="Output JSON report path")
    parser.add_argument("--top", type=int, default=20, help="Maximum flagged jumps to report (default: 20)")
    parser.add_argument("--min-score", type=float, default=18.0, help="Minimum discontinuity score (default: 18.0)")
    args = parser.parse_args(argv)

    if not args.video.exists():
        print(f"error: video not found: {args.video}", file=sys.stderr)
        return 1

    src_w, src_h, _, _ = probe_video(args.video)
    analysis_h = 478
    analysis_w = max(120, int(round(analysis_h * (src_w / float(src_h)))) // 2 * 2)
    frames_rgb = load_video_frames(args.video, analysis_w=analysis_w, analysis_h=analysis_h, fps=60.0)
    luma = rgb_to_luma(frames_rgb)
    candidates = analyze_luma_frames(
        luma, src_w=src_w, src_h=src_h, fps=60.0, max_results=args.top, min_score=args.min_score
    )
    if args.sheet is not None:
        render_contact_sheet(frames_rgb, candidates, args.sheet)
    if args.json is not None:
        args.json.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "video": str(args.video),
            "source_width": src_w,
            "source_height": src_h,
            "fps": 60.0,
            "frames_analyzed": int(len(frames_rgb)),
            "duration_s": round(len(frames_rgb) / 60.0, 3),
            "jumps": [asdict(c) for c in candidates],
        }
        args.json.write_text(json.dumps(payload, indent=2) + "\n")

    print(format_report(args.video, len(frames_rgb), candidates), end="")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
