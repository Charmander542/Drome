#!/bin/bash
# Launches the built Mac app offline (the UI-test fixture library, no server)
# and screenshots the sidebar layout. CI: .github/workflows/apple-screenshots.yml
#   ci-screenshots-mac.sh <Boop.app> <out-dir>
set -u
APP=$1; OUT=$2
mkdir -p "$OUT"
system_profiler SPDisplaysDataType 2>/dev/null | grep -iE "resolution|display type" || true

# shoot <name> <sidebar section> <Up Next shown: true|false> [launch args…]
shoot() {
    local name=$1 section=$2 queue=$3
    shift 3
    defaults write drome.app.mac boop.wide.section -string "$section"
    defaults write drome.app.mac boop.wide.queueShown -bool "$queue"
    "$APP/Contents/MacOS/Boop" -UITestWalk -UITestSkipOnboarding "$@" > "$OUT/mac-$name.log" 2>&1 &
    local pid=$!
    sleep 25
    osascript -e "tell application \"System Events\" to set frontmost of (first process whose unix id is $pid) to true" 2>/dev/null || true
    sleep 2
    screencapture -x "$OUT/mac-$name.png" || echo "screencapture failed for $name"
    kill "$pid" 2>/dev/null; sleep 3; kill -9 "$pid" 2>/dev/null || true
}

shoot home home false
shoot playlists playlists true
shoot albums albums false
shoot settings settings false
shoot search search false
shoot podcasts podcasts false
shoot meditate meditate false
shoot nowplaying home false -UITestOpenNowPlaying
shoot artists artists false
shoot album albums false -UITestOpenAlbum
shoot artist artists false -UITestOpenArtist
shoot playlist playlists false -UITestOpenPlaylist
shoot songs songs false
ls -la "$OUT"
