#!/bin/zsh
# Capture README screenshots (docs/screenshots/*.png).
#
# The panel normally hides from screen capture (sharingType .none), so this
# launches the installed app with AIUSAGE_NOTCH_SCREENSHOT set: demo data,
# panel visible to capture, pinned open (or collapsed). No real account
# numbers are captured. Requires an app installed by ./build.sh and a
# logged-in GUI session.
set -euo pipefail
cd "$(dirname "$0")/.."

APP_BIN="/Applications/AIUsageNotch.app/Contents/MacOS/AIUsageNotch"
OUT="docs/screenshots"
mkdir -p "$OUT"

if [[ ! -x "$APP_BIN" ]]; then
  echo "Installed app not found at $APP_BIN — run ./build.sh first." >&2
  exit 1
fi

# Screen frame + notch rect (points), for capture regions.
read FRAME_W FRAME_H NOTCH_X NOTCH_W <<< "$(swift -e '
import AppKit
let s = NSScreen.main!
var w = s.frame.width
if s.safeAreaInsets.top > 0, let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea {
    w = s.frame.width - l.width - r.width
    print(Int(s.frame.width), Int(s.frame.height), Int(l.width), Int(w))
} else {
    print(Int(s.frame.width), Int(s.frame.height), Int((s.frame.width - 340) / 2), 340)
}
' 2>/dev/null)"

MID_X=$(( FRAME_W / 2 ))
EXP_X=$(( MID_X - 260 ))
COL_X=$(( NOTCH_X - 104 ))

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
  echo "wrote $OUT/$file"
}

capture expanded "$EXP_X" 0 520 470 expanded.png
capture collapsed "$COL_X" 0 $(( NOTCH_W + 208 )) 64 collapsed.png
