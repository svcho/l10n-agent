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
        var locales: Set<String> = []

        func covers(_ other: Record) -> Bool { other.count <= count && other.locales.isSubset(of: locales) }
    }

    private(set) var records: [Identity: Record]

    init(_ diagnostics: [Diagnostic]) {
        records = Self.group(diagnostics.filter(Self.canHide))
    }

    private static func group(_ diagnostics: [Diagnostic]) -> [Identity: Record] {
        diagnostics.reduce(into: [:]) { result, diagnostic in
            result[Identity(diagnostic), default: Record()].count += 1
            result[Identity(diagnostic), default: Record()].locales.formUnion(diagnostic.locales ?? [])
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
    func serialized() -> Data {
        var files = JSONObject()
        for (file, inFile) in Dictionary(grouping: records, by: \.key.file) {
            var rules = JSONObject()
            for (rule, inRule) in Dictionary(grouping: inFile, by: \.key.rule) {
                let entries = inRule.map { identity, record in
                    var entry = JSONObject()
                    let values = JSONValue.array(identity.values.map { $0.map { .string($0.string) } ?? .null })
                    if let key = identity.key { entry["key"] = .string(key.string) }
                    if let text = identity.text { entry["text"] = .string(text.string) }
                    if !identity.values.isEmpty { entry["values"] = values }
                    if !record.locales.isEmpty { entry["locales"] = .array(record.locales.sorted().map(JSONValue.string)) }
                    if record.count > 1 { entry["count"] = .number(String(record.count)) }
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
        do { root = try JSONParser.parse(data) } catch { throw malformed("\(error)") }
        // Another program's file may have these two fields too.
        guard root.objectValue?.members.count == 2 else { throw malformed("expected only \"findings\" and \"version\"") }
        guard root["version"] == .number("1") else { throw malformed("missing or unsupported \"version\"") }
        guard let files = root["findings"]?.objectValue else { throw malformed("missing \"findings\" object") }
        records = [:]
        for file in files.members {
            guard let rules = file.value.objectValue else { throw malformed("\(file.key) is not an object") }
            for rule in rules.members {
                guard case .array(let entries) = rule.value else { throw malformed("\(rule.key) of \(file.key) is not a list") }
                for entry in entries {
                    var record = Record(count: 1)
                    var subject = BaselineSubject()
                    guard let fields = entry.objectValue else { throw malformed("an entry of \(file.key) is not an object") }
                    for field in fields.members {
                        switch (field.key, field.value) {
                        case ("key", .string(let value)): subject.key = value
                        case ("text", .string(let value)): subject.text = value
                        case ("values", .array(let values)):
                            guard values.allSatisfy({ $0 == .null || $0.stringValue != nil }) else { throw malformed("invalid \"values\" in \(file.key)") }
                            subject.values = values.map(\.stringValue)
                        case ("count", .number(let value)):
                            guard let count = Int(value), count > 0 else { throw malformed("invalid \"count\" in \(file.key)") }
                            record.count = count
                        case ("locales", .array(let values)):
                            record.locales = Set(values.compactMap(\.stringValue))
                            guard record.locales.count == values.count else { throw malformed("invalid \"locales\" in \(file.key)") }
                        default: throw malformed("unexpected \"\(field.key)\" in \(file.key)")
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
            throw L10nError.notFound("The lint baseline \(url.path) does not exist; create it with `l10n-agent lint --write-baseline <file>`")
        }
        do {
            return try LintBaseline(data: Data(contentsOf: url))
        } catch {
            throw L10nError.config("could not use \(url.path): \((error as? Malformed)?.description ?? error.localizedDescription)")
        }
    }

    /// Replaces only a valid baseline that is still the file just checked: the project lock does
    /// not keep other programs from saving here.
    private func save(to url: URL, root: URL) throws {
        let data = serialized()
        guard FileManager.default.fileExists(atPath: url.path) else {
            // Lint would read the new file as whatever the link stands for, such as the fingerprints.
            if let link = Self.link(to: url, in: root) {
                throw L10nError.config("no baseline written, since \(link.path) is a link to \(url.path); choose another file, or remove the link")
            }
            guard try AtomicFile.create(data, at: url) else { throw L10nError.config("\(url.path) was not replaced, since it appeared just now") }
            return
        }
        guard let existing = try? Data(contentsOf: url), (try? LintBaseline(data: existing)) != nil else {
            throw L10nError.config("\(url.path) was not replaced, since it is not a valid lint baseline; choose another file, or delete it first")
        }
        guard (try? Data(contentsOf: url)) == existing else { throw L10nError.config("\(url.path) was not replaced, since it changed just now") }
        try AtomicFile.write(data, to: url)
    }

    /// A symbolic link in the project that leads to `url`, where nothing exists yet.
    private static func link(to url: URL, in root: URL) -> URL? {
        let files = FileManager.default
        /// The folder itself, however its path is spelled.
        func folder(_ url: URL) -> [NSNumber]? {
            guard let attributes = try? files.attributesOfItem(atPath: url.deletingLastPathComponent().path + "/.") else { return nil }
            return [attributes[.systemNumber], attributes[.systemFileNumber]].compactMap { $0 as? NSNumber }
        }
        let destination = folder(url)
        // The folder of the fingerprints may be a link out of the project, which is not searched.
        var links = [FingerprintStore.path(root: root)]
        let entries = files.enumerator(at: root.resolvingSymlinksInPath(), includingPropertiesForKeys: nil)
        while let entry = entries?.nextObject() as? URL {
            if (try? files.destinationOfSymbolicLink(atPath: entry.path)) != nil { links.append(entry) }
        }
        for link in links {
            var target = link
            // As many links in a row as the system follows.
            for _ in 0..<32 {
                guard let next = try? files.destinationOfSymbolicLink(atPath: target.path) else { break }
                // Not standardized: `..` after a linked folder is the parent of the folder it leads to.
                target = URL(fileURLWithPath: next.hasPrefix("/") ? next : target.deletingLastPathComponent().path + "/" + next)
                if target.lastPathComponent.caseInsensitiveCompare(url.lastPathComponent) == .orderedSame, folder(target) == destination { return link }
            }
        }
        return nil
    }

    /// Records every current finding of the project in `url` and returns the report that
    /// linting with this baseline gives, and how many findings it recorded.
    public static func write(project: Project, to url: URL) throws -> (report: LintReport, recorded: Int) {
        // Replacing a symlink itself would fail.
        let url = url.resolvingSymlinksInPath()
        // A new file must not become a catalog, the config, source code or the fingerprints.
        guard url.pathExtension.lowercased() == "json", url.lastPathComponent.lowercased() != FingerprintStore.path(root: project.root).lastPathComponent else {
            throw L10nError.config("a lint baseline must be a .json file, and not named fingerprints.json: \(url.path)")
        }
        guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) else {
            throw L10nError.notFound("The folder \(url.deletingLastPathComponent().path) does not exist")
        }
        return try ProjectLock.withLock(root: project.root) {
            let (report, unreadable) = try Linter(project: project).collect(LintOptions())
            guard unreadable.isEmpty else {
                throw L10nError.config("no baseline written, since findings of these catalogs are unknown until they can be parsed: \(unreadable.joined(separator: ", "))")
            }
            let baseline = LintBaseline(report.diagnostics)
            try baseline.save(to: url, root: project.root)
            return (baseline.filter(report, complete: true), report.diagnostics.count)
        }
    }
}
