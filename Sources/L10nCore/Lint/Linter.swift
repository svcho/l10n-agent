import Foundation

public struct LintOptions: Sendable {
    /// Restrict to these rule IDs or names. `nil` runs every enabled rule; an empty set or an unknown name is refused.
    public var rules: Set<String>?
    /// Restrict code scanning to these paths (relative to the project root).
    public var files: [String]?
    public var code: Bool
    public var catalogs: Bool

    public init(rules: Set<String>? = nil, files: [String]? = nil, code: Bool = true, catalogs: Bool = true) {
        self.rules = rules
        self.files = files
        self.code = code
        self.catalogs = catalogs
    }
}

/// Inline suppressions: `// l10n-agent:ignore [L10N001,…]` on the line or the line above,
/// and `// l10n-agent:disable-file [L10N001,…]` anywhere in the file.
struct Suppressions {
    private var lines: [Int: Set<String>] = [:]
    private var file: Set<String>?

    init(source: String) {
        for (offset, line) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            guard let range = line.range(of: "l10n-agent:") else { continue }
            let directive = line[range.upperBound...]
            let parts = directive.split(whereSeparator: { $0 == " " || $0 == "," || $0 == "\t" }).map(String.init)
            guard let command = parts.first else { continue }
            let rules = Set(parts.dropFirst().filter { $0.hasPrefix("L10N") || Rules.info($0) != nil }.map { Rules.info($0)?.id ?? $0 })
            let lineNumber = offset + 1
            switch command {
            case "ignore":
                let standalone = line.trimmingCharacters(in: .whitespaces).hasPrefix("//")
                let target = standalone ? lineNumber + 1 : lineNumber
                lines[target, default: []].formUnion(rules.isEmpty ? ["*"] : rules)
            case "disable-file":
                file = (file ?? []).union(rules.isEmpty ? ["*"] : rules)
            default:
                continue
            }
        }
    }

    func suppresses(rule: String, line: Int) -> Bool {
        if let file, file.contains("*") || file.contains(rule) { return true }
        guard let rules = lines[line] else { return false }
        return rules.contains("*") || rules.contains(rule)
    }
}

/// Catalog keys a source file can resolve, per table, from the catalogs of its own target.
struct FileKeys {
    var keys: [String: Set<ByteKey>] = [:]
    /// Keys marked "Don't translate" (`shouldTranslate: false`).
    var doNotTranslate: [String: Set<ByteKey>] = [:]
    /// Keys marked Don't translate or with text of their own in any catalog, for calls whose
    /// table or bundle is computed.
    var settledAnywhere: Set<ByteKey> = []
    var hasOwnText: [String: Set<ByteKey>] = [:]

    func contains(_ key: String, table: String?) -> Bool {
        keys[table ?? "Localizable"]?.contains(ByteKey(key)) ?? false
    }
}

public struct Linter {
    public let project: Project
    /// Declarations and references across all project files.
    public let index: ProjectIndex
    private let modules = ModuleResolver()

    public init(project: Project) {
        self.init(project: project, index: ProjectIndex.build(project: project))
    }

    public init(project: Project, index: ProjectIndex) {
        self.project = project
        self.index = index
    }

    var scanner: SwiftScanner {
        var scanner = SwiftScanner(userFacing: project.config.userFacing, index: index)
        scanner.module = { [project, modules] in modules.module(of: project.root.appendingPathComponent($0), table: $1, project: project) }
        return scanner
    }

    func severity(_ rule: RuleInfo) -> Severity {
        project.config.rules[rule.id] ?? project.config.rules[rule.name]
            ?? (rule.id == Rules.textAsKey.id && !project.config.semanticKeys ? .off : rule.id == Rules.keyStyle.id && !project.config.semanticKeys ? .off : rule.defaultSeverity)
    }

    func enabled(_ rule: RuleInfo, _ options: LintOptions) -> Bool {
        if let selected = options.rules, !selected.contains(rule.id), !selected.contains(rule.name) { return false }
        return severity(rule) != .off
    }

