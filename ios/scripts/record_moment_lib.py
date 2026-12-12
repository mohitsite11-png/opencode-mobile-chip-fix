#!/usr/bin/env python3
"""Deterministic CFR trimming, vsync phase locking, moment slicing, HUD compositing,
and quality verification for `scripts/record-moment.sh`."""

from __future__ import annotations

import argparse
import cmath
import json
import math
import os
import re
import statistics
import subprocess
import sys
from pathlib import Path
from typing import Any

# Status-bar sync flash geometry (matches scripts/lab-sync-marker.m and scripts/lab-compare.sh).
MARKER_PROBE = (0.26, 0.016, 0.07, 0.016)
MARKER_COVER = (0.245, 0.012, 0.095, 0.025)


def even(value: float | int, minimum: int = 2) -> int:
    n = int(round(value))
    n -= n % 2
    return max(minimum, n)


def compute_vsync_phase_offset(
    pts: list[float],
    anchor_time: float,
    fps: int = 60,
    window_sec: float = 8.0,
    active_min_ms: float = 10.0,
    active_max_ms: float = 23.0,
) -> float:
    """Computes a small timestamp offset in [-0.5/fps, +0.5/fps] so active vsync
    frames around `anchor_time` land at the center (0.5 / fps) of each CFR output
    bucket instead of straddling bucket boundaries."""
    if len(pts) < 2:
        return 0.5 / fps
    phases: list[float] = []
    for prev_t, cur_t in zip(pts, pts[1:]):
        if cur_t < anchor_time - 0.5 or cur_t > anchor_time + window_sec:
            continue
        dt_ms = (cur_t - prev_t) * 1000.0
        if active_min_ms <= dt_ms <= active_max_ms:
            frac = ((cur_t - anchor_time) * fps) % 1.0
            phases.append(frac)
    if not phases:
        return 0.5 / fps
    # Circular mean of phases in [0, 1) mapped to unit circle.
    mean_vec = sum(cmath.rect(1.0, 2.0 * math.pi * p) for p in phases) / len(phases)
    if abs(mean_vec) < 1e-6:
        mean_phase = statistics.median(phases)
    else:
        angle = cmath.phase(mean_vec)
        if angle < 0:
            angle += 2.0 * math.pi
        mean_phase = angle / (2.0 * math.pi)
    # Shift so `(t - anchor_time + shift) * fps mod 1 == 0.5`.
    delta_ticks = 0.5 - mean_phase
    while delta_ticks > 0.5:
        delta_ticks -= 1.0
    while delta_ticks <= -0.5:
        delta_ticks += 1.0
    return round(delta_ticks / fps, 6)


def resolve_crop_box(
    crop_spec: str | None, width: int, height: int
) -> tuple[int, int, int, int] | None:
    """Resolves a crop specification (`full`, `transcript-tail`, or `x,y,w,h`)
    into even pixel coordinates `(x, y, w, h)` within `width x height`."""
    if not crop_spec or crop_spec == "full":
        return None
    if crop_spec == "transcript-tail":
        x = 0
        y = even(height * 0.42, 0)
        w = even(width)
        h = min(even(height * 0.52), even(height - y))
        return (x, y, w, h)
    if crop_spec == "drawer-button":
        scale_pt = width / 440.0
        x = 0
        y = even(42.0 * scale_pt, 0)
        w = min(even(160.0 * scale_pt), even(width - x))
        h = min(even(120.0 * scale_pt), even(height - y))
        return (x, y, w, h)
    parts = [float(p.strip()) for p in crop_spec.split(",")]
    if len(parts) != 4:
        raise ValueError(f"Invalid crop spec: {crop_spec!r}")
    rx, ry, rw, rh = parts
    if all(0.0 <= v <= 1.0 for v in parts):
        x = even(rx * width, 0)
        y = even(ry * height, 0)
        w = min(even(rw * width), even(width - x))
        h = min(even(rh * height), even(height - y))
    else:
        x = even(rx, 0)
        y = even(ry, 0)
        w = min(even(rw), even(width - x))
        h = min(even(rh), even(height - y))
    return (x, y, w, h)


