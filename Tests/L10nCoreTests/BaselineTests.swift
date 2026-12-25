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

    static func write(_ root: URL, _ baseline: URL) throws -> (report: LintReport, recorded: Int) {
        try LintBaseline.write(project: Project.discover(root: root), to: baseline)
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

        let written = try Self.write(root, url)
        #expect(written.recorded == before.diagnostics.count)
        let report = try Self.lint(root, url)
        #expect(report == written.report)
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
        for options in [LintOptions(rules: ["L10N002"]), LintOptions(files: ["App/Other"]), LintOptions(code: false), LintOptions(catalogs: false)] {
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
        let recorded = try Data(contentsOf: url)
        try Self.edit(root, ".l10n-agent.yml") { $0 + config }
        try Self.edit(root, "App/Localizable.xcstrings") { _ in "<<<<<<< HEAD" }

        #expect(throws: L10nError.self) { try Self.write(root, url) }
        #expect(try Data(contentsOf: url) == recorded)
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

        // Not even when the file names one.
        let forged = #"{"findings": {"App/Localizable.xcstrings": {"L10N100": [{}]}}, "version": 1}"#
        #expect(try LintBaseline(data: Data(forged.utf8)).filter(report, complete: false).diagnostics.count == report.diagnostics.count)
    }

    @Test func otherFilesAreNeverReplaced() throws {
        let (root, url) = try Self.makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let catalog = root.appendingPathComponent("App/Localizable.xcstrings")
        let before = try Data(contentsOf: catalog)
        #expect(throws: L10nError.self) { try Self.write(root, catalog) }
        #expect(try Data(contentsOf: catalog) == before)
        #expect(throws: L10nError.self) { try Self.write(root, root) }

        // A link to a baseline keeps being a link.
        _ = try Self.write(root, url)
        let link = root.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        try Self.edit(root, "App/Home.swift") { $0.replacingOccurrences(of: "Welcome back", with: "Hello there") }
        _ = try Self.write(root, link)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == url.path)
        #expect(try Self.lint(root, url).diagnostics.isEmpty)
    }

    @Test(arguments: [".l10n-agent/fingerprints.json", ".l10n-agent/Fingerprints.JSON", "App/Settings.xcstrings", "App/New.swift", "App/baseline"])
    func filesTheToolReadsAreNeverCreated(path: String) throws {
        let (root, _) = try Self.makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let before = try Linter(project: Project.discover(root: root)).run()
        let url = root.appendingPathComponent(path)
        #expect(throws: L10nError.self) { try Self.write(root, url) }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(try Linter(project: Project.discover(root: root)).run() == before)
    }

    /// Links that lead nowhere until the baseline exists.
    @Test(
        arguments: [".l10n-agent/fingerprints.json", "App/Settings.xcstrings", ".l10n-agent.yml"],
        ["l10n-baseline.json", "App/../L10N-baseline.json", "linked/../l10n-baseline.json", "hop.json"])
    func aBaselineNeverBecomesAFileTheToolReads(link: String, target: String) throws {
        let (root, url) = try Self.makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("linked").path, withDestinationPath: "App")
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("hop.json").path, withDestinationPath: "l10n-baseline.json")
        let link = root.appendingPathComponent(link)
        try? FileManager.default.removeItem(at: link)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: root.path + "/" + target)
        let before = try Linter(project: Project.discover(root: root)).run()
        #expect(!before.diagnostics.isEmpty)
        #expect(throws: L10nError.self) { try Self.write(root, url) }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(try Linter(project: Project.discover(root: root)).run() == before)
    }

    @Test func linkedProjectsAndStateFoldersAreSearchedToo() throws {
        let (root, url) = try Self.makeProject()
        let outside = try TestSupport.makeProject(["state/keep": ""])
        defer { for folder in [root, outside] { try? FileManager.default.removeItem(at: folder) } }
        let alias = outside.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let catalog = root.appendingPathComponent("App/Settings.xcstrings")
        try FileManager.default.createSymbolicLink(at: catalog, withDestinationURL: url)
        #expect(throws: L10nError.self) { try Self.write(alias, alias.appendingPathComponent("l10n-baseline.json")) }
        try FileManager.default.removeItem(at: catalog)

        let state = root.appendingPathComponent(".l10n-agent")
        try? FileManager.default.removeItem(at: state)
        try FileManager.default.createSymbolicLink(at: state, withDestinationURL: outside.appendingPathComponent("state"))
        let fingerprints = outside.appendingPathComponent("state/fingerprints.json")
        try FileManager.default.createSymbolicLink(at: fingerprints, withDestinationURL: url)
        #expect(throws: L10nError.self) { try Self.write(root, url) }
        #expect(!FileManager.default.fileExists(atPath: url.path))

        try FileManager.default.removeItem(at: fingerprints)
        _ = try Self.write(root, url)
        #expect(try Self.lint(root, url).diagnostics.isEmpty)
    }

    @Test func missingFoldersAreNotCreated() throws {
        let (root, _) = try Self.makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent(".l10n-agent")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: state.appendingPathComponent("fingerprints.json").path, withDestinationPath: "../reports")
        #expect(throws: L10nError.self) { try Self.write(root, root.appendingPathComponent("reports/baseline.json")) }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("reports").path))
        #expect(try !Linter(project: Project.discover(root: root)).run().diagnostics.isEmpty)
    }

    @Test(arguments: [
        "", "[]", "{}", #"{"findings": {}}"#, #"{"findings": {}, "version": 2}"#, #"{"application": {}, "findings": {}, "version": 1}"#, #"{"findings": [], "version": 1}"#,
        #"{"findings": {"A.swift": []}, "version": 1}"#, #"{"findings": {"A.swift": {"L10N001": {}}}, "version": 1}"#,
        #"{"findings": {"A.swift": {"L10N001": [{"text": 1}]}}, "version": 1}"#, #"{"findings": {"A.swift": {"L10N001": [{"count": 0}]}}, "version": 1}"#,
        #"{"findings": {"A.swift": {"L10N001": [{"locales": [1]}]}}, "version": 1}"#, #"{"findings": {"A.swift": {"L10N001": [{"values": [1]}]}}, "version": 1}"#,
        #"{"findings": {"A.swift": {"L10N001": [{"text": "a"}, {"text": "a"}]}}, "version": 1}"#,
    ])
    func malformedBaselinesAreRefused(content: String) throws {
        let (root, url) = try Self.makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: L10nError.self) { try LintBaseline.load(url) }
        try content.write(to: url, atomically: true, encoding: .utf8)
        #expect(throws: L10nError.self) { try LintBaseline.load(url) }
    }

    @Test func textsAreComparedByBytes() throws {
        let baseline = try LintBaseline(
            data: Data("{\"findings\": {\"A.swift\": {\"L10N001\": [{\"text\": \"caf\u{E9}\"}, {\"text\": \"cafe\u{301}\", \"count\": 2}]}}, \"version\": 1}".utf8))
        #expect(baseline.records.count == 2)
    }
}