    public func run(_ options: LintOptions = LintOptions()) throws -> LintReport {
        try collect(options).report
    }

    /// Leaves out the findings the baseline lists.
    public func run(_ options: LintOptions = LintOptions(), baseline: LintBaseline) throws -> LintReport {
        let (report, unreadable) = try collect(options)
        // A baseline says nothing about a catalog that cannot be parsed, so a project that turned
        // L10N100 off must not pass with one.
        let rule = Rules.catalogParse
        let isSelected = options.rules.map { $0.contains(rule.id) || $0.contains(rule.name) } ?? true
        if !unreadable.isEmpty, isSelected, severity(rule) == .off {
            throw L10nError.config("the baseline cannot be used until these catalogs can be parsed: \(unreadable.joined(separator: ", "))")
        }
        let complete = options.rules == nil && options.files == nil && options.code && options.catalogs && unreadable.isEmpty
        return baseline.filter(report, complete: complete)
    }

    /// All findings, and the catalogs that could not be parsed (also when L10N100 is off).
    func collect(_ options: LintOptions) throws -> (report: LintReport, unreadable: [String]) {
        if let rules = options.rules { try Rules.validate(selection: rules) }
        if !options.code, let files = options.files { _ = try selectedSwiftFiles(files) }
        var diagnostics: [Diagnostic] = []
        var summary = LintSummary()
        var unreadable: [String] = []

        var catalogs: [StringCatalog] = []
        for url in project.catalogURLs {
            do {
                catalogs.append(try StringCatalog.load(url))
            } catch let error as L10nError {
                unreadable.append(project.relativePath(url))
                if enabled(Rules.catalogParse, options) {
                    diagnostics.append(
                        Diagnostic(rule: Rules.catalogParse, severity: severity(Rules.catalogParse), message: error.description, file: project.relativePath(url), line: 1))
                }
            }
        }
        summary.catalogs = project.catalogURLs.count

        if options.code {
            let (codeDiagnostics, scanned) = try lintCode(catalogs: catalogs, options: options)
            diagnostics += codeDiagnostics
            summary.swiftFiles = scanned
        }
        if options.catalogs {
            diagnostics += try lintCatalogs(catalogs, options: options)
        }

        diagnostics.sort { lhs, rhs in
            if lhs.file != rhs.file { return lhs.file.utf8.lexicographicallyPrecedes(rhs.file.utf8) }
            if (lhs.line ?? 0) != (rhs.line ?? 0) { return (lhs.line ?? 0) < (rhs.line ?? 0) }
            if (lhs.column ?? 0) != (rhs.column ?? 0) { return (lhs.column ?? 0) < (rhs.column ?? 0) }
            return lhs.rule < rhs.rule
        }
        summary.count(diagnostics)
        return (LintReport(diagnostics: diagnostics, summary: summary), unreadable)
    }

    // MARK: Code

    /// Scans Swift files and returns the string sites, honoring file filters and suppressions.
    public func scanSites(files: [String]? = nil) throws -> [StringSite] {
        let scanner = self.scanner
        var sites: [StringSite] = []
        for url in try selectedSwiftFiles(files) {
            let source = try String(contentsOf: url, encoding: .utf8)
            sites += scanner.scan(source: source, path: project.relativePath(url))
        }
        return sites
    }

    func selectedSwiftFiles(_ files: [String]?) throws -> [URL] {
        try project.selectSwiftFiles(files).files
    }

