#!/usr/bin/env bash
# Compile Made for you's season / weather card rules (and what they lean on) with the runner.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP="$ROOT/ios/Drome"
RUNNER="$ROOT/ios/scripts/test-mix-moments.swift"
OUT="$(mktemp -t drome-mix-moments.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" -parse-as-library \
  "$APP/Core/Services/MixMoments.swift" \
  "$APP/Core/Services/VibeEngine.swift" \
  "$APP/Core/Services/VibeFeedback.swift" \
  "$APP/Core/Services/SessionFlow.swift" \
  "$APP/Core/Services/Energy.swift" \
  "$APP/Core/Services/GenreNormalizer.swift" \
  "$APP/Core/Services/ListenerMemory.swift" \
  "$APP/Core/Models/SubsonicModels.swift" \
  "$APP/Core/Models/SubsonicJSON.swift" \
  "$APP/Core/API/SubsonicError.swift" \
  "$APP/Shared/MoodVibe.swift" \
  "$RUNNER" -o "$OUT"
"$OUT"
