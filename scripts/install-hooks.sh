#!/usr/bin/env bash
# Installs the versioned hooks in .githooks as git hooks (pre-commit: secret scan and format
# of staged Swift files; pre-push: scripts/check.sh for main and release/*).
#
# The entry points live outside the worktree (in the user's config dir, overridable with
# L10N_AGENT_HOOKS_DIR): a sparse checkout that excludes .githooks/ would make git silently
# skip hooks installed at .githooks, so the wrappers fail closed when the versioned hook is
# missing. Hooks run with the repository root as working directory, so the wrappers are
# repo-agnostic and shared safely between clones.
set -euo pipefail
cd "$(dirname "$0")/.."
hooks_dir="${L10N_AGENT_HOOKS_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/l10n-agent/hooks}"
mkdir -p "$hooks_dir"
# Normalize to an absolute path: a relative XDG_CONFIG_HOME would otherwise become a
# relative core.hooksPath resolved against the worktree root.
hooks_dir=$(cd "$hooks_dir" && pwd -P)
for hook in pre-commit pre-push; do
  cat > "$hooks_dir/$hook" <<EOF
#!/usr/bin/env bash
# Installed by scripts/install-hooks.sh; runs the versioned .githooks/$hook and fails closed
# if it is missing (e.g. a sparse checkout excluded .githooks/).
set -euo pipefail
if [ ! -f ".githooks/$hook" ]; then
  echo "$hook: .githooks/$hook is missing (sparse checkout?); refusing to continue unverified." >&2
  exit 1
fi
exec bash ".githooks/$hook" "\$@"
EOF
  chmod +x "$hooks_dir/$hook"
done
git config core.hooksPath "$hooks_dir"
echo "Git hooks installed (core.hooksPath=$hooks_dir wrapping .githooks/)."
