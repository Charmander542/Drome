#!/usr/bin/env bash
# Compile the real DownloadSearch.swift (offline Downloads search) and the
# LyricsFuzzySearch helpers it builds on with the test runner.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RUNNER="$ROOT/ios/scripts/test-download-search.swift"
OUT="$(mktemp -t drome-download-search.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" -parse-as-library \
  "$ROOT/ios/Drome/Shared/DownloadSearch.swift" \
  "$ROOT/ios/Drome/Core/Services/LyricsFuzzySearch.swift" \
  "$RUNNER" -o "$OUT"
"$OUT"
