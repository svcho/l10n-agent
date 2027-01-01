# l10n-agent

> Early-stage tool. It edits Swift files and String Catalogs. Commit first, review the diffs, and keep the catalog under version control.

`l10n-agent` is a local-first localization assistant for Xcode projects. It:

- **lints** Swift code for text that reaches the UI without being localized, and String Catalogs (`.xcstrings`) for missing, stale and broken translations
- **fixes** code automatically: adds semantic keys with translator comments to the catalog and rewrites the code to use them (Xcode 26+ generated symbols such as `Text(.settingsTitle)`, or `String(localized:defaultValue:comment:)`)
- **translates** missing strings with a **local LLM** (Ollama, LM Studio or any OpenAI-compatible server on your machine, or Apple's on-device model on macOS 26+), including plural forms, and protects format specifiers
- plugs into **Xcode** (inline warnings from a build phase), **CI** (SARIF), and **coding agents** (an MCP server and a Claude Code skill)

The String Catalog is the single source of truth. There is no separate JSON store to keep in sync, and git provides history and rollback.

## Requirements

- macOS 14+ with Xcode 15+ (Xcode 26+ for generated symbols)
- Swift 6 toolchain (ships with Xcode)
- For `translate`: [Ollama](https://ollama.com) or another local OpenAI-compatible server with a model installed (for example `ollama pull qwen3`), or, with no setup, Apple's on-device model on macOS 26+ with Apple Intelligence turned on (`provider: apple`)

## Install

```bash
git clone https://github.com/svcho/l10n-agent.git
cd l10n-agent
scripts/install.sh            # builds a release binary into ~/.local/bin
```

Or run from the checkout: `swift run l10n-agent --help`.

## Quick start

From your app repository (the folder with the `.xcodeproj` or `Package.swift`):

```bash
l10n-agent migrate --apply    # only for legacy .lproj/*.strings: converts them to String Catalogs
l10n-agent init               # writes .l10n-agent.yml, detects locales, the key scheme and a local model (Ollama, else Apple's on-device model)
l10n-agent doctor             # checks Xcode, catalogs, locales and the translator
l10n-agent lint               # what is not localized or not translated
l10n-agent fix                # preview code + catalog fixes
l10n-agent fix --apply        # apply them
l10n-agent translate          # fill translations with your local model
l10n-agent status             # coverage per locale
```

Then open the catalog in Xcode, review the machine translations (state *Needs Review*) and mark them reviewed. Approved translations are never overwritten by the tool.

## How it works

### Source of truth and review states

The tool reads and writes `.xcstrings` files losslessly: unknown fields are kept and the output is byte-identical to what Xcode 27.3 and later write (verified against `xcstringstool` in the test suite). Earlier Xcode versions order keys differently, so the first write to a catalog they saved also reorders it. One exception: when two keys differ only in Unicode composition (`é` as one or two code points), Xcode 27.3 merges them and drops the second one's content, while this tool keeps both. Large catalogs use an in-memory index that compares keys by their exact UTF-8 bytes. It uses Xcode's own translation states:

| State | Meaning | Tool behavior |
|---|---|---|
| *(missing)* / `new` | not translated | `translate` fills it |
| `needs_review` | machine-translated, or written by an agent | `translate` may replace it when the source changes |
| `translated` | approved by a human in Xcode | never overwritten; source changes are reported (L10N103) |

### Detecting source changes

Xcode does not flag translations of manual keys when their source text changes. `l10n-agent` keeps one small file, `.l10n-agent/fingerprints.json`, that records which source text each translation was made from. Commit it with your catalogs. Editing a key's comment does not make translations stale; editing its text does.

After reviewing a translation whose source changed, run `l10n-agent accept --key <key>` (or edit the translation in Xcode and accept). When the same key exists in several targets, pass `--catalog` to acknowledge only the catalog you reviewed:

```bash
l10n-agent accept --catalog pangi-apple/pangi/Localizable.xcstrings --key color.name.blue --locale de
```

Catalog, key and locale selectors intersect. A catalog is named by its full path relative to the project root; a root-level catalog by its filename, which is its full relative path. A filename that only matches nested catalogs is refused, and so is an absolute path or a `..` component: the selector is checked before it is normalized. Without `--catalog`, acceptance stays project-wide. Every discovered catalog is loaded to derive the target locales, so a malformed sibling catalog blocks a scoped acceptance too.

### Keys and code style

By default, fixes use **semantic keys** (`settings.notifications.title`) with a `comment` for translators:

| Context | Generated symbols (Xcode 26+) | Literal style |
|---|---|---|
| `Text("Welcome")` | `Text(.homeWelcome)` | `Text(String(localized: "home.welcome", defaultValue: "Welcome", comment: "…"))` |
| `Button("Save") {}` | `Button(String(localized: .settingsSaveButton)) {}` | `Button(String(localized: "settings.save.button", defaultValue: "Save", comment: "…")) {}` |
| `label.text = "Hello \(name)"` | `label.text = String(localized: .profileHello(name))` | `label.text = String(localized: "profile.hello", defaultValue: "Hello \(name)", comment: "…")` |
| `Settings.xcstrings` table | `.Settings.someKey` | adds `table: "Settings"` |

`codeStyle: auto` (default) decides per file. It uses generated symbols when the Xcode project that owns the file sets `STRING_CATALOG_GENERATE_SYMBOLS = YES` (the default for projects created with Xcode 26) and no app or extension configuration sets it to `NO`; unit and UI test bundles are ignored. It uses literals for everything else: other projects, mixed settings and Swift package targets. `doctor` names the configurations that turn symbols off. Values of a type no symbol takes (`Int64`, `UInt8`, `Substring`) are skipped with a reason. Generated symbol names follow Xcode's rules exactly (checked against `xcstringstool generate-symbols`), and keys that would produce colliding or reserved symbols are rejected before Xcode fails the build.

When an English-text key such as `Text("Welcome back")` already has translations, `fix` copies them to the new semantic key, so no translation work is lost. Stale translations keep their recorded fingerprint, so `lint` still reports them unless the text in code is the one they were made from.

Interpolations become placeholders. When the file declares the interpolated value's type (a function or closure parameter, a typed local, or a typed property of the enclosing type), the specifier follows it: `UInt32` → `%u`, `Int` → `%lld`, `Double` → `%lf`, `String` → `%@`. Otherwise the type is guessed from the name, and the fix is marked **needsReview**. Fixes for text that was found only by an argument label or a variable name (`present(title: "…")`, `var errorMessage: String { "…" }`) are **needsReview** too, since the API may not show it. These are applied only with `--include-review`, or after you or an agent confirm them in the plan.

New keys follow the project's scheme: they reuse the dotted prefix shared by the keys the same type (or file) already uses, else the first segment almost all keys of the catalog share (`mac.appSettings.space.label` in a catalog of `mac.*` keys), else a scope derived from the type name. Generic words (`Cancel`, `OK`) go under `common.`. Comments name the type and member (`Label in MacAppSettings.keyLabel(for:).`).

`fix` never rewrites code it cannot rewrite faithfully. These sites are reported as *skipped* with a reason:

- the text is part of a larger expression inside `Text(...)`/`String(localized:)` (for example `Text(flag ? "On" : "Off")`)
- the call has arguments the rewrite would drop (`bundle:`, `locale:`, `defaultValue:`, or a `table:`/`comment:` that is not a plain string literal)
- multiline or raw literals
- `String(format:)` and literals that already contain printf specifiers

A developer's `comment:` argument becomes the catalog comment. In literal style, files inside a Swift package get `bundle: .module`.

Literals without letters that Xcode still extracts as keys (`Text("\(count)")` → `%lld`, `Text("%@ · %@")`, `Text("6")`) are reported as L10N006. Their fix leaves the code alone and adds the key to the catalog as *Don't translate*; it is **needsReview** when the type of an interpolated value is guessed, since Xcode's key depends on it.

A literal that is already a key of the file's catalog is never rewritten into a `defaultValue`. Passed to a function the project declares with a `LocalizedStringKey` or `LocalizedStringResource` parameter, it is a lookup like `Text("settings.title")` (checked by L10N004). At a known UI API such as `label.text =` it is reported as a raw key.

Lookups inside an interpolation (`"\(String(localized: "home.title")): \(name)"`) are checked, and renamed by `keys rename --update-code`, when they use a localization function (`String(localized:)`, `NSLocalizedString`, …) or `Text`. If your project declares something with that name itself, qualify the call (`SwiftUI.Text`); otherwise its text only counts as a use of the key. So does a call with a computed table, or with a bundle other than `.main` or `#bundle` (in a framework pass `#bundle`, in a Swift package `#bundle` or `.module`: the default is the app's bundle; a package target outside `Sources/<Target>` needs a `catalogRoutes` entry for its own catalog). `fix` reports English text there but does not rewrite it; move it to a key by hand.

Saved plans are treated as untrusted input. `apply` re-scans every file and takes code and interpolations from the source. Only `key`, `comment`, `placeholders[].specifier` and `status` come from the plan. Each key goes into the catalog computed for its file, and the code style must match the project's current setting. `fix --plan plan.json` without `--apply` shows exactly what apply would write from the edited plan, including notes such as "%u is keyCode." updated to the edited specifier.

## Commands

| Command | Purpose |
|---|---|
| `lint [--format text\|xcode\|json\|sarif] [--rules …] [--files …] [--fail-on error\|warning\|info\|off] [--baseline <file>]` | Report findings. Exit code 1 when a finding reaches `--fail-on` (default `warning`, so unlocalized text and missing or stale translations fail; info never does). With `--baseline`, only findings that the file does not list are reported and can fail. `--rules` takes rule IDs or names, separated by spaces or commas; an unknown one is refused (exit code 2), since a gate with a misspelled rule would always pass. `--files` takes Swift files or folders (relative, `./`, absolute); every path that does not exist is refused (exit code 2) naming it, even next to valid ones. Paths that exist but select no scannable Swift file (test files, excluded files, non-Swift files, empty folders) are skipped and counted in the output. |
| `lint --print-baseline > <file>` | Print a file for `--baseline` that lists all current findings of the project (see [Failing on new findings only](#failing-on-new-findings-only)). |
| `fix [--apply] [--include-review] [--llm-keys] [--plan-out plan.json] [--plan plan.json] [--rules …] [--ids …] [--files …]` | Preview or apply code + catalog fixes. `--llm-keys` asks the local model for better key names and comments. Plans can be saved, edited and applied later; apply refuses if a file changed in between. `--rules` is read as for `lint`, and refused when it names only rules `fix` cannot fix. `--files` validates paths as for `lint`. `--ids` takes finding IDs from `lint --format json`; every ID that no current finding has is refused (exit code 2) naming it, even next to valid ones. |
| `translate [--locale …] [--key …] [--catalog …] [--model …] [--batch-size N] [--dry-run]` | Translate missing and stale strings with the local model. Repeated locales count once. `--catalog` takes project-relative paths or file names (a file name selects every catalog of that name); one the project does not have is refused (exit code 2). An explicit `--locale` that is not a target locale (the source language included, also next to valid ones) is refused before any model request or write, naming it, the target list and how to add a locale under `locales:` in `.l10n-agent.yml` or in the Xcode project's languages. A `--key` absent by exact bytes from every selected catalog is refused too, naming it; a key that exists but has no work left stays valid. A dry run also says when the real run would be refused (for example a cloud model without the opt-in). |
| `set-translation --key K --locale L (--value V \| --form one=… --form other=…) [--catalog C] [--replace-approved]`, or `--file t.json` | Write translations you made yourself. Same validation as MCP `l10n_set_translations`; written as `needs_review`. Your format specifiers are kept as written and checked against the source (index, conversion and length of every use, so `%d` or `%hhd` for `%lld` is refused while flags, width and precision may change; no mixed positional and sequential forms; `*` widths only in the source's order); a mismatch is refused, never rewritten. Plural form names must be categories of the locale. Approved entries are never overwritten, except a plain approved value with the explicit `--replace-approved` (for a broken value; it then needs review again). |
| `keys remove <key>… [--catalog C] [--force]` | Remove unused keys (L10N106) with all their translations and fingerprints. Without `--force` only manual keys no Swift code of the catalog's target uses, and stale keys, can go; keys Xcode extracts from code and `InfoPlist`/`AppShortcuts` keys are refused. |
| `keys rename <old> <new> [--catalog C] [--update-code]` | Rename a key, keeping its translations, review states, source text and fingerprints. While code looks the key up, the rename needs `--update-code`, which rewrites those lookups (key literals and generated symbols in localization calls; in tests, previews, debug-only code and inside `\(…)` only those of localization functions and `Text`) in the files that use the catalog. A key that is also used as a plain or built string (`"color.name.blue"` as data, `"onboarding.step\(n)"`, or under `keys.dynamicPrefixes`) is refused: those uses keep it alive for L10N106 and must be renamed by hand first. So is a key looked up in a file that may read it from several catalogs, such as one an app shares with its widget, until a `catalogRoutes` entry names one (inside `\(…)` only when every target that compiles the file has that catalog). |
| `status [--fail-under N] [--approved-only]` | Coverage per catalog and locale. A key is eligible when any source variant (plain value, device case, plural form or substitution) has letters after format specifiers are removed, and each eligible key counts once per locale (a source with no values at all falls back to its key; an empty value counts as no text); keys without text (`%lld`, `•`) and *Don't translate* keys are listed as not counted. With `--fail-under 100`, exit code 1 when any catalog/locale is below 100% (approved + needs review, or approved only); the failing catalogs are printed after the table. |
| `accept [--catalog <path>] [--key …] [--locale …]` | Mark translations as matching the current source text. `--catalog` limits the update to one discovered catalog (path relative to the project root); without it every matching catalog is updated. |
| `doctor` | Environment and configuration checks, including unknown rules under `rules:`. |
| `init [--model …] [--force] [--allow-remote]` | Create `.l10n-agent.yml` and record fingerprints for translations that have none. Running it again (also with `--force`, which only replaces the config) keeps stale translations reported; clear them with `accept`. Infers the key style and depth from existing manual keys. `--allow-remote` writes `allowRemote: true` for a remote endpoint or `:cloud` model. |
| `migrate [--apply] [--remove-legacy]` | Convert legacy `.lproj/*.strings` and `*.stringsdict` files into String Catalogs (see below). |
| `rules` | List lint rules. |
| `mcp` | Run the MCP server over stdio. |

Exit codes: `0` success; `1` findings at `--fail-on`, coverage below `--fail-under`, refused or failed items (`set-translation`, `migrate`, `keys`), `doctor` errors, or an unexpected error; `2` a configuration, project or input error (including a busy project lock or a changed plan); `3` a translator error (server unreachable or timed out, HTTP error, Apple model unavailable) or strings that failed to translate; `64` invalid command-line usage. `doctor` reports translator problems as warnings and still exits 0, since `lint` and `fix` work without a model.

All commands accept `--path <project root>` (default: current directory).

`lint`, `fix`, `translate`, `set-translation`, `status`, `doctor`, `migrate`, `keys remove` and `keys rename` support `--format text` (the default) and `--format json`. Only `lint` also supports `--format xcode` and `--format sarif`. An unsupported format stops the command before it writes anything (exit code 64).

## Lint rules

| ID | Name | Default | Finds |
|---|---|---|---|
| L10N001 | unlocalized-string | warning | UI text that is never localized: UIKit/AppKit properties and initializers (`label.text`, `UIAlertController(title:)`, `setTitle(_:for:)`), `NSError` `userInfo` messages (`NSLocalizedDescriptionKey`, …), user-facing variables (`let errorTitle = "…"`, `var title: String { "…" }`), custom APIs from config. Also a catalog key shown as is (`label.text = "settings.title"`). |
| L10N002 | text-as-key | warning | Localized text that uses its English copy as key (`Text("Welcome")`, `Button("Save")`, `String(localized: "Sign out")`). Off when `semanticKeys: false`. |
| L10N003 | concatenated-string | warning | `"Hello " + name` and `String(format:)` with UI text |
| L10N004 | missing-key | error | `String(localized: "a.key")` / `Text("a.key")` with no such key in the catalog |
| L10N005 | plural-candidate | info | `"\(count) items"`: needs a plural variation |
| L10N006 | non-text-literal | info | A literal without letters that Xcode extracts as a key (`Text("\(count)")`, `Text("%@ · %@")`); `fix` marks it *Don't translate* |
| L10N100 | catalog-parse | error | Catalog is not valid JSON. Unicode escapes require four hexadecimal digits after `\u`. |
| L10N101 | missing-translation | warning | Key not translated for a target locale, including missing required device cases and plural categories |
| L10N102 | needs-review | info | Translation waiting for review |
| L10N103 | stale-translation | warning | Source text changed since the translation was made |
| L10N104 | format-mismatch | error | Translation's format specifiers differ from the source by argument index or type, or an explicit named-substitution index differs (reordering with `%2$@` is fine) |
| L10N105 | missing-comment | info | Key without a translator comment |
| L10N106 | unused-key | info | Xcode marked the key stale, or no Swift file of the project references a manual key: not as a literal, a generated symbol, a built prefix (`"settings.\(name)"`, `"settings." + name`) or a `keys.dynamicPrefixes` entry. Only the Swift files of the catalog's own target count, plus Swift package code and files that see no catalog (shared code often holds keys the app looks up). L10N106 skips both stale and manual keys in the `InfoPlist` and `AppShortcuts` tables. |
| L10N107 | key-style | warning | Manual key violates the configured key style |
| L10N108 | glossary | warning | Translation does not use the required glossary term (or one of its listed forms) |
| L10N109 | untranslated-copy | info | Translation identical to the source |
| L10N110 | symbol-collision | error | Keys generate the same or a reserved Swift symbol (Xcode build error) |
| L10N111 | source-language | warning | Catalog `sourceLanguage` differs from the project |
| L10N112 | catalog-plural-candidate | info | A catalog value counts something (`"%d accounts"`, `"%lld item(s)"`) but has no plural variation |
| L10N113 | malformed-translation | warning | A translation is wrapped instead of being the text itself: a JSON object or array (`{"text":"…"}`) or a Markdown code fence where the source has none. `translate` rejects such model output and retranslates `needs_review` entries that fail it. |

Detection uses SwiftSyntax and an allowlist of user-facing APIs, so logging (`print`, `Logger`), asset names (`Image("logo")`), URLs, `UserDefaults` keys, queue and lock names (`DispatchQueue(label:)`) and dotted identifiers (`"com.example.queue"`) stay quiet. Before scanning a file, the tool indexes the whole project: functions with `LocalizedStringKey`/`LocalizedStringResource` parameters localize their literal arguments, and a property or function whose every use is a logging call (`logger.warning(issue.warningMessage)`) is not UI text. Code in `#if DEBUG`, `#Preview`, `PreviewProvider`, test files (including every file in a folder that only unit or UI test targets compile, read from the Xcode project), and generated files (a header saying "GENERATED … do not edit", `@generated` or "autogenerated") is skipped. `Text(verbatim:)` is treated as an intentional opt-out.

### Suppressing findings

```swift
label.text = "™"                       // l10n-agent:ignore
// l10n-agent:ignore L10N001
debugLabel.text = "Internal build"
// l10n-agent:disable-file L10N002      (anywhere in the file)
```

Rule severities can be changed or turned off in `.l10n-agent.yml` under `rules:`, by rule ID or name. A misspelled rule there has no effect; `doctor` warns about it.

### Failing on new findings only

An app that already has findings can still use `lint` as a gate. Record what is there once, commit the file, and pass it to every run:

```bash
l10n-agent lint --print-baseline > l10n-baseline.json
l10n-agent lint --baseline l10n-baseline.json
```

Recorded findings, errors included, no longer appear in any output format and do not fail the run; the text and JSON summaries say how many were left out. `fix`, `translate` and `status` ignore the baseline, so you can work through the old findings at your own pace.

- A finding is recognized by its file, rule, and text or key, not by its line, so edits elsewhere in a file do not bring it back. Moving or renaming the file does.
- These count as new: one more copy of a recorded text in the same file (all copies are listed, since nothing tells which one is new), a recorded key that is missing, stale or waiting for review in one more locale, other format specifiers in a broken translation, a changed glossary term, and another source edit after a stale translation was recorded. Replacing one copy of a text with another in the same file does not.
- A catalog that cannot be parsed (L10N100) is always reported, and no baseline is printed while there is one. If you turned that rule off, `lint --baseline` stops with exit code 2 instead.
- When recorded findings are fixed, `lint` tells how many entries are outdated. Once it passes, print the baseline again to drop them, so that they fail if they come back. Printing it while `lint` fails would record the new findings too.
- `--print-baseline` checks the whole project and prints only the baseline, so it refuses options that would narrow the check or change the output or exit code. `lint` itself writes no file; `>` replaces whatever file you name, even when the command then fails, so keep the baseline in git. A missing, empty or damaged baseline stops `lint` with exit code 2.

## Translating with a local model

```yaml
translator:
  provider: ollama            # or: openai (LM Studio, llama.cpp server, vLLM), apple (on-device, macOS 26+)
  baseURL: http://localhost:11434
  model: qwen3                # any installed local model
  batchSize: 20
  maxRetries: 2
  timeoutSeconds: 600         # per HTTP request; no effect for provider apple
  allowRemote: false
  instructions:               # style guide for the model, by locale ("*" for all); not checked by lint
    de: "Use informal du. Say Konto/Konten, never Account."
```

- Strings are sent in batches with their key and comment as context, plus your glossary and `instructions`.
- Format specifiers are replaced by tokens (`⟦1⟧`, `⟦@files⟧`) before sending and restored afterwards. If the model reorders arguments, positional specifiers (`%2$lld … %1$@`) are written. Positional named substitutions such as `%2$#@COUNT@` are masked as `⟦@COUNT⟧` (distinct spellings of the same name get numbered tokens such as `⟦@COUNT#2⟧`) and restored with their original spelling, including the explicit index. Answers that drop, add or retype a placeholder are rejected and retried with feedback. Translations without letters (`110`, `❤️`, `→`, `%@`) are valid; only a copied `...` from the reply format is rejected (unless the source is itself an ellipsis), and values you set yourself never get that check.
- Plural keys get exactly the CLDR categories of the target language (`one/few/many/other` for Polish, `other` for Japanese, `one/two/few/many/other` for Maltese). A language missing from the built-in table is never guessed: its plural keys are reported until you list its categories under `pluralCategories`. `%#@name@` substitutions keep their `argNum` and `formatSpecifier`.
- Each request numbers its items 1…n, and retries go one item at a time. In a batch, a reply that uses an id outside 1…n (`0`, negative, huge, `01`) or has an answer without an id is discarded as a whole, because its numbering may be shifted. A one-item request (a retry, or batch size 1) accepts id 1 with one consistent answer, a single unlabeled or bare-text answer, or a lone other id (only `2`, or only `17`) answered consistently, since one item cannot be shifted. That off-numbered fallback applies only when the reply is one JSON object (prose before it and a code fence are ignored) with one answer source. A top-level array, an object cut out of a larger value or next to other JSON, a top-level answer next to a `translations` or `items` list, both lists, or list entries the parser skips turn it off, and the item fails. A valid id 1 is read as before, also next to an echoed list or top-level item. Any other id next to id 1 or conflicting answers also fail it. In either case an id answered twice with different text is treated as missing. Failed items are retried one at a time; items whose retries fail are reported as failed and the command exits non-zero. Answers that look shifted between items (different sources, identical translations) are retried individually.
- Machine translations (`needs_review`) whose placeholders are broken or whose value is wrapped in JSON/code fences (L10N113) are retranslated. Approved translations are never touched, not even single plural categories. They are listed under *approved skipped* when their source changed or their structure differs (for example plain text where the source is now plural).
- If Apple refuses a batch or exceeds its context window, or a local server returns HTTP 400, 413 or 422, `translate` tries each string separately even with `maxRetries: 0`. It reports each refused string with the reason and continues. After **three consecutive single-string refusals** across batches or languages, it asks the model to translate “OK”. An answer resets the count and lets later strings through. If the model refuses that test too, the run stops. A model that refuses everything receives at most six translation requests (up to two batches, three individual strings and one test). A model that answers only the test gets one extra request per three refusals until the plan ends. The test item and its answer stay out of reports, catalogs and fingerprints. Connection failures, timeouts, authentication failures and unavailable models stop it immediately, on the probe too. On a stop, the report counts and lists unattempted strings across all locales. Accepted translations are saved even if a retry fails, so rerunning skips them. Translation failures exit with code 3.
- Progress is written after each batch, so an interrupted run just continues where it stopped the next time.
- You can keep working in Xcode while `translate` runs. Before saving a batch it reads the catalogs again and changes only the strings it translated. A translation you edited, approved or cleared meanwhile is left as it is (with a warning), a key you removed or marked *Don't translate* is left alone, and a string whose source text changed is reported as failed so the next run translates the new text. The run stops without writing if a catalog was deleted or no longer parses (for example a merge conflict). Save in Xcode before the run writes: unsaved editor changes are not visible to it.
- **Apple's on-device model** (`provider: apple`): on macOS 26+ with Apple Intelligence turned on, `translator: { provider: apple }` is enough: no server, `baseURL` or `model`, and strings never leave the Mac (FoundationModels runs in-process). `batchSize` defaults to 8 because the model's context window is small (about 4K tokens); lower it if a run reports the context window was exceeded. Each request starts a fresh session. `timeoutSeconds` has no effect (the model runs in-process; FoundationModels has no request timeout). The model is much smaller than typical Ollama models and supports fewer languages: in our runs it sometimes left strings in English or missed plural forms, so review its output closely (everything is written as `needs_review`). Before translating, each target locale (and the source language) is checked with `SystemLanguageModel.supportsLocale`: a locale it does not support (for example Swahili) is skipped with a warning naming it (reported before any request, so it appears even when another locale aborts the run), its strings are listed as failed, and its catalog values and fingerprints are left exactly as they were (approved values included), while supported locales still translate. `--dry-run` and `doctor` list the locales a real run would skip. `init` picks it when no local Ollama model is installed, and `doctor` reports why it is unavailable (Mac not eligible, Apple Intelligence turned off, model still downloading, or macOS older than 26).
- **Local only by default.** Non-localhost endpoints and Ollama `:cloud` models are refused. Remote use needs both `allowRemote: true` in the config **and** `L10N_AGENT_ALLOW_REMOTE=1` in your environment, so a cloned repository cannot send your strings elsewhere on its own. For OpenAI-compatible servers that need a key, set `L10N_AGENT_API_KEY`.
- Small models work for checking the pipeline: the test runs used `translategemma` (4B) and `qwen3.8:27b`. A 4B model may fail to return plural forms. Those keys are reported as failed and left untouched, so you can rerun with a larger model or translate them in Xcode.

## Xcode integration

Add a **Run Script** build phase to the app target to see findings inline in Xcode:

```bash
if command -v l10n-agent >/dev/null; then
  l10n-agent lint --format xcode --path "$SRCROOT" || true
fi
```

With *User Script Sandboxing* enabled (`ENABLE_USER_SCRIPT_SANDBOXING = YES`, the default for new projects) the script cannot read your sources; disable it for this target or run the lint as a pre-commit hook or CI step instead. Remove `|| true` to fail the build on findings (`--fail-on error` to fail on errors only).

When passing changed paths to `lint --files` or `fix --files`, use `git diff --name-only --diff-filter=d` to omit deleted files. Skip the command if the list is empty. The CLI reports skipped paths on standard error for JSON output. With `fix`, IDs must match lint findings for the selected files and rules. Findings that `fix` cannot handle are ignored. A saved `--plan` already defines the selection and cannot be combined with `--files` or `--ids`.

As a gate (pre-commit hook or CI), run both: `lint` fails on unlocalized text and missing, stale or broken translations, and `status --fail-under 100` fails when a catalog is not fully translated:

```bash
l10n-agent lint && l10n-agent status --fail-under 100
```

If the project still has old findings, gate on new ones with [`lint --baseline`](#failing-on-new-findings-only).

For CI, upload SARIF to GitHub code scanning:

```bash
l10n-agent lint --format sarif > l10n.sarif
```

## Coding agents

### MCP server

```bash
claude mcp add --scope project l10n-agent -- l10n-agent mcp
```

or in `.mcp.json`:

```json
{ "mcpServers": { "l10n-agent": { "command": "l10n-agent", "args": ["mcp"] } } }
```

Tools: `l10n_lint`, `l10n_status`, `l10n_plan_fixes`, `l10n_apply_fixes`, `l10n_translate`, `l10n_set_translations`, `l10n_add_keys` (also `shouldTranslate: false` for *Don't translate* keys), `l10n_accept`, `l10n_migrate_strings`, `l10n_remove_keys` (unused keys only; there is no force over MCP), `l10n_rename_key`. Arguments that do not match the schema a tool declares are refused before anything runs: undeclared or misspelled names (also inside list items, such as `keys[0].should_translate`), missing or wrongly typed values, unknown `scope` values, and an explicit `null`, also for `arguments` as a whole (omit it instead). Unknown rules and an empty `rules` list are refused too. `l10n_lint` `paths` and `l10n_plan_fixes` `paths`/`finding_ids` validate like the CLI `--files`/`--ids`: every nonexistent path and every unknown finding ID is refused, naming it. Fields inside a fix plan are checked by `l10n_apply_fixes` itself.

An agent can lint, plan fixes, rename keys or improve comments in the plan, and apply it. It can then run the local translator or supply its own translations. Its translations are validated for placeholder parity, accepted only for target locales, and written as `needs_review`. All paths are confined to the project root, including through symlinks.

`l10n_accept` takes the same optional scope as the CLI, with paths relative to the server's project root:

```json
{"catalog":"pangi-apple/pangi/Localizable.xcstrings","keys":["color.name.blue"],"locales":["de"]}
```

Catalog, key and locale selectors intersect; omitting `catalog` keeps the project-wide default. An explicit `null` for any selector is refused instead of being read as omission, and for `catalog` the same project-relative path rules apply (no absolute paths or `..` components).

### Claude Code skill

Copy `skills/apple-l10n` to `~/.claude/skills/` (or `.claude/skills/` in your app repo). The skill tells Claude when and how to run the lint → fix → translate loop and how to write new UI code with localized keys from the start.

## Configuration

`.l10n-agent.yml` (all keys optional; unknown keys are an error; `Package.swift` manifests are never scanned):

```yaml
sourceLanguage: en
locales: [de, ja, pl]               # default: the Xcode project's knownRegions; a repeated locale counts once
catalog: App/Localizable.xcstrings  # where new keys go (default: nearest Localizable.xcstrings)
catalogRoutes:                      # only for layouts the tool cannot infer (e.g. Sources/X + Resources/X)
  - { files: "Sources/Shared/**", catalog: "Resources/Shared/Localizable.xcstrings" }
codeStyle: auto                     # auto | symbols | literal
semanticKeys: true
keys:
  style: dotted.camel               # dotted.camel | dotted.lower | dotted.snake; only the first segment must start with a letter
  minDepth: 2
  maxDepth: 4
  scopes: []                        # allowed first segments
  forbiddenPrefixes: ["tmp.", "debug.", "test."]
  dynamicPrefixes: ["onboarding.step"]   # keys code builds at runtime; never reported unused
include: []                         # globs; default everything
exclude: ["**/Tests/**"]
rules: { L10N105: off }
glossary:
  "Acme Cloud": { de: "Acme Cloud", ja: "Acme Cloud" }
  account: { de: [Konto, Konten] }  # several accepted forms
pluralCategories: { xx: [one, few, other] }   # only for languages missing from the built-in CLDR table
userFacing:
  functions: [{ name: PrimaryButton, labels: ["_"] }]
  properties: [headlineCopy]
translator: { provider: ollama, model: qwen3, instructions: { de: "Use informal du." } }
```

## Adoption guides

**App with a String Catalog already.** Run `init`, then `lint`. Existing translations are adopted as they are (fingerprints are recorded so future source edits are detected). Use `fix` to move English-text keys to semantic keys; existing translations move with them. To gate CI before all findings are fixed, [record them in a baseline](#failing-on-new-findings-only).

**App with legacy `Localizable.strings`.** Run `l10n-agent migrate` to preview, then `l10n-agent migrate --apply --remove-legacy`. Every `<locale>.lproj/<Table>.strings` group becomes `<Table>.xcstrings` next to the `.lproj` folders:

- values are kept and other languages become `translated`; comments come from the comment directly above an entry, else the `comment:` of the `NSLocalizedString`/`String(localized:)` call in the target's code, else the comment heading its group of entries, else the section comment it is under (file titles and copyright headers are ignored)
- `.stringsdict` plural rules become plural variations, or substitutions with the right `argNum`, including variables used only inside another variable's text (`%d files in %#@folders@`); when one language of a key needs a substitution, all of them use it. Every specifier keeps reading the argument Foundation gives it: `%#@photos@ by %@` becomes `%#@photos@ by %2$@`, because a catalog's `%#@photos@` does not consume an argument. A table with a rule a catalog cannot express (a variable that counts different arguments in different places, refers to itself or has no rule, an invalid argument position, a declared value type that names one (`1$d`), a bare `%` that reads an argument as in `100% discount`, a specifier merged with a following joiner or accent next to other arguments, or a `*` width without explicit positions after a variable) is reported as failed and left alone
- semantic keys become manual keys (Xcode never marks them stale), and fingerprints are recorded
- each file's parse is cross-checked against Foundation's own reader, and every value is verified in the catalog before anything is written
- an existing catalog keeps its own values; conflicts are listed
- storyboard and XIB strings are left to Xcode

Projects with synchronized folders pick up the new catalogs automatically; otherwise `migrate` tells you which project references to replace. Then follow the steps above. Xcode's own *Migrate to String Catalog* works too.

**App without localization.** Add languages under *Project > Info > Localizations*. Run `l10n-agent fix --apply`: it creates `Localizable.xcstrings` next to your sources if none exists (make sure the file is a member of your app target), adds keys and rewrites the code. Then run `translate`.

**Writing new UI code.** Add keys first (`l10n_add_keys` for agents, or in Xcode's catalog editor) and reference them through generated symbols: `Text(.onboardingWelcomeTitle)`, `String(localized: .settingsSaveButton)`. `lint` catches anything that slips through.

## Breaking changes in this release

- **`lint` fails on warnings by default.** `--fail-on` now defaults to `warning` (it was `error`). Unlocalized text and missing or stale translations make `lint` exit 1, so a CI step or build phase that ran `l10n-agent lint` without `|| true` starts failing. Pass `--fail-on error` for the old behavior, or `--fail-on off` to only report.
- Fixes for text found only by an argument label or a variable name, and for `NSError` `userInfo` messages, are now `needsReview`, so `fix --apply` skips them unless you add `--include-review` or confirm them in the plan.

## Upgrading from 0.3 (TypeScript, iOS + Android)

Version 0.4 is a rewrite in Swift that targets Apple platforms only. The `l10n/` canonical JSON store, `sync`, Android `strings.xml` support, `rollback`, `repair`, `import` and Codex CLI translation are gone. If you used `.xcstrings`, your catalog already holds your translations; run `l10n-agent init` and delete the `l10n/` folder once you have checked the catalog. Translations marked `reviewed: true` in the old JSON files correspond to state `translated` in the catalog.

## Development

```bash
scripts/check.sh           # format, project rules, secret scan, warnings-as-errors build and all tests
scripts/format.sh          # apply swift-format (.swift-format) in place
scripts/install-hooks.sh   # pre-commit: secret scan + format; pre-push: check.sh for main and release/*
```

The tests include checks against `xcstringstool` and an iOS type-check when Xcode is installed. `SourceContractTests` uses SwiftSyntax to check target imports, common stdout and direct file write calls, and `FoundationModels` imports under `#if canImport(FoundationModels)`.

Tests never call a live model; the translator is replaced by a scripted fake. Do not commit credentials, `.env*` files, private keys or recorded model output.
