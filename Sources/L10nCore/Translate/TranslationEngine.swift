import Foundation

public struct TranslateOptions: Sendable {
    public var locales: [String]?
    public var keys: [String]?
    public var catalogs: [String]?
    public var dryRun: Bool
    public var batchSize: Int?

    public init(locales: [String]? = nil, keys: [String]? = nil, catalogs: [String]? = nil, dryRun: Bool = false, batchSize: Int? = nil) {
        self.locales = locales
        self.keys = keys
        self.catalogs = catalogs
        self.dryRun = dryRun
        self.batchSize = batchSize
    }
}

/// One translatable piece of a key for one locale: a plain string unit, or a full set
/// of plural forms (top-level, per device, or inside a `%#@name@` substitution).
public struct TranslationUnit: Codable, Equatable, Sendable {
    public var id: String
    public var catalog: String
    public var key: String
    public var locale: String
    public var path: [String]
    public var source: String?
    public var sourceForms: [String: String]?
    public var categories: [String]?
    public var comment: String?
    /// `missing`, `stale` or `invalid` (machine translation with broken format specifiers or an L10N113 wrapper).
    public var reason: String

    public var isPlural: Bool { sourceForms != nil }
}

public struct TranslationIssue: Codable, Equatable, Sendable {
    public var catalog: String
    public var key: String
    public var locale: String
    public var reason: String
}

public struct TranslateReport: Codable, Equatable, Sendable {
    public var model: String?
    public var dryRun: Bool
    public var planned: Int
    public var translated: Int
    public var perLocale: [String: Int]
    public var failed: [TranslationIssue]
    /// Approved (`translated`) translations that need a human (source changed, or the
    /// structure differs). Never overwritten; review them in Xcode.
    public var approvedSkipped: [TranslationIssue]
    public var warnings: [String]
    public var units: [TranslationUnit]?
    public var aborted: String?
}

/// A translation supplied directly (for example by a coding agent over MCP).
public struct ProvidedTranslation: Codable, Equatable, Sendable {
    public var catalog: String?
    public var key: String
    public var locale: String
    /// For plain strings.
    public var value: String?
    /// For plural keys: CLDR category → text.
    public var forms: [String: String]?

    public init(catalog: String? = nil, key: String, locale: String, value: String? = nil, forms: [String: String]? = nil) {
        self.catalog = catalog
        self.key = key
        self.locale = locale
        self.value = value
        self.forms = forms
    }

    /// From `set-translation` options: either a value or `category=text` forms.
    public static func fromOptions(key: String, locale: String, value: String?, forms: [String], catalog: String?) throws -> ProvidedTranslation {
        var parsed: [String: String] = [:]
        for entry in forms {
            guard let separator = entry.firstIndex(of: "="), separator != entry.startIndex else {
                throw L10nError.config("--form must be category=text, got \(entry)")
            }
            parsed[String(entry[..<separator])] = String(entry[entry.index(after: separator)...])
        }
        guard (value == nil) != parsed.isEmpty else { throw L10nError.config("pass either --value or --form") }
        return ProvidedTranslation(catalog: catalog, key: key, locale: locale, value: value, forms: parsed.isEmpty ? nil : parsed)
    }
}

public final class TranslationEngine: @unchecked Sendable {
    /// Why a real run with this translator would stop (for `--dry-run`), or nil when it would start.
    public static func refusal(_ config: TranslatorConfig, modelOverride: String? = nil) async -> String? {
        do {
            _ = try await ChatModelFactory.make(config, modelOverride: modelOverride)
            return nil
        } catch {
            return "a real run would stop: \(error)"
        }
    }

    /// Warnings for `--dry-run`: why a real run would stop, or which planned target locales
    /// the translator does not support (a real run skips them and writes nothing for them).
    public static func dryRunWarnings(_ config: TranslatorConfig, modelOverride: String? = nil, sourceLanguage: String, locales: [String]) async -> [String] {
        let model: ChatModel
        do {
            model = try await ChatModelFactory.make(config, modelOverride: modelOverride)
        } catch {
            return ["a real run would stop: \(error)"]
        }
        return Set(locales).sorted().compactMap { locale in
            model.unsupportedLanguageReason(source: sourceLanguage, target: locale).map {
                "\(LanguageNames.displayName(locale)) (\(locale)): a real run would skip it and write nothing for it. \($0)"
            }
        }
    }

    public let project: Project
    public var progress: (@Sendable (String) -> Void)?

    public init(project: Project, progress: (@Sendable (String) -> Void)? = nil) {
        self.project = project
        self.progress = progress
    }

    // MARK: Planning

    struct Loaded {
        var catalogs: [String: StringCatalog]
        var order: [String]
        var fingerprints: FingerprintStore
        var locales: [String]
        /// Locales the translator cannot handle: their catalog values and fingerprints are
        /// never changed (no baseline adoption, no pruning, no writes).
        var untouchedLocales: Set<String> = []
        /// Where each file really was after the last save, by path. A file or folder that became
        /// a symlink since then would send the next save into another catalog or project.
        private var locations: [String: String] = [:]

        init(catalogs: [String: StringCatalog], order: [String], fingerprints: FingerprintStore, locales: [String]) {
            self.catalogs = catalogs
            self.order = order
            self.fingerprints = fingerprints
            self.locales = locales
        }

        private var currentLocations: [String: String] {
            let urls = catalogs.values.map(\.url) + [fingerprints.url]
            return Dictionary(urls.map { ($0.path, $0.resolvingSymlinksInPath().path) }, uniquingKeysWith: { first, _ in first })
        }

        mutating func recordLocations() { locations = currentLocations }

        func checkLocations() throws {
            for (path, location) in currentLocations.sorted(by: { $0.key < $1.key }) where locations[path] != location {
                throw L10nError.config("\(path) points to another place than before the request")
            }
        }
    }

    func load(_ options: TranslateOptions, validatingTranslation: Bool = false) throws -> Loaded {
        let paths = project.catalogURLs.map(project.relativePath)
        let names = paths + project.catalogURLs.map(\.lastPathComponent)
        if let unknown = options.catalogs?.first(where: { !names.contains($0) }) {
            throw L10nError.invalidArgument("\"\(unknown)\" is not a String Catalog of this project; it has \(paths.isEmpty ? "none" : paths.joined(separator: ", "))")
        }
        var catalogs: [String: StringCatalog] = [:]
        var order: [String] = []
        var allCatalogs: [StringCatalog] = []
        for url in project.catalogURLs {
            let catalog = try StringCatalog.load(url)
            allCatalogs.append(catalog)
            let path = project.relativePath(url)
            if let filter = options.catalogs, !filter.contains(path), !filter.contains(url.lastPathComponent) { continue }
            catalogs[path] = catalog
            order.append(path)
        }
        // Target locales come from the whole project, even when only some catalogs are processed.
        let allLocales = project.targetLocales(catalogs: allCatalogs)
        if validatingTranslation {
            if let locale = options.locales?.first(where: { !allLocales.contains($0) }) {
                let reason = locale == project.sourceLanguage ? "is the source language, not a target locale" : "is not a target locale"
                let targets = allLocales.isEmpty ? "none" : allLocales.joined(separator: ", ")
                throw L10nError.invalidArgument(
                    "\"\(locale)\" \(reason). Target locales: \(targets). Add a language under locales: in \(L10nConfig.fileName) or in the Xcode project's languages.")
            }
            // Check membership by exact bytes before planning filters out completed entries.
            if let key = options.keys?.first(where: { key in !catalogs.values.contains { $0.contains(key) } }) {
                throw L10nError.invalidArgument("\"\(key)\" is not a key in any selected catalog")
            }
        }
        // Repeated locales (`--locale sw sw`, or a config that lists one twice) count once.
        var seen: Set<String> = []
        let locales = (options.locales.map { requested in requested.filter { $0 != project.sourceLanguage } } ?? allLocales)
            .filter { seen.insert($0).inserted }
        return Loaded(catalogs: catalogs, order: order, fingerprints: try FingerprintStore.load(root: project.root), locales: locales)
    }

