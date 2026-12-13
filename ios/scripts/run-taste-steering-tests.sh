#!/usr/bin/env bash
# Compile the real ListenerMemory.swift with the test runner.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RUNNER="$ROOT/ios/scripts/test-taste-steering.swift"
OUT="$(mktemp -t drome-taste-steering.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" -parse-as-library "$ROOT/ios/Drome/Core/Services/ListenerMemory.swift" "$RUNNER" -o "$OUT"
"$OUT"
