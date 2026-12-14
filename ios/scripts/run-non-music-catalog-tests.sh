#!/usr/bin/env bash
# Compile the real NonMusicCatalog.swift with the test runner.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RUNNER="$ROOT/ios/scripts/test-non-music-catalog.swift"
OUT="$(mktemp -t drome-non-music-catalog.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" -parse-as-library "$ROOT/ios/Drome/Core/Services/NonMusicCatalog.swift" "$RUNNER" -o "$OUT"
"$OUT"
