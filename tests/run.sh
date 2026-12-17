#!/bin/bash
# Tests the Xone:K2 logic without a K2, AsteraApp or any lights.
set -euo pipefail
cd "$(dirname "$0")"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/k2tests.XXXXXX")"; trap 'rm -rf "$OUT"' EXIT
swiftc -parse-as-library -swift-version 5 -module-cache-path "$OUT/mc" ../app/k2.swift k2_tests.swift -o "$OUT/k2_tests"
"$OUT/k2_tests"
