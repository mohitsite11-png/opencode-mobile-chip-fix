#!/usr/bin/env python3
"""Measure and render cold-launch captures on a render worker.

Usage: render-launch-proof.py BEFORE_DIR AFTER_DIR OUTPUT_DIR
Uses decoded frame timestamps, not frame count, for simulator VFR recordings.
"""
import json
from pathlib import Path
import subprocess
import sys
from PIL import Image, ImageChops, ImageDraw, ImageFilter, ImageFont, ImageStat

before, after, output = map(Path, sys.argv[1:])
output.mkdir(parents=True, exist_ok=True)
labels = Image.new("RGB", (864, 36), "#111111")
draw = ImageDraw.Draw(labels)
font = ImageFont.truetype("/System/Library/Fonts/Supplemental/Arial.ttf", 22)
draw.text((216, 18), "Before", font=font, fill="white", anchor="mm")
draw.text((648, 18), "After", font=font, fill="white", anchor="mm")
labels.save(output / "labels.png")

def run(*args):
    subprocess.run(args, check=True)

def inspect(path):
    probe = json.loads(subprocess.check_output([
        "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_frames",
        "-show_entries", "frame=best_effort_timestamp_time", "-of", "json", str(path)]))
    times = [float(f["best_effort_timestamp_time"]) for f in probe["frames"]]
    width, height = 220, 478
    data = subprocess.check_output(["ffmpeg", "-v", "error", "-i", str(path), "-vf",
        f"scale={width}:{height}", "-fps_mode", "passthrough", "-enc_time_base", "1:600",
        "-pix_fmt", "gray", "-f", "rawvideo", "-"])
    size = width * height
    images = [Image.frombytes("L", (width, height), data[i:i+size]) for i in range(0, len(data), size)]
    assert len(times) == len(images)
    # Ignore system status and home indicator, retaining the entire app surface.
    rect = (0, 35, width, height - 30)
    crop = lambda image: image.crop(rect)
    difference = lambda a, b: ImageStat.Stat(ImageChops.difference(a, b)).mean[0]
    home = crop(images[0])
    final = crop(images[-1])
    onset = next(i for i, image in enumerate(images) if difference(crop(image), home) > 8)
    ready = next(i for i in range(onset, len(images)) if difference(crop(images[i]), final) < 2)
    samples = []
    for t, image in zip(times, images):
        center = image.crop((70, 195, 150, 285))
        mask = center.point(lambda p: 255 if p > 65 else 0)
        bounds = mask.getbbox()
        # Edge energy is a comparative sharpness signal, not a fitted blur radius.
        text = image.crop((0, 65, width, 180))
        sharpness = ImageStat.Stat(text.filter(ImageFilter.FIND_EDGES)).mean[0]
        samples.append({"seconds": t, "contentError": round(difference(crop(image), final), 3),
                        "textEdgeEnergy": round(sharpness, 3), "markBounds": bounds})
    return {"onset": times[onset], "content": times[ready],
            "launchToContent": times[ready] - times[onset], "samples": samples}

report = {}
for scenario in ["cached", "delayed"]:
    files = [before / f"{scenario}.mp4", after / f"{scenario}.mp4"]
    metrics = [inspect(file) for file in files]
    report[scenario] = dict(zip(["before", "after"], metrics))
    starts = [max(0, m["onset"] - 0.25) for m in metrics]
    duration = max(m["content"] - s for m, s in zip(metrics, starts)) + 0.7
    filters = []
    for i, (start, label) in enumerate(zip(starts, ["Before", "After"])):
        filters.append(f"[{i}:v]trim=start={start},setpts=PTS-STARTPTS,fps=60,scale=432:-2,"
                       f"pad=iw:ih+36:0:36:color=0x111111,tpad=stop_mode=clone:stop_duration=2[v{i}]")
    filters.append("[v0][v1]hstack=shortest=1[joined];[joined][2:v]overlay=0:0[v]")
    destination = output / f"{scenario}-compare.mp4"
    run("ffmpeg", "-v", "error", "-y", "-i", str(files[0]), "-i", str(files[1]),
        "-i", str(output / "labels.png"), "-filter_complex", ";".join(filters), "-map", "[v]", "-t", str(duration),
        "-c:v", "libx264", "-threads", "2", "-crf", "18", "-pix_fmt", "yuv420p",
        "-movflags", "+faststart", str(destination))
    run("ffmpeg", "-v", "error", "-y", "-i", str(destination), "-vf", "setpts=4*PTS,fps=60",
        "-c:v", "libx264", "-threads", "2", "-crf", "18", "-pix_fmt", "yuv420p",
        "-movflags", "+faststart", str(output / f"{scenario}-slow4x.mp4"))
    run("ffmpeg", "-v", "error", "-y", "-i", str(destination), "-vf",
        f"fps=12/{duration},scale=576:-2,tile=6x2", "-frames:v", "1", str(output / f"{scenario}-strip.png"))
    print(scenario, [{k: v for k, v in m.items() if k != "samples"} for m in metrics])
(output / "launch-frames.json").write_text(json.dumps(report, indent=2))
