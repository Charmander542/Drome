#!/usr/bin/env bash
# Compile the real ListenRecs.swift (recommended podcasts and audiobooks:
# Apple genres, author / title matching, chart / lookup / search parsing, the
# pick pipelines against canned answers) with the test runner.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RUNNER="$ROOT/ios/scripts/test-listen-recs.swift"
OUT="$(mktemp -t drome-listen-recs.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" -parse-as-library \
  "$ROOT/ios/Drome/Core/Services/ListenRecs.swift" \
  "$RUNNER" -o "$OUT"
"$OUT"
