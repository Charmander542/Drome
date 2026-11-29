#!/usr/bin/env bash
# Compile the real PlaybackResilience.swift with the test runner (no mirrored copy).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HELPER="$ROOT/ios/Drome/Core/Player/PlaybackResilience.swift"
RUNNER="$ROOT/ios/scripts/test-playback-resilience.swift"
OUT="$(mktemp -t drome-playback-resilience.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" && -x /tmp/swift/usr/bin/swiftc ]]; then
  SWIFTC=/tmp/swift/usr/bin/swiftc
fi
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
# Helper is a library-style enum file; runner is a script with top-level code.
"$SWIFTC" "$HELPER" "$RUNNER" -o "$OUT"
"$OUT"
