#!/usr/bin/env bash
# Project rules that a tool can decide, checked on Sources/. Each rule names the
# AGENTS.md invariant it protects. Fails with one line per violation.
set -euo pipefail
cd "$(dirname "$0")/.."

status=0
fail() {
  echo "$1"
  status=1
}

# Swift files of a target (tracked plus untracked, not ignored).
files_of() {
  git ls-files --cached --others --exclude-standard -- "Sources/$1/*.swift" | sort -u
}

# Module boundaries. Each target imports only what Package.swift declares for it, so
# the core library never grows a dependency on a front end (MCP, CLI).
check_imports() {
  local target=$1 allowed=$2 file module
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    while IFS= read -r module; do
      case " $allowed " in
        *" $module "*) ;;
        *) fail "$file: $target must not import $module (allowed: $allowed)" ;;
      esac
    done < <(sed -nE 's/^[[:space:]]*(@[A-Za-z_]+(\([^)]*\))?[[:space:]]+)*import[[:space:]]+(class |struct |enum |protocol |func |var |let |typealias )?([A-Za-z_][A-Za-z0-9_]*).*/\4/p' "$file")
  done < <(files_of "$target")
}
check_imports L10nCore "Foundation FoundationNetworking CryptoKit FoundationModels SwiftSyntax SwiftParser SwiftOperators Yams"
check_imports L10nMCP "Foundation L10nCore MCP"
check_imports l10n-agent "Foundation ArgumentParser L10nCore L10nMCP"

# The MCP server speaks JSON-RPC over stdout: library code never prints.
while IFS= read -r file; do
  [ -n "$file" ] || continue
  if hits=$(grep -nE '^[[:space:]]*(print|debugPrint|dump)\(|FileHandle\.standardOutput|\bputs\(|\bputchar\(' "$file"); then
    while IFS= read -r hit; do fail "$file:$hit  <- no stdout writes outside the CLI target"; done <<<"$hits"
  fi
done < <(files_of L10nCore; files_of L10nMCP)

# Files are written only through the atomic writer and FileTransaction in Support.swift,
# so every catalog, fingerprint and source write is covered by the rollback.
writer='Sources/L10nCore/Support/Support.swift'
while IFS= read -r file; do
  [ -n "$file" ] && [ "$file" != "$writer" ] || continue
  if hits=$(grep -nE '\.write\((to|toFile):|createFile\(atPath:|FileHandle\((forWritingTo|forUpdating|forWritingAtPath|forUpdatingAtPath)' "$file"); then
    while IFS= read -r hit; do fail "$file:$hit  <- write files through $writer (atomic write / FileTransaction)"; done <<<"$hits"
  fi
done < <(files_of L10nCore; files_of L10nMCP; files_of l10n-agent)

# FoundationModels stays behind `#if canImport(FoundationModels)` so the package builds
# with SDKs that lack it (macOS 14 deployment target, weak link).
while IFS= read -r file; do
  [ -n "$file" ] || continue
  awk -v file="$file" '
    /^[[:space:]]*#if[[:space:]]+canImport\(FoundationModels\)/ { depth++; guarded[depth] = 1; next }
    /^[[:space:]]*#if/ { depth++; guarded[depth] = 0; next }
    /^[[:space:]]*#endif/ { if (depth > 0) depth--; next }
    /^[[:space:]]*import[[:space:]]+FoundationModels/ {
      ok = 0
      for (i = 1; i <= depth; i++) if (guarded[i]) ok = 1
      if (!ok) { printf "%s:%d: import FoundationModels outside #if canImport(FoundationModels)\n", file, NR; bad = 1 }
    }
    END { exit bad }
  ' "$file" || status=1
done < <(files_of L10nCore; files_of L10nMCP; files_of l10n-agent)

if [ "$status" -eq 0 ]; then
  echo "Project rules passed."
fi
exit $status
