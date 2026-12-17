#!/usr/bin/env bash
# Audiobook read-along: EPUB reading, lines and matching keys, lining
# transcribed speech up with the text, saved timings and the per-book store.
# Compiles the real Core/ReadAlong sources (the on-device speech and the
# screen need a phone).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RUNNER="$ROOT/ios/scripts/test-read-along.swift"
OUT="$(mktemp -t drome-read-along.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" -parse-as-library -O \
  "$ROOT/ios/Drome/Core/ReadAlong/EpubReader.swift" \
  "$ROOT/ios/Drome/Core/ReadAlong/ReadAlongText.swift" \
  "$ROOT/ios/Drome/Core/ReadAlong/ReadAlongAligner.swift" \
  "$ROOT/ios/Drome/Core/ReadAlong/ReadAlongStore.swift" \
  "$RUNNER" -o "$OUT"
"$OUT"
