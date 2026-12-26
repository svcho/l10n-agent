import Foundation

public struct RuleInfo: Sendable, Equatable, Codable {
    public let id: String
    public let name: String
    public let defaultSeverity: Severity
    public let summary: String
}

public enum Rules {
    public static let catalogParse = RuleInfo(id: "L10N100", name: "catalog-parse", defaultSeverity: .error, summary: "A String Catalog could not be parsed.")
    public static let unlocalized = RuleInfo(id: "L10N001", name: "unlocalized-string", defaultSeverity: .warning, summary: "User-facing text reaches the UI without localization.")
    public static let textAsKey = RuleInfo(
        id: "L10N002", name: "text-as-key", defaultSeverity: .warning, summary: "Localized text uses its own English copy as key instead of a semantic key.")
    public static let concatenation = RuleInfo(
        id: "L10N003", name: "concatenated-string", defaultSeverity: .warning,
        summary: "User-facing text is assembled by concatenation or String(format:), which translators cannot reorder.")
    public static let missingKey = RuleInfo(id: "L10N004", name: "missing-key", defaultSeverity: .error, summary: "Code looks up a key that no String Catalog defines.")
    public static let pluralCandidate = RuleInfo(
        id: "L10N005", name: "plural-candidate", defaultSeverity: .info, summary: "A count is interpolated into text; a plural variation is likely needed.")
    public static let nonTextLiteral = RuleInfo(
        id: "L10N006", name: "non-text-literal", defaultSeverity: .info,
        summary: "A literal without letters (\"\\(count)\", \"%@ · %@\") is extracted as a catalog key; mark it Don't translate.")
    public static let missingTranslation = RuleInfo(id: "L10N101", name: "missing-translation", defaultSeverity: .warning, summary: "A key has no translation for a target locale.")
    public static let needsReview = RuleInfo(id: "L10N102", name: "needs-review", defaultSeverity: .info, summary: "A translation is waiting for human review.")
    public static let staleTranslation = RuleInfo(
        id: "L10N103", name: "stale-translation", defaultSeverity: .warning, summary: "The source text changed after the translation was made.")
    public static let formatMismatch = RuleInfo(
        id: "L10N104", name: "format-mismatch", defaultSeverity: .error,
        summary: "A translation differs from the source in format arguments or named substitutions, including explicit substitution indices.")
    public static let missingComment = RuleInfo(id: "L10N105", name: "missing-comment", defaultSeverity: .info, summary: "A key has no comment to give translators context.")
    public static let unusedKey = RuleInfo(
        id: "L10N106", name: "unused-key", defaultSeverity: .info, summary: "A key is no longer used: Xcode marked it stale, or no Swift file references a manual key.")
    public static let keyStyle = RuleInfo(id: "L10N107", name: "key-style", defaultSeverity: .warning, summary: "A manual key does not follow the configured key style.")
    public static let glossary = RuleInfo(id: "L10N108", name: "glossary", defaultSeverity: .warning, summary: "A translation does not use the required glossary term.")
    public static let untranslatedCopy = RuleInfo(id: "L10N109", name: "untranslated-copy", defaultSeverity: .info, summary: "A translation is identical to the source text.")
    public static let symbolCollision = RuleInfo(
        id: "L10N110", name: "symbol-collision", defaultSeverity: .error, summary: "Keys generate the same Swift symbol, or a reserved one; Xcode fails the build.")
    public static let sourceLanguageMismatch = RuleInfo(
        id: "L10N111", name: "source-language", defaultSeverity: .warning, summary: "A catalog's sourceLanguage differs from the project's source language.")
    public static let malformedTranslation = RuleInfo(
        id: "L10N113", name: "malformed-translation", defaultSeverity: .warning, summary: "A translation is wrapped (a JSON value, a code fence) instead of being the text itself.")
    public static let catalogPluralCandidate = RuleInfo(
        id: "L10N112", name: "catalog-plural-candidate", defaultSeverity: .info, summary: "A catalog value counts something (\"%lld item(s)\") but has no plural variation.")