def resolve_moment_windows(
    syncs: list[float],
    ends: list[float],
    duration_sec: float,
    speed: float = 1.0,
    pre_sec: float = 0.15,
    post_sec: float | None = None,
    requested_moments: list[str] | None = None,
    lab_moments: list[dict[str, Any]] | None = None,
    scenario_moments: dict[str, dict[str, float]] | None = None,
    default_name: str = "moment",
) -> list[dict[str, Any]]:
    """Resolves one or more `[anchor - lead, anchor + keep]` trim windows (in
    wall-clock video seconds) from visual sync flashes and `/lab/state` metadata."""
    if not syncs:
        raise ValueError("No sync marker flash found in recording")
    speed = max(0.05, min(2.0, float(speed)))
    anchor0 = float(syncs[0])
    end0 = float(ends[-1]) if ends else max(anchor0 + 0.5, duration_sec - 0.1)
    lab_moments = lab_moments or []
    scenario_moments = scenario_moments or {}

    by_name_lab: dict[str, dict[str, Any]] = {}
    for idx, entry in enumerate(lab_moments):
        mname = str(entry.get("moment") or entry.get("name") or f"{default_name}-{idx + 1}")
        by_name_lab[mname] = entry

    names = [n.strip() for n in (requested_moments or []) if n.strip()]
    if not names:
        if len(syncs) == 1:
            names = [
                str(lab_moments[0].get("moment"))
                if lab_moments and lab_moments[0].get("moment")
                else default_name
            ]
        else:
            names = [
                str(lab_moments[i].get("moment"))
                if i < len(lab_moments) and lab_moments[i].get("moment")
                else f"{default_name}-{i + 1}"
                for i in range(len(syncs))
            ]

    windows: list[dict[str, Any]] = []
    for idx, name in enumerate(names):
        if name in scenario_moments and name != default_name:
            sm = scenario_moments[name]
            v_start = float(sm.get("startSec", 0.0))
            v_end = float(sm.get("endSec", v_start + 1.0))
            anchor = anchor0 + v_start / speed
            lead = max(0.0, min(pre_sec, anchor - 0.02))
            if post_sec is not None:
                active_wall = post_sec / speed
            else:
                active_wall = max(0.25, (v_end - v_start) / speed)
            keep = min(max(0.25, duration_sec - anchor), active_wall)
            windows.append(
                {
                    "name": name,
                    "anchor": round(anchor, 6),
                    "lead": round(lead, 6),
                    "keep": round(keep, 6),
                    "speed": speed,
                }
            )
            continue

        entry = by_name_lab.get(name)
        if entry is not None:
            m_idx = int(entry.get("index", 0))
            if 0 <= m_idx < len(syncs):
                anchor = float(syncs[m_idx])
                next_bound = float(syncs[m_idx + 1]) if m_idx + 1 < len(syncs) else end0
            else:
                offset_s = float(entry.get("offsetMs", 0)) / 1000.0
                anchor = anchor0 + offset_s
                next_bound = end0
            m_pre = float(entry["pre"]) if entry.get("pre") is not None else pre_sec
            m_post = float(entry["post"]) if entry.get("post") is not None else post_sec
        else:
            s_idx = min(idx, len(syncs) - 1)
            anchor = float(syncs[s_idx])
            next_bound = float(syncs[s_idx + 1]) if s_idx + 1 < len(syncs) else end0
            m_pre = pre_sec
            m_post = post_sec

        lead = max(0.0, min(m_pre, anchor - 0.02))
        if m_post is not None:
            # Explicit `--post` is given in virtual animation seconds and scales with 1/speed.
            raw_keep = m_post / speed
        else:
            raw_keep = max(0.25, next_bound - anchor)
        keep = min(max(0.25, duration_sec - anchor), raw_keep)
        windows.append(
            {
                "name": name,
                "anchor": round(anchor, 6),
                "lead": round(lead, 6),
                "keep": round(keep, 6),
                "speed": speed,
            }
        )
    return windows


def trim_idle_bounds(
    yavgs: list[float],
    fps: int = 60,
    lead_frames: int = 9,
    tail_hold_frames: int = 12,
    min_active_frames: int = 12,
    threshold: float = 0.012,
    ymaxes: list[float] | None = None,
) -> tuple[int, int]:
    """Given per-frame YAVG scene-difference values for a segment whose moment
    anchor sits at `lead_frames`, returns `(start_frame, end_frame_exclusive)`
    that trims dead waiting after the animation settles while keeping `lead_frames`
    before the first motion and `tail_hold_frames` after the last motion."""
    total = len(yavgs)
    if total <= min_active_frames:
        return (0, total)
    # Find last frame after lead_frames with visual change >= threshold (or localized glyph morph YMAX >= 12).
    active_after_anchor = [
        i
        for i in range(max(0, lead_frames - 2), total)
        if yavgs[i] >= threshold or (ymaxes is not None and i < len(ymaxes) and ymaxes[i] >= 12.0)
    ]
    if not active_after_anchor:
        return (0, total)
    last_active = active_after_anchor[-1]
    end_frame = min(total, max(lead_frames + min_active_frames, last_active + 1 + tail_hold_frames))
    return (0, end_frame)


