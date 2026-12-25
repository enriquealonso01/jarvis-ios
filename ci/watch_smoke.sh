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
# What it cannot do: press an Action button, run a Siri phrase, hear a voice, or reach an iPhone.
# Those rest on the trace the Watch sends to the phone on a real device (log category
# `watchapp`). A step `fakemic` stands in for the microphone, and `answer=` for the phone.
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

echo "== app intents in the bundles"
# A control that opens its app needs its intent in both the app and the widget extension (Apple).
# What the build wrote for the system is read here: the four control intents must be in both.
python3 - "$APP" > "$OUT/appintents.txt" <<'PY'
import glob, json, os, sys
app = sys.argv[1]
wanted = ["VoiceNoteControlIntent", "AskJarvisControlIntent", "RequestsControlIntent", "LastReplyControlIntent"]
extensions = sorted(glob.glob(os.path.join(app, "PlugIns", "*.appex")))
bundles = {"app": app, "widget extension": extensions[0] if extensions else os.path.join(app, "PlugIns", "none.appex")}
bad = False
for label, bundle in bundles.items():
    path = os.path.join(bundle, "Metadata.appintents", "extract.actionsdata")
    if not os.path.exists(path):
        print(f"{label}: no Metadata.appintents at {path}")
        bad = True
        continue
    raw = open(path, encoding="utf-8", errors="replace").read()
    try:
        actions = json.loads(raw).get("actions", {})
    except ValueError:
        actions = {}
    print(f"{label}: {len(actions)} intents")
    # What the system reads to decide where an intent runs and whether the app comes forward.
    for name in sorted(actions):
        fields = actions[name]
        shown = {key: value for key, value in fields.items()
                 if any(word in key.lower() for word in ("mode", "openapp", "foreground", "discoverable", "protocol"))}
        shown["parameters"] = [parameter.get("name") for parameter in fields.get("parameters", [])]
        print(f"{label}: {name} {json.dumps(shown, sort_keys=True, default=str)[:600]}")
    for name in wanted:
        if name not in raw:
            print(f"{label}: MISSING {name}")
            bad = True
sys.exit(1 if bad else 0)
PY
INTENTS=$?
cat "$OUT/appintents.txt"
if [[ $INTENTS -ne 0 ]]; then echo "error: a control's intent is not in both bundles"; exit 1; fi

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
  # The system's permission sheet would cover the recording screen.
  xcrun simctl privacy "$UDID" grant microphone "$BUNDLE" || echo "   microphone not granted"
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

scenario 01-home-with-chat        "chat,messages"                              6
scenario 02-home-no-chat          "nochat"                                     6
scenario 03-home-mic-real         "chat,tap=mic"                               6 4
scenario 04-home-mic              "chat,fakemic,tap=mic"                       7
scenario 05-home-ask              "chat,fakemic,tap=ask"                       7
scenario 06-shortcut-note-chat    "chat,fakemic,open=note"                     6
scenario 07-shortcut-note-nochat  "nochat,fakemic,open=note"                   6
scenario 08-shortcut-ask-nochat   "nochat,fakemic,open=ask"                    6
scenario 09-send-no-phone         "chat,fakemic,tap=mic,send,stay"             9
scenario 10-send-no-phone-closes  "chat,fakemic,tap=mic,send"                  14
scenario 10b-link-up-after-send   "chat,fakemic,tap=mic,send,linkup"           15
scenario 11-mic-cannot-start      "chat,brokenmic,tap=mic"                     8
scenario 12-sent-new-chat         "chat,fakemic,tap=mic,send,answer=sent,stay" 11
scenario 13-ask-opens-its-chat    "chat,fakemic,tap=ask,send,answer=sent"      13
scenario 14-phone-refused         "chat,fakemic,tap=mic,send,answer=failed"    11
scenario 15-chat                  "chat,messages,tap=chat"                     6
scenario 16-chat-reply            "chat,messages,fakemic,tap=reply"            8
scenario 17-chat-reply-sent       "chat,messages,fakemic,tap=reply,send,answer=sent" 14
scenario 18-shortcut-requests     "chat,open=requests"                         6
scenario 19-shortcut-last-reply   "chat,messages,open=lastReply"               6
scenario 20-last-reply-no-chat    "nochat,open=lastReply"                      6
scenario 21-stale-call-then-note  "chat,staleCall,fakemic,open=note"           6
scenario 22-on-call-shortcut      "chat,onCall,fakemic,open=ask"               6
scenario 23-held-replies          "chat,held"                                  6
scenario 24-control-kept-note     "nochat,fakemic,kept=note"                   7
scenario 25-control-kept-requests "chat,kept=requests"                         7

ls -la "$OUT" | tail -60
exit $FAILED
