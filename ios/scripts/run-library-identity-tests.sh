#!/bin/bash
# Compile LibraryIdentity + Account with the test runner (no mirrored helpers).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
IDENTITY="$ROOT/ios/Drome/Core/Auth/LibraryIdentity.swift"
ACCOUNT="$ROOT/ios/Drome/Core/Auth/Account.swift"
TEST="$ROOT/ios/scripts/test-library-identity.swift"
OUT="$(mktemp -d)/library-identity-tests"
swiftc -parse-as-library \
  "$IDENTITY" "$ACCOUNT" "$TEST" \
  -o "$OUT"
"$OUT"
