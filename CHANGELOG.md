# Changelog

All notable changes to `l10n-agent` are documented here.

## Unreleased

- `lint --files`, `fix --files` and MCP `l10n_lint` `paths` / `l10n_plan_fixes` `paths` now refuse every path that does not exist inside the project root, naming each one, even next to valid ones (CLI exit 2, MCP error result). Previously a misspelled path silently selected no files, so `lint --files App/Veiw.swift` reported nothing and passed, in CI too. Paths that exist but select no scannable Swift file (test-only files, excluded files, non-Swift files, empty folders) are still allowed and counted as skipped; the CLI reports how many in text output or on stderr for JSON. Relative, `./`, absolute and folder paths all work; no globs. `fix --ids` and MCP `finding_ids` likewise refuse every finding ID absent from the selected lint findings, naming each one, before writing. A saved `--plan` cannot be combined with `--files` or `--ids`.
- `translate` and MCP `l10n_translate` now reject non-target locales (including the source language) and keys missing from all selected catalogs before contacting the translator. This also applies to dry runs. Previously a typo could create translations for an unintended locale or silently select no keys.
- `translate` now retries refused or oversized batches one string at a time and saves accepted answers even if a retry fails. After three consecutive refusals it tries a short test string. If the model answers, translation continues so later keys and languages still get a turn. If the model refuses the test too, the run stops. The report lists how many strings remain unattempted across all locales.
- The JSON parser now rejects signs in Unicode escapes. Previously it could read `\u+065` as the letter e and `\u-000` as a null character, silently changing catalog keys or values on write.
- L10N106 now skips stale keys in `InfoPlist` and `AppShortcuts`, just as it already skipped manual keys. The build can use these keys without a Swift reference.
- Commands other than `lint` now reject `--format xcode` and `--format sarif` before writing anything (exit code 64). They used to advertise these formats in `--help` and silently fall back to text. For example, `set-translation --format sarif` could write a translation and report success in plain text. In scripts, omit the option for text or use `--format json`.
- `translate --catalog` refuses a catalog the project does not have (exit code 2) and lists the ones it has. A misspelled name selected nothing, so the command reported 0 strings and succeeded, and next to a valid name it was ignored.
- `lint --rules` and `fix --rules` refuse rules that do not exist (exit code 2). A misspelled rule matched no finding, so `lint --rules L10N0101` reported nothing and passed, in CI too, and so did the comma-separated `--rules L10N001,L10N101`. Commas now work, an empty value is refused, and `fix --rules` with only rules it cannot fix says so. MCP `l10n_lint` and `l10n_plan_fixes` refuse unknown rules and an empty `rules` list as well. A script that passes an unknown rule next to valid ones now fails: remove it. `doctor` warns about unknown rules under `rules:` in `.l10n-agent.yml`, which still have no effect.
- `fix` keeps the recorded fingerprint of a stale translation when it moves it from an English-text key to a semantic key. It recorded the translation as up to date, or not at all, so the L10N103 finding disappeared although nobody had reviewed it. The finding now stays, unless the text in code is the one the translation was made from. Projects that already ran `fix` can compare `.l10n-agent/fingerprints.json` with its Git history.
- `lint --baseline <file>` reports and fails on new findings only, so an app that already has findings can use `lint` in CI or a build phase right away. `lint --print-baseline > <file>` records the current ones. They are recognized without line numbers, unlike finding ids, so edits elsewhere in a file do not bring them back; a further copy of a text, a further locale, or a source edit after a recorded stale translation is new. Unreadable catalogs (L10N100) are never hidden, and the summary says how many findings were left out and how many entries are outdated. Without these options nothing changes.
- Running `init` again no longer marks stale translations as reviewed. It re-recorded the fingerprint of every translation, so each L10N103 finding in the project disappeared and `lint` passed although nobody had looked at the translations; its own hint to re-run it with `--allow-remote` led there. `init` now records only missing fingerprints, also with `--force`, and `accept` stays the way to clear a finding. If you ran `init` more than once, translations whose source changed before the last run are no longer reported: compare `.l10n-agent/fingerprints.json` with its history. `init` also keeps a `.l10n-agent.yml` that was created while it looked for a local model (it replaced it without `--force`), and leaves no half-finished setup behind when it fails, for example on a malformed `fingerprints.json`. When a command that writes several files fails and undoes its writes, files that somebody else changed in the meantime are now left alone. A failed write no longer leaves a hidden `.tmp` file next to its target.
- MCP tools check their arguments against the schema they declare. `l10n_accept` with `"keys": null`, `"locales": null` or `"arguments": null` accepted every key or locale, which cleared stale-translation findings nobody had reviewed. Misspelled fields of list items (`should_translate` in `l10n_add_keys`, `catalogue` in `l10n_set_translations`) were dropped while the call reported success, and `l10n_lint` read an unknown `scope` as `all`. Such calls, and any other declared argument that is `null`, missing or wrongly typed, are now refused with the path of the argument before anything is written. Fields inside a fix plan are not declared and are read as before. Clients that send `null` for optional arguments must omit them.
- Localization lookups inside string interpolations (`"\(String(localized: "home.title")): \(name)"`) are no longer missed. `keys rename` renamed such a key without touching the code, even without `--update-code`, so the app showed the raw key and a later `keys remove` could delete the translations; it now rewrites those lookups, and refuses when the key is used there as a plain or built string, or when a file with a lookup may read the key from another catalog too (also one that an app shares with a widget with a catalog of its own; `keys remove` and L10N106 count its uses for both). `fix --apply` marked an English-text key stale while an interpolation still used it, and `keys remove` then deleted it. It now marks such a key stale only when no string literal left in the project (excluded files too) could be or build it, whatever API it is passed to, so unused keys may stay unmarked until Xcode's next build. `keys rename --update-code` also rewrites localization functions and `Text` in debug-only code, previews and tests. Strings that visibly interpolate a SwiftUI `Text` or `Image`, or use a SwiftUI-only label such as `\(date, style: .relative)`, are now skipped by `fix`, since the rewrite would not compile; so is `\(total, format: .number)` where fixes use generated symbols. The text of `Text("…", format: style)` and of other types that share a name with a system one (`PDF.Text("…")`) is no longer taken for a lookup. `keys rename` also counts letterless lookups (`"123"`, `%lld`) and interpolated ones whose specifier it can only guess. `keys remove`, `keys rename` and L10N106 also recognize keys built with `+` (`"menu." + name`), from a short segment (`"a.\(name)"`) or an escaped prefix (`"menu\u{2e}item\(n)"`); such keys could be deleted. `lint` now reports undefined keys (L10N004), English-text keys (L10N002) and letterless keys (L10N006) there, so it can show findings it missed before. L10N006 no longer flags a letterless key that stands for text (`"404"` with the value "Page not found"), which `fix` marked as not to translate, and its fix is now `needsReview` when the key contains a guessed specifier. Keys with `Int8`, `Int16`, `UInt8` and `UInt16` values now use `%d` and `%u`, which Xcode extracts, instead of `%hhd`, `%hd`, `%hhu` and `%hu`. `fix` lists text inside interpolations as skipped and leaves its code to you.
- `fix` no longer writes a generated-symbol call whose argument would not compile: values declared `Int64`, `UInt8`, `Int16`, `Substring` and the like are skipped with a reason. *Don't translate* marks (L10N006) go only into the table the code reads, never into an entry that has text of its own. When the call may read another catalog (a computed table, or the app's bundle in framework or package code), `fix` leaves the mark to you.
- `migrate` keeps the `comment:` of `AttributedString(localized:)` calls. An Xcode project whose `project.pbxproj` links out of the project folder is no longer read.
- Large catalogs load faster. Parsing and looking up keys now use a byte-exact index for large JSON objects, avoiding repeated scans of the entire key list.
- `migrate` keeps the argument order of `.stringsdict` rules. A specifier after a plural variable (`%#@photos@ by %@`) or a second number inside one was migrated so that it read the variable's argument again, which showed the wrong value or crashed the app, and a variable used only inside another variable's text (`%d files in %#@folders@`) was dropped, which broke the Xcode build and, with `--remove-legacy`, lost its translations. Specifiers now get explicit positions where they need them, nested variables become substitutions, and so do rules whose counted number Xcode cannot infer from their texts or the source language's (no number at all, or a mix of `%d` and `%ld`), which did not compile before. Rules a catalog cannot express are reported as failed, and nothing of their table is written or removed. If you migrated such rules with an earlier version, compare those keys with the `.stringsdict` in your history.
- String Catalogs are written in the key order of Xcode 27.3 (numbers by value, case-insensitive first: `file9`, `file10`, `zh-Hans`, `zh-HK`), which replaced the code-point order of earlier versions, so Xcode and `l10n-agent` no longer reorder each other's files. The first write to a catalog saved in the old order reorders it once; its content does not change, and reports list keys in the new order. Teams still on an earlier Xcode will see that Xcode order the keys its own way again. Keys that differ only in Unicode composition stay separate, although Xcode 27.3 merges them. `.l10n-agent/fingerprints.json` keeps its order.
- `translate` no longer overwrites catalog changes saved while it runs. It loaded every catalog once and wrote that copy back after each batch, so a translation approved in Xcode during the run was replaced by the machine draft, and keys, comments or other languages added meanwhile disappeared without a message. Each batch now starts from the files on disk: edited or cleared translations are left as they are with a warning, removed or *Don't translate* keys are left alone, strings whose source text changed are reported as failed (exit 3), and a catalog or `fingerprints.json` that was deleted, moved behind a symlink or no longer parses stops the run without being written.
- `translate`, `fix --llm-keys` and `doctor` report an unreachable Ollama or OpenAI-compatible server in one line ("Ollama is not reachable at … Start it with `ollama serve`.") instead of a raw `NSError` dump. A translation request that times out points at `translator.timeoutSeconds` and `batchSize`; a model listing that times out says so instead of calling the server unreachable. `doctor` now also contacts an OpenAI-compatible server when `translator.model` is set (it reported a stopped server as ok; any HTTP answer counts, so servers without `/v1/models` still pass) and keeps reporting translator problems as warnings (exit 0), and when a run aborts, `translate` text output lists the interrupted batch's strings without repeating the cause on every line. Translator requests no longer follow HTTP redirects (a 3xx is reported as an HTTP error), so a local server cannot forward strings to a host the local-only check never saw. All translator errors now exit 3: an unreachable server exited 1 (the code `lint` uses for findings), and HTTP errors or an unavailable Apple model exited 2. Exit codes are now documented in the README.
- Development: `scripts/check.sh` is the single gate (swift-format lint, secret scan, warnings-as-errors build, source contracts and tests). `scripts/install-hooks.sh` installs wrapper entry points outside the worktree that run the versioned `.githooks/` hooks and fail closed when a sparse checkout excludes `.githooks/`; the pre-push hook runs `check.sh` for `main` and `release/*`, and the pre-commit hook also checks formatting of staged Swift files. Sources are formatted with the toolchain's swift-format (`.swift-format`).
- `lint` no longer skips catalog checks (`L10N102`–`L10N104`, `L10N108`, `L10N109`, `L10N113`) on partially translated localizations: populated leaves and substitution metadata (`argNum`/`formatSpecifier`) are validated alongside `L10N101`, so format mismatches and malformed wrappers in incomplete plural, device, or substitution entries are caught even with `--fail-on error` or `--rules L10N104`. Empty or `new` leaves still report only `L10N101`.
- `translate` now automatically plans and repairs `needs_review` plain, device, and plural leaves that fail `L10N113` (JSON-wrapped or Markdown code-fenced values, reported with reason `invalid`), while leaving approved (`translated`) entries untouched.
- `fix --llm-keys` (and MCP `l10n_plan_fixes` with `llm_keys: true`) now leaves `L10N006` *Don't translate*, skipped, and reused-key items untouched, preserves `Fixer.plan`'s scope/role groupings, checks symbol collisions against existing manual catalog keys per file and catalog, and uses byte-exact (`ByteKey`) key comparisons. `fix --apply` now also rejects a key whose generated symbol clashes with a canonically equivalent but byte-different manual key (and shares one manual-key symbol validator with `add-keys` and `keys rename`).
- `set-translation` and MCP `l10n_set_translations` check your format specifiers as written instead of rebuilding them from the source. A wrong type or length (`%@`, `%d` or `%hhd` where the source has `%lld`, also in swapped positional forms or a repeated `%1$d … %1$@`), an invalid `n$` index, mixed positional and sequential specifiers, and `*` widths the source does not have (or that read other arguments than the source's, or mix positional and sequential addressing) are refused; before, they were silently replaced with the source's specifiers. Your own precision and flags (`%.2f` for `%.1f`) are kept, literal `⟦…⟧` text is allowed, and plural form names that are not categories of the locale (`few` for German) are refused instead of silently dropped. Error messages name the specifiers instead of internal `⟦…⟧` tokens, and no longer print `Problem(message: …)`.
- `translator.provider: apple`: translate (and name keys with `fix --llm-keys`, MCP `l10n_translate` / `l10n_plan_fixes`) with Apple's on-device FoundationModels model on macOS 26+ with Apple Intelligence. No server, `baseURL` or `model`; never remote. `batchSize` defaults to 8 for this provider, and each request uses a fresh session. `doctor` reports why the model is unavailable, and `init` configures it when no local Ollama model is installed. The binary still runs on macOS 14 (FoundationModels is weak-linked). The on-device model is small: expect weaker translations than a large local model and review them closely.
- `translate` rejects a model reply that is just the prompt's `...` example (unless the source is an ellipsis), and takes the `forms` of a plural item even when the model adds a `text` next to them. Letterless translations such as `110`, emoji, symbols or `%@` stay valid, and `set-translation` / `l10n_set_translations` never get this check.
- `translate` treats a reply id that is answered twice with different text as missing, so the item is retried instead of taking the last answer. In a batch, a reply that uses ids outside the request or has unlabeled answers is discarded as a whole. A one-item request (a retry, or batch size 1) accepts id 1 with one consistent answer, a single unlabeled or bare-text answer, or a lone off-numbered id (only `2`, or only `17`) answered consistently. That fallback is used only when the reply is one JSON object (leading prose and a code fence aside) with one answer source: not for a top-level array or an object cut out of a larger value or next to other JSON, and not when a top-level answer sits beside a `translations` or `items` list, both lists are present, or the list has entries the parser skips. Those replies, and extra, mixed or conflicting ids, fail the item instead of writing another item's text. A valid id 1 is read as before, also next to an echoed list or top-level item. Prose around the JSON is still ignored. `fix --llm-keys` ignores key ids answered twice differently.
- Repeated target locales (`--locale sw sw`, or a config that lists a locale twice) count once instead of crashing `translate`. A config that lists a locale twice no longer crashes `status` or MCP `l10n_status` (which took the MCP server down), and `lint` and `doctor` no longer list that locale twice.
- `provider: apple` checks each target locale (and the source language) with `supportsLocale` before translating: an unsupported locale such as Swahili is reported by name before any request (so the warning survives an abort in another locale), its strings are listed as failed, and its catalog values and fingerprints stay untouched, approved values included; supported locales still translate. `--dry-run`, MCP `l10n_translate` `dry_run` and `doctor` list the locales that would be skipped.
- `status` and `lint` now check all source values, including device variants, plural forms and substitutions, when deciding whether a key needs translation. Coverage can drop after upgrading if a previously overlooked variant is missing, and `status --fail-under 100` can fail. L10N101 names the affected key and locale. The other per-key checks (L10N102-L10N105, L10N108, L10N109, L10N113) now also run for these keys, so existing problems in their translations can surface. Positional substitutions (`%1$#@COUNT@`) are recognized as format tokens, no longer count as text, and keep their exact `%n$#@name@` spelling through translation masking. L10N104 now checks that each explicit named-substitution index in a translation matches the source. Keys that vary by device now also require their shared substitution forms.
- `l10n-agent accept --catalog <project-relative path>` and MCP `l10n_accept` `catalog`: acknowledge a reviewed translation in one String Catalog only, so the same key in another target keeps its L10N103 finding. Catalog, key and locale selectors intersect; without the scope, acceptance and `init` seeding stay project-wide. The selector must be project-relative: absolute paths and `..` components are refused before normalization, and MCP refuses an explicit `catalog: null` instead of treating it as omission.

## 0.5.0 — 2026-10-16

Follow-up to the pangi rerun (R1–R11 in `docs/plan-trial-fixes.md`).

- `l10n-agent keys remove` / `keys rename` (MCP `l10n_remove_keys`, `l10n_rename_key`): remove unused keys, or rename keys with their translations, review states, source text and fingerprints. Renames of keys that code uses need `--update-code`, which rewrites only localization lookups; keys also used as plain or built strings are refused. Remove refuses extracted and `InfoPlist`/`AppShortcuts` keys without `--force`, and MCP has no force.
- New rule L10N113 (malformed-translation): JSON-wrapped or code-fenced translations; `translate` rejects such model output.
- `set-translation --replace-approved` replaces a broken approved plain value (written as `needs_review`).
- L10N106 counts references per target, so a key used only by another target's catalog is reported.
- Files that only test targets compile (pbxproj synchronized folders) are not scanned.
- `migrate` keeps more comments: group comments apply to their block, then `comment:` from code, then section comments; file titles are skipped. On pangi it now keeps nearly as many comments as a hand-written script.
- `NSError` messages need review before fixing, and use the catalog's `error.` scope; long phrases keep their last word in key names.
- `status` lists keys without text and *Don't translate* keys as not counted, and `--fail-under` prints the failing catalogs.
- MCP tools refuse arguments they do not declare.
- `--version` reports 0.5.0.

## 0.4.0 — 2026-10-09

Rewrite in Swift, Apple platforms only. The String Catalog (`.xcstrings`) is now the source of truth; the TypeScript CLI, the `l10n/` JSON store and Android support are removed. See `docs/audit-and-apple-redesign.md` for the reasons (lossy round trips, placeholder argument numbering, `sync --locale` deleting other locales, among others).

### New

- `lint`: SwiftSyntax scanner for unlocalized UI text (L10N001), English-text keys (L10N002), concatenation and `String(format:)` (L10N003), missing keys (L10N004), plural candidates (L10N005) and letterless extracted literals (L10N006), plus catalog rules L10N100-L10N112. Output as text, Xcode build-phase diagnostics, JSON or SARIF. Inline `// l10n-agent:ignore` suppressions.
- `fix`: plans and applies code + catalog fixes with semantic keys and translator comments. Uses Xcode 26 generated symbols (`Text(.key)`, table namespaces) or `String(localized:defaultValue:comment:)`. Migrates existing translations from English-text keys. Plans can be saved, edited and re-applied; apply refuses when files changed. `--llm-keys` asks the local model for key names.
- `translate`: batched translation through Ollama or OpenAI-compatible local servers, with placeholder masking, positional reordering, CLDR plural categories, substitutions, glossary enforcement, retries with feedback, and `needs_review` output. Remote endpoints and cloud models are refused unless explicitly allowed.
- `status`, `doctor`, `init`, `accept`, `rules`.
- `mcp`: stdio MCP server with lint, status, plan/apply fixes, translate, set translations, add keys and accept tools.
- Claude Code skill in `skills/apple-l10n`.
- Catalog serialization verified byte-for-byte against `xcstringstool`; symbol naming verified against `xcstringstool generate-symbols`; fixed code type-checked against generated symbols in the test suite.

### Hardening from the independent review and live model runs

- Approved translations are never overwritten, not even single plural categories. Structural mismatches are reported as *approved skipped*.
- Fixes never drop surrounding code (ternaries, `??`, `bundle:` arguments). They keep `comment:` arguments, and add `bundle: .module` inside Swift packages.
- `fix --apply` treats plans as untrusted: it re-scans sources, restricts catalogs to the project, and touches catalogs only for applied edits.
- Paths are confined to the project root through symlinks. Provided translations must target configured locales. Remote translators need an environment opt-in.
- Full CLDR plural-category table plus a `pluralCategories` override; unknown languages are reported instead of assumed to be `one/other`. Device variations count toward completeness. L10N004 and named-table fixes are scoped to the file's own target, and new tables keep their name. Glossary checks cover every variation. Unknown plural rules are reported even when an `other` form exists. Glossary validation during translation compares each plural form with its own source form. `translate --catalog` keeps the project-wide locale set. Provided translations must name the catalog when a key is ambiguous. English-text keys stay live while other code still uses them. Symbol rewrites are decided per project and target. Apply validates state before writing sources. `init` writes under a single lock. `%*d` widths count as arguments. Only debug-only `#if` branches are skipped. Sibling resource catalogs resolve through the owning Xcode project. L10N110 is limited to symbol-generating targets. Provided plural forms can fill categories next to approved ones. `% d` is recognized. The secret scan checks staged blobs. Fix-time symbol checks are per file. Plural forms are validated against their own source form. Non-JSON numbers are rejected. Typed `LocalizedStringResource` declarations get type-correct rewrites. Key lookups, fingerprints and `--key` filters are byte-exact. `init` pins `catalog:` only when unambiguous. Blank catalogs are reported. Migrations merge missing variation leaves. Approved substitution forms no longer block the root string. `init` stops on malformed catalogs before writing. Provided forms keep the staleness of approved neighbors. Fix planning tracks keys byte-exactly. The secret scan can no longer be fooled by SIGPIPE. `init` leaves `locales` unset when none are detected. Sibling catalogs in a shared project resolve per target. Malformed fingerprint stores are rejected. Symlinks leaving the project are ignored during discovery. Migrations keep source-language variations. `l10n_add_keys` requires a catalog when ambiguous. New `catalogRoutes` config for split Sources/Resources layouts. Translation groups are byte-exact. Concatenations inside calls with other arguments are not rewritten. Colocated Xcode projects no longer decide symbol generation arbitrarily. Language-specific plural/device variations count as complete. Substitution metadata is part of fingerprints and L10N104. The secret scan also reads binary files. `fix --apply`, `translate` saves and `l10n_add_keys` are transactional: catalogs (and fingerprints) are written together, before code, and any failed write rolls everything back. Non-literal `table:`/`comment:` arguments block whole-call rewrites.
- Translation requests use per-request item ids, retry one item at a time, detect shifted answers, reject plural forms that hard-code the count, and repair broken machine translations.

### From the first real-repo trial (pangi: iOS, watchOS, macOS, widgets, AutoFill; 692 keys)

- **Breaking:** `lint --fail-on` defaults to `warning` (was `error`): missing or stale translations and unlocalized text now fail `lint`. Use `--fail-on error` for the old behavior. Label- or name-only fixes are `needsReview`.

- **Fix correctness.** A key passed to a function the project declares with a `LocalizedStringKey`/`LocalizedStringResource` parameter is treated as a lookup and never rewritten into a `defaultValue` that would not compile. Existing keys shown as is at a known UI API are reported as raw keys.
- **Fewer false positives.** L10N001 hits on pangi went from 161 to 3, all real.
  - Queue, lock and log names (`DispatchQueue(label:)`) and dotted identifiers are ignored.
  - Properties used only in logging calls are ignored.
  - Generated files are skipped.
  - Text found only by a label or name needs review before it is fixed.
- **Better fixes.**
  - Placeholder specifiers come from declared types (`UInt32` → `%u`).
  - New keys follow the keys the type already uses, or the catalog's dominant prefix.
  - Comments name the member.
  - Previews of edited plans show exactly what apply writes.
- **Configuration.**
  - `codeStyle: auto` ignores unit and UI test bundles, and `doctor` names the configurations that turn symbols off.
  - `doctor` says when a translator is remote.
  - `init` infers the key style and depth from existing keys, notes cloud models, and takes `--allow-remote`.
  - `translate --dry-run` warns when a real run would be refused.
  - Key segments after the first may start with a digit.
  - Glossary terms may list several forms (`de: [Konto, Konten]`).
  - New `translator.instructions` for style guidance such as formality.
- **New features.**
  - `l10n-agent migrate` (and MCP `l10n_migrate_strings`) converts `.strings`/`.stringsdict` to String Catalogs. It was verified on pangi's 692 English and 692 German values with nothing lost.
  - `l10n-agent set-translation`.
  - `status --fail-under`. `lint` now fails on warnings by default.
  - L10N006 marks letterless extracted literals *Don't translate*, and `l10n_add_keys` accepts `shouldTranslate: false`.
  - L10N106 reports unused manual keys (`keys.dynamicPrefixes` for runtime keys).
  - L10N112 suggests plural variations from catalog values.
  - `NSError` `userInfo` messages are detected.

### Removed

`sync`, `check`, `dedupe`, `rename`, `rollback`, `import`, `repair`, Android `strings.xml`, `Localizable.strings`, Codex CLI provider, and the `l10n/` canonical JSON files.

## 0.3.1-beta.0 — 2026-04-25

### Correctness fixes

**Persisted translation placeholder parity** — `check`, `sync`, and `import` now validate placeholder parity for existing/imported translation JSON, not only fresh provider output. A translation whose `source_hash` matches but whose text drops, duplicates, or reorders positional placeholders now emits `L10N_E0041`.

**Android BCP-47 locale directories** — Android output now uses `values-b+...` qualifiers for locales that cannot be represented by legacy `values-xx` / `values-xx-rYY` directories, such as `zh-Hant-TW` and `es-419`.

### Reliability fixes

**SIGINT lock cleanup** — Interrupted `sync` runs now detach the active sync context before async cleanup and prevent released lock handles from being refreshed back onto disk.

**Greenfield init containers** — `init --no-import-existing` now creates empty native containers for explicit iOS and Android paths when they do not already exist.

**Repair lock boundary** — Non-dry-run `repair` now acquires the sync lock before loading and scanning managed localization files, then holds it through snapshots and rewrites.

## 0.3.0 — 2026-04-19

### Correctness fixes

**Diagnostic code collisions eliminated** — Several diagnostic codes were reused across unrelated checks, making it impossible to reliably filter or suppress a specific class of problem:

- Glossary term mismatch (`lintGlossary`) previously shared `L10N_E0072` with lint autofix "no safe destination key". Glossary violations are now `L10N_E0087`.
- Repair JSON parse and conflict-merge errors previously shared `L10N_E0073` with lint autofix "source key no longer exists". Repair errors are now `L10N_E0088`.
- The reviewed-translation stale warning emitted during `sync` previously shared `L10N_E0064` with the `check` command's stale-source-hash diagnostic. The sync warning is now `L10N_E0090`.

**Glossary word-boundary matching** — `lint --glossary` previously used a bare substring match, causing false positives when a glossary term appeared as part of a longer word (for example "App" matching inside "Apple"). Matching now uses Unicode letter lookbehind/lookahead (`(?<!\p{L})…(?!\p{L})`) so only genuine word boundaries trigger a violation.

**Locale code validation expanded** — The `LocaleCode` validator previously rejected valid BCP-47 tags with three-letter primary subtags (`fil` for Filipino, `yue` for Cantonese) and four-letter script subtags (`zh-Hans`, `zh-Hant`, `sr-Latn`). The regex now accepts the form `[a-z]{2,3}(-[A-Za-z]{4})?(-([A-Z]{2}|\d{3}))?`.

### Reliability fixes

**Sync lock now held by `rename`, `import`, `repair`, and `lint --fix`** — Previously only `sync` and `rollback` acquired the `.lock` file before writing managed localization state. Running a rename, import, repair, or lint-fix concurrently with an active sync could silently corrupt state. All write-path commands now acquire and release the sync lock around their file I/O, consistent with the behavior of `sync` and `rollback`.

**`repair` now writes per-file instead of blocking all rewrites on any parse error** — If one managed file had unparseable JSON, `repair` previously aborted every rewrite, including files that were fully valid and ready to be canonically re-sorted. The parse-error diagnostic is still emitted; only files that successfully parsed are now written, independently of errors in other files.

**Codex subprocess timeout** — `SpawnCodexExecTransport` previously had no timeout. A hung Codex process would block `sync`, `dedupe`, and `lint --fix` indefinitely. Each execution is now cancelled after five minutes (default) using `AbortController`. Preflight `codex --version` and `codex login status` calls are capped at 15 seconds. A hung or cancelled invocation emits `L10N_E0056` and is treated as a retryable provider error.

### Cache garbage collection

`sync` now prunes the cache file after each completed run:

- Entries whose `source_hash` no longer matches any key in the current source file are removed.
- For each `(source_hash, locale, config_hash)` group, only the two most-recently written model-version entries are kept.

This bounds cache growth when provider model versions change over time or when source keys are deleted.

### New diagnostic codes

- `L10N_E0056` — Codex subprocess timed out. Retrying usually resolves this; if it persists, check the network connection or upgrade Codex CLI.
- `L10N_E0087` — A translation does not preserve a configured glossary term (previously `L10N_E0072`).
- `L10N_E0088` — `repair` could not parse or merge a managed JSON file (previously `L10N_E0073`).
- `L10N_E0090` — A reviewed translation was left stale because `sync` does not overwrite human-reviewed entries (previously `L10N_E0064` in `sync`; `check` continues to use `L10N_E0064` for its own stale-source-hash diagnostic).

---

## 0.2.0 — 2026-04-18

### Correctness fixes

**Cache invalidation now includes provider config** — Previously the translation cache was keyed only on `source_hash + locale + model_version`, so changing the glossary or provider settings in `l10n/config.yaml` could silently serve stale cached translations. Cache entries now include a `config_hash` derived from the provider-relevant config subset (`type`, `model`, `codex_min_version`, `glossary`). Entries from cache files written by v0.1.0 (schema v2) are automatically discarded on first load and a diagnostic (`L10N_E0086`) is emitted. The next `sync` will re-translate from the provider and rebuild the cache in the new v3 format.

**Placeholder validation is now order- and count-sensitive** — The previous check sorted placeholder names before comparing, which meant a translation that swapped positional placeholders (`{0} loves {1}` → `{1} loves {0}`) would pass validation. Validation now:
- enforces that the total placeholder count matches between source and translation
- enforces multiset equality so repeated placeholders (`{name} and {name}`) cannot be collapsed to a single occurrence (`{name}`) without detection
- enforces that digit-named positional placeholders (`{0}`, `{1}`, …) appear in the same order in the translation
- allows named ICU placeholders (`{count}`, `{user}`, …) to be freely reordered, which is necessary for grammatical correctness across languages

**Rollback pre-flight safety** — `rollback --to <id>` now:
- acquires the sync lock before touching any files, preventing a race with a concurrent `sync`
- validates the target snapshot exists and has a sound structure *before* creating a recovery snapshot, so a missing or malformed target no longer leaves a useless file in `l10n/.snapshots/`
- rejects snapshot files that contain paths escaping the project root (path traversal guard)

### Schema changes

- `l10n/.cache.json` schema bumped from v2 to v3. The new `config_hash` field on each entry is required. v1 and v2 cache files are silently dropped with a `L10N_E0086` warning.

### New diagnostic code

- `L10N_E0086` — emitted when an existing cache file uses a schema version older than v3. All cached translations are dropped and will be re-fetched on the next `sync`.

---

## 0.1.0 — 2026-04-18

Initial release.

### Commands

- `init` — scaffold `l10n/`, detect native localization files, and optionally import existing strings
- `sync` — reconcile source, translations, cache, history, and native platform files
- `lint` — validate key naming rules; `--fix` proposes and applies renames via Codex CLI
- `status` — show running or interrupted sync state and per-locale progress
- `check` — deterministic CI gate for lint failures, missing/stale translations, and platform drift
- `doctor` — report locale coverage, reviewed vs. machine-translated counts, and provider health
- `dedupe` — report exact and semantic duplicate source copy
- `rename` — rename a canonical key across all managed files in one transactional pass
- `rollback` — restore managed localization files to a prior history snapshot
- `import` — ingest source and reviewed translations from native iOS or Android platform files
- `repair` — re-canonicalize managed JSON and auto-merge simple disjoint-key git conflict markers

### Supported platforms

- iOS `.xcstrings` and `Localizable.strings`
- Android `strings.xml`

### Provider

- local Codex CLI only; no hosted backend required
