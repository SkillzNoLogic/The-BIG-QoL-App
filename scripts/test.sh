#!/bin/bash
# Runs every module's tests, then the whole-app self-test. Reports all failures, not just the first.
set -uo pipefail
cd "$(dirname "$0")/.."
failed=()
for p in Packages/*/; do
  name="$(basename "$p")"; echo "== $name"
  (cd "$p" && swift test) || failed+=("$name")
done
{ swift build && "$(swift build --show-bin-path)/BigQoL" --selftest; } || failed+=("self-test")
if [ ${#failed[@]} -gt 0 ]; then echo "FAILED: ${failed[*]}"; exit 1; fi
echo "All tests passed"
