import Foundation
import Testing

@testable import L10nCore

@Suite("Lint baseline")
struct BaselineTests {
    static let view = """
        import SwiftUI
        struct Home: View {
            var body: some View {
                Text("Welcome back")
                Text(String(localized: "home.gone"))
            }
        }
        """

    /// A project with findings in code and in its catalog, and the file its baseline goes to.
    static func makeProject(locales: String = "de, fr", entries: [String: Any]? = nil) throws -> (root: URL, baseline: URL) {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [\(locales)]\nkeys: { dynamicPrefixes: [home.] }\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON(entries ?? ["home.title": TestSupport.manual("Home")]),
            "App/Home.swift": view,
        ])
        return (root, root.appendingPathComponent("l10n-baseline.json"))
    }

    static func lint(_ root: URL, _ baseline: URL, _ options: LintOptions = LintOptions()) throws -> LintReport {
        try Linter(project: Project.discover(root: root)).run(options, baseline: LintBaseline.load(baseline))
    }

    /// As `lint --print-baseline > file` does, and how many findings it recorded.
    static func write(_ root: URL, _ baseline: URL) throws -> Int {
        let (file, recorded) = try LintBaseline.record(project: Project.discover(root: root))
        try file.write(to: baseline)
        return recorded
    }

    static func edit(_ root: URL, _ path: String, _ change: (String) -> String) throws {
        let url = root.appendingPathComponent(path)
        try change(String(contentsOf: url, encoding: .utf8)).write(to: url, atomically: true, encoding: .utf8)
    }

    static func setCatalog(_ root: URL, _ entries: [String: Any]) throws {
        try edit(root, "App/Localizable.xcstrings") { _ in TestSupport.catalogJSON(entries) }
    }

    @Test func recordedFindingsAreHiddenInEveryFormat() throws {
        let root = try TestSupport.copyFixture("SampleApp")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("l10n-baseline.json")
        let before = try Linter(project: Project.discover(root: root)).run()
        #expect(before.exitCode(failOn: .warning) == 1)
        #expect(before.summary.baselined == nil)

        #expect(try Self.write(root, url) == before.diagnostics.count)
        let report = try Self.lint(root, url)
        #expect(report.diagnostics.isEmpty)
        #expect(report.exitCode(failOn: .info) == 0)
        #expect(report.summary.baselined == before.diagnostics.count)
        #expect(report.summary.outdatedBaseline == 0)
        #expect(
            Reporter.render(report, format: .text, root: root)
                == "0 errors, 0 warnings, 0 info in 3 Swift files and 1 catalog (\(before.diagnostics.count) known findings in the baseline not shown)")
        #expect(Reporter.render(report, format: .xcode, root: root).isEmpty)
        #expect(try JSONDecoder().decode(LintReport.self, from: Data(Reporter.render(report, format: .json, root: root).utf8)) == report)
        #expect(try JSONParser.parse(Reporter.render(report, format: .sarif, root: root))["runs"] != nil)

        // Writing again gives the same bytes, and reading loses nothing.
        let data = try Data(contentsOf: url)
        _ = try Self.write(root, url)
        #expect(try Data(contentsOf: url) == data)
        #expect(try LintBaseline(data: data).serialized() == data)
    }

    @Test func onlyNewCodeFindingsAreReported() throws {
        let (root, url) = try Self.makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try Self.write(root, url)

        try Self.edit(root, "App/Home.swift") { "// moved\n\n" + $0.replacingOccurrences(of: "Text(\"W", with: "Text( \"W") }
        #expect(try Self.lint(root, url).diagnostics.isEmpty)

        try Self.edit(root, "App/Home.swift") { $0.replacingOccurrences(of: "        Text(String", with: "        Text(\"Sign out\")\n        Text(String") }
        let new = try Self.lint(root, url)
        #expect(new.diagnostics.map(\.rule) == [Rules.textAsKey.id])
        #expect(new.diagnostics.first?.message.contains("Sign out") == true)
        #expect(new.summary.warnings == 1 && new.summary.errors == 0)
        #expect(new.exitCode(failOn: .warning) == 1)

        // Another copy of a recorded text: nothing tells which one is new.
        try Self.edit(root, "App/Home.swift") { $0.replacingOccurrences(of: "Sign out", with: "Welcome back") }
        #expect(try Self.lint(root, url).diagnostics.map(\.rule) == [Rules.textAsKey.id, Rules.textAsKey.id])

        // The same missing key in another table is another finding.
        try Self.edit(root, "App/Home.swift") {
            $0.replacingOccurrences(of: "Text(\"Welcome back\")\n        Text(String", with: "Text(String(localized: \"home.gone\", table: \"Other\"))\n        Text(String")
        }
        #expect(try Self.lint(root, url).diagnostics.map(\.message) == ["Key \"home.gone\" is not defined in Other.xcstrings"])
    }

    @Test func anInterpolationIsNotItsEscapedText() throws {
        let (root, url) = try Self.makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.edit(root, "App/Home.swift") { $0.replacingOccurrences(of: "Welcome back", with: #"Welcome \\(name)"#) }
        _ = try Self.write(root, url)
        #expect(try Self.lint(root, url).diagnostics.isEmpty)
        try Self.edit(root, "App/Home.swift") { $0.replacingOccurrences(of: #"\\(name)"#, with: #"\(name)"#) }
        #expect(try Self.lint(root, url).diagnostics.map(\.rule) == [Rules.textAsKey.id])
    }

    @Test func onlyNewCatalogFindingsAreReported() throws {
        func entry(_ translations: [String: [String: Any]]) -> [String: Any] { ["home.title": TestSupport.manual("Home %@", translations: translations)] }
        let de = TestSupport.unit("Start %@")
        let fr = TestSupport.unit("Accueil %@")
        let (root, url) = try Self.makeProject(entries: entry(["de": TestSupport.unit("Start %d"), "fr": fr]))
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try Self.write(root, url)

        // Another problem of the same translation, and the same problem in another locale.
        try Self.setCatalog(root, entry(["de": TestSupport.unit("Start"), "fr": fr]))
        #expect(try Self.lint(root, url).diagnostics.map(\.rule) == [Rules.formatMismatch.id])
        try Self.setCatalog(root, entry(["de": TestSupport.unit("Start %d"), "fr": TestSupport.unit("Accueil %d")]))
        #expect(try Self.lint(root, url).diagnostics.map(\.locales) == [["fr"]])

        // Missing in de and fr, then translated to de: nothing new. Missing in ja too: new.
        try Self.setCatalog(root, entry([:]))
        _ = try Self.write(root, url)
        try Self.setCatalog(root, entry(["de": de]))
        let translated = try Self.lint(root, url)
        #expect(translated.diagnostics.isEmpty)
        #expect(translated.summary.outdatedBaseline == 1)
        #expect(Reporter.render(translated, format: .text, root: root).contains("1 baseline entry is outdated"))
        try Self.edit(root, ".l10n-agent.yml") { $0.replacingOccurrences(of: "[de, fr]", with: "[de, fr, ja]") }
        #expect(try Self.lint(root, url).diagnostics.map(\.rule) == [Rules.missingTranslation.id])
    }

    @Test func aLaterSourceEditOfAStaleTranslationIsNew() throws {
        func entry(_ source: String) -> [String: Any] { ["home.title": TestSupport.manual(source, translations: ["de": TestSupport.unit("Start")])] }
        let (root, url) = try Self.makeProject(locales: "de", entries: entry("Home"))
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try TranslationEngine(project: Project.discover(root: root)).accept(keys: nil, locales: nil, catalog: nil)
        try Self.setCatalog(root, entry("Begin"))
        _ = try Self.write(root, url)
        #expect(try Self.lint(root, url).diagnostics.isEmpty)
        try Self.setCatalog(root, entry("Leave"))
        #expect(try Self.lint(root, url).diagnostics.map(\.rule) == [Rules.staleTranslation.id])

        // Two sources with the same fingerprint, since that joins the texts.
        func plural(_ one: String, _ other: String) -> [String: Any] {
            ["home.title": TestSupport.entry(["en": TestSupport.variation("plural", ["one": one, "other": other]), "de": TestSupport.unit("Start")])]
        }
        func fingerprint() throws -> String? {
            let catalog = try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings"))
            return catalog.entry("home.title")?.localization("en").map(FingerprintStore.sourceFingerprint)
        }
        let joint = "\u{1E}variations/plural/other="
        try Self.setCatalog(root, plural("a", "b\(joint)c"))
        _ = try Self.write(root, url)
        #expect(try Self.lint(root, url).diagnostics.isEmpty)
        let before = try #require(try fingerprint())
        try Self.setCatalog(root, plural("a\(joint)b", "c"))
        #expect(try fingerprint() == before)
        #expect(try Self.lint(root, url).diagnostics.map(\.rule) == [Rules.staleTranslation.id])
    }

    @Test func everyFormatProblemOfATranslationCounts() throws {
        func entry(_ de: String, source: String = "Home %@ %@") -> [String: Any] { ["home.title": TestSupport.manual(source, translations: ["de": TestSupport.unit(de)])] }
        let (root, url) = try Self.makeProject(locales: "de", entries: entry("Start %d %@"))
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try Self.write(root, url)
        // The words do not matter, but a second mismatch does, although the message names only the first.
        try Self.setCatalog(root, entry("Anfang: %d %@", source: "Home: %@ %@"))
        #expect(try Self.lint(root, url).diagnostics.isEmpty)
        try Self.setCatalog(root, entry("Start %d %f"))
        #expect(try Self.lint(root, url).diagnostics.map(\.rule) == [Rules.formatMismatch.id])

        // The same texts, but only a plural case may leave out an argument.
        func plural(_ source: [String: Any], _ de: [String: Any]) -> [String: Any] { ["home.title": TestSupport.entry(["en": source, "de": de])] }
        for text in ["Start %#@EXTRA@", "Start %d"] {
            let de = TestSupport.variation("plural", ["one": text, "other": "Starts %@ %@"])
            try Self.setCatalog(root, plural(TestSupport.variation("plural", ["one": "Home %@ %@", "other": "Homes %@ %@"]), de))
            _ = try Self.write(root, url)
            #expect(try Self.lint(root, url).diagnostics.isEmpty)
            try Self.setCatalog(root, plural(TestSupport.unit("Homes %@ %@"), TestSupport.unit(text)))
            #expect(try Self.lint(root, url).diagnostics.map(\.rule) == [Rules.formatMismatch.id])
        }
        try Self.setCatalog(root, plural(TestSupport.variation("plural", ["one": "Home %@", "other": "Homes %@"]), TestSupport.unit("Start %#@EXTRA@")))
        _ = try Self.write(root, url)
        try Self.setCatalog(root, plural(TestSupport.unit("Homes %@"), TestSupport.unit("Start %#@EXTRA@")))
        #expect(try Self.lint(root, url).diagnostics.map(\.rule) == [Rules.formatMismatch.id])
    }

    @Test func aMissingSpecifierOfASubstitutionIsNotAQuestionMark() throws {
        func entry(_ format: String?) -> [String: Any] {
            func node(_ argument: Int, _ format: String?) -> [String: Any] {
                var node = TestSupport.counted("%#@COUNT@", index: argument, forms: ["one": "%arg file", "other": "%arg files"])
                var substitution = (node["substitutions"] as! [String: [String: Any]])["COUNT"]!
                substitution["formatSpecifier"] = format
                node["substitutions"] = ["COUNT": substitution]
                return node
            }
            return ["home.title": TestSupport.entry(["en": node(1, nil), "de": node(2, format)])]
        }
        let (root, url) = try Self.makeProject(locales: "de", entries: entry(nil))
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try Self.write(root, url)
        #expect(try Self.lint(root, url).diagnostics.isEmpty)
        try Self.setCatalog(root, entry("?"))
        #expect(try Self.lint(root, url).diagnostics.map(\.rule) == [Rules.formatMismatch.id])
    }

    @Test func changedKeyRulesAreNew() throws {
        let (root, url) = try Self.makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        func setKeys(_ keys: String) throws { try Self.edit(root, ".l10n-agent.yml") { _ in "locales: []\nkeys: { dynamicPrefixes: [home.], \(keys) }\n" } }
        try setKeys("scopes: [a, b]")
        _ = try Self.write(root, url)
        try setKeys("scopes: ['a, b']")
        #expect(try Self.lint(root, url).diagnostics.map(\.rule) == [Rules.keyStyle.id])
        try setKeys("forbiddenPrefixes: [home.]")
        _ = try Self.write(root, url)
        #expect(try Self.lint(root, url).diagnostics.isEmpty)
        try setKeys("forbiddenPrefixes: [home., home.t]")
        #expect(try Self.lint(root, url).diagnostics.map(\.rule) == [Rules.keyStyle.id])
    }

    @Test func aChangedGlossaryTermIsNew() throws {
        let entries = ["home.title": TestSupport.manual("Folder", translations: ["de": TestSupport.unit("Mappe")])]
        let (root, url) = try Self.makeProject(locales: "de", entries: entries)
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.edit(root, ".l10n-agent.yml") { $0 + "glossary: { Folder: { de: [Ordner, Verzeichnis] } }\n" }
        _ = try Self.write(root, url)
        #expect(try Self.lint(root, url).diagnostics.isEmpty)
        for forms in ["Verzeichnis", "Ordner or Verzeichnis", #"'Ordner" or "Verzeichnis'"#] {
            try Self.edit(root, ".l10n-agent.yml") { $0.replacing(/de: .* } }/, with: "de: \(forms) } }") }
            #expect(try Self.lint(root, url).diagnostics.map(\.rule) == [Rules.glossary.id])
        }
    }

    @Test func entriesATableLacksAreFindingsOfThatTable() throws {
        let (root, url) = try Self.makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.edit(root, "App/Home.swift") { $0.replacingOccurrences(of: "Text(\"Welcome back\")", with: "Text(\"404\", tableName: \"First\")") }
        _ = try Self.write(root, url)
        // Naming the default table changes nothing.
        try Self.edit(root, "App/Home.swift") { $0.replacingOccurrences(of: "\"home.gone\"", with: "\"home.gone\", table: \"Localizable\"") }
        #expect(try Self.lint(root, url).diagnostics.isEmpty)
        try Self.edit(root, "App/Home.swift") { $0.replacingOccurrences(of: "First", with: "Second") }
        #expect(try Self.lint(root, url).diagnostics.map(\.rule) == [Rules.nonTextLiteral.id])
    }

    @Test func partialRunsDoNotCallEntriesOutdated() throws {
        let (root, url) = try Self.makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try Self.write(root, url)
        for options in [LintOptions(rules: ["L10N002"]), LintOptions(files: ["App/Localizable.xcstrings"]), LintOptions(code: false), LintOptions(catalogs: false)] {
            let report = try Self.lint(root, url, options)
            #expect(report.diagnostics.isEmpty)
            #expect(report.summary.outdatedBaseline == nil)
        }
    }

    @Test(arguments: ["", "rules: { L10N100: off }\n"])
    func unreadableCatalogsAreNeverHidden(config: String) throws {
        let (root, url) = try Self.makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try Self.write(root, url)
        try Self.edit(root, ".l10n-agent.yml") { $0 + config }
        try Self.edit(root, "App/Localizable.xcstrings") { _ in "<<<<<<< HEAD" }

        #expect(throws: L10nError.self) { try Self.write(root, url) }
        guard config.isEmpty else {
            // Turned off, it cannot be reported, so the run must not pass.
            for rules in [nil, ["L10N100"], ["catalog-parse"]] as [Set<String>?] {
                #expect(throws: L10nError.self) { try Self.lint(root, url, LintOptions(rules: rules)) }
            }
            return
        }
        let report = try Self.lint(root, url)
        #expect(report.diagnostics.contains { $0.rule == Rules.catalogParse.id })
        #expect(report.summary.outdatedBaseline == nil)
    }

    static func file(_ entries: String, rule: String = "L10N002") -> Data {
        Data(#"{"findings": {"A.swift": {"\#(rule)": \#(entries)}}, "version": 1}"#.utf8)
    }

    @Test(arguments: [
        "", "[]", "{}", #"{"findings": {}}"#, #"{"findings": {}, "version": 2}"#, #"{"application": {}, "findings": {}, "version": 1}"#, #"{"findings": [], "version": 1}"#,
        #"{"findings": {"A.swift": []}, "version": 1}"#,
    ])
    func malformedBaselinesAreRefused(content: String) throws {
        let (root, url) = try Self.makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: L10nError.self) { try LintBaseline.load(url) }
        try content.write(to: url, atomically: true, encoding: .utf8)
        #expect(throws: L10nError.self) { try LintBaseline.load(url) }
    }

    @Test func malformedEntriesAreRefused() throws {
        let fields = [("key", #""a""#), ("text", #""b""#), ("values", #"["c", null]"#), ("locales", #"["de"]"#), ("count", "2")]
        func entry(_ fields: [(String, String)]) -> String { "{" + fields.map { "\"\($0.0)\": \($0.1)" }.joined(separator: ", ") + "}" }
        func refuses(_ entries: String, rule: String = "L10N002") -> Bool { (try? LintBaseline(data: Self.file(entries, rule: rule))) == nil }
        let valid = entry(fields)
        #expect(!refuses("[\(valid)]"))
        #expect(refuses(valid) && refuses("[{}]") && refuses("[1]") && refuses("[\(valid), \(valid)]"))
        #expect(refuses("[\(valid)]", rule: "L10N100") && refuses("[\(valid)]", rule: "L10N0O2"))
        #expect(refuses("[\(entry(fields + [("extra", "1")]))]"))
        let invalid = [
            "key": ["1"], "text": ["null", "1", #""H\u+065llo""#, #""\u-000""#], "values": ["[]", "[1]", #""c""#],
            "locales": ["[]", "[1]", #"["de", "de"]"#, #""de""#], "count": ["null", "0", "-1", "1.5", #""1""#],
        ]
        for (index, field) in fields.enumerated() {
            var other = fields
            other.remove(at: index)
            #expect(refuses("[\(entry(other))]"), "without \(field.0)")
            for value in invalid[field.0] ?? [] {
                other = fields
                other[index].1 = value
                #expect(refuses("[\(entry(other))]"), "\(field.0): \(value)")
            }
        }
    }

    @Test(arguments: [500, 20_000])
    func nestedBaselinesAreRefused(depth: Int) {
        let nested = String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
        #expect(throws: LintBaseline.Malformed.self) { try LintBaseline(data: Data("{\"extra\": \(nested), \"findings\": {}, \"version\": 1}".utf8)) }
    }

    @Test func everyTextSurvivesTheFile() throws {
        let scalars = (0...0x2FF).compactMap(Unicode.Scalar.init) + ["\u{2028}", "\u{FEFF}", "\u{FFFF}", "\u{1F600}", "\u{10FFFF}"]
        var diagnostic = Diagnostic(rule: Rules.textAsKey, severity: .warning, message: "", file: "A \"b\"\\c.swift", line: 1)
        diagnostic.subject = BaselineSubject(key: "", text: scalars.map { String(Character($0)) }.joined(), values: scalars.map { String(Character($0)) } + [nil, ""])
        let baseline = LintBaseline([diagnostic])
        #expect(try LintBaseline(data: baseline.serialized()).records == baseline.records)
    }

    @Test func textsAreComparedByBytes() throws {
        let entries = ["caf\u{E9}", "cafe\u{301}"].map { #"{"key": null, "text": "\#($0)", "values": null, "locales": null, "count": 1}"# }
        #expect(try LintBaseline(data: Self.file("[\(entries.joined(separator: ", "))]")).records.count == 2)
    }
}
