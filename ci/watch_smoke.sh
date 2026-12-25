#!/bin/bash
# The Watch app on a watchOS simulator, for PR CI's manual mode `watch-smoke`.
#
# Build 125 shipped on a compile and unit tests alone, and on the owner's wrist none of its ways
# in did anything. This builds the Watch app (Debug), installs it on a watchOS simulator, and
# launches it once per scenario with `-jarvisSmoke <steps>` (JarvisWatchApp/WatchSmoke.swift:
# it seeds what a phone would have sent, then runs exactly the code a real way in runs). After
# each launch it takes screenshots and collects the app's own trace lines. The screenshots are
# the proof: somebody has to look at them.
#
# What it cannot do: press an Action button, run a Siri phrase, or reach an iPhone. Those rest
# on the trace the Watch sends to the phone on a real device (log category `watchapp`).
#
#   ci/watch_smoke.sh <output folder>
set -uo pipefail

OUT=${1:-watch-smoke}
mkdir -p "$OUT"
PROJECT=HermesMobile.xcodeproj
BUILD="$PWD/watch-build"

echo "== simulator"
xcrun simctl list devices available --json > "$OUT/devices.json"
UDID=$(python3 - "$OUT/devices.json" <<'PY'
import json, sys
devices = json.load(open(sys.argv[1]))["devices"]
found = []
for runtime, rows in devices.items():
    if "watchOS" not in runtime:
        continue
    for row in rows:
        if row.get("isAvailable") and "Apple Watch" in row["name"]:
            found.append((("Ultra" in row["name"]), runtime, row["name"], row["udid"]))
found.sort(reverse=True)
if found:
    print(found[0][3])
    sys.stderr.write(f"using {found[0][2]} on {found[0][1]}\n")
PY
)
if [[ -z "$UDID" ]]; then
  echo "No watchOS simulator on this image. Runtimes:"; xcrun simctl list runtimes
  echo "Creating one."
  RUNTIME=$(xcrun simctl list runtimes | awk '/watchOS/ {print $NF}' | tail -1)
  TYPE=$(xcrun simctl list devicetypes | grep -E 'Apple Watch Ultra' | tail -1 | sed -E 's/.*\((com\.apple[^)]*)\).*/\1/')
  [[ -z "$TYPE" ]] && TYPE=$(xcrun simctl list devicetypes | grep -E 'Apple Watch' | tail -1 | sed -E 's/.*\((com\.apple[^)]*)\).*/\1/')
  if [[ -z "$RUNTIME" || -z "$TYPE" ]]; then echo "error: no watchOS runtime or device type"; exit 1; fi
  UDID=$(xcrun simctl create "Smoke Watch" "$TYPE" "$RUNTIME") || exit 1
fi
echo "watch simulator $UDID"

echo "== build"
# The Watch app and its widget extension alone: far quicker than the whole scheme. Signed to run
# locally, so the simulator gives the app its App Group.
if ! xcodebuild build -project "$PROJECT" -target JarvisWatchApp -configuration Debug -sdk watchsimulator \
      SYMROOT="$BUILD" OBJROOT="$BUILD/obj" CODE_SIGN_IDENTITY=- AD_HOC_CODE_SIGNING_ALLOWED=YES \
      COMPILER_INDEX_STORE_ENABLE=NO > "$OUT/build.log" 2>&1; then
  echo "The target build failed:"; grep -E "error:|BUILD FAILED" "$OUT/build.log" | sort -u | head -40
  exit 1
fi
APP=$(find "$BUILD" -maxdepth 2 -name "JarvisWatchApp.app" -type d | head -1)
if [[ -z "$APP" ]]; then echo "error: no JarvisWatchApp.app under $BUILD"; find "$BUILD" -maxdepth 2 | head -30; exit 1; fi
BUNDLE=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")
echo "built $APP ($BUNDLE)"

echo "== boot"
xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b || { echo "error: the simulator did not boot"; exit 1; }

FAILED=0
# name | steps | seconds before each screenshot
scenario() {
  local name=$1 steps=$2; shift 2
  echo "-- $name ($steps)"
  xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1 || true
  xcrun simctl uninstall "$UDID" "$BUNDLE" >/dev/null 2>&1 || true
  if ! xcrun simctl install "$UDID" "$APP"; then echo "   install failed"; FAILED=1; return; fi
  local started
  started=$(date -u '+%Y-%m-%d %H:%M:%S')
  if ! xcrun simctl launch "$UDID" "$BUNDLE" -jarvisSmoke "$steps" > "$OUT/$name.launch.txt" 2>&1; then
    echo "   launch failed: $(cat "$OUT/$name.launch.txt")"; FAILED=1; return
  fi
  local shot=1 wait
  for wait in "$@"; do
    sleep "$wait"
    xcrun simctl io "$UDID" screenshot "$OUT/$name-$shot.png" >/dev/null 2>&1 || echo "   screenshot $shot failed"
    shot=$((shot + 1))
  done
  xcrun simctl spawn "$UDID" log show --start "$started" --style compact \
      --predicate 'subsystem == "com.enriquecodes.jarvis.watchkitapp"' 2>/dev/null \
    | sed -E 's/^[0-9-]+ [0-9:.]+ +[A-Za-z]+ +[^ ]+ +//' > "$OUT/$name.log"
  if ! xcrun simctl spawn "$UDID" launchctl list 2>/dev/null | grep -q "$BUNDLE"; then
    echo "   the app does not show as running after this scenario (look at its screenshot)"
    echo "not running at the end" >> "$OUT/$name.log"
  fi
  sed 's/^/   | /' "$OUT/$name.log" | tail -25
}

scenario 01-home-with-chat        "chat,messages"                 6
scenario 02-home-no-chat          "nochat"                        6
scenario 03-shortcut-note-chat    "chat,open=note"                4 6
scenario 04-shortcut-ask-chat     "chat,open=ask"                 4 6
scenario 05-shortcut-note-nochat  "nochat,open=note"              4 6
scenario 06-shortcut-ask-nochat   "nochat,open=ask"               4 6
scenario 07-shortcut-requests     "chat,open=requests"            6
scenario 08-shortcut-last-reply   "chat,messages,open=lastReply"  6
scenario 09-last-reply-no-chat    "nochat,open=lastReply"         6
scenario 10-button-mic-nochat     "nochat,tap=mic"                6 4
scenario 11-button-ask-chat-say   "chat,tap=ask,say"              4 5 4
scenario 12-stale-call-then-note  "chat,staleCall,open=note"      6
scenario 13-on-call-shortcut      "chat,onCall,open=ask"          6
scenario 14-button-chat           "chat,messages,tap=chat"        6
scenario 15-note-screen-nochat    "nochat,nodictate,tap=mic"      6
scenario 16-note-screen-words     "chat,nodictate,tap=mic,say"    4 4

ls -la "$OUT" | tail -60
exit $FAILED
