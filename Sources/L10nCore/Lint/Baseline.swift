import Foundation

/// What a baseline recognizes a finding by, besides its rule and file. Unlike the finding's
/// `id` it has no line or column, so edits elsewhere in the file do not matter.
struct BaselineSubject: Equatable, Sendable {
    var key: String?
    /// The text in code, or what tells two findings of one key apart.
    var text: String?
    /// The raw values a message is made of, where its text alone could stand for others: a
    /// missing value and `"?"`, or one glossary form that reads like two.
    var values: [String?] = []

    /// Only the linter sets a subject and it is not encoded, so it never makes findings differ.
    static func == (lhs: Self, rhs: Self) -> Bool { true }
}

/// Known findings that `lint --baseline` leaves out, so that a project with existing findings
/// can fail on new ones only. The user chooses the file, and only `lint` uses it.
public struct LintBaseline: Sendable {
    struct Identity: Hashable, Sendable {
        var file: ByteKey
        var rule: String
        var key: ByteKey?
        var text: ByteKey?
        var values: [ByteKey?]

        init(file: String, rule: String, _ subject: BaselineSubject) {
            self.file = ByteKey(file)
            self.rule = rule
            key = subject.key.map(ByteKey.init)
            text = subject.text.map(ByteKey.init)
            values = subject.values.map { $0.map(ByteKey.init) }
        }

        init(_ diagnostic: Diagnostic) {
            self.init(file: diagnostic.file, rule: diagnostic.rule, diagnostic.subject)
        }
    }

    struct Record: Equatable, Sendable {
        var count = 0
        var locales: Set<ByteKey> = []

        func covers(_ other: Record) -> Bool { other.count <= count && other.locales.isSubset(of: locales) }
    }

    private(set) var records: [Identity: Record]

    init(_ diagnostics: [Diagnostic]) {
        records = Self.group(diagnostics.filter(Self.canHide))
    }

    private static func group(_ diagnostics: [Diagnostic]) -> [Identity: Record] {
        diagnostics.reduce(into: [:]) { result, diagnostic in
            result[Identity(diagnostic), default: Record()].count += 1
            result[Identity(diagnostic), default: Record()].locales.formUnion((diagnostic.locales ?? []).map(ByteKey.init))
        }
    }

    /// A catalog that cannot be read hides all its other findings.
    private static func canHide(_ diagnostic: Diagnostic) -> Bool { diagnostic.rule != Rules.catalogParse.id }

    /// The report without the recorded findings. When a text occurs more often than recorded,
    /// all its occurrences stay, since nothing tells which one is new; so does a finding with a
    /// locale that was not recorded.
    /// - Parameter complete: the report covers the whole project, so records without a finding are outdated.
    func filter(_ report: LintReport, complete: Bool) -> LintReport {
        let current = Self.group(report.diagnostics)
        let kept = report.diagnostics.filter { diagnostic in
            let identity = Identity(diagnostic)
            guard Self.canHide(diagnostic), let known = records[identity], let found = current[identity] else { return true }
            return !known.covers(found)
        }
        var result = LintReport(diagnostics: kept, summary: report.summary)
        result.summary.count(kept)
        result.summary.baselined = report.diagnostics.count - kept.count
        if complete { result.summary.outdatedBaseline = records.count { current[$0.key]?.covers($0.value) != true } }
        return result
    }

    // MARK: File

    /// `{"findings": {file: {rule: [{"key", "text", "values", "locales", "count"}]}}, "version": 1}`
    /// Every entry has all five fields, `null` for none, so that a lost one is noticed.
    func serialized() -> Data {
        var files = JSONObject()
        for (file, inFile) in Dictionary(grouping: records, by: \.key.file) {
            var rules = JSONObject()
            for (rule, inRule) in Dictionary(grouping: inFile, by: \.key.rule) {
                let entries = inRule.map { identity, record in
                    let values = JSONValue.array(identity.values.map { $0.map { .string($0.string) } ?? .null })
                    var entry = JSONObject()
                    entry["key"] = identity.key.map { .string($0.string) } ?? .null
                    entry["text"] = identity.text.map { .string($0.string) } ?? .null
                    entry["values"] = identity.values.isEmpty ? .null : values
                    entry["locales"] = record.locales.isEmpty ? .null : .array(record.locales.sorted().map { .string($0.string) })
                    entry["count"] = .number(String(record.count))
                    let order = (identity.key ?? ByteKey(""), identity.text ?? ByteKey(""), ByteKey(XcodeJSONWriter.string(values, keyOrder: .codePoint)))
                    return (order: order, entry: JSONValue.object(entry))
                }
                rules[rule] = .array(entries.sorted { $0.order < $1.order }.map(\.entry))
            }
            files[file.string] = .object(rules)
        }
        let root = JSONValue.object(JSONObject(["findings": .object(files), "version": .number("1")]))
        return Data((XcodeJSONWriter.string(root, keyOrder: .codePoint) + "\n").utf8)
    }

