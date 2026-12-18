#!/usr/bin/env bash
# Compile the real CloudSyncModels.swift (which settings travel through
# iCloud, how two devices' taste and podcast copies merge) and run the checks.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RUNNER="$ROOT/ios/scripts/test-cloud-sync.swift"
OUT="$(mktemp -t drome-cloud-sync.XXXXXX)"
trap 'rm -f "$OUT"' EXIT
SWIFTC="${SWIFTC:-$(command -v swiftc || true)}"
if [[ -z "$SWIFTC" ]]; then
  echo "swiftc not found" >&2
  exit 127
fi
"$SWIFTC" -parse-as-library \
  "$ROOT/ios/Drome/Shared/CloudSyncModels.swift" \
  "$RUNNER" -o "$OUT"
"$OUT"
