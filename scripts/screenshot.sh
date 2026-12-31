#!/bin/zsh
# Capture README screenshots (docs/screenshots/*.png).
#
# The panel normally hides from screen capture (sharingType .none), so this
# launches the installed app with AIUSAGE_NOTCH_SCREENSHOT set: demo data
# (all three services + rings, whatever the user's Settings say), panel
# visible to capture, pinned open (or collapsed). No real account numbers
# are captured. Requires an app installed by ./build.sh and a logged-in
# GUI session.
#
# Captures are taken at the panel's exact rect (no margin) and then masked
# to the panel shape on a black background, so the published screenshots
# show only the panel — nothing behind it, not even in the rounded corners.
set -euo pipefail
cd "$(dirname "$0")/.."

APP_BIN="/Applications/AIUsageNotch.app/Contents/MacOS/AIUsageNotch"
OUT="docs/screenshots"
mkdir -p "$OUT"

if [[ ! -x "$APP_BIN" ]]; then
  echo "Installed app not found at $APP_BIN — run ./build.sh first." >&2
  exit 1
fi

# Panel geometry (points), computed the same way the app computes it:
#   expanded: 480 wide, centred on the notch; height from the demo seed
#             (44 base + 86+86+110 per-provider + 18 bottom padding = 344;
#             keep in sync with seedSnapshotsForScreenshot/expandedHeight)
#   collapsed: notch rect extended left by the 3-ring wing
#             (3*24 rings + 2*6 gaps + 2*padding, padding = (notchH-24)/2)
read FRAME_W FRAME_H NOTCH_X NOTCH_W NOTCH_H WING EXP_H EXP_X COL_X <<< "$(swift -e '
import AppKit
let s = NSScreen.main!
var w = s.frame.width
var nx = (s.frame.width - 340) / 2
var nh: CGFloat = 36
if s.safeAreaInsets.top > 0, let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea {
    w = s.frame.width - l.width - r.width
    nx = l.width
    nh = s.safeAreaInsets.top
}
let padding = max(4.0, (nh - 24) / 2)
let wing = 3 * 24.0 + 2 * 6.0 + 2 * padding
let midX = s.frame.width / 2
let expH = 44 + 86 + 86 + 110 + 18
print(Int(s.frame.width), Int(s.frame.height), Int(nx), Int(w), Int(nh), Int(wing), expH, Int(midX - 240), Int(nx - wing))
' 2>/dev/null)"

capture() {
  local mode="$1" x="$2" y="$3" w="$4" h="$5" file="$6"
  pkill -x AIUsageNotch 2>/dev/null || true
  # The app is single-instance: launching while the previous capture's
  # instance is still dying makes the new one exit immediately and leaves
  # the old panel on screen. Wait for it to actually be gone.
  for _ in {1..20}; do
    pgrep -x AIUsageNotch >/dev/null || break
    sleep 0.25
  done
  AIUSAGE_NOTCH_SCREENSHOT="$mode" "$APP_BIN" >/dev/null 2>&1 &
  sleep 3
  screencapture -x -R"${x},${y},${w},${h}" "$OUT/$file"
  pkill -x AIUsageNotch 2>/dev/null || true
  echo "wrote $OUT/$file (pre-mask)"
}

capture expanded "$EXP_X" 0 480 "$EXP_H" expanded.png
capture collapsed "$COL_X" 0 $(( NOTCH_W + WING )) "$NOTCH_H" collapsed.png

# Mask both captures to their panel shapes on a black background, so no
# window/content behind the panel shows through (including the corners).
python3 - "$OUT" "$WING" "$NOTCH_W" << 'PYEOF'
import sys
from PIL import Image, ImageChops, ImageDraw

out, wing, notch_w = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])

def mask_expanded(w, h):
    # Inset ~1.5pt everywhere: the panel's own antialiased border may spill
    # a hair outside a geometric mask, and inset shapes stay safely inside
    # the real silhouette (content is all inset >=10pt, so nothing clips).
    s = w / 480
    i = max(1, int(1.5 * s))
    m = Image.new("L", (w, h), 0)
    d = ImageDraw.Draw(m)
    d.rounded_rectangle([i, i, w - 1 - i, h - 1 - i], radius=int(20 * s), fill=255)
    # Restore the squarer top corners (radius 6, not 20).
    top_h = int(20 * s) + i
    top = Image.new("L", (w, top_h), 0)
    ImageDraw.Draw(top).rounded_rectangle(
        [i, i, w - 1 - i, top_h - 1 - i], radius=int(6 * s), fill=255)
    m.paste(top, (0, 0))
    return m

def mask_collapsed(w, h):
    # Shape = left semicircle (radius h/2, concentric with the leftmost
    # ring) union the rect to its right (right corners radius ~10).
    # Intersecting with the right-half strip stops the rounded rect's
    # corners leaking past the semicircle near the top/bottom-left.
    s = w / (notch_w + wing)
    i = max(1, int(1.5 * s))
    body = Image.new("L", (w, h), 0)
    d = ImageDraw.Draw(body)
    d.rounded_rectangle([i, i, w - 1 - i, h - 1 - i], radius=int(10 * s), fill=255)
    strip = Image.new("L", (w, h), 0)
    ImageDraw.Draw(strip).rectangle([h // 2, i, w - 1 - i, h - 1 - i], fill=255)
    cap = Image.new("L", (w, h), 0)
    ImageDraw.Draw(cap).ellipse([i, i, h - 1 - i, h - 1 - i], fill=255)
    return ImageChops.add(ImageChops.multiply(body, strip), cap)

for name, make in (("expanded.png", mask_expanded), ("collapsed.png", mask_collapsed)):
    p = f"{out}/{name}"
    img = Image.open(p).convert("RGB")
    masked = Image.new("RGB", img.size, (0, 0, 0))
    masked.paste(img, (0, 0), make(*img.size))
    masked.save(p)
    print(f"masked {p}")
PYEOF
