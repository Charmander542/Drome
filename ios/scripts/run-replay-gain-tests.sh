#!/usr/bin/env bash
# Compile the real AudioFX.swift (ReplayGain levelling) with its model
# dependencies and the test runner.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP="$ROOT/ios/Drome"
RUNNER="$ROOT/ios/scripts/test-replay-gain.swift"
OUT="$(mktemp -t drome-replay-gain.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" -parse-as-library \
  "$APP/Core/Player/AudioFX.swift" \
  "$APP/Core/Player/PlaybackResilience.swift" \
  "$APP/Core/Services/Energy.swift" \
  "$APP/Core/Services/GenreNormalizer.swift" \
  "$APP/Core/Models/SubsonicModels.swift" \
  "$APP/Core/Models/SubsonicJSON.swift" \
  "$APP/Core/API/SubsonicError.swift" \
  "$RUNNER" -o "$OUT"
"$OUT"
