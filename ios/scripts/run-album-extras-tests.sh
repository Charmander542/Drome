#!/usr/bin/env bash
# Compile the real AlbumExtras.swift (popular-song stars, wishlist songs on
# their way) with the test runner.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RUNNER="$ROOT/ios/scripts/test-album-extras.swift"
OUT="$(mktemp -t drome-album-extras.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" -parse-as-library \
  "$ROOT/ios/Drome/Core/Services/AlbumExtras.swift" \
  "$RUNNER" -o "$OUT"
"$OUT"