    public static let all: [RuleInfo] = [
        unlocalized, textAsKey, concatenation, missingKey, pluralCandidate, nonTextLiteral,
        catalogParse, missingTranslation, needsReview, staleTranslation, formatMismatch, missingComment,
        unusedKey, keyStyle, glossary, untranslatedCopy, symbolCollision, sourceLanguageMismatch, catalogPluralCandidate, malformedTranslation,
    ]

    public static func info(_ id: String) -> RuleInfo? {
        all.first { $0.id == id || $0.name == id }
    }

    /// The rule IDs and names in command-line values, each of which may list several, separated
    /// by commas or spaces. A blank value (an unset shell variable) stays, as a name to refuse.
    public static func names(in values: [String]) -> Set<String> {
        Set(values.flatMap { value in value.allSatisfy(\.isWhitespace) ? [""] : value.split { $0 == "," || $0.isWhitespace }.map(String.init) })
    }

    static func unknown(in names: some Sequence<String>) -> [String] {
        names.filter { info($0) == nil }.sorted()
    }

    /// Refuses a selection that checks less than it says: an unknown name would match no finding.
    static func validate(selection: Set<String>) throws {
        guard !selection.allSatisfy(\.isEmpty) else {
            throw L10nError.invalidArgument("The rule selection is empty; name at least one rule, or leave it out for the default.")
        }
        let unknown = unknown(in: selection)
        guard unknown.isEmpty else {
            throw L10nError.invalidArgument("Unknown rule(s): \(unknown.map { "\"\($0)\"" }.joined(separator: ", ")). `l10n-agent rules` lists the rule IDs and names.")
        }
    }
}

public struct Diagnostic: Codable, Equatable, Sendable {
    /// Stable identifier, usable across runs to select findings to fix.
    public var id: String
    public var rule: String
    public var name: String
    public var severity: Severity
    public var message: String
    public var file: String
    public var line: Int?
    public var column: Int?
    public var key: String?
    public var locales: [String]?
    public var fixable: Bool
    /// Not encoded.
    var subject = BaselineSubject()

    private enum CodingKeys: String, CodingKey {
        case id, rule, name, severity, message, file, line, column, key, locales, fixable
    }

    public init(
        rule: RuleInfo, severity: Severity, message: String, file: String, line: Int? = nil, column: Int? = nil, key: String? = nil, locales: [String]? = nil,
        fixable: Bool = false, identity: String = ""
    ) {
        self.rule = rule.id
        self.name = rule.name
        self.severity = severity
        self.message = message
        self.file = file
        self.line = line
        self.column = column
        self.key = key
        self.locales = locales
        self.fixable = fixable
        self.id =
            "\(rule.id)-"
            + Hashing.shortHash([rule.id, file, key ?? "", identity, line.map(String.init) ?? "", column.map(String.init) ?? ""].joined(separator: "\u{1F}")).prefix(8)
    }
}

public struct LintSummary: Codable, Equatable, Sendable {
    public var errors = 0
    public var warnings = 0
    public var infos = 0
    public var swiftFiles = 0
    public var catalogs = 0
    /// Findings left out because the baseline lists them; `nil` without a baseline.
    public var baselined: Int?
    /// Baseline entries whose findings no longer (all) occur; `nil` without a baseline, or when
    /// only a part of the project was checked.
    public var outdatedBaseline: Int?

    public init() {}

    mutating func count(_ diagnostics: [Diagnostic]) {
        errors = diagnostics.count { $0.severity == .error }
        warnings = diagnostics.count { $0.severity == .warning }
        infos = diagnostics.count { $0.severity == .info }
    }
}

public struct LintReport: Codable, Equatable, Sendable {
    public var diagnostics: [Diagnostic]
    public var summary: LintSummary

    public func failed(threshold: Severity) -> Bool {
        diagnostics.contains { $0.severity >= threshold && $0.severity != .off }
    }

    /// Exit status of `lint --fail-on <threshold>`: 1 when a finding reaches it, never for `off`.
    public func exitCode(failOn threshold: Severity) -> Int32 {
        threshold != .off && failed(threshold: threshold) ? 1 : 0
    }
}
