#!/usr/bin/env bash
# Compile the real MeditationPairing.swift with the test runner.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HELPER="$ROOT/ios/Drome/Core/Meditation/MeditationPairing.swift"
RUNNER="$ROOT/ios/scripts/test-meditation-pairing.swift"
OUT="$(mktemp -t drome-meditation-pairing.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" -parse-as-library "$HELPER" "$RUNNER" -o "$OUT"
"$OUT"
