#!/usr/bin/env bash
# Compile the real CleanMode.swift (swear-word masking, explicit song list,
# skip rule) with stand-in app types and run the checks.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RUNNER="$ROOT/ios/scripts/test-clean-mode.swift"
OUT="$(mktemp -t drome-clean-mode.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" -parse-as-library -D CLEAN_MODE_TESTS \
  "$ROOT/ios/Drome/Shared/CleanMode.swift" \
  "$RUNNER" -o "$OUT"
"$OUT"
