#!/usr/bin/env bash
# Karaoke scoring: melody file, live pitch tracker, the judge (pitch,
# timing, steadiness, vibrato, slides, dynamics, phrasing, lag, octaves,
# rapped songs, party turns) and the voice match. Compiles the real
# Core/Karaoke sources against synthetic voices and singers.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RUNNER="$ROOT/ios/scripts/test-karaoke.swift"
OUT="$(mktemp -t drome-karaoke.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" -O -parse-as-library \
  "$ROOT/ios/Drome/Core/Karaoke/KaraokeMelody.swift" \
  "$ROOT/ios/Drome/Core/Karaoke/PitchTracker.swift" \
  "$ROOT/ios/Drome/Core/Karaoke/VoiceProfile.swift" \
  "$ROOT/ios/Drome/Core/Karaoke/KaraokeScoring.swift" \
  "$RUNNER" -o "$OUT"
"$OUT"
