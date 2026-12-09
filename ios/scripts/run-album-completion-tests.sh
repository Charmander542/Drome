#!/usr/bin/env bash
# Compile the real AlbumCompletion.swift with the test runner (no mirrored copy).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HELPER="$ROOT/ios/Drome/Shared/AlbumCompletion.swift"
RUNNER="$ROOT/ios/scripts/test-album-completion.swift"
OUT="$(mktemp -t drome-album-completion.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" && -x /tmp/swift/usr/bin/swiftc ]]; then
  SWIFTC=/tmp/swift/usr/bin/swiftc
fi
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" "$HELPER" "$RUNNER" -o "$OUT"
"$OUT"