    func lintCode(catalogs: [StringCatalog], options: LintOptions) throws -> ([Diagnostic], Int) {
        let scanner = self.scanner
        var diagnostics: [Diagnostic] = []
        let files = try selectedSwiftFiles(options.files)
        let catalogIndex = CatalogKeyIndex(catalogs)
        var scanned = 0

        for url in files {
            let source = try String(contentsOf: url, encoding: .utf8)
            let relative = project.relativePath(url)
            if !SwiftScanner.isSkipped(path: relative, source: source) { scanned += 1 }
            let suppressions = Suppressions(source: source)
            let sites = scanner.scan(source: source, path: relative)
            let keys = fileKeys(for: url, sites: sites, catalogs: catalogIndex)
            for site in sites {
                for diagnostic in codeDiagnostics(for: site, keys: keys, options: options)
                where !suppressions.suppresses(rule: diagnostic.rule, line: site.line) {
                    diagnostics.append(diagnostic)
                }
            }
        }
        return (diagnostics, scanned)
    }

    /// Byte-exact key sets of loaded catalogs, by catalog URL.
    struct CatalogKeyIndex {
        var keys: [URL: Set<ByteKey>] = [:]
        var doNotTranslate: [URL: Set<ByteKey>] = [:]
        /// Keys whose source value has text.
        var hasOwnText: [URL: Set<ByteKey>] = [:]

        init(_ catalogs: [StringCatalog]) {
            for catalog in catalogs {
                let url = catalog.url.standardizedFileURL
                guard keys[url] == nil else { continue }
                keys[url] = Set(catalog.keys.map(ByteKey.init))
                // A key without letters (`404`) may still stand for text.
                hasOwnText[url] = Set(catalog.entries.filter { $0.entry.localization(catalog.sourceLanguage)?.hasTranslatableText() == true }.map { ByteKey($0.key) })
                doNotTranslate[url] = Set(catalog.entries.filter { !$0.entry.shouldTranslate }.map { ByteKey($0.key) })
            }
        }
    }

    /// Keys this file can resolve, per table, from the catalogs of its own target.
    func fileKeys(for url: URL, sites: [StringSite], catalogs: CatalogKeyIndex) -> FileKeys {
        var result = FileKeys()
        for table in Set(sites.map { $0.table ?? "Localizable" }).union(["Localizable"]) {
            let urls = project.catalogURLs(forTable: table, file: url).map(\.standardizedFileURL)
            result.keys[table] = urls.reduce(into: Set<ByteKey>()) { $0.formUnion(catalogs.keys[$1] ?? []) }
            result.hasOwnText[table] = urls.reduce(into: Set<ByteKey>()) { $0.formUnion(catalogs.hasOwnText[$1] ?? []) }
            result.doNotTranslate[table] = urls.reduce(into: Set<ByteKey>()) { $0.formUnion(catalogs.doNotTranslate[$1] ?? []) }
        }
        if sites.contains(where: { $0.kind == .nonText && !$0.fixable }) {
            for keys in [catalogs.hasOwnText, catalogs.doNotTranslate].flatMap(\.values) { result.settledAnywhere.formUnion(keys) }
        }
        return result
    }

    /// `com.example.queue`, `settings.title`: dotted identifiers are not prose.
    static func looksLikeIdentifier(_ text: String) -> Bool {
        text.wholeMatch(of: /[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)+/) != nil
    }

