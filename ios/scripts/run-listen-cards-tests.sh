#!/usr/bin/env bash
# Compile the real BookBlurbs.swift (Listen tab cover cards: HTML to text,
# book blurb search / parsing / caching, meta lines, which books and episodes
# get cards) with the test runner. The file is iOS-only in the app; the
# LISTEN_CARDS_TESTS flag lets it build on the Mac.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RUNNER="$ROOT/ios/scripts/test-listen-cards.swift"
OUT="$(mktemp -t drome-listen-cards.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" -parse-as-library -D LISTEN_CARDS_TESTS \
  "$ROOT/ios/Drome/Core/Audiobooks/BookBlurbs.swift" \
  "$RUNNER" -o "$OUT"
"$OUT"
