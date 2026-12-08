#!/usr/bin/env bash
# Points git at the versioned hooks in .githooks (pre-commit: secret scan and format of
# staged Swift files; pre-push: scripts/check.sh for main and release/*).
set -euo pipefail
cd "$(dirname "$0")/.."
git config core.hooksPath .githooks
echo "Git hooks installed (core.hooksPath=.githooks)."