    func plan(_ loaded: inout Loaded, options: TranslateOptions, adoptBaselines: Bool) -> (
        units: [TranslationUnit], staleApproved: [TranslationIssue], unsupported: [TranslationIssue]
    ) {
        var units: [TranslationUnit] = []
        var staleApproved: [TranslationIssue] = []
        var unsupported: [TranslationIssue] = []
        let keyFilter = options.keys.map { Set($0.map(ByteKey.init)) }

        for path in loaded.order {
            guard let catalog = loaded.catalogs[path] else { continue }
            for (key, entry) in catalog.entries {
                if let keyFilter, !keyFilter.contains(ByteKey(key)) { continue }
                guard entry.shouldTranslate, !entry.isStale else { continue }
                let sourceNode = entry.sourceNode(key: key, sourceLanguage: catalog.sourceLanguage)
                // Like lint and status: a key is planned only when some source value has words; once it
                // qualifies, its placeholder-only cases (a "%lld" device case) are planned too.
                guard sourceNode.hasTranslatableText() else { continue }
                let fingerprint = FingerprintStore.sourceFingerprint(sourceNode)
                let shapes = Self.unitShapes(sourceNode, path: [])

                for locale in loaded.locales {
                    let target = entry.localization(locale)
                    let recorded = loaded.fingerprints.fingerprint(catalog: path, key: key, locale: locale)
                    let isStale = recorded != nil && recorded != fingerprint
                    var complete = true
                    var approvedNotes: Set<String> = []
                    let knownCategories = PluralRules.categories(for: locale, overrides: project.config.pluralCategories)
                    let categories = knownCategories ?? ["other"]
                    let leaves = target?.leaves ?? []

                    for shape in shapes {
                        if let forms = shape.forms {
                            // Never guess plural rules: unknown languages are reported, whatever the target holds.
                            if knownCategories == nil {
                                unsupported.append(
                                    TranslationIssue(
                                        catalog: path, key: key, locale: locale,
                                        reason: "plural categories for \(locale) are unknown; add them under pluralCategories in \(L10nConfig.fileName)"))
                                complete = false
                                continue
                            }
                            // A plain approved translation where the source is plural: leave it to a human.
                            if leaves.contains(where: { $0.path == shape.path && $0.unit.isApproved }) {
                                approvedNotes.insert("the approved translation has no plural variations; add them in Xcode")
                                complete = false
                                continue
                            }
                            let byCategory = Dictionary(Self.pluralLeaves(leaves, shape: shape).map { ($0.path.last ?? "", $0) }, uniquingKeysWith: { first, _ in first })
                            let allPresent = categories.allSatisfy { byCategory[$0].map { !$0.unit.isMissing } ?? false }
                            var needed: [String] = []
                            var reason = "missing"
                            for category in categories {
                                guard let leaf = byCategory[category], !leaf.unit.isMissing else {
                                    needed.append(category)
                                    continue
                                }
                                if leaf.unit.isApproved {
                                    if isStale { approvedNotes.insert("source changed after this translation was approved; review it in Xcode, then run `l10n-agent accept`") }
                                    continue
                                }
                                let reference = forms[category] ?? forms["other"] ?? ""
                                if FormatParity.problem(source: reference, target: leaf.unit.value, allowsOmission: category != "other") != nil
                                    || FormatParity.wrapperProblem(source: reference, target: leaf.unit.value) != nil
                                {
                                    needed.append(category)
                                    if allPresent { reason = "invalid" }
                                } else if isStale {
                                    needed.append(category)
                                    if allPresent, reason == "missing" { reason = "stale" }
                                }
                            }
                            guard !needed.isEmpty else { continue }
                            complete = false
                            units.append(
                                TranslationUnit(
                                    id: String(units.count + 1), catalog: path, key: key, locale: locale, path: shape.path,
                                    source: nil, sourceForms: forms, categories: needed, comment: entry.comment, reason: reason
                                ))
                            continue
                        }

                        // Plain string unit. A language may vary it by plural/device on its own
                        // (Xcode "Vary by Plural" per language): never machine-translate those,
                        // and only flag them when incomplete or when the source changed.
                        if let target, let varied = Self.languageVariationsComplete(target, at: shape.path, categories: knownCategories) {
                            if !varied {
                                approvedNotes.insert("the translation varies by plural/device but some cases are empty; finish them in Xcode")
                                complete = false
                            } else if isStale {
                                approvedNotes.insert("source changed after this translation was approved; review it in Xcode, then run `l10n-agent accept`")
                                complete = false
                            }
                            continue
                        }
                        let leaf = leaves.first { $0.path == shape.path }
                        let reason: String
                        if leaf == nil || leaf!.unit.isMissing {
                            reason = "missing"
                        } else if leaf!.unit.isApproved {
                            if isStale {
                                approvedNotes.insert("source changed after this translation was approved; review it in Xcode, then run `l10n-agent accept`")
                                complete = false
                            }
                            continue
                        } else if Self.hasInvalidMachineTranslation([leaf!], source: sourceNode) {
                            reason = "invalid"
                        } else if isStale {
                            reason = "stale"
                        } else {
                            continue
                        }
                        complete = false
                        units.append(
                            TranslationUnit(
                                id: String(units.count + 1), catalog: path, key: key, locale: locale, path: shape.path,
                                source: shape.source, sourceForms: nil, categories: nil, comment: entry.comment, reason: reason
                            ))
                    }
                    for note in approvedNotes.sorted() {
                        staleApproved.append(TranslationIssue(catalog: path, key: key, locale: locale, reason: note))
                    }
                    if adoptBaselines, complete, !isStale, recorded == nil, target != nil, !loaded.untouchedLocales.contains(locale) {
                        // Existing translations made before the tool tracked them: adopt the current source.
                        loaded.fingerprints.set(catalog: path, key: key, locale: locale, fingerprint: fingerprint)
                    }
                }
            }
        }
        return (units, staleApproved, unsupported)
    }

    struct UnitShape {
        var path: [String]
        var source: String?
        var forms: [String: String]?
    }

    static func unitShapes(_ node: LocalizationNode, path: [String]) -> [UnitShape] {
        let variations = node.variations
        if let plural = variations["plural"] {
            let forms = plural.compactMapValues { $0.stringUnit?.value }
            return forms.isEmpty ? [] : [UnitShape(path: path, source: nil, forms: forms)]
        }
        var shapes: [UnitShape] = []
        if let device = variations["device"] {
            // Device cases may share the localization's root substitutions, collected below.
            shapes = device.keys.sorted().flatMap { name in
                unitShapes(device[name]!, path: path + ["variations", "device", name])
            }
        } else if let unit = node.stringUnit {
            shapes.append(UnitShape(path: path, source: unit.value, forms: nil))
        }
        for (name, substitution) in node.substitutions.sorted(by: { $0.key < $1.key }) {
            if let plural = substitution.variations["plural"] {
                let forms = plural.compactMapValues { $0.stringUnit?.value }
                if !forms.isEmpty {
                    shapes.append(UnitShape(path: path + ["substitutions", name], source: nil, forms: forms))
                }
            }
        }
        return shapes
    }

    /// A `needs_review` (machine) translation whose format specifiers do not match the
    /// source or whose value is wrapped in JSON or a Markdown code fence (L10N113).
    /// Approved translations are left alone and only reported by lint.
    static func hasInvalidMachineTranslation(_ leaves: [LocalizationNode.Leaf], source: LocalizationNode) -> Bool {
        leaves.contains { leaf in
            guard !leaf.unit.isApproved, let match = FormatParity.sourceLeaf(for: leaf.path, in: source) else { return false }
            return FormatParity.problem(source: match.leaf.value, target: leaf.unit.value, allowsOmission: match.isPluralCase && leaf.path.last != "other") != nil
                || FormatParity.wrapperProblem(source: match.leaf.value, target: leaf.unit.value) != nil
        }
    }

    /// The direct plural cases of a plural shape among a translation's leaves.
    static func pluralLeaves(_ leaves: [LocalizationNode.Leaf], shape: UnitShape) -> [LocalizationNode.Leaf] {
        let prefix = shape.path + ["variations", "plural"]
        return leaves.filter { $0.path.count == prefix.count + 1 && Array($0.path.prefix(prefix.count)) == prefix }
    }

    /// A translation is complete when every leaf has a value and plural keys have all
    /// CLDR categories of the locale.
    /// Plural keys of languages with unknown categories (no CLDR entry, no override) are
    /// never considered complete.
    public static func isComplete(_ target: LocalizationNode?, source: LocalizationNode, locale: String, overrides: [String: [String]] = [:]) -> Bool {
        guard let target else { return false }
        let leaves = target.leaves
        if leaves.isEmpty || leaves.contains(where: \.unit.isMissing) { return false }
        let categories = PluralRules.categories(for: locale, overrides: overrides)
        return unitShapes(source, path: []).allSatisfy { shape in
            if shape.forms != nil {
                guard let categories else { return false }
                return hasAllCategories(pluralLeaves(leaves, shape: shape), categories: categories)
            }
            // Plain shapes, including each device variation, must exist at their own path, or the
            // language varies the string itself (Xcode's per-language "Vary by Plural/Device").
            return leaves.contains { $0.path == shape.path }
                || languageVariationsComplete(target, at: shape.path, categories: categories) == true
        }
    }

