#!/usr/bin/env bash
# The one check entrypoint: run it before committing, pushing or merging.
#   scripts/check.sh    format, project rules, secret scan, warnings-as-errors build and the test suite
# The pre-push hook runs it for pushes to main and release/*, unless it already passed on the same clean tree.
set -euo pipefail
cd "$(dirname "$0")/.."

step() { printf '\n==> %s\n' "$1"; }
start=$(date +%s)
# With fleet installed, the build takes turns with other repositories and a pass is remembered for the hook.
heavy() { if fleet heavy --help >/dev/null 2>&1; then fleet heavy --label l10n-agent -- "$@"; else "$@"; fi; }
fleet_gate() { command -v fleet >/dev/null 2>&1 && fleet gate "$@" 2>/dev/null; }
tree=$(fleet_gate tree || true)

step "Format (swift format lint --strict; fix with scripts/format.sh)"
swift format lint --strict --parallel --recursive Sources Tests Package.swift

step "Secret scan"
scripts/secret-scan.sh

step "Build, project rules and tests (warnings are errors)"
heavy swift test -Xswiftc -warnings-as-errors

[ -z "$tree" ] || fleet_gate record check "$tree" || true
echo
echo "All checks passed in $(( $(date +%s) - start ))s."
