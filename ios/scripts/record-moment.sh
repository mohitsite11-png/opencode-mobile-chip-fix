#!/bin/zsh
# Record deterministic, key-moment-trimmed 60 fps CFR motion-review clips at
# true render-time slow motion (`AnimationTimeScale` + lab-scaled SSE clock).
#
#   scripts/record-moment.sh <scenario|Class/method>
#       [--speeds 1,0.25,0.1] [--compare <before-ref>] [--after <after-ref>]
#       [--moments a,b] [--cadence steady|bursty|slow] [--paragraphs 1|2]
#       [--crop full|transcript-tail|x,y,w,h] [--also-crop transcript-tail]
#       [--pre S] [--post S] [--hud|--no-hud] [--loop|--no-loop] [--strip|--no-strip]
#       [--appearance dark|light] [--name NAME] [--out DIR] [--env KEY=VALUE]...
#       [--reprocess-only]

set -euo pipefail

ROOT=${0:A:h:h}

usage() {
  sed -n '2,12s/^# \{0,1\}//p' $0 >&2
  exit 64
}

target=
speeds="1,0.25"
compare_ref=
after_ref=$ROOT
moments=
cadence="steady"
paragraphs=
crop="full"
also_crop=
pre="0.15"
post=
hud=1
loop=1
strip=1
appearance="dark"
name=
out=
reprocess_only=0
typeset -a extra_env=()

while (( $# )); do
  case $1 in
    --speeds) speeds=$2; shift 2 ;;
    --compare) compare_ref=$2; shift 2 ;;
    --after) after_ref=$2; shift 2 ;;
    --moments) moments=$2; shift 2 ;;
    --cadence) cadence=$2; shift 2 ;;
    --paragraphs) paragraphs=$2; shift 2 ;;
    --crop) crop=$2; shift 2 ;;
    --also-crop) also_crop=$2; shift 2 ;;
    --pre) pre=$2; shift 2 ;;
    --post) post=$2; shift 2 ;;
    --hud) hud=1; shift ;;
    --no-hud) hud=0; shift ;;
    --loop) loop=1; shift ;;
    --no-loop) loop=0; shift ;;
    --strip) strip=1; shift ;;
    --no-strip) strip=0; shift ;;
    --appearance) appearance=$2; shift 2 ;;
    --name) name=$2; shift 2 ;;
    --out) out=$2; shift 2 ;;
    --env) extra_env+=("$2"); shift 2 ;;
    --reprocess-only) reprocess_only=1; shift ;;
    -h|--help) usage ;;
    -*) usage ;;
    *)
      if [[ -z $target ]]; then
        target=$1
      else
        usage
      fi
      shift
      ;;
  esac
done

[[ -n $target ]] || usage