    /// For a translation that adds its own variations where the source is plain: `nil` when
    /// there are none, otherwise whether every case is filled (plural: every CLDR category).
    static func languageVariationsComplete(_ target: LocalizationNode, at path: [String], categories: [String]?) -> Bool? {
        guard let object = path.isEmpty ? target.raw : target.value(at: path)?.objectValue else { return nil }
        let variations = LocalizationNode(raw: object).variations
        guard !variations.isEmpty else { return nil }
        for (kind, cases) in variations {
            if kind == "plural" {
                guard let categories, categories.allSatisfy({ cases[$0] != nil }) else { return false }
            }
            for node in cases.values {
                let leaves = node.leaves
                if leaves.isEmpty || leaves.contains(where: \.unit.isMissing) { return false }
            }
        }
        return true
    }

    static func hasAllCategories(_ leaves: [LocalizationNode.Leaf], categories: [String]) -> Bool {
        let present = Set(leaves.compactMap(\.path.last))
        return categories.allSatisfy(present.contains)
    }

    // MARK: Running

    public func run(_ options: TranslateOptions, model: ChatModel?) async throws -> TranslateReport {
        try await run(options, dryRunModel: model) { model }
    }

    package func runConfigured(_ options: TranslateOptions, modelOverride: String? = nil) async throws -> TranslateReport {
        try await run(options, dryRunModel: nil) {
            try await ChatModelFactory.make(self.project.config.translator, modelOverride: modelOverride)
        }
    }

    private func run(_ options: TranslateOptions, dryRunModel: ChatModel?, makeModel: () async throws -> ChatModel?) async throws -> TranslateReport {
        if options.dryRun {
            var loaded = try load(options, validatingTranslation: true)
            let planned = plan(&loaded, options: options, adoptBaselines: false)
            return TranslateReport(
                model: dryRunModel?.name, dryRun: true, planned: planned.units.count, translated: 0, perLocale: [:], failed: planned.unsupported,
                approvedSkipped: planned.staleApproved,
                warnings: [], units: planned.units, aborted: nil)
        }
        // Discovery can send HTTP requests and taking the lock creates a file. Reject bad
        // selectors first, then reload and revalidate under the lock in case catalogs changed.
        if options.locales != nil || options.keys != nil || options.catalogs != nil {
            _ = try load(options, validatingTranslation: true)
        }
        guard let model = try await makeModel() else { throw L10nError.translator("No translation model configured") }
        return try await ProjectLock.withLock(root: project.root) {
            try await self.runLocked(options, model: model)
        }
    }

    private func runLocked(_ options: TranslateOptions, model: ChatModel) async throws -> TranslateReport {
        var loaded = try load(options, validatingTranslation: true)
        // Resolved before planning: an unsupported locale gets no request, no catalog write and
        // no fingerprint change (not even baseline adoption for approved values), and is
        // reported before any request can abort the run.
        let unsupportedLocales = Dictionary(
            uniqueKeysWithValues: loaded.locales.compactMap { locale in
                model.unsupportedLanguageReason(source: project.sourceLanguage, target: locale).map { (locale, $0) }
            })
        loaded.untouchedLocales = Set(unsupportedLocales.keys)
        let planned = plan(&loaded, options: options, adoptBaselines: true)
        var report = TranslateReport(
            model: model.name, dryRun: false, planned: planned.units.count, translated: 0, perLocale: [:], failed: planned.unsupported, approvedSkipped: planned.staleApproved,
            warnings: [], units: nil, aborted: nil)
        for (locale, reason) in unsupportedLocales.sorted(by: { $0.key < $1.key }) {
            let units = planned.units.filter { $0.locale == locale }
            report.warnings.append("\(LanguageNames.displayName(locale)) (\(locale)): skipped \(units.count) string(s); nothing was written for it. \(reason)")
            progress?("Skipping \(LanguageNames.displayName(locale)) (\(locale)): \(units.count) string(s); \(model.name) does not support it")
            for unit in units {
                report.failed.append(
                    TranslationIssue(
                        catalog: unit.catalog, key: unit.key, locale: unit.locale,
                        reason: "\(LanguageNames.displayName(locale)) (\(locale)) is not supported by \(model.name); nothing was written"))
            }
        }
        try saveTouched(&loaded, catalogs: [])

        let batchSize = max(1, options.batchSize ?? project.config.translator.batchSize)
        let translatable = planned.units.filter { unsupportedLocales[$0.locale] == nil }
        let byLocale = Dictionary(grouping: translatable, by: \.locale)
        // Units still outstanding per key and locale; a fingerprint is recorded once all succeed.
        var outstanding = Dictionary(grouping: translatable, by: { GroupKey($0.catalog, $0.key, $0.locale) }).mapValues { Set($0.map(\.id)) }
        // Keys with approved translations that still need a human keep their old fingerprint.
        var failedGroups: Set<GroupKey> = Set((planned.staleApproved + planned.unsupported).map { GroupKey($0.catalog, $0.key, $0.locale) })
        // What each planned key and locale looked like, to notice edits made while the model works.
        var baselines: [GroupKey: Baseline] = [:]
        for unit in translatable {
            let group = GroupKey(unit.catalog, unit.key, unit.locale)
            if baselines[group] == nil { baselines[group] = Baseline(unit, in: loaded) }
        }
        var done = 0

        var consecutiveContentErrors = 0
        let ordered = byLocale.keys.sorted().flatMap { byLocale[$0]! }
        func abort(_ reason: String, remaining: [TranslationUnit]) {
            report.aborted = "\(reason) (\(remaining.count) string(s) not attempted)"
            for unit in remaining {
                report.failed.append(TranslationIssue(catalog: unit.catalog, key: unit.key, locale: unit.locale, reason: "not attempted: \(reason)"))
            }
        }

        outer: for locale in byLocale.keys.sorted() {
            for batch in Self.batches(byLocale[locale]!, size: batchSize) {
                progress?("Translating \(LanguageNames.displayName(locale)) (\(locale)): \(done + 1)-\(done + batch.count) of \(translatable.count)")
                let outcome = await translate(batch, locale: locale, model: model, consecutiveContentErrors: &consecutiveContentErrors)
                done += batch.count
                do {
                    // Xcode does not take the project lock: continue from what is on disk now, so
                    // edits saved while the model was working are never written over.
                    try reload(&loaded)
                } catch {
                    for unit in batch.dropLast(outcome.unattempted.count) {
                        report.failed.append(TranslationIssue(catalog: unit.catalog, key: unit.key, locale: unit.locale, reason: "could not reload the project"))
                    }
                    abort("\(error)", remaining: outcome.unattempted + ordered.dropFirst(done))
                    break outer
                }
                report.warnings += outcome.warnings
                var touched: Set<String> = []
                // Outside edits come first, whatever the model answered: they are reported and kept.
                var edited: Set<String> = []
                for unit in batch.dropLast(outcome.unattempted.count) {
                    let group = GroupKey(unit.catalog, unit.key, unit.locale)
                    guard let baseline = baselines[group] else { continue }
                    guard let edit = baseline.outsideEdit(of: unit, in: loaded) else { continue }
                    edited.insert(unit.id)
                    failedGroups.insert(group)
                    switch edit {
                    case .notTranslatable:
                        report.warnings.append("\(unit.key) [\(locale)]: removed or no longer translatable since the run started; nothing was written")
                    case .target:
                        report.warnings.append("\(unit.key) [\(locale)]: its translation was edited or cleared during the run and was left as it is now")
                    case .source:
                        report.failed.append(
                            TranslationIssue(
                                catalog: unit.catalog, key: unit.key, locale: locale,
                                reason: "its source text changed during the run, so nothing was written; run translate again"))
                    }
                }
                for (unit, problem) in outcome.failures where !edited.contains(unit.id) {
                    report.failed.append(TranslationIssue(catalog: unit.catalog, key: unit.key, locale: unit.locale, reason: problem))
                    failedGroups.insert(GroupKey(unit.catalog, unit.key, unit.locale))
                }
                for (unit, result) in outcome.results where !edited.contains(unit.id) {
                    let group = GroupKey(unit.catalog, unit.key, unit.locale)
                    guard var baseline = baselines[group] else { continue }
                    write(result, for: unit, into: &loaded)
                    touched.insert(unit.catalog)
                    report.translated += 1
                    report.perLocale[locale, default: 0] += 1
                    outstanding[group]?.remove(unit.id)
                    let complete = outstanding[group]?.isEmpty == true && !failedGroups.contains(group)
                    let recorded = loaded.fingerprints.fingerprint(catalog: unit.catalog, key: unit.key, locale: locale)
                    // A part of a key without a fingerprint is recorded right away: the rest may fail,
                    // and the source may change before the next run. An existing fingerprint is replaced
                    // only once the key is complete, and never when someone else changed it meanwhile.
                    if recorded == baseline.fingerprint, complete || recorded == nil {
                        loaded.fingerprints.set(catalog: unit.catalog, key: unit.key, locale: locale, fingerprint: baseline.source)
                    }
                    baseline.recordWrite(of: unit, in: loaded)
                    baselines[group] = baseline
                }
                // What is missing on disk right now may be back in a moment (an undo, a branch
                // switch); its fingerprint is what marks it as stale then. The next run prunes.
                try saveTouched(&loaded, catalogs: touched, prune: false)
                if let fatalError = outcome.fatalError {
                    abort(fatalError, remaining: outcome.unattempted + ordered.dropFirst(done))
                    break outer
                }
            }
        }
        return report
    }

