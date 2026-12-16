#!/usr/bin/env bash
# Compile the real ConcertMatching.swift (Listen > Concerts: artist matching,
# Ticketmaster / MusicBrainz / companion parsing, months, distance, cache keys)
# with the test runner.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RUNNER="$ROOT/ios/scripts/test-concerts.swift"
OUT="$(mktemp -t drome-concerts.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" -parse-as-library \
  "$ROOT/ios/Drome/Core/Services/ConcertMatching.swift" \
  "$RUNNER" -o "$OUT"
"$OUT"