    func codeDiagnostics(for site: StringSite, keys: FileKeys, options: LintOptions) -> [Diagnostic] {
        var result: [Diagnostic] = []
        func add(_ rule: RuleInfo, _ message: String, fixable: Bool) {
            guard enabled(rule, options) else { return }
            var diagnostic = Diagnostic(
                rule: rule, severity: severity(rule), message: message, file: site.file, line: site.line, column: site.column, key: site.key, fixable: fixable,
                identity: site.displayText)
            // These are about the entry a table lacks, the others about the text itself.
            let isAboutEntry = rule == Rules.missingKey || rule == Rules.nonTextLiteral
            diagnostic.subject = isAboutEntry ? BaselineSubject(key: site.key, text: "table \(site.table ?? "Localizable")") : BaselineSubject(text: site.unambiguousText)
            result.append(diagnostic)
        }
        let quoted = "\"\(Self.abbreviate(site.displayText))\""

        switch site.kind {
        case .unlocalized:
            // Only semantic keys (`settings.title`) count: English text that Xcode extracted
            // as a key elsewhere (`Text("Cancel")`) is still plain text here.
            if !site.hasInterpolation, KeyPolicy.looksSemantic(site.staticText), keys.contains(site.staticText, table: site.table) {
                // An existing key: a heuristic match is most likely a parameter that localizes
                // it (`errorAlert(title: "content.error.title")`). At a known UI API the raw key
                // would be shown, but rewriting it into a defaultValue would be wrong too.
                // NSError messages are heuristic only because they may never be shown; a raw
                // key there is still shown as is whenever they are.
                if !site.heuristic || site.api.hasPrefix("userInfo[") {
                    add(Rules.unlocalized, "\(quoted) is a catalog key but \(site.api) shows it as is; wrap it in String(localized:)", fixable: false)
                }
            } else if !site.hasInterpolation, Self.looksLikeIdentifier(site.staticText) {
                break
            } else {
                add(Rules.unlocalized, "\(quoted) is shown to users via \(site.api) but is not localized", fixable: site.fixable)
            }
        case .nonText:
            // `String(localized: "404", defaultValue: "Page not found")` has text of its own, wherever it is.
            if let key = site.key, !site.hasDefaultValue, !index.hasDefaultValue(key) {
                let table = site.table ?? "Localizable"
                // Which catalog the call reads is not known.
                let isSettled = !site.fixable && keys.settledAnywhere.contains(ByteKey(key))
                if !isSettled, keys.hasOwnText[table]?.contains(ByteKey(key)) != true, !(keys.doNotTranslate[table]?.contains(ByteKey(key)) ?? false) {
                    add(
                        Rules.nonTextLiteral,
                        "\(quoted) has no text to translate but \(site.api) extracts it as a key; mark it Don't translate\(site.fixable ? " (fix)" : " in its catalog") or use Text(verbatim:)",
                        fixable: site.fixable)
                }
            }
        case .localizedText:
            add(Rules.textAsKey, "\(quoted) is localized with its English text as key (\(site.api)); use a semantic key", fixable: site.fixable)
        case .localizedKey:
            if let key = site.key, !site.hasDefaultValue {
                let table = site.table ?? "Localizable"
                if !keys.contains(key, table: table) {
                    add(Rules.missingKey, "Key \"\(key)\" is not defined in \(table).xcstrings", fixable: false)
                }
            }
        case .concatenation:
            add(Rules.concatenation, "\(quoted) is built with + for \(site.api); use one localized string with interpolation", fixable: site.fixable)
        case .formatString:
            add(Rules.concatenation, "\(quoted) uses String(format:); use String(localized:) with interpolation", fixable: false)
        }

        if site.kind != .localizedKey, site.kind != .nonText, let plural = Self.pluralHint(site.segments) {
            add(Rules.pluralCandidate, "\"\(plural)\" interpolates a count into text; add a plural variation in the catalog", fixable: false)
        }
        return result
    }

    static func pluralHint(_ segments: [LiteralSegment]) -> String? {
        for (index, segment) in segments.enumerated() {
            guard case .expression(let expression) = segment,
                PlaceholderGuess.guess(expression).specifier == "%lld",
                index + 1 < segments.count, case .text(let next) = segments[index + 1]
            else { continue }
            let word = next.drop(while: { $0 == " " }).prefix(while: \.isLetter)
            if next.first == " ", word.count > 2, word.hasSuffix("s") {
                return "\\(\(expression))\(next.prefix(word.count + 1))"
            }
        }
        return nil
    }

    static func abbreviate(_ text: String) -> String {
        let flattened = text.replacingOccurrences(of: "\n", with: "\\n")
        return flattened.count > 60 ? String(flattened.prefix(57)) + "..." : flattened
    }

    // MARK: Catalogs

