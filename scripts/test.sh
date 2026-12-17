#!/bin/bash
# Runs every module's tests, then the whole-app self-test.
set -euo pipefail
cd "$(dirname "$0")/.."
for p in Packages/*/; do echo "== $p"; (cd "$p" && swift test); done
swift build
"$(swift build --show-bin-path)/BigQoL" --selftest
