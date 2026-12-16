#!/usr/bin/env bash
# Compile the real RadioCatalog.swift (Radio page rules: stream matching,
# server + phone merging, shelf order, subtitles, curated Easy add list)
# with the test runner.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RUNNER="$ROOT/ios/scripts/test-radio-directory.swift"
OUT="$(mktemp -t drome-radio-directory.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" -parse-as-library \
  "$ROOT/ios/Drome/Core/Radio/RadioCatalog.swift" \
  "$RUNNER" -o "$OUT"
"$OUT"