    func lintCatalogs(_ catalogs: [StringCatalog], options: LintOptions) throws -> [Diagnostic] {
        var diagnostics: [Diagnostic] = []
        let fingerprints = try FingerprintStore.load(root: project.root)
        let targetLocales = project.targetLocales(catalogs: catalogs)
        let projectSource = project.sourceLanguage

        for catalog in catalogs {
            let file = project.relativePath(catalog.url)
            let lines = Self.keyLines(catalog: catalog)
            let source = catalog.sourceLanguage
            // A baseline takes a finding with another message for a new one, unless `subject` says what
            // to compare instead: where the message lists locales (compared one by one) or only gives advice.
            // `values` holds what the message shows ambiguously or not at all.
            func add(_ rule: RuleInfo, _ message: String, key: String?, locales: [String]? = nil, fixable: Bool = false, subject: String? = nil, values: [String?] = []) {
                guard enabled(rule, options) else { return }
                var diagnostic = Diagnostic(
                    rule: rule, severity: severity(rule), message: message, file: file, line: key.flatMap { lines[$0] } ?? 1, column: key == nil ? nil : 5, key: key,
                    locales: locales, fixable: fixable, identity: locales?.joined(separator: ",") ?? "")
                diagnostic.subject = BaselineSubject(key: key, text: subject ?? message, values: values)
                diagnostics.append(diagnostic)
            }

            if source != projectSource {
                add(
                    Rules.sourceLanguageMismatch, "Catalog sourceLanguage is \"\(source)\" but the project source language is \"\(projectSource)\"", key: nil,
                    values: [source, projectSource])
            }

            var manualKeys: [String] = []
            // Info.plist and App Shortcuts tables are referenced by the build, not by Swift code.
            let checksReferences = !catalog.isBuildTable
            let references = checksReferences ? self.references(for: catalog) : ProjectIndex.References()
            for (key, entry) in catalog.entries {
                if entry.isManual { manualKeys.append(key) }
                if entry.isStale {
                    if checksReferences {
                        add(Rules.unusedKey, "Key \"\(key)\" is no longer referenced in code (extractionState: stale)", key: key, subject: "unused")
                    }
                    continue
                }
                if entry.isManual, checksReferences, !isReferenced(key, in: references) {
                    add(
                        Rules.unusedKey,
                        "Key \"\(key)\" is not referenced by any Swift file that uses this catalog; remove it (l10n-agent keys remove), or list its prefix under keys.dynamicPrefixes if code builds it at runtime",
                        key: key, subject: "unused")
                }
                if entry.isManual, project.config.semanticKeys {
                    let violations = project.config.keys.violations(for: key)
                    if !violations.isEmpty {
                        add(Rules.keyStyle, "Key \"\(key)\" \(violations.joined(separator: "; "))", key: key, values: project.config.keys.violatedNames(for: key))
                    }
                }
                guard entry.shouldTranslate else { continue }
                let sourceNode = entry.sourceNode(key: key, sourceLanguage: source)
                guard sourceNode.hasTranslatableText(fallback: key) else { continue }

                if entry.comment?.trimmingCharacters(in: .whitespaces).isEmpty ?? true {
                    add(Rules.missingComment, "Key \"\(key)\" has no comment for translators", key: key, subject: "no comment")
                }
                if sourceNode.variations.isEmpty, sourceNode.substitutions.isEmpty, let hint = Self.catalogPluralHint(sourceNode.stringUnit?.value ?? key) {
                    add(
                        Rules.catalogPluralCandidate, "Key \"\(key)\" counts something (\"\(hint)\"); add a plural variation (Vary by Plural) instead of one text for every count",
                        key: key)
                }

                let currentFingerprint = FingerprintStore.sourceFingerprint(sourceNode)
                var missing: [String] = []
                var review: [String] = []
                var stale: [String] = []
                var identical: [String] = []

                for locale in targetLocales {
                    guard let target = entry.localization(locale) else {
                        missing.append(locale)
                        continue
                    }
                    let leaves = target.leaves
                    if !TranslationEngine.isComplete(target, source: sourceNode, locale: locale, overrides: project.config.pluralCategories) {
                        missing.append(locale)
                    }
                    let populatedLeaves = leaves.filter { !$0.unit.isMissing }
                    if populatedLeaves.contains(where: { $0.unit.state == StringUnit.State.needsReview }) {
                        review.append(locale)
                    }
                    if !populatedLeaves.isEmpty,
                        let recorded = fingerprints.fingerprint(catalog: file, key: key, locale: locale),
                        recorded != currentFingerprint
                    {
                        stale.append(locale)
                    }
                    for (name, substitution) in target.substitutions.sorted(by: { $0.key < $1.key }) {
                        guard let expected = sourceNode.substitutions[name] else { continue }
                        if substitution.argNum != expected.argNum || substitution.formatSpecifier != expected.formatSpecifier {
                            add(
                                Rules.formatMismatch,
                                "Translation \(locale) of \"\(key)\": substitution %#@\(name)@ uses argument \(substitution.argNum.map(String.init) ?? "?") (\(substitution.formatSpecifier ?? "?")) but the source uses \(expected.argNum.map(String.init) ?? "?") (\(expected.formatSpecifier ?? "?"))",
                                key: key, locales: [locale],
                                values: [
                                    name, substitution.argNum.map(String.init), substitution.formatSpecifier, expected.argNum.map(String.init), expected.formatSpecifier,
                                ])
                        }
                    }
                    for leaf in populatedLeaves {
                        guard let match = FormatParity.sourceLeaf(for: leaf.path, in: sourceNode) else { continue }
                        let allowsOmission = match.isPluralCase && leaf.path.last != "other"
                        if let problem = FormatParity.problem(source: match.leaf.value, target: leaf.unit.value, allowsOmission: allowsOmission) {
                            let place = leaf.label.isEmpty ? "" : " (\(leaf.label))"
                            // The message names only the first problem; the specifiers of both texts decide about the others.
                            let used = [leaf.unit.value, match.leaf.value].flatMap { text -> [String?] in
                                [nil] + FormatSpecifier.tokens(in: text).filter { $0.kind != .percentLiteral }.map(\.text)
                            }
                            add(
                                Rules.formatMismatch, "Translation \(locale)\(place) of \"\(key)\": \(problem)", key: key, locales: [locale],
                                values: leaf.path + [nil, allowsOmission ? "may omit arguments" : nil] + used)
                        }
                        if let problem = FormatParity.wrapperProblem(source: match.leaf.value, target: leaf.unit.value) {
                            let place = leaf.label.isEmpty ? "" : " (\(leaf.label))"
                            add(
                                Rules.malformedTranslation, "Translation \(locale)\(place) of \"\(key)\" \(problem); users would see it verbatim", key: key, locales: [locale],
                                values: leaf.path)
                        }
                        if leaf.unit.value == match.leaf.value, leaf.unit.value.contains(" "), leaf.unit.value.contains(where: \.isLetter) {
                            if !identical.contains(locale) { identical.append(locale) }
                        }
                    }
                    for (term, translations) in project.config.glossary.sorted(by: { $0.key < $1.key }) {
                        guard let required = translations[locale] else { continue }
                        // Every populated variation whose source uses the term must use the required translation.
                        let violating = populatedLeaves.filter { leaf in
                            guard let match = FormatParity.sourceLeaf(for: leaf.path, in: sourceNode),
                                match.leaf.value.range(of: term, options: .caseInsensitive) != nil
                            else { return false }
                            return !required.isUsed(in: leaf.unit.value)
                        }
                        if !violating.isEmpty {
                            let place = violating.map(\.label).filter { !$0.isEmpty }
                            let scope = place.isEmpty ? "" : " (\(place.joined(separator: ", ")))"
                            add(
                                Rules.glossary, "Translation \(locale) of \"\(key)\"\(scope) should use \(required.display) for \"\(term)\"", key: key, locales: [locale],
                                values: [term, nil] + required.forms.sorted() + violating.flatMap { leaf -> [String?] in [nil] + leaf.path })
                        }
                    }
                }

                if !missing.isEmpty {
                    add(
                        Rules.missingTranslation, "Key \"\(key)\" is missing translations for \(missing.joined(separator: ", "))", key: key, locales: missing, fixable: true,
                        subject: "missing")
                }
                if !review.isEmpty {
                    add(Rules.needsReview, "Key \"\(key)\" needs review in \(review.joined(separator: ", "))", key: key, locales: review, subject: "needs review")
                }
                if !stale.isEmpty {
                    // What the fingerprint covers, but as separate values: joined, two sources can read the same.
                    let leaves = sourceNode.leaves
                    let texts = leaves.flatMap { leaf -> [String?] in leaf.path + [nil, leaf.unit.value] }
                    let substitutions = sourceNode.substitutions.sorted { $0.key < $1.key }.flatMap { name, substitution -> [String?] in
                        [name, substitution.argNum.map(String.init), substitution.formatSpecifier]
                    }
                    add(
                        Rules.staleTranslation, "Source of \"\(key)\" changed since it was translated to \(stale.joined(separator: ", "))", key: key, locales: stale, fixable: true,
                        subject: "source changed", values: [String(leaves.count)] + texts + substitutions)
                }
                if !identical.isEmpty {
                    add(
                        Rules.untranslatedCopy, "Translation of \"\(key)\" is identical to the source in \(identical.joined(separator: ", "))", key: key, locales: identical,
                        subject: "identical")
                }
            }

            // Symbol checks only apply where Xcode actually generates symbols for this catalog.
            if project.usesSymbols(for: catalog.url) {
                for key in manualKeys where SymbolNaming.symbol(for: key) == .reserved {
                    add(Rules.symbolCollision, "Key \"\(key)\" is too close to a Swift keyword to generate a symbol", key: key)
                }
                for group in SymbolNaming.collisions(among: manualKeys) {
                    let name = SymbolNaming.bareName(for: group[0]) ?? ""
                    for key in group {
                        add(Rules.symbolCollision, "Keys \(group.map { "\"\($0)\"" }.joined(separator: ", ")) all generate the symbol .\(name)", key: key, values: group)
                    }
                }
            }
        }
        return diagnostics
    }

    /// Whether any Swift file of the project uses `key`: as a complete literal, as the
    /// generated symbol, as an interpolated literal (`"\(count) attempts"`) or under its prefix
    /// (`"settings.\(name)"`), or
    /// under a configured dynamic prefix.
    func isReferenced(_ key: String, in references: ProjectIndex.References) -> Bool {
        if references.literals.contains(ByteKey(key)) { return true }
        if let symbol = SymbolNaming.bareName(for: key), references.identifiers.contains(symbol) { return true }
        if project.config.keys.dynamicPrefixes.contains(where: { key.hasBytePrefix($0) }) { return true }
        return references.prefixKeys.contains { SwiftScanner.mayBuild(key, prefix: $0.string) } || references.shapes.contains(SwiftScanner.keyShape(key))
    }

    /// References from the Swift files that resolve this catalog for its table (its own
    /// target). A file whose catalog is ambiguous counts for every candidate. Files in Swift
    /// packages, and files that see no catalog at all, count for every catalog: shared code
    /// often holds keys that the app looks up in its own bundle (`NSLocalizedString(color.name)`).
    func references(for catalog: StringCatalog) -> ProjectIndex.References {
        var result = ProjectIndex.References()
        for file in referenceFiles(for: catalog) {
            guard let refs = index.files[file.standardizedFileURL.path] else { continue }
            result.literals.formUnion(refs.literals)
            result.prefixKeys.formUnion(refs.prefixKeys)
            result.shapes.formUnion(refs.shapes)
            result.identifiers.formUnion(refs.identifiers)
        }
        return result
    }

    /// The files whose literals count as uses of this catalog's keys (see `references(for:)`).
    func referenceFiles(for catalog: StringCatalog) -> [URL] {
        let url = catalog.url.standardizedFileURL
        return project.swiftFiles.filter { file in
            let candidates = project.servingCatalogURLs(forTable: catalog.tableName, file: file).map(\.standardizedFileURL)
            return candidates.contains(url) || project.catalogURLs(forTable: catalog.tableName, file: file).isEmpty || modules.isUnderPackage(file, project: project)
        }
    }

    /// `"%lld item(s)"`, `"%d accounts"`: a counted noun without plural variation.
    static func catalogPluralHint(_ value: String) -> String? {
        let tokens = FormatSpecifier.tokens(in: value)
        let counts = tokens.filter {
            if case .argument(_, let type) = $0.kind { return type == .integer || type == .unsigned }
            return false
        }
        guard !counts.isEmpty else { return nil }
        if let match = value.firstMatch(of: /\w+\((s|es|en|n|e)\)/) { return String(match.0) }
        for token in counts {
            let rest = value[token.range.upperBound...]
            guard rest.first == " " else { continue }
            let word = rest.dropFirst().prefix(while: \.isLetter)
            if word.count > 2, word.hasSuffix("s"), !["ss", "us", "is", "os"].contains(where: { word.hasSuffix($0) }) {
                return String(value[token.range.lowerBound..<word.endIndex])
            }
        }
        return nil
    }

    /// Line of each key in the catalog file (Xcode formatting: `    "key" : {`).
    static func keyLines(catalog: StringCatalog) -> [String: Int] {
        guard let text = try? String(contentsOf: catalog.url, encoding: .utf8) else { return [:] }
        var result: [String: Int] = [:]
        var lineNumber = 1
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("    \""), !line.hasPrefix("     "), let end = line.range(of: "\" : ") {
                let encoded = line[line.index(line.startIndex, offsetBy: 4)..<end.upperBound].dropLast(3)
                if let value = try? JSONParser.parse(String(encoded)), let key = value.stringValue {
                    result[key] = lineNumber
                }
            }
            lineNumber += 1
        }
        return result
    }
}