    /// Replaces the loaded catalogs and fingerprints with what is on disk. Everything is read
    /// before anything is replaced; a file that is gone or malformed (for example a merge
    /// conflict) throws, so the run stops instead of writing over it. That includes the
    /// fingerprints: starting over with an empty file would forget which translations are stale.
    func reload(_ loaded: inout Loaded) throws {
        var catalogs: [String: StringCatalog] = [:]
        for (path, catalog) in loaded.catalogs.sorted(by: { $0.key < $1.key }) {
            // The path may have become a symlink since discovery.
            _ = try PathUtil.resolveInside(path, root: project.root)
            guard FileManager.default.fileExists(atPath: catalog.url.path) else {
                throw L10nError.notFound("\(path) was removed during the run")
            }
            catalogs[path] = try StringCatalog.load(catalog.url)
        }
        let store = loaded.fingerprints.url
        guard FileManager.default.fileExists(atPath: store.path) else {
            throw L10nError.notFound("\(store.path) was removed during the run; restore it from git, or run translate again to start over")
        }
        try loaded.checkLocations()
        let fingerprints = try FingerprintStore.load(root: project.root)
        loaded.catalogs = catalogs
        loaded.fingerprints = fingerprints
    }

    /// The source and translation of a key in one locale as this run last saw or wrote them.
    struct Baseline {
        enum Edit {
            case notTranslatable
            case target
            case source
        }

        /// Fingerprint of the source text the model was given.
        let source: String
        private let sourceLanguage: String
        private var target: Data?
        /// The fingerprint recorded for the translation.
        private(set) var fingerprint: String?

        init?(_ unit: TranslationUnit, in loaded: Loaded) {
            guard let catalog = loaded.catalogs[unit.catalog], let entry = catalog.entry(unit.key), entry.shouldTranslate, !entry.isStale else { return nil }
            source = FingerprintStore.sourceFingerprint(entry.sourceNode(key: unit.key, sourceLanguage: catalog.sourceLanguage))
            sourceLanguage = catalog.sourceLanguage
            target = Self.content(of: entry, locale: unit.locale)
            fingerprint = loaded.fingerprints.fingerprint(catalog: unit.catalog, key: unit.key, locale: unit.locale)
        }

        mutating func recordWrite(of unit: TranslationUnit, in loaded: Loaded) {
            target = loaded.catalogs[unit.catalog]?.entry(unit.key).flatMap { Self.content(of: $0, locale: unit.locale) }
            let recorded = loaded.fingerprints.fingerprint(catalog: unit.catalog, key: unit.key, locale: unit.locale)
            // Someone else's fingerprint stays unknown, so later parts do not replace it either.
            if recorded == source { fingerprint = recorded }
        }

        /// What someone else changed about the unit's key and locale since this baseline.
        func outsideEdit(of unit: TranslationUnit, in loaded: Loaded) -> Edit? {
            guard let current = Baseline(unit, in: loaded) else { return .notTranslatable }
            guard current.source == source, current.sourceLanguage == sourceLanguage else { return .source }
            return current.target == target ? nil : .target
        }

        /// Xcode's serialization, which ignores member order and compares exact bytes; nil for
        /// no translation and for the empty plain placeholder Xcode may add. Reads the raw JSON:
        /// the typed accessors show a malformed value (`"de" : "Text"`) as no translation.
        private static func content(of entry: CatalogEntry, locale: String) -> Data? {
            guard let localizations = entry.raw["localizations"] else { return nil }
            guard localizations.objectValue != nil else { return XcodeJSONWriter.data(localizations) }
            guard let node = localizations[locale] else { return nil }
            let placeholder = JSONValue.object(JSONObject(["state": .string(StringUnit.State.new), "value": .string("")]))
            let blanks = [JSONValue.object(JSONObject()), .object(JSONObject(["stringUnit": placeholder]))].map { XcodeJSONWriter.data($0) }
            let data = XcodeJSONWriter.data(node)
            return blanks.contains(data) ? nil : data
        }
    }

    /// Writes touched catalogs and the fingerprint store as one unit: if any write fails,
    /// everything written in this call is restored, so translations never land without
    /// their fingerprints (which would make the next run retranslate them). `prune` drops the
    /// fingerprints of translations that no longer exist.
    func saveTouched(_ loaded: inout Loaded, catalogs: Set<String>, prune: Bool = true) throws {
        let untouched = loaded.untouchedLocales
        for (path, catalog) in loaded.catalogs where prune {
            loaded.fingerprints.prune(catalog: path) { key, locale in
                untouched.contains(locale) || catalog.entry(key)?.localization(locale) != nil
            }
        }
        try FileTransaction.run { transaction in
            for path in catalogs.sorted() {
                guard let catalog = loaded.catalogs[path] else { continue }
                try transaction.write(catalog.serialized(), to: catalog.url)
            }
            try transaction.write(loaded.fingerprints.serialized(), to: loaded.fingerprints.url)
        }
        loaded.recordLocations()
    }

    static func batches(_ units: [TranslationUnit], size: Int) -> [[TranslationUnit]] {
        var batches: [[TranslationUnit]] = []
        var current: [TranslationUnit] = []
        var characters = 0
        for unit in units {
            let length = (unit.source?.count ?? 0) + (unit.sourceForms?.values.reduce(0) { $0 + $1.count } ?? 0) + (unit.comment?.count ?? 0)
            if !current.isEmpty, current.count >= size || characters + length > 6000 {
                batches.append(current)
                current = []
                characters = 0
            }
            current.append(unit)
            characters += length
        }
        if !current.isEmpty { batches.append(current) }
        return batches
    }

    /// Catalog + byte-exact key + locale.
    struct GroupKey: Hashable {
        let catalog: String
        let key: ByteKey
        let locale: String

        init(_ catalog: String, _ key: String, _ locale: String) {
            self.catalog = catalog
            self.key = ByteKey(key)
            self.locale = locale
        }
    }

    // MARK: Model round trips

    enum UnitResult: Equatable {
        case text(String)
        case forms([String: String])
    }

    struct BatchOutcome {
        var results: [(TranslationUnit, UnitResult)] = []
        var failures: [(TranslationUnit, String)] = []
        var warnings: [String] = []
        /// A fatal (transport, auth, configuration) error that stopped the batch. Accepted
        /// results are still written; `unattempted` lists units never sent to the model.
        var fatalError: String?
        var unattempted: [TranslationUnit] = []
    }

    /// Count consecutive single-item refusals across batches and locales.
    static let maxConsecutiveContentErrors = 3

    /// Only used to build a request. Never add this item to the plan or process its reply.
    static let probeUnit = TranslationUnit(
        id: "probe", catalog: "", key: "probe", locale: "", path: [],
        source: "OK", sourceForms: nil, categories: nil, comment: nil, reason: "probe")

