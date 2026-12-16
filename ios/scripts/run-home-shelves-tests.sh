#!/usr/bin/env bash
# Compile the real HomeShelves.swift (favorite artists, random albums) and
# NonMusicCatalog.swift with the test runner.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RUNNER="$ROOT/ios/scripts/test-home-shelves.swift"
OUT="$(mktemp -t drome-home-shelves.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" -parse-as-library \
  "$ROOT/ios/Drome/Core/Services/HomeShelves.swift" \
  "$ROOT/ios/Drome/Core/Services/NonMusicCatalog.swift" \
  "$RUNNER" -o "$OUT"
"$OUT"
