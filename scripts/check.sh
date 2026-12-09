#!/usr/bin/env bash
# The one check entrypoint: run it before committing, pushing or merging.
#   scripts/check.sh    format, project rules, secret scan, warnings-as-errors build and the test suite
# The pre-push hook runs it for pushes to main and release/*.
set -euo pipefail
cd "$(dirname "$0")/.."

step() { printf '\n==> %s\n' "$1"; }
start=$(date +%s)

step "Format (swift format lint --strict; fix with scripts/format.sh)"
swift format lint --strict --parallel --recursive Sources Tests Package.swift

step "Secret scan"
scripts/secret-scan.sh

step "Build, project rules and tests (warnings are errors)"
UPDATE_GOLDEN=0 swift test -Xswiftc -warnings-as-errors

echo
echo "All checks passed in $(( $(date +%s) - start ))s."
