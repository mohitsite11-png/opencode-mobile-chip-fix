#!/usr/bin/env python3
"""Core library for `scripts/proof`: scenario & lab-link resolution, lockstep
auto-trimming, frame-strip generation, strict video/image quality verification,
optional jump checks, and Problems board uploads."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, urlparse

from scripts import record_moment_lib as rml

ROOT = Path(__file__).resolve().parent.parent

# Built-in LabCompareTests/testScenario scenarios.
SCRIPTED_SCENARIOS = {"showcase", "shell-glyph", "stream-text"}

# Known session-lab.py checkpoints that do not have a dedicated test<Camel> method.
KNOWN_LAB_CHECKPOINTS = {
    "intro",
    "markdown",
    "tool-running",
    "tool-completed",
    "tool-image",
    "tool-images",
    "compaction",
    "compaction-states",
    "permission",
    "question",
    "complete",
    "error",
    "subagent",
    "long",
    "history",
    "background-work",
    "move-background",
    "subagent-notice",
    "spacing",
    "spacing-pending",
    "spacing-markdown",
    "spacing-cards",
    "playground",
    "empty",
    "browser",
    "typography-bugs",
    "typography-session",
}

# Explicit scenario aliases -> (Class/method, canonical slug, extra env).
SCENARIO_ALIASES: dict[str, tuple[str, str, list[str]]] = {
    "drawer-search": ("LabCompareTests/testDrawerSearch", "drawer-search", []),
    "drawer-search-pill": ("LabCompareTests/testDrawerSearch", "drawer-search", []),
    "dictation-fold": ("LabCompareTests/testDictationFold", "dictation-fold", []),
    "background-work-panel": ("LabCompareTests/testBackgroundWorkPanel", "background-work-panel", []),
    "background-work-counts": ("LabCompareTests/testBackgroundWorkCounts", "background-work-counts", []),
    "launch-bloom": ("LabCompareTests/testLaunchBloom", "launch-bloom", []),
    "rolling-numbers": ("LabCompareTests/testRollingNumbers", "rolling-numbers", []),
    "drawer-dot-arrival": ("LabCompareTests/testDrawerDotArrival", "drawer-dot-arrival", []),
    "working-finish": ("LabCompareTests/testWorkingFinish", "working-finish", []),
    "outside-send": ("LabCompareTests/testOutsideSend", "outside-send", []),
    "steer-then-stop": ("LabCompareTests/testSteerThenStop", "steer-then-stop", []),
    "catch-up-drift": ("LabCompareTests/testCatchUpDrift", "catch-up-drift", []),
    "catch-up-swipe-physics": ("LabCompareTests/testCatchUpSwipePhysics", "catch-up-swipe-physics", []),
    "catch-up-leave": ("LabCompareTests/testCatchUpLeave", "catch-up-leave", []),
    "composer-expand-plain-picker": ("LabCompareTests/testComposerExpandPlainPicker", "composer-expand-plain-picker", []),
    "session-typography": ("LabCompareTests/testSessionTypography", "session-typography", []),
    "streamed-text-reveal": ("LabCompareTests/testStreamedTextReveal", "streamed-text-reveal", []),
    "mark-loading": ("LabCompareTests/testMarkLoading", "mark-loading", []),
}

FORBIDDEN_MEDIA_PATTERNS = (
    re.compile(r"(^|/)scrawl([/_.-]|$)", re.IGNORECASE),
    re.compile(r"ScreenRecording_", re.IGNORECASE),
    re.compile(r"\.board\.local\.json", re.IGNORECASE),
    re.compile(r"(^|/)relay\.json$", re.IGNORECASE),
    re.compile(r"(^|/)\.env(\.|$)", re.IGNORECASE),
    re.compile(r"Photos\s*Library", re.IGNORECASE),
    re.compile(r"(^|/)DCIM(/|$)", re.IGNORECASE),
    re.compile(r"id_(rsa|ed25519)", re.IGNORECASE),
)


@dataclass
class ResolvedTarget:
    raw: str
    test: str
    scenario: str
    slug: str
    extra_env: list[str] = field(default_factory=list)


def check_safe_path(path: Path | str) -> None:
    """Refuses any file path (or its resolved symlink target) that looks like a
    Scrawl capture, personal screen recording, photo library asset, or credential file."""
    candidates = [str(path)]
    try:
        resolved = str(Path(path).expanduser().resolve())
        if resolved not in candidates:
            candidates.append(resolved)
    except OSError:
        pass
    for text in candidates:
        for pat in FORBIDDEN_MEDIA_PATTERNS:
            if pat.search(text):
                raise ValueError(
                    f"proof: refusing path '{path}' (matches forbidden pattern '{pat.pattern}'; "
                    "never include secrets, private data, Scrawl frames, or personal photos)"
                )


def normalize_slow_scale(raw_slow: str | float | int | None) -> float | None:
    """Normalizes `--slow` into a render-time `AnimationTimeScale` in `[0.05, 1.0)`.
    Accepts either a direct time scale (`0.25`, `0.1`, `0.5`) or an integer divisor
    (`4` -> `0.25`)."""
    if raw_slow is None or raw_slow == "":
        return None
    val = float(raw_slow)
    if val <= 0:
        raise ValueError(f"proof: --slow must be positive, got {raw_slow}")
    if val >= 1.5:
        val = round(1.0 / val, 4)
    if not (0.05 <= val < 1.0):
        raise ValueError(f"proof: --slow render-time scale must be in 0.05..<1.0 (e.g. 0.25), got {raw_slow}")
    return val


def format_scale_label(scale: float) -> str:
    text = f"{scale:.2f}".rstrip("0").rstrip(".")
    return text or "1"


def _kebab_to_camel(slug: str) -> str:
    parts = [w for w in slug.replace("_", "-").split("-") if w]
    return "".join(w[:1].upper() + w[1:] for w in parts)


def _camel_to_kebab(name: str) -> str:
    if name.startswith("test") and len(name) > 4 and name[4].isupper():
        name = name[4:]
    s1 = re.sub(r"([a-z0-9])([A-Z])", r"\1-\2", name)
    return s1.lower()


def _sanitize_query_param(key: str, val: str) -> str:
    if not re.match(r"^[A-Za-z0-9_.,/-]+$", val):
        raise ValueError(f"proof: invalid characters in link parameter {key}={val!r}")
    return val


def redact_login_param(url: str | None) -> str | None:
    """Strips `?login=lc_...` or `&login=lc_...` from a board link before writing
    any manifest to disk."""
    if not url:
        return url
    cleaned = re.sub(r"([?&])login=[^&#]+(&?)", lambda m: m.group(1) if m.group(2) else "", url)
    return cleaned.rstrip("?&")


def resolve_target(raw: str) -> ResolvedTarget:
    """Resolves `<scenario or lab link>` into a `lab-compare.sh` `--test`,
    `--scenario`, slug, and `--env` list."""
    target = raw.strip()
    if not target:
        raise ValueError("proof: missing <scenario or lab link>")

    # 1. URL / deep-link form: lab://..., opencode://..., http://127.0.0.1:...
    if "://" in target:
        parsed = urlparse(target)
        scheme = parsed.scheme.lower()
        host = (parsed.hostname or "").lower()
        if scheme in ("http", "https"):
            if host not in ("127.0.0.1", "localhost", "::1"):
                raise ValueError(
                    f"proof: refusing non-loopback URL '{target}'; only loopback lab links or lab:// / opencode:// links are allowed"
                )
        elif scheme not in ("lab", "opencode", "opencode-ios"):
            raise ValueError(f"proof: unsupported link scheme '{scheme}://' in '{target}'")

        qs = parse_qs(parsed.query)
        extra_env: list[str] = []
        if "cadence" in qs and qs["cadence"]:
            extra_env.append(f"LAB_STREAM_CADENCE={_sanitize_query_param('cadence', qs['cadence'][0])}")
        if "paragraphs" in qs and qs["paragraphs"]:
            extra_env.append(f"LAB_STREAM_PARAGRAPHS={_sanitize_query_param('paragraphs', qs['paragraphs'][0])}")
        if "experiments" in qs and qs["experiments"]:
            extra_env.append(f"LAB_COMPARE_EXPERIMENTS={_sanitize_query_param('experiments', qs['experiments'][0])}")
        if "drawer" in qs and qs["drawer"] and qs["drawer"][0] in ("1", "true", "yes"):
            extra_env.append("LAB_COMPARE_DRAWER=1")
        if "action" in qs and qs["action"]:
            extra_env.append(f"LAB_COMPARE_ACTION={_sanitize_query_param('action', qs['action'][0])}")

        path_parts = [p for p in parsed.path.strip("/").split("/") if p and p != "lab"]
        candidate = ""
        if "scenario" in qs and qs["scenario"]:
            candidate = _sanitize_query_param("scenario", qs["scenario"][0])
        elif "test" in qs and qs["test"]:
            candidate = _sanitize_query_param("test", qs["test"][0])
        elif "playground" in qs and qs["playground"]:
            pg = _sanitize_query_param("playground", qs["playground"][0])
            if pg in ("session-list", "drawer"):
                pg = "session-list"
            extra_env.append(f"LAB_COMPARE_PLAYGROUND={pg}")
            return ResolvedTarget(
                raw=raw,
                test="LabCompareTests/testLabLink",
                scenario="showcase",
                slug=f"playground-{pg}",
                extra_env=extra_env,
            )
        elif "checkpoint" in qs and qs["checkpoint"]:
            cp = _sanitize_query_param("checkpoint", qs["checkpoint"][0])
            extra_env.append(f"LAB_COMPARE_CHECKPOINT={cp}")
            return ResolvedTarget(
                raw=raw,
                test="LabCompareTests/testLabLink",
                scenario="showcase",
                slug=f"lab-{cp}",
                extra_env=extra_env,
            )
        elif scheme == "lab" and host and host not in ("checkpoint", "scenario"):
            candidate = host if not path_parts else f"{host}/{'/'.join(path_parts)}"
        elif scheme == "lab" and host == "checkpoint" and path_parts:
            cp = _sanitize_query_param("checkpoint", path_parts[0])
            extra_env.append(f"LAB_COMPARE_CHECKPOINT={cp}")
            return ResolvedTarget(
                raw=raw,
                test="LabCompareTests/testLabLink",
                scenario="showcase",
                slug=f"lab-{cp}",
                extra_env=extra_env,
            )
        elif scheme in ("opencode", "opencode-ios") and host == "tune":
            pg = _sanitize_query_param("playground", qs.get("playground", ["transcript"])[0])
            extra_env.append(f"LAB_COMPARE_PLAYGROUND={pg}")
            return ResolvedTarget(
                raw=raw,
                test="LabCompareTests/testLabLink",
                scenario="showcase",
                slug=f"playground-{pg}",
                extra_env=extra_env,
            )
        elif path_parts:
            candidate = "/".join(path_parts)
        elif host and scheme in ("opencode", "opencode-ios", "lab"):
            candidate = host

        if candidate:
            sub = resolve_target(candidate)
            merged_env = list(dict.fromkeys(sub.extra_env + extra_env))
            return ResolvedTarget(
                raw=raw,
                test=sub.test,
                scenario=sub.scenario,
                slug=sub.slug,
                extra_env=merged_env,
            )
        extra_env.append("LAB_COMPARE_CHECKPOINT=intro")
        return ResolvedTarget(
            raw=raw,
            test="LabCompareTests/testLabLink",
            scenario="showcase",
            slug="lab-intro",
            extra_env=extra_env,
        )

    # 2. Explicit Class/method (or OpenCodeUITests/Class/method).
    cleaned = target.removeprefix("OpenCodeUITests/")
    if "/" in cleaned:
        parts = cleaned.split("/")
        if len(parts) != 2 or not all(re.match(r"^[A-Za-z0-9_]+$", p) for p in parts):
            raise ValueError(f"proof: invalid test target '{raw}' (expected Class/method)")
        cls, method = parts
        slug = _camel_to_kebab(method)
        return ResolvedTarget(raw=raw, test=f"{cls}/{method}", scenario="showcase", slug=slug)

    # 3. Scripted scenarios (`showcase`, `shell-glyph`, `stream-text`).
    norm = target.lower().replace("_", "-")
    if norm in SCRIPTED_SCENARIOS:
        return ResolvedTarget(
            raw=raw,
            test="LabCompareTests/testScenario",
            scenario=norm,
            slug=norm,
        )

    # 4. Known scenario aliases (`drawer-search`, etc.).
    if norm in SCENARIO_ALIASES:
        test_name, slug, env_list = SCENARIO_ALIASES[norm]
        return ResolvedTarget(
            raw=raw,
            test=test_name,
            scenario="showcase",
            slug=slug,
            extra_env=list(env_list),
        )

    # 5. Known session-lab.py checkpoint name (`background-work`, `spacing-cards`, etc.).
    if norm in KNOWN_LAB_CHECKPOINTS:
        return ResolvedTarget(
            raw=raw,
            test="LabCompareTests/testLabLink",
            scenario="showcase",
            slug=norm,
            extra_env=[f"LAB_COMPARE_CHECKPOINT={norm}"],
        )

    # 6. `testFooBar` or `foo-bar` -> `LabCompareTests/testFooBar`.
    if target.startswith("test") and len(target) > 4 and target[4].isupper():
        method = target
        slug = _camel_to_kebab(method)
    else:
        camel = _kebab_to_camel(norm)
        method = f"test{camel}"
        slug = norm
    return ResolvedTarget(
        raw=raw,
        test=f"LabCompareTests/{method}",
        scenario="showcase",
        slug=slug,
    )


def compute_lockstep_trim_ranges(
    yavg_before: list[float],
    yavg_after: list[float],
    marker_frames: list[int],
    fps: int = 60,
    trim_mode: str = "auto",
    motion_threshold: float = 0.025,
    lead_frames: int | None = None,
    pre_sec: float | None = None,
    pre_touch_frames: int = 6,
    tail_hold_frames: int = 15,
    min_segment_frames: int = 24,
) -> tuple[list[tuple[int, int]], list[int]]:
    """Computes lockstep `[start_frame, end_frame)` intervals (end exclusive) to
    keep across `before`, `after`, and `compare` so all three stay frame-aligned
    at every sync point while stripping dead idle waiting."""
    total = min(len(yavg_before), len(yavg_after))
    if total <= 0:
        return [(0, 0)], []
    if trim_mode == "none" or total <= min_segment_frames:
        return [(0, total)], list(marker_frames)

    if lead_frames is None:
        lead_frames = max(0, int(round((0.15 if pre_sec is None else pre_sec) * fps)))

    combined = [max(float(b), float(a)) for b, a in zip(yavg_before[:total], yavg_after[:total])]
    markers = sorted(m for m in marker_frames if 0 <= m < total)
    if not markers:
        markers = [0]

    if trim_mode == "sync":
        start = max(0, markers[0] - lead_frames)
        seg_peak = max(combined[start:total], default=0.0)
        eff_threshold = max(motion_threshold, min(0.30, seg_peak * 0.05))
        last_active = markers[-1]
        for idx in range(start, total):
            if combined[idx] >= eff_threshold:
                last_active = idx
        end = min(total, max(start + min_segment_frames, last_active + 1 + tail_hold_frames))
        remapped = [m - start for m in markers if start <= m < end]
        return [(start, end)], remapped

    # trim_mode == "auto": trim dead waiting at the end of each sync-point segment.
    raw_ranges: list[tuple[int, int]] = []
    for seg_idx, m in enumerate(markers):
        next_m = markers[seg_idx + 1] if seg_idx + 1 < len(markers) else total
        seg_start = max(0, m - (lead_frames if seg_idx == 0 else pre_touch_frames))
        seg_limit = next_m
        seg_peak = max(combined[m:seg_limit], default=0.0)
        eff_threshold = max(motion_threshold, min(0.30, seg_peak * 0.05))
        last_active = m
        for f in range(m, seg_limit):
            if combined[f] >= eff_threshold:
                last_active = f
        seg_end = min(
            seg_limit,
            max(m + min_segment_frames, last_active + 1 + tail_hold_frames),
        )
        if seg_end > seg_start:
            raw_ranges.append((seg_start, seg_end))

    if not raw_ranges:
        return [(0, total)], list(markers)

    # Merge overlapping or nearly-touching intervals (gap <= 6 frames = 0.10 s).
    merged: list[tuple[int, int]] = [raw_ranges[0]]
    for s, e in raw_ranges[1:]:
        prev_s, prev_e = merged[-1]
        if s <= prev_e + 6:
            merged[-1] = (prev_s, max(prev_e, e))
        else:
            merged.append((s, e))

    # Map original marker frames into the trimmed timeline.
    remapped_markers: list[int] = []
    for m in markers:
        offset = 0
        for s, e in merged:
            if s <= m < e:
                remapped_markers.append(offset + (m - s))
                break
            offset += e - s

    return merged, remapped_markers


def _measure_body_motion_yavg(mp4_path: Path) -> list[float]:
    """Measures per-frame `tblend=all_mode=difference` YAVG on the app body
    (`y = 6%..100%`, excluding status bar). Prepends 0.0 for frame 0 so the
    returned list has length equal to the exact video frame count."""
    rows = rml.measure_frame_differences(mp4_path, skip_top_fraction=0.06)
    return [0.0] + [float(r["YAVG"]) for r in rows]


def _encode_selected_ranges(
    in_mp4: Path,
    out_mp4: Path,
    ranges: list[tuple[int, int]],
    fps: int = 60,
    quality: int = 82,
) -> None:
    """Slices `ranges` (`[start, end)` frame indices) from `in_mp4` and encodes
    an exact-CFR H.264 High profile `.mp4` at near-lossless UI quality."""
    expr = "+".join(f"between(n,{s},{max(s, e - 1)})" for s, e in ranges if e > s)
    vf = f"select='{expr}',setpts=N/({fps}*TB), format=yuv420p"
    vf = vf.replace(", format=", ",format=")
    tmp_mp4 = out_mp4.with_suffix(".tmp.mp4")
    cmd_vt = [
        "ffmpeg",
        "-nostdin",
        "-hide_banner",
        "-loglevel",
        "error",
        "-y",
        "-i",
        str(in_mp4),
        "-vf",
        vf,
        "-an",
        "-c:v",
        "h264_videotoolbox",
        "-profile:v",
        "high",
        "-q:v",
        str(quality),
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
        str(tmp_mp4),
    ]
    res = subprocess.run(cmd_vt, capture_output=True, text=True)
    if res.returncode != 0:
        cmd_sw = [
            "ffmpeg",
            "-nostdin",
            "-hide_banner",
            "-loglevel",
            "error",
            "-y",
            "-i",
            str(in_mp4),
            "-vf",
            vf,
            "-an",
            "-c:v",
            "libx264",
            "-profile:v",
            "high",
            "-crf",
            "16",
            "-preset",
            "fast",
            "-pix_fmt",
            "yuv420p",
            "-r",
            str(fps),
            "-fps_mode",
            "cfr",
            "-movflags",
            "+faststart",
            str(tmp_mp4),
        ]
        subprocess.run(cmd_sw, check=True)
    tmp_mp4.replace(out_mp4)


def trim_and_polish_pair(
    compare_mp4: Path,
    before_mp4: Path,
    after_mp4: Path,
    sync_json_path: Path,
    trim_mode: str = "auto",
    fps: int = 60,
    quality: int = 82,
    pre_sec: float = 0.35,
) -> dict[str, Any]:
    """Applies lockstep auto-trimming and near-lossless H.264 High CFR encoding
    to `compare_mp4`, `before_mp4`, and `after_mp4`, updating `sync_json_path`
    with the trimmed range metadata."""
    sync_data = json.loads(sync_json_path.read_text(encoding="utf-8"))
    marker_frames = sync_data.get("before", {}).get("markerFrames", [])
    offsets = sync_data.get("markerOffsetFrames")
    if not offsets or any(x != 0 for x in offsets):
        raise RuntimeError(f"proof: sync points are not aligned in {sync_json_path}: {offsets}")

    yavg_b = _measure_body_motion_yavg(before_mp4)
    yavg_a = _measure_body_motion_yavg(after_mp4)
    total_before_trim = min(len(yavg_b), len(yavg_a))
    ranges, remapped_markers = compute_lockstep_trim_ranges(
        yavg_before=yavg_b,
        yavg_after=yavg_a,
        marker_frames=marker_frames,
        fps=fps,
        trim_mode=trim_mode,
        pre_sec=pre_sec,
    )
    kept_frames = sum(e - s for s, e in ranges)
    for clip in (compare_mp4, before_mp4, after_mp4):
        _encode_selected_ranges(clip, clip, ranges=ranges, fps=fps, quality=quality)

    sync_data["trim"] = {
        "mode": trim_mode,
        "originalFrames": total_before_trim,
        "keptFrames": kept_frames,
        "keptRanges": [[s, e] for s, e in ranges],
        "trimmedMarkerFrames": remapped_markers,
    }
    sync_json_path.write_text(json.dumps(sync_data, indent=2) + "\n", encoding="utf-8")
    return sync_data["trim"]


def _probe_luma_region(mp4_path: Path, crop_expr: str | None = None) -> dict[str, float]:
    vf_parts = []
    if crop_expr:
        vf_parts.append(crop_expr)
    vf_parts.extend(["signalstats", "metadata=mode=print:file=-"])
    proc = subprocess.run(
        [
            "ffmpeg",
            "-nostdin",
            "-hide_banner",
            "-nostats",
            "-i",
            str(mp4_path),
            "-frames:v",
            "8",
            "-vf",
            ",".join(vf_parts),
            "-f",
            "null",
            "-",
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    yavgs, ymins, ymaxs = [], [], []
    for line in proc.stdout.splitlines():
        if m := re.search(r"lavfi\.signalstats\.YAVG=(-?[0-9.]+)", line):
            yavgs.append(float(m.group(1)))
        elif m := re.search(r"lavfi\.signalstats\.YMIN=(-?[0-9.]+)", line):
            ymins.append(float(m.group(1)))
        elif m := re.search(r"lavfi\.signalstats\.YMAX=(-?[0-9.]+)", line):
            ymaxs.append(float(m.group(1)))
    if not yavgs:
        return {"mean": 0.0, "dynamicRange": 0.0}
    mean_y = sum(yavgs) / len(yavgs)
    dyn = max((hi - lo for lo, hi in zip(ymins, ymaxs)), default=0.0)
    return {"mean": round(mean_y, 2), "dynamicRange": round(dyn, 2)}


def verify_clip_quality(
    mp4_path: Path,
    fps: int = 60,
    is_side_by_side: bool = False,
    min_duration: float = 0.4,
    max_duration: float = 60.0,
) -> dict[str, Any]:
    """Strictly verifies a video clip before it can be uploaded to the board:
    - Safe path (never Scrawl, personal recordings, secrets)
    - Non-blank (overall and per-side for side-by-side clips)
    - Frames actually differ (active motion present)
    - Duration is reasonable
    - H.264 High profile, yuv420p, even dimensions, +faststart, no audio
    - Constant 60 fps native frame rate with zero backwards DTS/PTS"""
    check_safe_path(mp4_path)
    if not mp4_path.is_file():
        raise ValueError(f"proof: clip does not exist: {mp4_path}")
    size_bytes = mp4_path.stat().st_size
    if size_bytes < 1024:
        raise ValueError(f"proof: clip is too small ({size_bytes} B): {mp4_path}")

    info_raw = subprocess.check_output(
        ["ffprobe", "-v", "error", "-show_streams", "-show_format", "-of", "json", str(mp4_path)],
        text=True,
    )
    info = json.loads(info_raw)
    streams = info.get("streams", [])
    v_streams = [s for s in streams if s.get("codec_type") == "video"]
    a_streams = [s for s in streams if s.get("codec_type") == "audio"]
    if len(v_streams) != 1:
        raise ValueError(f"proof: {mp4_path.name} must have exactly 1 video stream, found {len(v_streams)}")
    if a_streams:
        raise ValueError(f"proof: {mp4_path.name} must have no audio stream")

    v = v_streams[0]
    codec = v.get("codec_name")
    profile = v.get("profile")
    pix_fmt = v.get("pix_fmt")
    width = int(v.get("width", 0))
    height = int(v.get("height", 0))
    if codec != "h264" or profile != "High":
        raise ValueError(f"proof: {mp4_path.name} must be H.264 High profile, got codec={codec} profile={profile}")
    if pix_fmt != "yuv420p":
        raise ValueError(f"proof: {mp4_path.name} must use yuv420p, got {pix_fmt}")
    if width <= 0 or height <= 0 or width % 2 != 0 or height % 2 != 0:
        raise ValueError(f"proof: {mp4_path.name} must have positive even dimensions, got {width}x{height}")

    head = mp4_path.read_bytes()[: 1 << 20]
    if b"moov" not in head or (b"mdat" in head and head.index(b"moov") > head.index(b"mdat")):
        raise ValueError(f"proof: {mp4_path.name} is missing +faststart (moov atom before mdat)")

    probe = rml.verify_clip_quality(mp4_path)
    expected_rate = f"{fps}/1"
    if probe["rFrameRate"] != expected_rate or probe["avgFrameRate"] != expected_rate or not probe["cfrExact"]:
        raise ValueError(
            f"proof: {mp4_path.name} is not constant {fps} fps CFR "
            f"(r_frame_rate={probe['rFrameRate']}, avg_frame_rate={probe['avgFrameRate']})"
        )
    if probe["dtsBackwards"] > 0:
        raise ValueError(f"proof: {mp4_path.name} has {probe['dtsBackwards']} backwards DTS/PTS timestamps")

    duration = float(probe["durationSec"])
    if not (min_duration <= duration <= max_duration):
        raise ValueError(
            f"proof: {mp4_path.name} duration {duration:.2f}s is outside reasonable range [{min_duration:.2f}s, {max_duration:.2f}s]"
        )

    luma = _probe_luma_region(mp4_path)
    if not (2.0 <= luma["mean"] <= 252.0 and luma["dynamicRange"] >= 15.0):
        raise ValueError(f"proof: {mp4_path.name} appears blank (luma={luma})")

    if is_side_by_side:
        half_w = max(2, (width // 2) - 12)
        left_luma = _probe_luma_region(mp4_path, f"crop={half_w}:{height}:0:0")
        right_luma = _probe_luma_region(mp4_path, f"crop={half_w}:{height}:{width - half_w}:0")
        if left_luma["dynamicRange"] < 15.0 or not (2.0 <= left_luma["mean"] <= 252.0):
            raise ValueError(f"proof: {mp4_path.name} left (Before) side appears blank ({left_luma})")
        if right_luma["dynamicRange"] < 15.0 or not (2.0 <= right_luma["mean"] <= 252.0):
            raise ValueError(f"proof: {mp4_path.name} right (After) side appears blank ({right_luma})")

    yavgs = _measure_body_motion_yavg(mp4_path)
    active_frames = sum(1 for y in yavgs if y >= 0.025)
    max_diff = max(yavgs, default=0.0)
    if active_frames < 3 or max_diff < 0.05:
        raise ValueError(
            f"proof: {mp4_path.name} frames do not differ (activeMotionFrames={active_frames}, maxDiff={max_diff:.4f})"
        )

    bitrate_kbps = round((size_bytes * 8.0) / max(0.1, duration) / 1000.0, 1)
    return {
        "file": mp4_path.name,
        "width": width,
        "height": height,
        "codec": codec,
        "profile": profile,
        "pixFmt": pix_fmt,
        "fps": fps,
        "cfrExact": True,
        "durationSec": round(duration, 3),
        "nbFrames": probe["frameCount"],
        "activeMotionFrames": active_frames,
        "maxFrameDiff": round(max_diff, 3),
        "lumaMean": luma["mean"],
        "lumaDynamicRange": luma["dynamicRange"],
        "bitrateKbps": bitrate_kbps,
        "sizeBytes": size_bytes,
    }


def _analyze_video_jumps(mp4_path: Path, out_dir: Path, stem: str) -> dict[str, Any]:
    """Runs `scripts/find-jumps.py` via `uv run --with numpy --with pillow` (or
    system `python3` if `numpy` and `PIL` are installed) and returns the parsed report."""
    json_out = out_dir / f"{stem}-jumps.json"
    sheet_out = out_dir / f"{stem}-jumps.jpg"
    uv_bin = shutil.which("uv") or str(Path.home() / ".local" / "bin" / "uv")
    base_cmd = (
        [uv_bin, "run", "--with", "numpy", "--with", "pillow", "python3"]
        if os.path.exists(uv_bin)
        else ["python3"]
    )
    cmd = base_cmd + [
        str(ROOT / "scripts" / "find-jumps.py"),
        str(mp4_path),
        "--json",
        str(json_out),
        "--sheet",
        str(sheet_out),
        "--top",
        "10",
    ]
    subprocess.run(cmd, cwd=str(ROOT), check=True, capture_output=True, text=True)
    if not json_out.is_file():
        return {"flagged_count": 0, "high_count": 0, "flagged_frames": []}
    rep = json.loads(json_out.read_text(encoding="utf-8"))
    json_out.unlink(missing_ok=True)
    jumps = rep.get("jumps", [])
    if not jumps:
        sheet_out.unlink(missing_ok=True)
    high_count = sum(1 for j in jumps if j.get("severity") == "high")
    return {
        "flagged_count": len(jumps),
        "high_count": high_count,
        "flagged_frames": jumps,
    }


def run_jump_check(
    before_mp4: Path,
    after_mp4: Path,
    out_dir: Path,
    name: str,
    run_motion_check: bool = False,
) -> dict[str, Any]:
    """Runs `scripts/find-jumps.py` on `before_mp4` and `after_mp4` (and optional
    `scripts/motion-check.ts --changed`), saving `<name>-jumps.json` and returning
    a concise summary including net-new high-severity jumps."""
    rep_before = _analyze_video_jumps(before_mp4, out_dir, f"{name}-before")
    rep_after = _analyze_video_jumps(after_mp4, out_dir, f"{name}-after")
    before_high = int(rep_before.get("high_count", 0))
    after_high = int(rep_after.get("high_count", 0))
    new_high = max(0, after_high - before_high)

    def _fmt_side(rep: dict[str, Any]) -> str:
        cnt = rep.get("flagged_count", 0)
        if cnt == 0:
            return "0 jumps"
        items = [
            f"{it.get('kind', 'jump')}[{it.get('severity', '?')}]@f{it.get('frame', 0)}({it.get('timestamp_s', 0.0):.2f}s)"
            for it in rep.get("flagged_frames", [])[:4]
        ]
        return f"{cnt} jump{'s' if cnt != 1 else ''} ({', '.join(items)})"

    motion_lint_summary = None
    if run_motion_check:
        proc = subprocess.run(
            ["bun", str(ROOT / "scripts" / "motion-check.ts"), "--changed"],
            cwd=str(ROOT),
            capture_output=True,
            text=True,
        )
        first_line = next((l.strip() for l in proc.stdout.splitlines() if l.strip()), "ok")
        motion_lint_summary = f"exit {proc.returncode}: {first_line}"

    summary_line = f"before: {_fmt_side(rep_before)} -> after: {_fmt_side(rep_after)}"
    if new_high > 0:
        summary_line += f" [+{new_high} high-severity]"
    if motion_lint_summary:
        summary_line += f" | motion-check: {motion_lint_summary}"

    payload = {
        "summary": summary_line,
        "newHighCount": new_high,
        "before": {
            "flaggedCount": rep_before.get("flagged_count", 0),
            "highCount": before_high,
            "flaggedFrames": rep_before.get("flagged_frames", []),
        },
        "after": {
            "flaggedCount": rep_after.get("flagged_count", 0),
            "highCount": after_high,
            "flaggedFrames": rep_after.get("flagged_frames", []),
        },
        "motionCheck": motion_lint_summary,
    }
    (out_dir / f"{name}-jumps.json").write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    return payload


def parse_upload_media_url(stdout: str) -> str:
    """Extracts the `/media/...` path from `bun scripts/board.ts upload` output."""
    for line in reversed(stdout.strip().splitlines()):
        if m := re.search(r"(/media/[A-Za-z0-9._-]+)\s*$", line.strip()):
            return m.group(1)
        if m := re.search(r"Media URL:\s*(\S+)", line.strip()):
            return m.group(1)
    raise RuntimeError(f"proof: could not parse media URL from board.ts upload output: {stdout!r}")


def board_origin() -> str:
    """Returns the configured Problems board origin URL without minting a login link."""
    proc = subprocess.run(
        ["bun", str(ROOT / "scripts" / "board.ts"), "whoami"],
        cwd=str(ROOT),
        capture_output=True,
        text=True,
    )
    if proc.returncode == 0:
        for line in proc.stdout.strip().splitlines():
            if m := re.search(r"\bon\s+(https?://\S+)", line.strip()):
                return (redact_login_param(m.group(1)) or m.group(1)).rstrip("/")
    return "https://opencode-team-board.anomalyco.workers.dev"


def board_upload_file(
    file_path: Path,
    feature: str,
    role: str,
    title: str,
    review: str | None = None,
    as_agent: str | None = None,
) -> dict[str, str]:
    """Uploads one verified file to the board with `bun scripts/board.ts upload`
    and constructs its media link from the board origin + `media_url`."""
    check_safe_path(file_path)
    cmd = [
        "bun",
        str(ROOT / "scripts" / "board.ts"),
        "upload",
        str(file_path),
        "--feature",
        feature.upper(),
        "--role",
        role,
        "--title",
        title,
    ]
    if review:
        cmd.extend(["--review", review.upper()])
    if as_agent:
        cmd.extend(["--as", as_agent])
    proc = subprocess.run(cmd, cwd=str(ROOT), capture_output=True, text=True)
    if proc.returncode != 0:
        raise RuntimeError(f"proof: board.ts upload failed for {file_path.name}: {proc.stderr.strip() or proc.stdout.strip()}")
    media_url = parse_upload_media_url(proc.stdout)
    origin = board_origin()
    media_link = redact_login_param(f"{origin.rstrip('/')}{media_url}") or media_url
    return {
        "file": file_path.name,
        "role": role,
        "title": title,
        "mediaUrl": media_url,
        "link": media_link,
    }


def board_link(target: str) -> str:
    """Resolves a redacted board link (`board_origin() + target` for `/media/...`
    paths, or `bun scripts/board.ts link <target>` with `login=` stripped)."""
    if target.startswith("/media/"):
        return redact_login_param(f"{board_origin().rstrip('/')}{target}") or target
    proc = subprocess.run(
        ["bun", str(ROOT / "scripts" / "board.ts"), "link", target],
        cwd=str(ROOT),
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"proof: board.ts link failed for {target}: {proc.stderr.strip() or proc.stdout.strip()}")
    raw = proc.stdout.strip().splitlines()[-1].strip()
    return redact_login_param(raw) or raw


def _review_is_in_changes_state(review_id: str, as_agent: str) -> bool:
    """Checks `review_get` to see whether `review_id` is currently in the
    `Changes` state (which requires a `reply` when re-pushing recordings)."""
    proc = subprocess.run(
        [
            "bun",
            str(ROOT / "scripts" / "board.ts"),
            "review_get",
            json.dumps({"id": review_id.upper(), "as": as_agent}),
        ],
        cwd=str(ROOT),
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        return False
    out = proc.stdout
    return bool(re.search(r"\[Changes\]|\bstatus:\s*changes\b|\bverdict:\s*changes\b", out, re.IGNORECASE))


def board_attach_to_review(
    review_id: str,
    as_agent: str,
    split_url: str,
    before_url: str,
    after_url: str,
    extras: list[dict[str, str]],
    reply: str | None = None,
) -> None:
    """Attaches the uploaded proof recordings to an existing review `R-y` via
    `bun scripts/board.ts review_update`."""
    if not as_agent:
        raise ValueError("proof: --as <agent> (or OPENCODE_BOARD_AGENT) is required when updating a review")
    truncated_extras = [
        {"title": str(e.get("title", ""))[:60], "url": e["url"]}
        for e in extras[:6]
    ]
    effective_reply = reply
    if not effective_reply and _review_is_in_changes_state(review_id, as_agent):
        effective_reply = f"Updated proof recordings for {review_id.upper()}."
    payload: dict[str, Any] = {
        "as": as_agent,
        "id": review_id.upper(),
        "split": split_url,
        "before": before_url,
        "after": after_url,
        "extras": truncated_extras,
    }
    if effective_reply:
        payload["reply"] = effective_reply
    proc = subprocess.run(
        ["bun", str(ROOT / "scripts" / "board.ts"), "review_update", json.dumps(payload)],
        cwd=str(ROOT),
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0 and "reply" in (proc.stderr + proc.stdout).lower() and "reply" not in payload:
        payload["reply"] = f"Updated proof recordings for {review_id.upper()}."
        proc = subprocess.run(
            ["bun", str(ROOT / "scripts" / "board.ts"), "review_update", json.dumps(payload)],
            cwd=str(ROOT),
            capture_output=True,
            text=True,
        )
    if proc.returncode != 0:
        raise RuntimeError(f"proof: board.ts review_update failed for {review_id}: {proc.stderr.strip() or proc.stdout.strip()}")