    func translate(_ batch: [TranslationUnit], locale: String, model: ChatModel, consecutiveContentErrors: inout Int) async -> BatchOutcome {
        var outcome = BatchOutcome()
        var pending = batch
        var feedback: [String: String] = [:]
        let maxAttempts = project.config.translator.maxRetries + 1
        // A rejected batch is retried in order. Only its unsent suffix is unattempted.
        var attempted = 0
        func stop(_ message: String) -> BatchOutcome {
            var outcome = outcome
            outcome.fatalError = message
            let resolved = Set(outcome.results.map { $0.0.id } + outcome.failures.map { $0.0.id })
            for unit in batch.prefix(attempted) where !resolved.contains(unit.id) {
                outcome.failures.append((unit, feedback[unit.id] ?? "run stopped"))
            }
            outcome.unattempted = Array(batch.dropFirst(attempted))
            return outcome
        }

        for attempt in 1...maxAttempts {
            guard !pending.isEmpty else { break }
            let isLastAttempt = attempt == maxAttempts
            // The first attempt sends the whole batch; retries send one item per request so
            // a confused model cannot mix up items again.
            var groups = attempt == 1 ? [pending] : pending.reversed().map { [$0] }
            var stillPending: [TranslationUnit] = []
            while let group = groups.popLast() {
                if attempt == 1 { attempted += group.count }
                let response: String
                do {
                    response = try await model.complete(system: systemPrompt(locale: locale), user: userPrompt(group, feedback: feedback))
                    consecutiveContentErrors = 0
                } catch let refusal as TranslatorContentError {
                    if group.count > 1 {
                        // Isolation is part of the first attempt, even with zero validation retries.
                        attempted = 0
                        groups = group.reversed().map { [$0] }
                    } else {
                        consecutiveContentErrors += 1
                        outcome.failures.append((group[0], refusal.message))
                        if consecutiveContentErrors >= Self.maxConsecutiveContentErrors {
                            // Check whether the model also refuses a short, neutral string.
                            do {
                                _ = try await model.complete(
                                    system: systemPrompt(locale: locale), user: userPrompt([Self.probeUnit], feedback: [:]))
                                consecutiveContentErrors = 0
                            } catch is TranslatorContentError {
                                return stop("the translator refused \(consecutiveContentErrors) single-item requests in a row and the harmless probe too")
                            } catch {
                                return stop("\(error)")
                            }
                        }
                    }
                    continue
                } catch {
                    return stop("\(error)")
                }
                if ProcessInfo.processInfo.environment["L10N_AGENT_DEBUG"] != nil {
                    progress?("model reply (attempt \(attempt), \(group.count) item(s)):\n\(response)")
                }
                let reply = Self.parseReply(response, expecting: group)
                let parsed = reply.results
                var accepted: [(TranslationUnit, UnitResult)] = []
                for (index, unit) in group.enumerated() {
                    guard let raw = parsed[String(index + 1)] else {
                        feedback[unit.id] = reply.rejection ?? (parsed.isEmpty ? "The reply was not valid JSON." : "This id was missing from the reply or answered more than once.")
                        stillPending.append(unit)
                        continue
                    }
                    if let problem = Self.copiedReplyExample(raw, for: unit) {
                        feedback[unit.id] = problem
                        stillPending.append(unit)
                        continue
                    }
                    switch validate(raw, for: unit, input: .model) {
                    case .success(let result):
                        if let glossaryProblem = glossaryProblem(result, unit: unit) {
                            if isLastAttempt {
                                accepted.append((unit, result))
                                outcome.warnings.append("\(unit.key) [\(unit.locale)]: \(glossaryProblem)")
                            } else {
                                feedback[unit.id] = glossaryProblem
                                stillPending.append(unit)
                            }
                        } else {
                            accepted.append((unit, result))
                        }
                    case .failure(let problem):
                        feedback[unit.id] = problem.message
                        stillPending.append(unit)
                    }
                }
                // Different source texts answered with the same text usually means the model
                // shifted answers between items. Retry those individually.
                if group.count > 1, !isLastAttempt {
                    let suspicious = Self.mixedUpUnits(accepted)
                    for (unit, _) in accepted where suspicious.contains(unit.id) {
                        feedback[unit.id] = "The answer duplicated another item with different source text. Translate only this item's own text."
                        stillPending.append(unit)
                    }
                    accepted.removeAll { suspicious.contains($0.0.id) }
                }
                outcome.results += accepted
            }
            pending = stillPending
        }
        for unit in pending {
            outcome.failures.append((unit, feedback[unit.id] ?? "no valid translation"))
        }
        return outcome
    }