def probe_video_pts_and_size(video_path: str | Path) -> tuple[int, int, float, list[float]]:
    out = subprocess.check_output(
        [
            "ffprobe",
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=width,height,duration",
            "-show_entries",
            "frame=pts_time",
            "-of",
            "json",
            str(video_path),
        ],
        text=True,
    )
    info = json.loads(out)
    stream = info["streams"][0]
    width = int(stream["width"])
    height = int(stream["height"])
    pts = [float(f["pts_time"]) for f in info.get("frames", []) if "pts_time" in f]
    duration = float(stream.get("duration") or (pts[-1] if pts else 0.0))
    return width, height, duration, pts


def detect_markers(
    video_path: str | Path,
    probe_rect: tuple[float, float, float, float] = MARKER_PROBE,
) -> dict[str, Any]:
    """Detects magenta sync flashes and green end flashes in the status bar,
    plus video dimensions, duration, and raw frame PTS timestamps."""
    width, height, duration, pts = probe_video_pts_and_size(video_path)
    rx, ry, rw, rh = probe_rect
    cx = max(0, int(round(width * rx)))
    cy = max(0, int(round(height * ry)))
    cw = max(2, int(round(width * rw)))
    ch = max(2, int(round(height * rh)))

    vf = f"crop={cw}:{ch}:{cx}:{cy},signalstats,metadata=mode=print:file=-"
    proc = subprocess.run(
        [
            "ffmpeg",
            "-hide_banner",
            "-nostats",
            "-fflags",
            "+igndts",
            "-i",
            str(video_path),
            "-vf",
            vf,
            "-fps_mode",
            "passthrough",
            "-f",
            "null",
            "-",
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    frames: list[dict[str, float]] = []
    current: dict[str, float] | None = None
    for line in proc.stdout.splitlines():
        if line.startswith("frame:"):
            if current is not None:
                frames.append(current)
            m = re.search(r"pts_time:([0-9.]+)", line)
            current = {"t": float(m.group(1)) if m else 0.0}
        elif current is not None and "=" in line:
            key, _, val = line.partition("=")
            if key.startswith("lavfi.signalstats."):
                try:
                    current[key.removeprefix("lavfi.signalstats.")] = float(val)
                except ValueError:
                    pass
    if current is not None:
        frames.append(current)

    first = frames[0]["t"] if frames else 0.0
    rel_pts = [round(f["t"] - first, 6) for f in frames]
    rel_duration = round((frames[-1]["t"] - first), 6) if frames else duration

    def colour(f: dict[str, float]) -> str:
        u = f.get("UAVG", 128.0)
        v = f.get("VAVG", 128.0)
        return "m" if u > 170.0 and v > 170.0 else "g" if u < 90.0 and v < 90.0 else ""

    tagged = [(round(f["t"] - first, 6), colour(f)) for f in frames]
    syncs: list[float] = []
    prev_c = ""
    for t, c in tagged:
        if c == "m" and prev_c != "m" and (not syncs or t - syncs[-1] >= 0.18):
            syncs.append(t)
        prev_c = c
    last_sync = syncs[-1] if syncs else 0.0
    ends = [t for t, c in tagged if c == "g" and t > last_sync + 0.05]
    if ends:
        ends = [ends[0]]
    return {
        "width": width,
        "height": height,
        "duration": rel_duration,
        "pts": rel_pts,
        "syncs": syncs,
        "ends": ends,
    }


def measure_frame_differences(
    video_path: str | Path, skip_top_fraction: float = 0.06
) -> list[dict[str, float]]:
    """Measures per-frame luminance change (`YAVG`, `YMAX`) below the status bar."""
    width, height, _, _ = probe_video_pts_and_size(video_path)
    y = even(height * skip_top_fraction, 0)
    h = even(height - y)
    vf = f"crop={even(width)}:{h}:0:{y},tblend=all_mode=difference,signalstats,metadata=mode=print:file=-"
    proc = subprocess.run(
        [
            "ffmpeg",
            "-hide_banner",
            "-nostats",
            "-i",
            str(video_path),
            "-vf",
            vf,
            "-fps_mode",
            "passthrough",
            "-f",
            "null",
            "-",
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    rows: list[dict[str, float]] = []
    cur: dict[str, float] | None = None
    for line in proc.stdout.splitlines():
        if line.startswith("frame:"):
            if cur is not None:
                rows.append(cur)
            m = re.search(r"pts_time:([0-9.]+)", line)
            cur = {"t": float(m.group(1)) if m else 0.0, "YAVG": 0.0, "YMAX": 0.0}
        elif cur is not None and "=" in line:
            k, _, v = line.partition("=")
            if k in ("lavfi.signalstats.YAVG", "lavfi.signalstats.YMAX"):
                cur[k.rsplit(".", 1)[-1]] = float(v)
    if cur is not None:
        rows.append(cur)
    return rows


def verify_clip_quality(mp4_path: str | Path) -> dict[str, Any]:
    """Audits an output MP4 for exact 60 fps CFR, zero backward DTS, resolution,
    bitrate, active motion ratio, and mid-motion freeze frames."""
    out = subprocess.check_output(
        [
            "ffprobe",
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=width,height,r_frame_rate,avg_frame_rate,bit_rate,codec_name,profile,duration,nb_frames",
            "-show_entries",
            "frame=pts_time,pkt_dts_time",
            "-of",
            "json",
            str(mp4_path),
        ],
        text=True,
    )
    info = json.loads(out)
    stream = info["streams"][0]
    frames = info.get("frames", [])
    pts = [float(f["pts_time"]) for f in frames if "pts_time" in f]
    dts = [float(f["pkt_dts_time"]) for f in frames if "pkt_dts_time" in f]
    deltas_ms = [round((b - a) * 1000.0, 3) for a, b in zip(pts, pts[1:])]
    dts_backwards = sum(1 for a, b in zip(dts, dts[1:]) if b <= a)

    diffs = measure_frame_differences(mp4_path)
    yavgs = [d["YAVG"] for d in diffs]
    ymaxes = [d["YMAX"] for d in diffs]
    moving_indices = [i for i, v in enumerate(yavgs) if v >= 0.012 or ymaxes[i] >= 6.0]
    if moving_indices:
        first_mov = moving_indices[0]
        last_mov = moving_indices[-1]
        lead_idle_s = round(first_mov / 60.0, 3)
        tail_idle_s = round(max(0, len(yavgs) - 1 - last_mov) / 60.0, 3)
    else:
        lead_idle_s = 0.0
        tail_idle_s = 0.0

    # A mid-motion freeze frame is a zero-change frame sandwiched between two active frames.
    mid_freezes = [
        i
        for i in range(1, len(yavgs) - 1)
        if yavgs[i] < 0.002 and ymaxes[i] == 0.0 and yavgs[i - 1] > 0.04 and yavgs[i + 1] > 0.04
    ]
    cfr_exact = bool(deltas_ms) and all(15.5 <= d <= 17.8 for d in deltas_ms) and dts_backwards == 0

    return {
        "file": str(mp4_path),
        "width": int(stream["width"]),
        "height": int(stream["height"]),
        "codec": stream.get("codec_name"),
        "profile": stream.get("profile"),
        "rFrameRate": stream.get("r_frame_rate"),
        "avgFrameRate": stream.get("avg_frame_rate"),
        "bitrateKbps": int(stream.get("bit_rate", 0) or 0) // 1000,
        "durationSec": round(float(stream.get("duration") or (pts[-1] if pts else 0.0)), 3),
        "frameCount": len(pts),
        "ptsDeltaMinMs": min(deltas_ms) if deltas_ms else 0.0,
        "ptsDeltaMedianMs": round(statistics.median(deltas_ms), 3) if deltas_ms else 0.0,
        "ptsDeltaMaxMs": max(deltas_ms) if deltas_ms else 0.0,
        "dtsBackwards": dts_backwards,
        "cfrExact": cfr_exact,
        "activeMotionFrames": len(moving_indices),
        "activeMotionRatio": round(len(moving_indices) / max(1, len(yavgs)), 3),
        "midMotionFreezeFrames": len(mid_freezes),
        "leadIdleSec": lead_idle_s,
        "tailIdleSec": tail_idle_s,
    }


def verify_non_blank_image(image_path: str | Path) -> dict[str, Any]:
    """Verifies that a contact sheet / frame strip PNG has non-blank dynamic range."""
    proc = subprocess.run(
        [
            "ffmpeg",
            "-hide_banner",
            "-nostats",
            "-i",
            str(image_path),
            "-vf",
            "signalstats,metadata=mode=print:file=-",
            "-f",
            "null",
            "-",
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    vals: dict[str, float] = {}
    for line in proc.stdout.splitlines():
        if "=" in line and "lavfi.signalstats." in line:
            k, _, v = line.partition("=")
            try:
                vals[k.rsplit(".", 1)[-1]] = float(v)
            except ValueError:
                pass
    ymin = vals.get("YMIN", 0.0)
    ymax = vals.get("YMAX", 0.0)
    yavg = vals.get("YAVG", 0.0)
    non_blank = (ymax - ymin) >= 25.0 and yavg >= 2.0
    if not non_blank:
        raise RuntimeError(f"Blank or low-contrast image {image_path}: {vals}")
    return {"file": str(image_path), "YMIN": ymin, "YMAX": ymax, "YAVG": yavg, "nonBlank": True}


def render_trimmed_clip(
    raw_mov: str | Path,
    out_mp4: str | Path,
    anchor: float,
    lead: float,
    keep: float,
    phase_offset: float,
    fps: int = 60,
    crop_spec: str | None = None,
    hud_bin: str | Path | None = None,
    hud_label: str = "",
    speed: float = 1.0,
    auto_trim_idle: bool = True,
    loop_hold_sec: float = 0.0,
) -> dict[str, Any]:
    """Renders one vsync-aligned, status-bar-cleaned CFR 60 fps MP4 clip from `raw_mov`."""
    width, height, _, _ = probe_video_pts_and_size(raw_mov)
    rx, ry, rw, rh = MARKER_COVER
    dx = max(1, int(round(width * rx)))
    dy = max(1, int(round(height * ry)))
    dw = max(4, int(round(width * rw)))
    dh = max(4, int(round(height * rh)))

    # Shift timestamps so `anchor` sits at 600.0 s + phase_offset (center of 60Hz bucket).
    adj_anchor = anchor - phase_offset
    trim_start = 600.0 - lead
    trim_end = 600.0 + keep + 0.1
    total_dur = round(lead + keep, 6)

    base_filters = [
        f"setpts=PTS-STARTPTS+(600-{adj_anchor:.6f})/TB",
        f"trim=end={trim_end:.6f}",
        f"fps={fps}",
        f"trim=start={trim_start:.6f}:duration={total_dur:.6f}",
        "setpts=PTS-STARTPTS",
        f"delogo=x={dx}:y={dy}:w={dw}:h={dh}",
    ]

    # Step 1: render clean uncropped base clip to measure exact motion bounds for auto-trim.
    tmp_clean = Path(str(out_mp4) + ".clean.tmp.mp4")
    subprocess.run(
        [
            "ffmpeg",
            "-nostdin",
            "-hide_banner",
            "-loglevel",
            "error",
            "-y",
            "-fflags",
            "+igndts",
            "-i",
            str(raw_mov),
            "-an",
            "-vf",
            ",".join(base_filters),
            "-c:v",
            "h264_videotoolbox",
            "-profile:v",
            "high",
            "-q:v",
            "82",
            "-allow_sw",
            "1",
            "-pix_fmt",
            "yuv420p",
            "-r",
            str(fps),
            "-fps_mode",
            "cfr",
            str(tmp_clean),
        ],
        check=True,
    )

    lead_frames = int(round(lead * fps))
    diffs = measure_frame_differences(tmp_clean)
    yavgs = [d["YAVG"] for d in diffs]
    ymaxes = [d["YMAX"] for d in diffs]
    total_frames = max(1, len(yavgs) + 1)

    if auto_trim_idle and len(yavgs) > lead_frames + 12:
        tail_hold = 12 if abs(speed - 1.0) < 1e-4 else 18
        _, end_frame = trim_idle_bounds(
            yavgs,
            fps=fps,
            lead_frames=lead_frames,
            tail_hold_frames=tail_hold,
            min_active_frames=15,
            ymaxes=ymaxes,
        )
        total_frames = max(15, min(total_frames, end_frame + 1))

    final_dur = round(total_frames / fps, 6)
    crop_box = resolve_crop_box(crop_spec, width, height)
    out_w = crop_box[2] if crop_box else even(width)
    out_h = crop_box[3] if crop_box else even(height)

    post_filters = [f"trim=end_frame={total_frames}", "setpts=PTS-STARTPTS"]
    if crop_box is not None:
        cx, cy, cw, ch = crop_box
        post_filters.append(f"crop={cw}:{ch}:{cx}:{cy}")
    else:
        post_filters.append(f"scale={out_w}:{out_h}")
    if loop_hold_sec > 0:
        post_filters.append(f"tpad=stop_mode=clone:stop_duration={loop_hold_sec:.4f}")

    total_out_frames = total_frames + int(round(loop_hold_sec * fps))

    if hud_bin and Path(hud_bin).is_file():
        hud_w = min(even(out_w - 32), 880)
        hud_h = max(44, min(68, even(out_w * 68.0 / 880.0)))
        if crop_box is not None and crop_box[1] < height * 0.25:
            hud_y = max(12, out_h - hud_h - 12)
        else:
            hud_y = 18 if crop_box is not None else max(116, even(out_h * 0.046))
        hud_x = max(16, (out_w - hud_w) // 2)
        filter_complex = (
            f"[0:v]{','.join(post_filters)}[base];"
            f"[base][1:v]overlay=x={hud_x}:y={hud_y}:format=auto:shortest=1,format=yuv420p[vout]"
        )
        tmp_hud = Path(str(out_mp4) + ".hud.tmp.rgba")
        try:
            with open(tmp_hud, "wb") as hf:
                subprocess.run(
                    [
                        str(hud_bin),
                        "--frames",
                        str(total_out_frames),
                        "--fps",
                        str(fps),
                        "--speed",
                        str(speed),
                        "--lead",
                        str(lead),
                        "--label",
                        hud_label,
                        "--width",
                        str(hud_w),
                        "--height",
                        str(hud_h),
                    ],
                    stdout=hf,
                    check=True,
                )
            subprocess.run(
                [
                    "ffmpeg",
                    "-nostdin",
                    "-hide_banner",
                    "-loglevel",
                    "error",
                    "-y",
                    "-i",
                    str(tmp_clean),
                    "-f",
                    "rawvideo",
                    "-pixel_format",
                    "rgba",
                    "-video_size",
                    f"{hud_w}x{hud_h}",
                    "-framerate",
                    str(fps),
                    "-i",
                    str(tmp_hud),
                    "-filter_complex",
                    filter_complex,
                    "-map",
                    "[vout]",
                    "-an",
                    "-c:v",
                    "h264_videotoolbox",
                    "-profile:v",
                    "high",
                    "-q:v",
                    "82",
                    "-allow_sw",
                    "1",
                    "-pix_fmt",
                    "yuv420p",
                    "-r",
                    str(fps),
                    "-fps_mode",
                    "cfr",
                    "-movflags",
                    "+faststart",
                    str(out_mp4),
                ],
                check=True,
            )
        finally:
            tmp_hud.unlink(missing_ok=True)
    else:
        subprocess.run(
            [
                "ffmpeg",
                "-nostdin",
                "-hide_banner",
                "-loglevel",
                "error",
                "-y",
                "-i",
                str(tmp_clean),
                "-an",
                "-vf",
                ",".join(post_filters + ["format=yuv420p"]),
                "-c:v",
                "h264_videotoolbox",
                "-profile:v",
                "high",
                "-q:v",
                "82",
                "-allow_sw",
                "1",
                "-pix_fmt",
                "yuv420p",
                "-r",
                str(fps),
                "-fps_mode",
                "cfr",
                "-movflags",
                "+faststart",
                str(out_mp4),
            ],
            check=True,
        )

    tmp_clean.unlink(missing_ok=True)
    metrics = verify_clip_quality(out_mp4)
    metrics["virtualDurationSec"] = round(final_dur * speed, 3)
    metrics["speed"] = speed
    return metrics


def render_loop_clip(
    src_mp4: str | Path,
    loop_mp4: str | Path,
    fps: int = 60,
    hold_sec: float = 0.35,
) -> None:
    """Clones the settled final frame of `src_mp4` for `hold_sec` so looping players
    pause briefly at rest before repeating."""
    subprocess.run(
        [
            "ffmpeg",
            "-nostdin",
            "-hide_banner",
            "-loglevel",
            "error",
            "-y",
            "-i",
            str(src_mp4),
            "-an",
            "-vf",
            f"tpad=stop_mode=clone:stop_duration={hold_sec:.4f},format=yuv420p",
            "-c:v",
            "h264_videotoolbox",
            "-profile:v",
            "high",
            "-q:v",
            "82",
            "-allow_sw",
            "1",
            "-pix_fmt",
            "yuv420p",
            "-r",
            str(fps),
            "-fps_mode",
            "cfr",
            "-movflags",
            "+faststart",
            str(loop_mp4),
        ],
        check=True,
    )
def render_frame_strip(
    mp4_path: str | Path,
    out_png: str | Path,
    cols: int = 6,
    rows: int = 2,
    tile_width: int = 440,
) -> dict[str, Any]:
    """Renders a `cols x rows` contact strip spread evenly across `mp4_path` and
    verifies it is non-blank."""
    _, _, duration, pts = probe_video_pts_and_size(mp4_path)
    total_tiles = cols * rows
    total_frames = max(1, len(pts))
    stride = max(1, total_frames // total_tiles)
    vf = (
        f"select='not(mod(n\\,{stride}))',"
        f"scale={tile_width}:-2:flags=lanczos,"
        f"tile={cols}x{rows}:padding=6:margin=6:color=0x111318"
    )
    subprocess.run(
        [
            "ffmpeg",
            "-nostdin",
            "-hide_banner",
            "-loglevel",
            "error",
            "-y",
            "-i",
            str(mp4_path),
            "-vf",
            vf,
            "-frames:v",
            "1",
            str(out_png),
        ],
        check=True,
    )
    return verify_non_blank_image(out_png)


def render_side_by_side(
    before_mp4: str | Path,
    after_mp4: str | Path,
    out_mp4: str | Path,
    fps: int = 60,
) -> dict[str, Any]:
    """Stacks `before_mp4` and `after_mp4` side-by-side at high resolution with
    matching frame counts and 60 fps CFR."""
    bw, bh, bdur, _ = probe_video_pts_and_size(before_mp4)
    aw, ah, adur, _ = probe_video_pts_and_size(after_mp4)
    dur = max(bdur, adur)
    side_w = min(even(bw), 720)
    side_h = even(bh * side_w / max(1, bw))
    filter_complex = (
        f"[0:v]scale={side_w}:{side_h}:flags=lanczos,"
        f"tpad=stop_mode=clone:stop_duration={dur:.4f},trim=duration={dur:.4f},setpts=PTS-STARTPTS[b];"
        f"[1:v]scale={side_w}:{side_h}:flags=lanczos,"
        f"tpad=stop_mode=clone:stop_duration={dur:.4f},trim=duration={dur:.4f},setpts=PTS-STARTPTS[a];"
        f"[b]pad={side_w + 8}:{side_h}:0:0:color=0x16181d[bp];"
        f"[bp][a]hstack=inputs=2,format=yuv420p[vout]"
    )
    subprocess.run(
        [
            "ffmpeg",
            "-nostdin",
            "-hide_banner",
            "-loglevel",
            "error",
            "-y",
            "-i",
            str(before_mp4),
            "-i",
            str(after_mp4),
            "-filter_complex",
            filter_complex,
            "-map",
            "[vout]",
            "-an",
            "-c:v",
            "h264_videotoolbox",
            "-profile:v",
            "high",
            "-q:v",
            "82",
            "-allow_sw",
            "1",
            "-pix_fmt",
            "yuv420p",
            "-r",
            str(fps),
            "-fps_mode",
            "cfr",
            "-movflags",
            "+faststart",
            str(out_mp4),
        ],
        check=True,
    )
    return verify_clip_quality(out_mp4)


def process_recording_cmd(args: argparse.Namespace) -> int:
    raw_mov = Path(args.raw_mov)
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    probe = detect_markers(raw_mov)
    syncs = probe["syncs"]
    ends = probe["ends"]
    pts = probe["pts"]
    duration = probe["duration"]
    if not syncs:
        raise SystemExit(
            f"record-moment: {raw_mov} has no sync marker flash (call markMoment() or markSyncPoint())"
        )

    lab_moments: list[dict[str, Any]] = []
    scenario_moments: dict[str, dict[str, float]] = {}
    if args.lab_state and Path(args.lab_state).is_file():
        state = json.loads(Path(args.lab_state).read_text())
        for mark in state.get("windowMarks", []):
            if isinstance(mark, dict) and mark.get("name") == "lab_moment":
                lab_moments.append(mark)
        st = state.get("streamText")
        if isinstance(st, dict) and isinstance(st.get("moments"), dict):
            scenario_moments.update(st["moments"])

    requested = [m for m in (args.moments or "").split(",") if m.strip()]
    windows = resolve_moment_windows(
        syncs=syncs,
        ends=ends,
        duration_sec=duration,
        speed=args.speed,
        pre_sec=args.pre,
        post_sec=args.post,
        requested_moments=requested,
        lab_moments=lab_moments,
        scenario_moments=scenario_moments,
        default_name=args.name,
    )

    crops = [args.crop or "full"]
    if args.also_crop and args.also_crop not in crops:
        crops.append(args.also_crop)

    speed_slug = f"{args.speed:g}x".replace(".", "p")
    manifest: list[dict[str, Any]] = []

    for win in windows:
        mname = re.sub(r"[^A-Za-z0-9._-]+", "-", win["name"]).strip("-") or args.name
        phase_offset = compute_vsync_phase_offset(pts, win["anchor"], fps=args.fps)
        base_stem = (
            f"{args.name}-{speed_slug}"
            if len(windows) == 1 and not requested
            else f"{args.name}-{mname}-{speed_slug}"
        )
        if args.side_suffix:
            base_stem = f"{base_stem}-{args.side_suffix}"

        for crop_idx, crop_spec in enumerate(crops):
            stem = base_stem if crop_idx == 0 and crop_spec == (args.crop or "full") else f"{base_stem}-{crop_spec}"
            mp4_path = out_dir / f"{stem}.mp4"
            hud_label = args.hud_label or mname
            metrics = render_trimmed_clip(
                raw_mov=raw_mov,
                out_mp4=mp4_path,
                anchor=win["anchor"],
                lead=win["lead"],
                keep=win["keep"],
                phase_offset=phase_offset,
                fps=args.fps,
                crop_spec=crop_spec,
                hud_bin=args.hud_bin if args.hud else None,
                hud_label=hud_label,
                speed=args.speed,
                auto_trim_idle=(args.post is None),
                loop_hold_sec=0.0,
            )
            entry: dict[str, Any] = {
                "moment": mname,
                "speed": args.speed,
                "crop": crop_spec,
                "video": str(mp4_path),
                "metrics": metrics,
            }
            if args.loop and not args.side_suffix:
                loop_path = out_dir / f"{stem}-loop.mp4"
                render_loop_clip(mp4_path, loop_path, fps=args.fps, hold_sec=0.35)
                entry["loopVideo"] = str(loop_path)
            if args.strip and not args.side_suffix:
                strip_path = out_dir / f"{stem}-strip.png"
                strip_info = render_frame_strip(mp4_path, strip_path)
                entry["strip"] = strip_info["file"]
            metrics_path = out_dir / f"{stem}-metrics.json"
            metrics_path.write_text(json.dumps(entry, indent=2) + "\n")
            manifest.append(entry)

    if args.manifest_out:
        Path(args.manifest_out).write_text(json.dumps(manifest, indent=2) + "\n")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="record_moment_lib")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_proc = sub.add_parser("process")
    p_proc.add_argument("--raw-mov", required=True)
    p_proc.add_argument("--out-dir", required=True)
    p_proc.add_argument("--name", required=True)
    p_proc.add_argument("--speed", type=float, default=1.0)
    p_proc.add_argument("--fps", type=int, default=60)
    p_proc.add_argument("--pre", type=float, default=0.15)
    p_proc.add_argument("--post", type=float, default=None)
    p_proc.add_argument("--moments", default="")
    p_proc.add_argument("--crop", default="full")
    p_proc.add_argument("--also-crop", default="")
    p_proc.add_argument("--hud", action="store_true")
    p_proc.add_argument("--hud-bin", default="")
    p_proc.add_argument("--hud-label", default="")
    p_proc.add_argument("--loop", action="store_true")
    p_proc.add_argument("--strip", action="store_true")
    p_proc.add_argument("--lab-state", default="")
    p_proc.add_argument("--side-suffix", default="")
    p_proc.add_argument("--manifest-out", default="")

    p_sbs = sub.add_parser("side-by-side")
    p_sbs.add_argument("--before", required=True)
    p_sbs.add_argument("--after", required=True)
    p_sbs.add_argument("--out", required=True)
    p_sbs.add_argument("--strip-out", default="")
    p_sbs.add_argument("--fps", type=int, default=60)

    args = parser.parse_args(argv)
    if args.cmd == "process":
        return process_recording_cmd(args)
    if args.cmd == "side-by-side":
        metrics = render_side_by_side(args.before, args.after, args.out, fps=args.fps)
        if args.strip_out:
            render_frame_strip(args.out, args.strip_out)
        print(json.dumps(metrics))
        return 0
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
