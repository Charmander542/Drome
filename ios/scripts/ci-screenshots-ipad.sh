#!/bin/bash
# Boots an iPad simulator, launches the built iOS app offline (the UI-test
# fixture library, no server) and screenshots the sidebar layout, portrait and
# landscape. CI: .github/workflows/apple-screenshots.yml
#   ci-screenshots-ipad.sh <Drome.app> <out-dir>
set -u
APP=$1; OUT=$2
mkdir -p "$OUT"
BUNDLE=$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "$APP/Info.plist")

# The newest iOS runtime's biggest iPad.
UDID=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
best = None
for runtime, items in json.load(sys.stdin)["devices"].items():
    if ".iOS-" not in runtime:
        continue
    version = tuple(int(x) for x in runtime.split(".iOS-")[-1].split("-"))
    for d in items:
        name = d["name"]
        if not d.get("isAvailable") or "iPad" not in name:
            continue
        score = (version, "iPad Pro" in name, "13-inch" in name)
        if best is None or score > best[0]:
            best = (score, d["udid"], name, runtime)
print(best[1])
print("simulator:", best[2], best[3], file=sys.stderr)
')
xcrun simctl boot "$UDID"
xcrun simctl bootstatus "$UDID" -b
xcrun simctl install "$UDID" "$APP"

# shoot <name> <sidebar section> <Up Next shown: true|false>
shoot() {
    local name=$1 section=$2 queue=$3
    xcrun simctl terminate "$UDID" "$BUNDLE" 2>/dev/null || true
    xcrun simctl spawn "$UDID" defaults write "$BUNDLE" boop.wide.section -string "$section"
    xcrun simctl spawn "$UDID" defaults write "$BUNDLE" boop.wide.queueShown -bool "$queue"
    xcrun simctl launch "$UDID" "$BUNDLE" -UITestWalk -UITestSkipOnboarding
    sleep 20
    xcrun simctl io "$UDID" screenshot "$OUT/ipad-$name.png"
}

shoot home home false
shoot playlists playlists true

# Landscape: Simulator's own Rotate (⌘→), when the runner allows UI scripting.
open -a Simulator --args -CurrentDeviceUDID "$UDID"
sleep 8
osascript -e 'tell application "Simulator" to activate' \
          -e 'delay 1' \
          -e 'tell application "System Events" to key code 124 using {command down}' 2>/dev/null \
    || echo "rotate failed"
sleep 4
shoot landscape-home home false
shoot landscape-albums albums true
ls -la "$OUT"