    struct Malformed: Error, CustomStringConvertible { let description: String }

    /// Anything but the exact schema is refused: skipping a damaged entry would report its
    /// finding as new.
    init(data: Data) throws {
        func malformed(_ detail: String) -> Malformed { Malformed(description: "it is not a valid lint baseline (\(detail))") }
        let root: JSONValue
        // The parser, which also reads catalogs, takes `\u+065` for an escape and has no limit for
        // nesting; a damaged file must neither hide a finding nor crash.
        guard (try? JSONSerialization.jsonObject(with: data)) != nil else { throw malformed("invalid JSON") }
        do { root = try JSONParser.parse(data) } catch { throw malformed("\(error)") }
        // Another program's file may have these two fields too.
        guard root.objectValue?.members.count == 2 else { throw malformed("expected only \"findings\" and \"version\"") }
        guard root["version"] == .number("1") else { throw malformed("missing or unsupported \"version\"") }
        guard let files = root["findings"]?.objectValue else { throw malformed("missing \"findings\" object") }
        records = [:]
        for file in files.members {
            guard let rules = file.value.objectValue else { throw malformed("\(file.key) is not an object") }
            for rule in rules.members {
                guard rule.key != Rules.catalogParse.id, Rules.all.contains(where: { $0.id == rule.key }) else { throw malformed("unknown rule \(rule.key)") }
                guard case .array(let entries) = rule.value else { throw malformed("\(rule.key) of \(file.key) is not a list") }
                for entry in entries {
                    var record = Record()
                    var subject = BaselineSubject()
                    guard let fields = entry.objectValue, fields.members.count == 5 else { throw malformed("an entry of \(file.key) does not have the five fields") }
                    for field in fields.members {
                        switch (field.key, field.value) {
                        case ("key", .null), ("values", .null), ("locales", .null): break
                        case ("key", .string(let value)): subject.key = value
                        case ("text", .string(let value)): subject.text = value
                        case ("values", .array(let values)) where !values.isEmpty && values.allSatisfy { $0 == .null || $0.stringValue != nil }:
                            subject.values = values.map(\.stringValue)
                        case ("locales", .array(let values)) where !values.isEmpty:
                            record.locales = Set(values.compactMap(\.stringValue).map(ByteKey.init))
                            guard record.locales.count == values.count else { throw malformed("invalid \"locales\" in \(file.key)") }
                        case ("count", .number(let value)):
                            guard let count = Int(value), count > 0 else { throw malformed("invalid \"count\" in \(file.key)") }
                            record.count = count
                        default: throw malformed("unexpected or invalid \"\(field.key)\" in \(file.key)")
                        }
                    }
                    guard records.updateValue(record, forKey: Identity(file: file.key, rule: rule.key, subject)) == nil else {
                        throw malformed("repeated entry in \(file.key)")
                    }
                }
            }
        }
    }

    public static func load(_ url: URL) throws -> LintBaseline {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw L10nError.notFound("The lint baseline \(url.path) does not exist; create it with `l10n-agent lint --print-baseline > <file>`")
        }
        do {
            return try LintBaseline(data: Data(contentsOf: url))
        } catch {
            throw L10nError.config("could not use \(url.path): \((error as? Malformed)?.description ?? error.localizedDescription)")
        }
    }

    /// The baseline file for every current finding of the project, and how many it lists. Only the
    /// caller decides where it goes: `lint` never writes files.
    public static func record(project: Project) throws -> (file: Data, recorded: Int) {
        let (report, unreadable) = try Linter(project: project).collect(LintOptions())
        guard unreadable.isEmpty else {
            throw L10nError.config("no baseline recorded, since findings of these catalogs are unknown until they can be parsed: \(unreadable.joined(separator: ", "))")
        }
        return (LintBaseline(report.diagnostics).serialized(), report.diagnostics.count)
    }
}