    /// Model replies only: the reply format in the prompt uses "..." as the value, and small
    /// models sometimes copy it instead of translating. Nothing else is rejected for lacking
    /// letters: "110", "❤️", "→" or "%@" are valid translations, and manual values never get
    /// this check. A source that is itself an ellipsis may keep it.
    static func copiedReplyExample(_ raw: UnitResult, for unit: TranslationUnit) -> String? {
        func isEllipsis(_ text: String) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed == "..." || trimmed == "…"
        }
        switch raw {
        case .text(let text):
            if isEllipsis(text), !isEllipsis(unit.source ?? "") {
                return "The translation is the \"...\" placeholder from the reply format; translate the text."
            }
        case .forms(let forms):
            for category in (unit.categories ?? forms.keys.sorted()) {
                guard let text = forms[category], isEllipsis(text) else { continue }
                let reference = unit.sourceForms?[category] ?? unit.sourceForms?["other"] ?? ""
                if !isEllipsis(reference) {
                    return "Form \(category) is the \"...\" placeholder from the reply format; translate the text."
                }
            }
        }
        return nil
    }

    /// IDs of plain units whose translation equals another unit's translation although
    /// their sources differ.
    static func mixedUpUnits(_ results: [(TranslationUnit, UnitResult)]) -> Set<String> {
        var byTranslation: [String: [(id: String, source: String)]] = [:]
        for (unit, result) in results {
            guard case .text(let text) = result, let source = unit.source else { continue }
            byTranslation[text, default: []].append((unit.id, source))
        }
        var suspicious: Set<String> = []
        for group in byTranslation.values where Set(group.map(\.source)).count > 1 {
            suspicious.formUnion(group.map(\.id))
        }
        return suspicious
    }

    struct Problem: Error, CustomStringConvertible {
        var message: String
        var description: String { message }
    }

    enum TranslationInput { case model, provided }

    func validate(_ raw: UnitResult, for unit: TranslationUnit, input: TranslationInput) -> Result<UnitResult, Problem> {
        switch (raw, unit.sourceForms) {
        case (.text(let text), nil):
            guard let source = unit.source else { return .failure(Problem(message: "internal: missing source")) }
            return Self.validateValue(text, source: source, input: input, category: nil).map(UnitResult.text)
        case (.forms(let forms), let sourceForms?):
            let categories = unit.categories ?? ["one", "other"]
            var checked: [String: String] = [:]
            for category in categories {
                guard let text = forms[category] else {
                    let hint = input == .model ? "Return forms for exactly" : "Provide forms for"
                    return .failure(Problem(message: "Missing plural form \"\(category)\". \(hint): \(categories.joined(separator: ", "))."))
                }
                // Restore each form against its own source, falling back only for absent categories.
                let source = sourceForms[category] ?? sourceForms["other"] ?? sourceForms.values.first ?? ""
                switch Self.validateValue(text, source: source, input: input, category: category) {
                case .failure(let problem): return .failure(problem)
                case .success(let value): checked[category] = value
                }
            }
            return .success(.forms(checked))
        case (.text, .some):
            let hint = input == .model ? "This item needs \"forms\" for" : "This key varies by plural; provide forms for"
            return .failure(Problem(message: "\(hint): \((unit.categories ?? []).joined(separator: ", "))."))
        case (.forms, nil):
            let hint = input == .model ? "This item needs a single \"text\"." : "This key has a single value; provide a value instead of plural forms."
            return .failure(Problem(message: hint))
        }
    }

    private static func validateValue(_ text: String, source: String, input: TranslationInput, category: String?) -> Result<String, Problem> {
        func failure(_ message: String) -> Result<String, Problem> {
            .failure(Problem(message: (category.map { "Form \($0): " } ?? "") + message))
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return failure("Empty translation.") }
        let body: String
        switch input {
        case .model:
            do {
                body = try MaskedText(source: source).unmask(trimmed)
            } catch {
                return failure("\(error)")
            }
        case .provided:
            // Keep the caller's specifiers verbatim. Escape stray percent signs in formatted strings.
            body = FormatSpecifier.tokens(in: source).isEmpty ? trimmed : escapeRawPercents(trimmed)
        }
        let leading = String(source.prefix { $0.isWhitespace })
        let trailing = String(source.reversed().prefix { $0.isWhitespace }.reversed())
        let value = leading + body + trailing

        // Plain strings and "other" must retain every argument. Model plural replies
        // report wrapper errors first so the retry gets the same correction prompt.
        let allowsOmission = category != nil && category != "other"
        var wrapper: String? { FormatParity.wrapperProblem(source: source, target: value) }
        if input == .model, let category, let wrapper {
            return .failure(Problem(message: "Form \(category) \(wrapper); return only the translated text."))
        }
        let parity = FormatParity.problem(source: source, target: value, allowsOmission: allowsOmission)
        switch input {
        case .model:
            if let parity {
                return failure(category == nil ? "Placeholder problem: \(parity). Keep every ⟦…⟧ token exactly once." : "\(parity). Keep the ⟦…⟧ tokens.")
            }
            if category == nil, let wrapper { return failure("The translation \(wrapper); return only the translated text.") }
        case .provided:
            if let problem = parity ?? FormatParity.useProblem(source: source, target: value, allowsOmission: allowsOmission) {
                return failure(
                    "Placeholder problem: \(problem). Keep each argument's conversion and length as in the source; flags, width and precision may change, and positional forms such as %2$@ may reorder arguments."
                )
            }
            if let wrapper { return failure("The translation \(wrapper); provide only the translated text.") }
        }

        // A plural may omit the count, but cannot replace it with a literal number.
        if category != nil, FormatSpecifier.argumentSignature(of: value).count < FormatSpecifier.argumentSignature(of: source).count {
            switch input {
            case .model:
                if text.contains(where: { $0.isASCII && $0.isNumber }), !source.contains(where: { $0.isASCII && $0.isNumber }) {
                    return failure("use the ⟦…⟧ token for the count instead of a literal number.")
                }
            case .provided:
                if hasDigitOutsideTokens(value), !hasDigitOutsideTokens(source) {
                    return failure("use a format specifier for the count instead of a literal number.")
                }
            }
        }
        return .success(value)
    }

    /// Escapes every `%` that is not part of a format token.
    static func escapeRawPercents(_ text: String) -> String {
        var output = ""
        var cursor = text.startIndex
        for token in FormatSpecifier.tokens(in: text) {
            output += MaskedText.escapePercents(String(text[cursor..<token.range.lowerBound]))
            output += text[token.range]
            cursor = token.range.upperBound
        }
        return output + MaskedText.escapePercents(String(text[cursor...]))
    }

    /// Whether a value has an ASCII digit outside its format tokens (a positional `%1$lld`
    /// does not count).
    static func hasDigitOutsideTokens(_ text: String) -> Bool {
        var remaining = text
        for token in FormatSpecifier.tokens(in: text).reversed() { remaining.removeSubrange(token.range) }
        return remaining.contains { $0.isASCII && $0.isNumber }
    }

    /// Each translated text must use the required term when its own source text uses the
    /// glossary term. Plural forms compare with the same source category, else `other`.
    func glossaryProblem(_ result: UnitResult, unit: TranslationUnit) -> String? {
        let pairs: [(source: String, target: String, label: String?)]
        switch result {
        case .text(let text):
            pairs = [(unit.source ?? "", text, nil)]
        case .forms(let forms):
            pairs = forms.sorted(by: { $0.key < $1.key }).map { category, text in
                (unit.sourceForms?[category] ?? unit.sourceForms?["other"] ?? "", text, category)
            }
        }
        for (term, translations) in project.config.glossary.sorted(by: { $0.key < $1.key }) {
            guard let required = translations[unit.locale] else { continue }
            for pair in pairs
            where pair.source.range(of: term, options: .caseInsensitive) != nil
                && !required.isUsed(in: pair.target)
            {
                let form = pair.label.map { " in form \"\($0)\"" } ?? ""
                return "Glossary: translate \"\(term)\" as \(required.display)\(form)."
            }
        }
        return nil
    }

    // MARK: Prompts

    func systemPrompt(locale: String) -> String {
        let source = project.sourceLanguage
        let targetName = LanguageNames.displayName(locale)
        var lines = [
            "You are a professional software localizer translating the user interface of an Apple platform app from \(LanguageNames.displayName(source)) (\(source)) to \(targetName) (\(locale)).",
            "Rules:",
            "- Translate \"text\", or every entry of \"forms\", of each item. Use \"key\" and \"comment\" only as context; never translate them.",
            "- Tokens such as ⟦1⟧, ⟦2⟧, ⟦@name⟧ and ⟦%⟧ are placeholders. Copy each token exactly as written. You may move tokens to fit \(targetName) grammar, but never translate, drop, duplicate or invent tokens.",
            "- Items with \"categories\" are plural strings: return \"forms\" with exactly those CLDR plural categories for \(targetName). A form may leave out the count token only where \(targetName) naturally does.",
            "- Keep brand names, product names, URLs and code-like text unchanged. Keep the source's tone, punctuation style and brevity; UI space is limited.",
            "- Use the terminology Apple uses in \(targetName) for iOS and macOS (for example Settings, Cancel, Done, Edit, Delete).",
            "- If an item has \"feedback\", your previous answer was rejected for that reason; fix it.",
        ]
        let glossary = project.config.glossary.sorted(by: { $0.key < $1.key }).compactMap { term, translations in
            translations[locale].map { "- \(term) => \($0.forms.joined(separator: " / "))" }
        }
        if !glossary.isEmpty {
            lines.append("Mandatory glossary (use the fitting grammatical form):")
            lines += glossary
        }
        let instructions = [project.config.translator.instructions["*"], project.config.translator.instructions[locale]].compactMap { $0 }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !instructions.isEmpty {
            lines.append("Style guide from the app's developers:")
            lines += instructions.map { "- \($0)" }
        }
        lines.append(
            #"Reply with only a JSON object: {"translations":[{"id":"1","text":"..."},{"id":"2","forms":{"one":"...","other":"..."}}]} containing every id exactly once. No markdown, no explanations."#
        )
        return lines.joined(separator: "\n")
    }

    /// Items are numbered 1…n per request; small models copy ids from the prompt example
    /// and lose track of long or non-sequential ids.
    func userPrompt(_ units: [TranslationUnit], feedback: [String: String]) -> String {
        let items: [[String: Any]] = units.enumerated().map { index, unit in
            var item: [String: Any] = ["id": String(index + 1), "key": unit.key]
            if let forms = unit.sourceForms {
                item["forms"] = forms.mapValues { MaskedText(source: $0).text }
                item["categories"] = unit.categories ?? []
            } else if let source = unit.source {
                item["text"] = MaskedText(source: source).text
            }
            if let comment = unit.comment, !comment.isEmpty { item["comment"] = comment }
            if let message = feedback[unit.id] { item["feedback"] = message }
            return item
        }
        let data = (try? JSONSerialization.data(withJSONObject: ["items": items], options: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    struct ParsedReply {
        /// Results keyed by the request's local item id ("1"…"n").
        var results: [String: UnitResult] = [:]
        /// Why the whole reply was discarded (feedback for the retry), if it was.
        var rejection: String?
    }

    /// Parses a model reply into results keyed by the request's local item id ("1"…"n").
    static func parseResponse(_ response: String, expecting units: [TranslationUnit] = []) -> [String: UnitResult] {
        parseReply(response, expecting: units).results
    }

    /// Ids come from the model and are trusted only when they match the request exactly:
    /// a reply that answers an id outside "1"…"n", or answers without an id next to other
    /// answers, may have shifted its numbering, so none of its answers is used. An id answered
    /// twice with different results is ambiguous and not used either; with a single expected
    /// item that discards the reply. A single expected item also accepts one unlabeled answer
    /// (or a bare-text reply for a plain item) when nothing else was answered, and a lone
    /// off-numbered id (only id "2", or only "17", answered consistently) when no other id
    /// and no unlabeled answer appears and the reply is one JSON object with one answer source
    /// (leading prose and a code fence aside): with one item there is nothing it could be
    /// shifted to. An object sliced out of an array or next to other JSON never takes it.
    static func parseReply(_ response: String, expecting units: [TranslationUnit] = []) -> ParsedReply {
        var text = response
        while let start = text.range(of: "<think>"), let end = text.range(of: "</think>", range: start.upperBound..<text.endIndex) {
            text.removeSubrange(start.lowerBound..<end.upperBound)
        }
        var results: [String: UnitResult] = [:]
        var unlabeled: [UnitResult] = []
        var conflicting: Set<String> = []
        var unknownIDs: [String] = []
        /// Answers under ids outside "1"…"n"; kept only for a single expected item.
        var offNumbered: [UnitResult] = []
        var malformedID = false
        var labeledInRange = false
        var parsedJSON = false
        /// The reply holds an answer the parser does not read: more than one answer source on the
        /// reply object (a top-level answer, "translations", "items"; only one is read), or an
        /// element of the read list that is skipped (not an object, no usable answer, or its own
        /// nested list). An off-numbered answer then cannot be called the only one.
        var unreadAnswers = false
        /// The parsed object is the whole reply, not a slice of a larger value: only then may a
        /// lone off-numbered answer be called the only answer.
        var objectIsWholeReply = false
        if let first = text.firstIndex(of: "{"), let last = text.lastIndex(of: "}"), first < last,
            let value = try? JSONParser.parse(String(text[first...last]))
        {
            parsedJSON = true
            objectIsWholeReply = Self.isOnlyJSONValue(prefix: text[..<first], suffix: text[text.index(after: last)...])
            let sources = [
                value["id"] != nil || value["text"] != nil || value["forms"] != nil,
                value["translations"] != nil,
                value["items"] != nil,
            ]
            unreadAnswers = sources.filter { $0 }.count > 1
            let list: [JSONValue]
            let readsList: Bool
            if case .array(let array)? = value["translations"] {
                list = array
                readsList = true
            } else if case .array(let array)? = value["items"] {
                list = array
                readsList = true
            } else {
                list = [value]
                readsList = false
            }
            for element in list {
                guard let object = element.objectValue else {
                    unreadAnswers = true
                    continue
                }
                if readsList, object["translations"] != nil || object["items"] != nil { unreadAnswers = true }
                let id: String?
                switch object["id"] {
                case .string(let value)?: id = value
                case .number(let value)?: id = value
                case nil: id = nil
                case .some:
                    id = "(not a string)"
                    malformedID = true
                }
                // Only "1"…"n" map to an item, checked before any arithmetic (Int.min - 1 traps).
                var index: Int?
                var isOffNumbered = false
                if let id {
                    index = Int(id).flatMap { $0 >= 1 && $0 <= units.count && String($0) == id ? $0 - 1 : nil }
                    if index == nil, !units.isEmpty {
                        unknownIDs.append(id)
                        // A single expected item may still take a lone off-numbered answer (below).
                        guard units.count == 1 else { continue }
                        index = 0
                        isOffNumbered = true
                    } else {
                        labeledInRange = true
                    }
                } else {
                    index = units.count == 1 ? 0 : nil
                }
                let forms = object["forms"]?.objectValue.map { forms in
                    var dictionary: [String: String] = [:]
                    for member in forms.members {
                        if let value = member.value.stringValue { dictionary[member.key] = value }
                    }
                    return dictionary
                }
                // Small models sometimes add a "text" (often the translated comment) next to
                // the forms of a plural item; the forms are the answer there.
                let expectsForms = index.map { units[$0].isPlural } ?? false
                let result: UnitResult
                if expectsForms, let forms, !forms.isEmpty {
                    result = .forms(forms)
                } else if let text = object["text"]?.stringValue {
                    result = .text(text)
                } else if let forms {
                    result = .forms(forms)
                } else {
                    unreadAnswers = true
                    continue
                }
                if isOffNumbered {
                    offNumbered.append(result)
                    continue
                }
                guard let id else {
                    unlabeled.append(result)
                    continue
                }
                if let previous = results[id], previous != result { conflicting.insert(id) }
                results[id] = result
            }
        }
        if !unknownIDs.isEmpty {
            // One item, and the reply is one JSON object that answered only one other id,
            // consistently, in its only answer source, with nothing under id "1", no unlabeled
            // answer and nothing left unread: that answer can only belong to the item.
            var distinct: [UnitResult] = []
            for answer in offNumbered where !distinct.contains(answer) { distinct.append(answer) }
            if units.count == 1, objectIsWholeReply, !malformedID, !unreadAnswers, Set(unknownIDs).count == 1, !labeledInRange, unlabeled.isEmpty, distinct.count == 1,
                let only = distinct.first
            {
                results = ["1": only]
            } else {
                let shown = unknownIDs.prefix(3).map { "\"\($0.prefix(24))\"" }.joined(separator: ", ")
                let expected = units.count == 1 ? "\"1\"" : "\"1\"…\"\(units.count)\""
                return ParsedReply(rejection: "The reply used ids that were not in the request (\(shown)). Answer only ids \(expected), each exactly once.")
            }
        }
        for id in conflicting { results[id] = nil }
        if !units.isEmpty {
            if units.count == 1 {
                if !conflicting.isEmpty {
                    return ParsedReply(rejection: "The reply answered id \"1\" more than once with different text. Return exactly one answer.")
                }
                var distinct: [UnitResult] = []
                for answer in Array(results.values) + unlabeled where !distinct.contains(answer) { distinct.append(answer) }
                if distinct.count > 1 {
                    return ParsedReply(rejection: "The reply contained several different answers. Return exactly one answer for id \"1\".")
                }
                if let only = distinct.first {
                    results = ["1": only]
                } else if !parsedJSON, units[0].sourceForms == nil {
                    let bare = Self.stripCodeFence(text).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"“”")))
                    if !bare.isEmpty, !bare.hasPrefix("{"), !bare.contains("\n") {
                        results["1"] = .text(bare)
                    }
                }
            } else if !unlabeled.isEmpty {
                return ParsedReply(rejection: "Some answers had no id. Give every answer the id of its item.")
            }
        }
        for (index, unit) in units.enumerated() {
            let id = String(index + 1)
            if unit.sourceForms == nil {
                // A plain item answered with a single plural-style form is still usable.
                if case .forms(let forms)? = results[id], let only = forms["other"] ?? (forms.count == 1 ? forms.values.first : nil) {
                    results[id] = .text(only)
                }
            } else if unit.categories?.count == 1, let category = unit.categories?.first, case .text(let text)? = results[id] {
                // A plural item that needs one category (e.g. Japanese "other") answered with text.
                results[id] = .forms([category: text])
            }
        }
        return ParsedReply(results: results)
    }

    /// Whether the text around a parsed `{…}` slice holds no other JSON: before the object only
    /// prose and an opening code fence (no `[`, `]`, `{`, `}` or `"`, so the object is not an
    /// element or member of a larger value and follows no quoted value), after it only whitespace
    /// and a closing code fence. An object cut out of an array, or next to another value, fails.
    static func isOnlyJSONValue(prefix: Substring, suffix: Substring) -> Bool {
        let trailing = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trailing.isEmpty || trailing == "```" else { return false }
        // Scalars, not characters: a combining mark must not hide a bracket inside a grapheme.
        let structural: Set<Unicode.Scalar> = ["[", "]", "{", "}", "\""]
        return !prefix.unicodeScalars.contains { structural.contains($0) }
    }

    static func stripCodeFence(_ text: String) -> String {
        var lines = text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        if lines.first?.hasPrefix("```") == true { lines.removeFirst() }
        if lines.last?.hasPrefix("```") == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    // MARK: Writing

    /// Writes a validated result as `needs_review`. Approved (`translated`) units are never
    /// replaced or removed, even if the plan asked for it.
    func write(_ result: UnitResult, for unit: TranslationUnit, into loaded: inout Loaded) {
        guard var catalog = loaded.catalogs[unit.catalog], var entry = catalog.entry(unit.key) else { return }
        var target = entry.localization(unit.locale) ?? LocalizationNode(raw: JSONObject())
        let state = StringUnit.State.needsReview
        let approvedPaths = Set(target.leaves.filter(\.unit.isApproved).map(\.path))
        switch result {
        case .text(let text):
            guard !approvedPaths.contains(unit.path) else { return }
            target.setUnit(StringUnit(state: state, value: text), at: unit.path)
        case .forms(let forms):
            // Substitutions keep their argNum/formatSpecifier from the source.
            if unit.path.contains("substitutions"),
                let sourceSubstitution = entry.sourceNode(key: unit.key, sourceLanguage: catalog.sourceLanguage).value(at: unit.path)?.objectValue
            {
                for member in sourceSubstitution.members where member.key != "variations" {
                    target.setValue(member.value, at: unit.path + [member.key])
                }
            }
            if !unit.path.contains("substitutions"), !approvedPaths.contains(unit.path) {
                target.removeStringUnit(at: unit.path)
            }
            for (category, text) in forms where !approvedPaths.contains(unit.path + ["variations", "plural", category]) {
                target.setUnit(StringUnit(state: state, value: text), at: unit.path + ["variations", "plural", category])
            }
        }
        entry.setLocalization(unit.locale, target)
        catalog.setEntry(unit.key, entry)
        loaded.catalogs[unit.catalog] = catalog
    }

    // MARK: Provided translations

    /// Validates and writes translations supplied by a caller (state `needs_review`).
    /// `replaceApproved` is the one explicit exception to "approved translations are never
    /// overwritten": a human asked to replace a broken approved plain value. The new value is
    /// still validated and written as `needs_review`, so it must be approved again.
    public func applyProvided(_ provided: [ProvidedTranslation], replaceApproved: Bool = false) throws -> TranslateReport {
        try ProjectLock.withLock(root: project.root) {
            var loaded = try load(TranslateOptions())
            var report = TranslateReport(
                model: "provided", dryRun: false, planned: provided.count, translated: 0, perLocale: [:], failed: [], approvedSkipped: [], warnings: [], units: nil, aborted: nil)
            var touched: Set<String> = []
            for item in provided {
                let matches = loaded.order.filter { loaded.catalogs[$0]?.contains(item.key) == true }
                if item.catalog == nil, matches.count > 1 {
                    report.failed.append(
                        TranslationIssue(
                            catalog: "", key: item.key, locale: item.locale, reason: "the key exists in several catalogs (\(matches.joined(separator: ", "))); set catalog"))
                    continue
                }
                let path =
                    item.catalog.map { project.relativePath((try? PathUtil.resolveInside($0, root: project.root)) ?? project.root.appendingPathComponent($0)) } ?? matches.first
                guard let path, let catalog = loaded.catalogs[path], let entry = catalog.entry(item.key) else {
                    report.failed.append(TranslationIssue(catalog: item.catalog ?? "", key: item.key, locale: item.locale, reason: "key not found in any catalog"))
                    continue
                }
                guard item.locale != catalog.sourceLanguage, loaded.locales.contains(item.locale) else {
                    report.failed.append(
                        TranslationIssue(
                            catalog: path, key: item.key, locale: item.locale, reason: "\(item.locale) is not a target locale (\(loaded.locales.joined(separator: ", ")))"))
                    continue
                }
                guard entry.shouldTranslate, !entry.isStale else {
                    report.failed.append(TranslationIssue(catalog: path, key: item.key, locale: item.locale, reason: "the key is marked as not translatable or unused"))
                    continue
                }
                var approvedLeaves = entry.localization(item.locale)?.leaves.filter(\.unit.isApproved) ?? []
                let replacesApproved = replaceApproved && item.forms == nil && approvedLeaves.map(\.path) == [[]]
                if replacesApproved, approvedLeaves.first?.unit.value.utf8.elementsEqual((item.value ?? "").utf8) == true {
                    report.warnings.append("\(item.key) [\(item.locale)]: the approved translation already has this value; left as is")
                    continue
                }
                if item.forms == nil, !approvedLeaves.isEmpty, !replacesApproved {
                    let hint = replaceApproved ? "only a plain approved value can be replaced" : "change it in Xcode, or pass --replace-approved"
                    report.failed.append(TranslationIssue(catalog: path, key: item.key, locale: item.locale, reason: "an approved translation exists; \(hint)"))
                    continue
                }
                // Plural forms: approved categories stay untouched; the caller fills the rest.
                let approvedCategories = Set(approvedLeaves.compactMap { $0.path.count >= 3 && $0.path[$0.path.count - 3] == "variations" ? $0.path.last : nil })
                if item.forms != nil, approvedLeaves.contains(where: { $0.path.isEmpty }) {
                    report.failed.append(
                        TranslationIssue(catalog: path, key: item.key, locale: item.locale, reason: "an approved plain translation exists; add plural variations in Xcode"))
                    continue
                }
                let sourceNode = entry.sourceNode(key: item.key, sourceLanguage: catalog.sourceLanguage)
                let shapes = Self.unitShapes(sourceNode, path: [])
                guard shapes.count == 1, let shape = shapes.first, shape.path.isEmpty else {
                    report.failed.append(
                        TranslationIssue(catalog: path, key: item.key, locale: item.locale, reason: "keys with device variations or substitutions must be edited in Xcode"))
                    continue
                }
                let categories = PluralRules.categories(for: item.locale, overrides: project.config.pluralCategories)
                if shape.forms != nil, categories == nil {
                    report.failed.append(
                        TranslationIssue(
                            catalog: path, key: item.key, locale: item.locale,
                            reason: "plural categories for \(item.locale) are unknown; add them under pluralCategories in \(L10nConfig.fileName)"))
                    continue
                }
                let needed = categories?.filter { !approvedCategories.contains($0) }
                if shape.forms != nil, needed?.isEmpty == true {
                    report.failed.append(TranslationIssue(catalog: path, key: item.key, locale: item.locale, reason: "every plural category is already approved"))
                    continue
                }
                let unit = TranslationUnit(
                    id: "1", catalog: path, key: item.key, locale: item.locale, path: [], source: shape.source, sourceForms: shape.forms,
                    categories: shape.forms == nil ? nil : needed, comment: entry.comment, reason: "provided")
                let raw: UnitResult
                if let forms = item.forms {
                    // Approved categories are ignored first; anything else must be a plural
                    // category of the locale, or the caller would think it was saved.
                    let pending = forms.filter { !approvedCategories.contains($0.key) }
                    if shape.forms != nil, let categories {
                        let unknown = pending.keys.filter { !categories.contains($0) }.sorted()
                        if !unknown.isEmpty {
                            let verb = unknown.count == 1 ? "is not a plural category" : "are not plural categories"
                            report.failed.append(
                                TranslationIssue(
                                    catalog: path, key: item.key, locale: item.locale,
                                    reason: "\(unknown.joined(separator: ", ")) \(verb) of \(item.locale); use \(categories.joined(separator: ", "))"))
                            continue
                        }
                    }
                    raw = .forms(pending)
                } else if let value = item.value {
                    raw = .text(value)
                } else {
                    report.failed.append(TranslationIssue(catalog: path, key: item.key, locale: item.locale, reason: "provide value or forms"))
                    continue
                }
                switch validate(raw, for: unit, input: .provided) {
                case .success(let result):
                    if replacesApproved, var replaced = loaded.catalogs[path], var target = replaced.entry(item.key) {
                        // Demote the approved value so the write below may replace it.
                        var node = target.localization(item.locale)
                        if let unit = node?.stringUnit { node?.stringUnit = StringUnit(state: StringUnit.State.needsReview, value: unit.value) }
                        target.setLocalization(item.locale, node)
                        replaced.setEntry(item.key, target)
                        loaded.catalogs[path] = replaced
                        approvedLeaves = []
                        report.warnings.append("\(item.key) [\(item.locale)]: replaced an approved translation; it needs review again")
                    }
                    write(result, for: unit, into: &loaded)
                    // Approved forms next to the provided ones were not reviewed against the
                    // current source: keep the old fingerprint so their staleness stays visible.
                    if approvedLeaves.isEmpty {
                        loaded.fingerprints.set(catalog: path, key: item.key, locale: item.locale, fingerprint: FingerprintStore.sourceFingerprint(sourceNode))
                    }
                    if let problem = glossaryProblem(result, unit: unit) { report.warnings.append("\(item.key) [\(item.locale)]: \(problem)") }
                    report.translated += 1
                    report.perLocale[item.locale, default: 0] += 1
                    touched.insert(path)
                case .failure(let problem):
                    report.failed.append(TranslationIssue(catalog: path, key: item.key, locale: item.locale, reason: problem.message))
                }
            }
            try saveTouched(&loaded, catalogs: touched)
            return report
        }
    }

    // MARK: Accept

    /// Marks current translations as matching the current source (after a human reviewed them).
    /// `catalog` limits the update to one discovered catalog (project-relative path).
    public func accept(keys: [String]?, locales: [String]?, catalog: String? = nil) throws -> Int {
        try ProjectLock.withLock(root: project.root) {
            // Validate the scope before loading fingerprints or changing anything.
            let scope = try catalog.map { try Self.acceptScope($0, project: project) }
            var loaded = try load(TranslateOptions(locales: locales))
            let count = stampFingerprints(of: scope.map { [$0] } ?? loaded.order, keys: keys, in: &loaded)
            try loaded.fingerprints.save()
            return count
        }
    }

    /// Adopts translations that have no fingerprint yet as matching the current source. Unlike
    /// `accept` it keeps every recorded fingerprint, so translations whose source changed stay
    /// stale until somebody reviews them. For callers that hold the project lock.
    func recordMissingFingerprints(in transaction: inout FileTransaction) throws -> Int {
        var loaded = try load(TranslateOptions())
        let count = stampFingerprints(of: loaded.order, onlyMissing: true, in: &loaded)
        try transaction.write(loaded.fingerprints.serialized(), to: loaded.fingerprints.url)
        return count
    }

    /// Sets the fingerprint of the current source for each translation; returns how many changed.
    private func stampFingerprints(of paths: [String], keys: [String]? = nil, onlyMissing: Bool = false, in loaded: inout Loaded) -> Int {
        let keyFilter = keys.map { Set($0.map(ByteKey.init)) }
        var count = 0
        for path in paths {
            guard let catalog = loaded.catalogs[path] else { continue }
            for (key, entry) in catalog.entries {
                if let keyFilter, !keyFilter.contains(ByteKey(key)) { continue }
                let fingerprint = FingerprintStore.sourceFingerprint(entry.sourceNode(key: key, sourceLanguage: catalog.sourceLanguage))
                for locale in loaded.locales where entry.localization(locale) != nil {
                    let recorded = loaded.fingerprints.fingerprint(catalog: path, key: key, locale: locale)
                    if recorded == fingerprint || (onlyMissing && recorded != nil) { continue }
                    loaded.fingerprints.set(catalog: path, key: key, locale: locale, fingerprint: fingerprint)
                    count += 1
                }
            }
        }
        return count
    }

    /// Validates the raw `catalog` selector before it is normalized. Acceptance names a
    /// catalog by its project-relative path only: an absolute path or a `..` component would
    /// address a discovered catalog by a spelling the project does not use.
    ///
    /// The check reads UTF-8 bytes: `String` comparisons work on grapheme clusters, so a
    /// combining mark can hide a `/` or a `..` component from `hasPrefix`/`split`.
    private static func acceptScope(_ catalog: String, project: Project) throws -> String {
        let bytes = Array(catalog.utf8)
        let slash = UInt8(ascii: "/")
        let parent = Array("..".utf8)
        let isAbsolute = bytes.first == slash
        let hasParentComponent = bytes.split(separator: slash).contains { $0.elementsEqual(parent) }
        guard !isAbsolute, !hasParentComponent else {
            throw L10nError.invalidArgument("\(catalog) is not a project-relative String Catalog path; pass a project-relative .xcstrings path without \"..\" components")
        }
        return try KeysCommand.resolveCatalogPath(catalog, project: project)
    }
}

extension LocalizationNode {
    /// Removes a plain `stringUnit` at `path` (used when a translation gains plural variations).
    mutating func removeStringUnit(at path: [String]) {
        guard var node = value(at: path)?.objectValue.map(LocalizationNode.init(raw:)) ?? (path.isEmpty ? self : nil) else { return }
        guard node.stringUnit != nil else { return }
        node.stringUnit = nil
        if path.isEmpty {
            self = node
        } else {
            setValue(.object(node.raw), at: path)
        }
    }
}
