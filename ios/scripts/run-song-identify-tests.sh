#!/usr/bin/env bash
# Compile the real SongIdentifyMatching.swift (+ AlbumCompletion.swift) with the test runner.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SHARED="$ROOT/ios/Drome/Shared"
RUNNER="$ROOT/ios/scripts/test-song-identify.swift"
OUT="$(mktemp -t drome-song-identify.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" -parse-as-library "$SHARED/AlbumCompletion.swift" "$SHARED/SongIdentifyMatching.swift" "$RUNNER" -o "$OUT"
"$OUT"
