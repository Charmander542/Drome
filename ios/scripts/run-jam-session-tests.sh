#!/usr/bin/env bash
# Compile the real Jam session reducer with the test runner (no mirrored copy).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
MODEL="$ROOT/ios/Drome/Core/Player/JamSessionModel.swift"
RUNNER="$ROOT/ios/scripts/test-jam-session.swift"
OUT="$(mktemp -t drome-jam-session.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" && -x /tmp/swift/usr/bin/swiftc ]]; then
  SWIFTC=/tmp/swift/usr/bin/swiftc
fi
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" "$MODEL" "$RUNNER" -o "$OUT"
"$OUT"
