#!/usr/bin/env bash
# Boop Arcade rules: seeded decks, scoring, answers, Blind Rank, challenge
# links, party scoring, Bigger Hit and its Deezer lookups, the Year drop
# reveal, Daily dates and Cover Peek. Compiles the real GameEngine.swift,
# BiggerHitEngine.swift, SongPopularity.swift and CoverPeekEngine.swift.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RUNNER="$ROOT/ios/scripts/test-games.swift"
OUT="$(mktemp -t drome-games.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" -parse-as-library \
  "$ROOT/ios/Drome/Core/Games/GameEngine.swift" \
  "$ROOT/ios/Drome/Core/Games/BiggerHitEngine.swift" \
  "$ROOT/ios/Drome/Core/Games/SongPopularity.swift" \
  "$ROOT/ios/Drome/Core/Games/CoverPeekEngine.swift" \
  "$ROOT/ios/Drome/Core/Services/AlbumExtras.swift" \
  "$ROOT/ios/Drome/Core/Services/LyricsFuzzySearch.swift" \
  "$RUNNER" -o "$OUT"
"$OUT"
