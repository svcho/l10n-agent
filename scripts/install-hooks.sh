#!/usr/bin/env bash
# Installs the versioned hooks in .githooks as git hooks (pre-commit: secret scan and format
# of staged Swift files; pre-push: scripts/check.sh for main and release/*).
#
# The entry points live outside the worktree (in the user's config dir, overridable with
# L10N_AGENT_HOOKS_DIR): a sparse checkout that excludes .githooks/ would make git silently
# skip hooks installed at .githooks, so the wrappers fail closed when the versioned hook is
# missing. Hooks run with the repository root as working directory, so the wrappers are
# repo-agnostic and shared safely between clones. Note: a future hook added to this list
# will also fail closed in older clones sharing the dir until they re-run this script.
# The in-worktree refusal below only covers the current worktree; core.hooksPath is shared
# across linked worktrees of the same repo, so point L10N_AGENT_HOOKS_DIR somewhere global.
set -euo pipefail
cd "$(dirname "$0")/.."
hooks_dir="${L10N_AGENT_HOOKS_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/l10n-agent/hooks}"
# Normalize to an absolute physical path before any mkdir or check, without requiring the
# directory to exist yet: a relative path would otherwise become a core.hooksPath resolved
# against whichever worktree git runs the hook from.
case "$hooks_dir" in /*) ;; *) hooks_dir="$PWD/$hooks_dir" ;; esac
# Resolve the deepest existing ancestor physically (symlinks included) and re-append the
# components that do not exist yet, so a nested new path or a symlink into the worktree
# cannot slip past the check below.
existing="$hooks_dir"
rest=""
while [ ! -d "$existing" ]; do
  rest="/$(basename "$existing")$rest"
  existing=$(dirname "$existing")
done
hooks_dir="$(cd "$existing" && pwd -P)$rest"
# The wrappers must live outside the worktree; a dir inside it could be sparse-excluded.
toplevel=$(git rev-parse --show-toplevel)
case "$hooks_dir/" in
  "$toplevel"/*) echo "install-hooks.sh: L10N_AGENT_HOOKS_DIR must be outside the worktree ($hooks_dir)" >&2; exit 1 ;;
esac
mkdir -p "$hooks_dir"
for hook in pre-commit pre-push; do
  # Write-then-rename so a hook running in another clone never reads a half-written wrapper.
  tmp="$hooks_dir/.$hook.$$"
  trap 'rm -f "$tmp"' EXIT
  cat > "$tmp" <<EOF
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
  chmod +x "$tmp"
  mv -f "$tmp" "$hooks_dir/$hook"
  trap - EXIT
done
git config core.hooksPath "$hooks_dir"
echo "Git hooks installed (core.hooksPath=$hooks_dir wrapping .githooks/)."
