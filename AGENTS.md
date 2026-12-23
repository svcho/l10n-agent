# AGENTS.md

## Purpose

`l10n-agent` is a local-first Swift CLI (plus MCP server and Claude Code skill) that manages localization of Xcode projects. It lints Swift code and String Catalogs, rewrites code to semantic catalog keys, and translates with a local LLM. Apple platforms only.

`README.md`, this file and `CHANGELOG.md` are the complete project context. `docs/audit-and-apple-redesign.md` records why the TypeScript version was replaced; `docs/plan-swift-rewrite.md` records the spikes behind key decisions.

## Product boundaries

In scope:

- `.xcstrings` String Catalogs as the only source of truth
- Swift / SwiftUI / UIKit / AppKit code scanning with SwiftSyntax (no type checking)
- code fixes using generated String Catalog symbols or `String(localized:defaultValue:comment:)`
- translation through local models (Ollama native API, OpenAI-compatible servers, Apple FoundationModels on-device)
- CLI, MCP server (stdio) and skill front ends over one core library

Out of scope:

- Android, web, cross-platform frameworks
- `.strings` / `.stringsdict` as a source of truth (`migrate` converts them to String Catalogs once)
- hosted services, remote state, OTA delivery
- Objective-C scanning
- authoring new plural variations in code (lint suggests them; translate fills existing ones)

## Layout

- `Sources/L10nCore/JSON/` order-preserving JSON parser and Xcode-identical writer
- `Sources/L10nCore/Catalog/` catalog model, format specifiers, parity, symbol naming, fingerprints
- `Sources/L10nCore/Project/` config (`.l10n-agent.yml`) and project discovery (pbxproj settings)
- `Sources/L10nCore/Scanner/` SwiftSyntax scanner, API tables and the project-wide index (`ProjectIndex`)
- `Sources/L10nCore/Lint/` rules, linter, reporters (text, xcode, json, sarif)
- `Sources/L10nCore/Fix/` key suggestion, fix plans, applying edits, LLM key naming
- `Sources/L10nCore/Translate/` chat-model clients, masking, plural rules, translation engine
- `Sources/L10nCore/Commands/` status, doctor, init, add-keys, migrate, keys (remove/rename)
- `Sources/L10nMCP/` MCP server
- `Sources/l10n-agent/` CLI (swift-argument-parser)
- `Tests/` Swift Testing suites; `Tests/L10nCoreTests/Fixtures/SampleApp` is the integration fixture
- `skills/apple-l10n/SKILL.md` Claude Code skill

## Behavioral rules (keep these true)

