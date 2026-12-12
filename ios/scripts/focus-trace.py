#!/usr/bin/env python3
"""Reads ComposerFocusTrace's `composer-focus-trace.json` (`-lab-focus-trace`).

  scripts/focus-trace.py TRACE.json                  jumps per moment and control
  scripts/focus-trace.py TRACE.json --frames SEG     every frame of one moment:
      keyboard top, capsule top/bottom, then each control's y (relative to the
      capsule's bottom) and opacity
"""
import json
import sys
from collections import Counter, OrderedDict


def main():
    path = sys.argv[1]
    data = json.load(open(path))
    frames = data["frames"]
    if "--frames" in sys.argv:
        seg = sys.argv[sys.argv.index("--frames") + 1]
        roles = ["plus", "mic", "trailing", "model", "placeholder"]
        print("ms      kb      capTop  capBot  " + "  ".join(f"{r:>14}" for r in roles))
        for f in frames:
            if f["seg"] != seg:
                continue
            items = f["items"]
            cap = next((i for i in items if i["role"] == "capsule"), None)
            row = f"{f['ms']:7.1f} {f.get('kb', 0):7.1f} "
            if cap:
                row += f"{cap['y'] - cap['h'] / 2:7.1f} {cap['y'] + cap['h'] / 2:7.1f} "
            else:
                row += " " * 16
            for r in roles:
                its = [i for i in items if i["role"] == r]
                if not its:
                    row += f"{'-':>16}"
                    continue
                cells = []
                for i in its:
                    rel = i["y"] - (cap["y"] + cap["h"] / 2) if cap else i["y"]
                    cells.append(f"{i['x']:.0f},{rel:.1f}@{i['a']:.2f}")
                row += f"{'|'.join(cells):>16}"
            print(row)
        return
    counts = Counter()
    for jump in data["jumps"]:
        counts[(jump["seg"], jump["role"], jump["kind"])] += 1
    by_seg = OrderedDict()
    for f in frames:
        by_seg.setdefault(f["seg"], 0)
    for seg in by_seg:
        parts = [f"{role}:{kind}×{n}" for (s, role, kind), n in sorted(counts.items()) if s == seg]
        print(f"{seg:16} {'  '.join(parts) or 'no jumps'}")


if __name__ == "__main__":
    main()