scenario="showcase"
test=
slug=
case $target in
  stream-text|showcase|shell-glyph)
    scenario=$target
    test="LabCompareTests/testScenario"
    slug=$target
    ;;
  */*)
    test=${target#OpenCodeUITests/}
    slug=${${${test#*/}:#test*}:-${test:t}}
    slug=${${slug#test}:l}
    ;;
  *)
    camel=$(python3 -c 'import sys; s=sys.argv[1]; print("".join(w.capitalize() for w in s.replace("_","-").split("-")))' "$target")
    test="LabCompareTests/test${camel}"
    slug=${target:l}
    ;;
esac

if [[ -z $name ]]; then
  if [[ $scenario == "stream-text" && $cadence != "steady" ]]; then
    name="${slug}-${cadence}"
  else
    name=$slug
  fi
fi

OUT_CACHE=${${TMPDIR:-/tmp}%/}/opencode/lab-compare
out=${${out:-${${TMPDIR:-/tmp}%/}/opencode/moments/$name}:A}
mkdir -p "$OUT_CACHE" "$out"

hud_bin=
if (( hud )); then
  hud_hash=$(shasum "$ROOT/scripts/render-hud.swift" | cut -c1-12)
  hud_bin="$OUT_CACHE/render-hud-$hud_hash"
  if [[ ! -x $hud_bin ]]; then
    swiftc -O "$ROOT/scripts/render-hud.swift" -o "${hud_bin}.tmp.$$"
    mv -f "${hud_bin}.tmp.$$" "$hud_bin"
  fi
fi

typeset -a speed_list=(${(s:,:)speeds})
typeset -a all_manifests=()

for sp in "${speed_list[@]}"; do
  [[ -n $sp ]] || continue
  sp_slug=$(print -r -- "${sp}x" | tr '.' 'p')
  run_name="${name}-raw-${sp_slug}"
  work_dir="$out/${run_name}.work"

  typeset -a run_env=("${extra_env[@]}")
  run_env+=("LAB_COMPARE_TIME_SCALE=$sp" "OPENCODE_LAB_TIME_SCALE=$sp")
  if [[ $scenario == "stream-text" ]]; then
    run_env+=("LAB_STREAM_CADENCE=$cadence")
    [[ -n $paragraphs ]] && run_env+=("LAB_STREAM_PARAGRAPHS=$paragraphs")
  fi

  if (( ! reprocess_only )); then
    typeset -a lc_args=()
    if [[ -n $compare_ref ]]; then
      lc_args+=("$compare_ref" "$after_ref")
    else
      lc_args+=("$after_ref" "$after_ref" --single-side)
    fi
    lc_args+=(
      --tests "$ROOT"
      --test "$test"
      --scenario "$scenario"
      --appearance "$appearance"
      --name "$run_name"
      --out "$out"
      --pre "$pre"
      --no-sheet
    )
    for e in "${run_env[@]}"; do
      lc_args+=(--env "$e")
    done
    "$ROOT/scripts/lab-compare.sh" "${lc_args[@]}"
    # Clean up intermediate lab-compare mp4s so only record-moment outputs remain in $out.
    rm -f "$out/${run_name}.mp4" "$out/${run_name}-before.mp4" "$out/${run_name}-after.mp4" \
      "$out/${run_name}-sync.png" "$out/${run_name}-sync.json" 2>/dev/null || true
  fi

  [[ -f "$work_dir/after.mov" ]] || {
    echo "record-moment: missing raw recording $work_dir/after.mov" >&2
    exit 1
  }

  hud_label=$name
  if [[ $scenario == "stream-text" ]]; then
    hud_label="stream-text · $cadence"
  fi

  manifest_after="$work_dir/manifest-after.json"
  typeset -a proc_args=(
    process
    --raw-mov "$work_dir/after.mov"
    --out-dir "$out"
    --name "$name"
    --speed "$sp"
    --pre "$pre"
    --crop "$crop"
    --hud-label "$hud_label"
    --manifest-out "$manifest_after"
  )
  [[ -n $post ]] && proc_args+=(--post "$post")
  [[ -n $moments ]] && proc_args+=(--moments "$moments")
  [[ -n $also_crop ]] && proc_args+=(--also-crop "$also_crop")
  [[ -f "$work_dir/after-state.json" ]] && proc_args+=(--lab-state "$work_dir/after-state.json")
  if (( hud )); then
    proc_args+=(--hud --hud-bin "$hud_bin")
  fi
  (( loop )) && proc_args+=(--loop)
  (( strip )) && proc_args+=(--strip)

  python3 "$ROOT/scripts/record_moment_lib.py" "${proc_args[@]}"
  all_manifests+=("$manifest_after")

  if [[ -n $compare_ref && -f "$work_dir/before.mov" ]]; then
    manifest_before="$work_dir/manifest-before.json"
    typeset -a b_args=(
      process
      --raw-mov "$work_dir/before.mov"
      --out-dir "$out"
      --name "$name"
      --speed "$sp"
      --pre "$pre"
      --crop "$crop"
      --hud-label "$hud_label · before"
      --side-suffix "before"
      --manifest-out "$manifest_before"
    )
    [[ -n $post ]] && b_args+=(--post "$post")
    [[ -n $moments ]] && b_args+=(--moments "$moments")
    [[ -n $also_crop ]] && b_args+=(--also-crop "$also_crop")
    [[ -f "$work_dir/before-state.json" ]] && b_args+=(--lab-state "$work_dir/before-state.json")
    if (( hud )); then
      b_args+=(--hud --hud-bin "$hud_bin")
    fi
    python3 "$ROOT/scripts/record_moment_lib.py" "${b_args[@]}"

    python3 - "$ROOT/scripts/record_moment_lib.py" "$manifest_before" "$manifest_after" "$out" "$strip" <<'PY'
import json, subprocess, sys
from pathlib import Path

lib, mb_path, ma_path, out_dir, want_strip = sys.argv[1], sys.argv[2], sys.argv[3], Path(sys.argv[4]), int(sys.argv[5])
mb = json.loads(Path(mb_path).read_text())
ma = json.loads(Path(ma_path).read_text())
for b_item, a_item in zip(mb, ma):
    a_vid = Path(a_item["video"])
    stem = a_vid.stem
    cmp_mp4 = out_dir / f"{stem}-compare.mp4"
    strip_png = out_dir / f"{stem}-compare-strip.png" if want_strip else ""
    cmd = ["python3", lib, "side-by-side", "--before", b_item["video"], "--after", a_item["video"], "--out", str(cmp_mp4)]
    if strip_png:
        cmd += ["--strip-out", str(strip_png)]
    out = subprocess.check_output(cmd, text=True).strip()
    a_item["compareVideo"] = str(cmp_mp4)
    if strip_png:
        a_item["compareStrip"] = str(strip_png)
    a_item["compareMetrics"] = json.loads(out)
Path(ma_path).write_text(json.dumps(ma, indent=2) + "\n")
PY
  fi
done

python3 - "$out/$name-summary.json" "${all_manifests[@]}" <<'PY'
import json, sys
from pathlib import Path

summary_path = Path(sys.argv[1])
items = []
for mpath in sys.argv[2:]:
    items.extend(json.loads(Path(mpath).read_text()))
summary_path.write_text(json.dumps({"clips": items}, indent=2) + "\n")

for item in items:
    m = item["metrics"]
    print(f"video:   {item['video']} ({m['width']}x{m['height']} @ {m['rFrameRate']}fps CFR={m['cfrExact']} dur={m['durationSec']}s vdur={m['virtualDurationSec']}s speed={item['speed']}x active={int(m['activeMotionRatio']*100)}% freeze={m['midMotionFreezeFrames']})")
    if "loopVideo" in item:
        print(f"loop:    {item['loopVideo']}")
    if "strip" in item:
        print(f"strip:   {item['strip']}")
    if "compareVideo" in item:
        print(f"compare: {item['compareVideo']}")
print(f"summary: {summary_path}")
PY