- Catalog writes must be byte-identical to Xcode's output for the same content. Object keys use the order of Xcode 27.3 and later (`XcodeJSONWriter.KeyOrder.xcode`: numbers by value, case-insensitive first, root locale); earlier Xcode versions sorted by code point and are not matched. `fingerprints.json` and SARIF keep code-point order. Xcode merges canonically equivalent keys (`é` precomposed and decomposed) and drops the second one's content; this tool never does. Unknown fields round-trip. Keys are compared by exact bytes, never normalized (use `ByteKey` for key sets and maps). Keep the large-object lookup index in `JSONObject` consistent with member order, including after direct edits to `members`.
- Symbol names must match `xcstringstool generate-symbols`; non-`Localizable` tables are namespaced (`.Settings.key`).
- Translations in state `translated` are never overwritten or removed by any command, including single plural categories. Tool output is written as `needs_review`. Broken `needs_review` translations (format mismatches or L10N113 JSON/code-fence wrappers) may be retranslated. The only exceptions are explicit commands: `keys remove` deletes whole keys, without `--force` (never available over MCP) only manual keys no code of their target uses and stale keys, never extracted or `InfoPlist`/`AppShortcuts` keys; and `set-translation --replace-approved` (CLI only) replaces one plain approved value with a validated `needs_review` one. `keys rename` keeps translations, states and the source text, and is refused while code still uses the old key unless it rewrites those lookups (`--update-code`, localization contexts only), and always when the key is also used as a plain or built string or sits under `keys.dynamicPrefixes` (those uses count for L10N106 and `keys remove`, so a rename would let a later remove delete the translations). MCP tools refuse undeclared arguments.
- `translate` runs for minutes and Xcode does not take the project lock, so every batch reloads catalogs and fingerprints from disk after the model answers (`TranslationEngine.reload`) and writes a unit only when its key is still translatable and its source and that locale's translation are unchanged since planning or this run's own last write (`Baseline`). Outside edits always win; a missing, moved or malformed file (`fingerprints.json` included) aborts the run without writing.
- Format parity compares argument index and type; reordering via positional specifiers is allowed; plural cases may omit arguments. Every explicit named-substitution index (`%2$#@COUNT@`) in a translation must match an explicit index for that substitution in the source; the target may omit the index. Substitution `argNum`/`formatSpecifier` must match the source and are part of the source fingerprint.
- A language may vary a plain source string by plural/device on its own (Xcode "Vary by Plural"); complete variations count as translated and are never machine-translated.
- Fix plans are untrusted input: apply re-scans files, matches items to fresh sites, and takes only key, comment, specifier and status from the plan. The code style and target catalog are recomputed from the project. It refuses when a file changed, verifies the rewritten file still parses, and changes catalogs only for applied edits.
- Rewrites keep declared types: literals typed `LocalizedStringResource` become a resource expression; `LocalizedStringKey`-typed literals are skipped. Literal-style resources in packages use `bundle: .atURL(Bundle.module.bundleURL)`.
- Whole-call rewrites never drop code: wrapped literals and calls with extra arguments (`bundle:`, `locale:`, `defaultValue:`, non-literal `table:`/`comment:`) are skipped.
- With `codeStyle: auto`, symbol rewrites are decided per file: only files of an `.xcodeproj` that enables symbol generation in every app/extension configuration get symbols (unit and UI test bundles are ignored; the pbxproj is read as a property list); package targets, mixed projects and files whose owner is ambiguous (several projects in the same folder) get literals.
- `apply` loads every piece of state that can fail before writing, computes all changes in memory, then commits catalogs and fingerprints before source files through a `FileTransaction` that restores every written file if any write fails. `translate` (catalogs + fingerprints per batch) and `l10n_add_keys` use the same transaction. `init` holds one lock for all its writes.
- `*` widths/precisions (`%*d`) count as integer arguments; strings with them are never reordered. The space flag (`% d`) counts only when the conversion ends the word, so prose such as "100% discount" stays text.
- L10N110 and fix-time symbol checks apply only where symbols are generated (per catalog / per rewritten file).
- Plural translations are restored and validated against their own source form (`other` only for categories the source lacks). Positional named substitutions such as `%2$#@COUNT@` are masked as `⟦@COUNT⟧` (distinct spellings of the same name get numbered tokens such as `⟦@COUNT#2⟧`) and restored with their original spelling, including the explicit index.
- The JSON parser accepts only RFC 8259 numbers; malformed or blank catalogs are reported (L10N100), never rewritten. Only nonexistent catalog paths start empty.
- `init` validates all catalogs before writing anything and writes `catalog:` only when the project has a single candidate catalog.
- A key/locale fingerprint is only re-stamped when no approved translation of it was left unreviewed.
- Migrating translations into an existing key merges only the leaves it lacks; existing leaves always win.
- Provided plural translations may fill categories next to approved ones; approved categories are ignored, never overwritten. Other form names that are not plural categories of the locale are refused.
- Provided translations (`set-translation`, `l10n_set_translations`) are not masked: their specifiers are stored as written and validated against the source (`FormatParity.problem`, then `useProblem`: every use of an index keeps the source's conversion and length, `l`/`ll`/`q`/`z`/`t`/`j` counting as one 64-bit length; `n$` indices must be valid; `*` widths only when the source has them, each specifier reading the same value and `*` arguments as the source's at its place, all positional or all sequential). Mismatches are refused, never replaced by the source's specifiers. Edge whitespace still comes from the source, and a raw `%` outside tokens becomes `%%` when the source has tokens.
- Only conditions that require `DEBUG` (`DEBUG`, `DEBUG && X`, `A || B` with both requiring it) are skipped by the scanner. Lint and fix skip debug-only code, previews, tests and generated files; `keys rename` and the decision to mark an English-text key stale count lookups there too (`includeSkipped`).
- Plural categories come from the CLDR table in `PluralRules` or `pluralCategories` in the config; unknown languages are reported, never guessed.
- `Project.targetLocales` counts a locale the config lists twice once (first occurrence keeps its place), so `status`, `lint`, `doctor`, `init` and MCP never see duplicates; `translate` also dedupes `--locale`.
- Catalog lookups are scoped to the file's own target (`catalogRoutes`, package target, nearest ancestor catalog, else the owning `.xcodeproj` folder ranked by shared prefix and folder names). When several catalogs remain, fixes are skipped and `l10n_add_keys` requires `catalog`; the tool never guesses. Discovered symlinks must resolve inside the project. L10N004 checks only those catalogs, and fixes for a named table use (or create) that table there instead of another target's catalog or `Localizable`.
- Glossary terms (L10N108) are checked in every variation whose source uses the term.
- Fixes whose placeholder types are guessed are `needsReview` and are not applied by default.
- Translation is local-only. Non-localhost URLs and Ollama `:cloud` models need `translator.allowRemote: true` plus `L10N_AGENT_ALLOW_REMOTE=1` in the user's environment. `provider: apple` uses only `SystemLanguageModel` (on-device, never Private Cloud Compute), is never remote, ignores `baseURL`, refuses any other `model`, ignores `timeoutSeconds`, and defaults `batchSize` to 8. Before planning it checks each target locale and the source language with `supportsLocale` (`ChatModel.unsupportedLanguageReason`): unsupported locales are reported first (before any request can abort the run), get no request, and their catalog values and fingerprints are left untouched (no baseline adoption, no pruning, approved values included); other locales proceed. FoundationModels code is `@available(macOS 26, *)` so the package keeps macOS 14 (`SourceContractTests` checks the import guard).
- Translator HTTP requests never follow redirects (`HTTP.NoRedirects`). Translator transport failures (server not running, timeouts) surface as a one-line `L10nError.translator`, never a raw `NSError`; the CLI exits 3 for any `L10nError.translator`, 2 for other `L10nError`s, and 1 for findings or refused items (README lists the exit codes).
- Mutating commands hold the `flock` project lock (`.l10n-agent/lock`); the kernel releases it on exit.
- `.l10n-agent/fingerprints.json` is the only extra state. Comment edits do not make translations stale. A file that does not match the schema stops the command instead of being treated as empty.
- `accept` writes only fingerprints, never catalogs. `--catalog` / MCP `catalog` limits it to one discovered catalog by its project-relative path (a root-level catalog by filename); catalog, key and locale selectors intersect, and omitting the scope keeps project-wide acceptance and `init` seeding. The selector is checked before normalization: absolute paths and `..` components are refused, and MCP refuses an explicit `catalog: null` instead of reading it as omission.
- MCP tools resolve every path inside the project root (symlinks resolved); provided translations are limited to target locales.
- Tests stay offline: no live model calls. Tests that need Xcode tools are skipped when `xcrun` is unavailable. The catalog parity test also needs Xcode 27.3 or later; run the gate with that before merging writer changes.
- Scanning uses a `ProjectIndex` of every project file: parameters declared `LocalizedStringKey`/`LocalizedStringResource` make literal arguments lookups (a `LocalizedStringKey` parameter is never rewritten) only when every same-named declaration with that label agrees, and properties or functions used only as arguments of logging calls (free logging functions, or `debug/info/warning/error/…` on a receiver named like a logger) are not UI text.
- A literal that is an existing semantic key (`a.b`, no spaces) of its file's catalogs is never turned into a `defaultValue`; English text that Xcode extracted as a key elsewhere is still plain text. At a known UI API it is reported as a raw key (unfixable); at heuristic (label or name) matches it is silent.
- Lookups inside `\(…)` (`"\(String(localized: "a.key")): \(name)"`) are sites of their own, so L10N002, L10N004, L10N006, `fix`, `keys rename` and `migrate` comments see them; other literals there belong to the outer string and are never sites, but count as plain or built uses that refuse a rename. When a fix inside `\(…)` and one of the outer string are both applied, the inner one wins and the outer is skipped as overlapping until the next run. Strings that interpolate a SwiftUI `Text` or `Image` are unfixable.
- Sites found only by an argument label or a variable name are `heuristic`; their fixes are `needsReview`. Generated files (a comment before the first declaration with "generated" plus "do not edit", or `@generated`/"autogenerated"; `///` doc comments do not count) and test files are skipped. `DispatchQueue(label:)` and other queue, lock and log names, and dotted identifiers, are not UI text.
- Interpolations use the type the file declares for them (parameters, typed locals, typed properties) for their specifier; the nearest binding wins, and an untyped one (`{ x in }`, `for x in`, `if let x`, `case let .a(x)`) makes the type unknown. Only unknown types are guessed. When a plan edits a specifier, generated "%x is name." notes follow it.
- `fix --plan` previews are recomputed through the same validation as `apply` (`Fixer.prepare`), never printed from the stored plan. `fix --llm-keys` (`LLMKeyNamer.improve`) leaves `doNotTranslate`, `.skipped`, and `reusesExistingKey` items untouched, preserves `Fixer.plan`'s per-group keys, checks per-file `usesSymbols(for:)` and catalog/planned symbol collisions via `SymbolNaming.manualKeySymbolIssue`, and compares keys by `ByteKey`.
- Letterless literals that Xcode extracts (L10N006) are fixed by a "Don't translate" catalog entry; the code is not changed. For entries with source leaves, lint and status exclude a key for lack of text only when every source leaf (plain value, device case, plural form, substitution) lacks letters after format specifiers are removed; an entry with no source leaves falls back to its key. Substitution references, positional ones (`%1$#@COUNT@`) included, are not text. Device variations also require the localization's root substitution forms for completeness.
- Unused manual keys (L10N106) count literals, generated-symbol identifiers, interpolated literal prefixes and `keys.dynamicPrefixes` from the Swift files that resolve the catalog for its table (its own target; ambiguous files, Swift package files and files that see no catalog count for every catalog); `InfoPlist` and `AppShortcuts` tables are not checked.
- Files in folders that only unit or UI test targets compile (synchronized folders in the pbxproj) are never scanned. `NSError` `userInfo` messages are heuristic (fixes need review): syntax cannot tell whether the error is shown.
- L10N113 and `translate` reject translations wrapped in JSON objects/arrays or code fences when the source is not, and `translate` retranslates `needs_review` leaves that fail L10N113. `lint` also runs catalog checks (L10N102-L10N104, L10N108, L10N109, L10N113) on populated leaves and substitution metadata of partially translated localizations (while still reporting L10N101 for the missing cases). `translate` also rejects a model reply (or plural form) that is just the reply format's `...` placeholder unless its source is an ellipsis, and prefers `forms` over an extra `text` for plural items. Letterless values (`110`, emoji, `%@`) are never rejected for lacking letters, and provided translations (`set-translation`, `l10n_set_translations`) never get the `...` check. Reply ids are validated as exactly 1…n before any arithmetic. In a batch, a reply that answers any other id or answers without an id is discarded as a whole, since its numbering may be shifted. A single-item request (a retry, or batch size 1) accepts id 1 with one consistent answer, one unlabeled answer (identical repeats included), a lone off-numbered id answered consistently with no other id and no unlabeled answer, or a bare-text reply that is not JSON. The off-numbered fallback applies only when the reply is one JSON object (leading prose and a code fence aside, nothing after it but a closing fence) whose only answer source is read: a top-level array, an object cut out of a larger value or next to other JSON, a top-level answer next to a `translations`/`items` list, both lists, or list entries the parser skips turn the fallback off (id 1 is still read as before, including in the read list); anything else (extra, mixed or conflicting ids) is a failed answer. An id answered twice with different results counts as missing. Repeated target locales (`--locale sw sw`, config) count once. `fix --llm-keys` ignores key ids answered twice differently.
- `migrate` runs under the project lock, never overwrites an existing catalog value, cross-checks every `.strings` parse against `PropertyListSerialization`, verifies every value in memory before writing, and writes catalogs and fingerprints in one transaction. It stamps fingerprints only for translations it wrote (against their legacy source), never deletes a legacy file whose values conflicted, and ignores symlinks that leave the project. Interface Builder strings are skipped. `.stringsdict` rules keep Foundation's argument numbering (a rule's text counts from its variable's argument; nested use does not move the outer count): nested variables become substitutions, specifiers get explicit positions where a catalog would number them differently, and a rule a catalog cannot express fails its table instead of being approximated (`MigrateStringsdictTests` compares both at runtime).
- `lint` fails on warnings by default (`--fail-on warning`). Glossary translations may list several accepted forms; `translator.instructions` only shapes the prompt.

## Lint rule IDs

L10N001-L10N006 (code), L10N100-L10N113 (catalogs). IDs are stable; add new rules with new IDs. `RepoContractTests` fails until the README rule table matches `Rules.all`.

## Checks

Run `scripts/check.sh` before committing or merging; it is the only gate (format, secret scan, warnings-as-errors build, source contracts and all tests). Fix formatting with `scripts/format.sh`. `scripts/install-hooks.sh` installs the pre-commit and pre-push hooks from a wrapper dir outside the worktree (pre-push runs `check.sh` for `main` and `release/*`); the wrappers exec `.githooks/` and fail closed if a sparse checkout excludes it; if the config dir is deleted, re-run the script to restore the gates.

## Release and docs policy

- Update README, this file and CHANGELOG in the same change as behavior changes.
- Keep the repo publish-safe: never commit credentials, `.env*`, private keys or recorded model output. `scripts/secret-scan.sh` runs in `scripts/check.sh` and the pre-commit hook.
