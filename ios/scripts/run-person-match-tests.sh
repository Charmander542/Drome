#!/usr/bin/env bash
# Compile the Vibe Tuner's one-person-per-station matching with the runner.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP="$ROOT/ios/Drome"
RUNNER="$ROOT/ios/scripts/test-person-match.swift"
OUT="$(mktemp -t drome-person-match.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" -parse-as-library \
  "$APP/Core/Services/PersonMatch.swift" \
  "$RUNNER" -o "$OUT"
"$OUT"