extension Project {
    package struct FileSelection {
        let files: [URL]
        let paths: [(given: String, relative: String)]

        /// Only the CLI needs a count. Stop checking a folder once a scannable file matches.
        package func skippedPaths(in project: Project) throws -> [String] {
            var remaining = Set(paths.map(\.relative))
            for url in files {
                if remaining.isEmpty { break }
                let relative = project.relativePath(url)
                let matches = remaining.filter { $0 == "." || $0 == relative || relative.hasPrefix($0 + "/") }
                guard !matches.isEmpty else { continue }
                let source = try SourceText.read(url)
                if !SwiftScanner.isSkipped(path: relative, source: source.text) {
                    remaining.subtract(matches)
                }
            }
            return paths.filter { remaining.contains($0.relative) }.map(\.given)
        }
    }

    package func selectSwiftFiles(_ paths: [String]?) throws -> FileSelection {
        let scannable = swiftFiles.filter { !isTestSource($0) }
        guard let paths, !paths.isEmpty else { return FileSelection(files: scannable, paths: []) }

        var missing: [String] = []
        let requested = try paths.map { path in
            let url = try PathUtil.resolveInside(path, root: root)
            if path.isEmpty || !FileManager.default.fileExists(atPath: url.path) { missing.append(path) }
            return (given: path, relative: relativePath(url))
        }
        guard missing.isEmpty else {
            throw L10nError.invalidArgument("Path(s) not found: \(missing.map { "\"\($0)\"" }.joined(separator: ", "))")
        }
        let wanted = Set(requested.map(\.relative))
        let files = scannable.filter { url in
            let file = relativePath(url)
            return wanted.contains(".") || wanted.contains(file) || wanted.contains { file.hasPrefix($0 + "/") }
        }
        return FileSelection(files: files, paths: requested)
    }
}
