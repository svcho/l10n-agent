import Foundation
import Testing

@testable import L10nCore

/// Xcode does not take the project lock: catalogs can change while `translate` waits for the model.
@Suite("Catalog edits during translate")
struct ConcurrentEditTests {
    static let path = "App/Localizable.xcstrings"

    let titles = ["a.title": TestSupport.manual("Open"), "b.title": TestSupport.manual("Close")]
    static let answer = #"{"translations":[{"id":"1","text":"Neu"}]}"#
    static let noAnswer = #"{"translations":[]}"#

    func fixture(_ strings: [String: Any]) throws -> URL {
        try TestSupport.makeProject([".l10n-agent.yml": "locales: [de]\n", Self.path: TestSupport.catalogJSON(strings)])
    }

    func run(_ root: URL, batchSize: Int = 1, model: ScriptedChatModel) async throws -> TranslateReport {
        try await TranslationEngine(project: Project.discover(root: root)).run(TranslateOptions(batchSize: batchSize), model: model)
    }

    /// Runs an outside edit during a model request. The test can also withhold its reply.
    func translate(
        _ strings: [String: Any], batchSize: Int = 1, during request: Int = 1, dropsReply: Bool = false,
        baseline: (key: String, fingerprint: String)? = nil, edit: @escaping @Sendable (URL) throws -> Void
    ) async throws -> (root: URL, report: TranslateReport) {
        let root = try fixture(strings)
        if let baseline { try Self.record(root, baseline.key, baseline.fingerprint) }
        let echo = EchoTranslator(transform: { _, text in "T " + text }).model()
        let calls = Counter()
        let model = ScriptedChatModel { system, user in
            let attempt = await calls.next()
            if attempt == request { try edit(root) }
            if dropsReply && attempt >= request { return Self.noAnswer }
            return try await echo.complete(system: system, user: user)
        }
        let report = try await run(root, batchSize: batchSize, model: model)
        if dropsReply { #expect(await calls.value == request + TranslatorConfig().maxRetries) }
        return (root, report)
    }

    static func record(_ root: URL, _ key: String, _ value: String) throws {
        var store = try FingerprintStore.load(root: root)
        store.set(catalog: path, key: key, locale: "de", fingerprint: value)
        try store.save()
    }

    static func update(_ root: URL, _ body: (inout StringCatalog) -> Void) throws {
        var catalog = try StringCatalog.load(root.appendingPathComponent(path))
        body(&catalog)
        try catalog.write()
    }

    static func set(_ root: URL, _ key: String, _ locale: String, _ value: String, state: String = "translated") throws {
        try update(root) { catalog in
            var entry = catalog.entry(key) ?? CatalogEntry()
            entry.setLocalization(locale, LocalizationNode(unit: StringUnit(state: state, value: value)))
            catalog.setEntry(key, entry)
        }
    }

    func catalog(_ root: URL) throws -> StringCatalog { try StringCatalog.load(root.appendingPathComponent(Self.path)) }

    func unit(_ root: URL, _ key: String, _ locale: String = "de") throws -> StringUnit? {
        try catalog(root).entry(key)?.localization(locale)?.stringUnit
    }

    func fingerprint(_ root: URL, _ key: String) throws -> String? {
        try FingerprintStore.load(root: root).fingerprint(catalog: Self.path, key: key, locale: "de")
    }

    @Test(arguments: ["translated", "needs_review", "new"], [1, 2])
    func translationsWrittenDuringTheRunAreKept(state: String, request: Int) async throws {
        // b.title is edited while an earlier batch (1) or its own batch (2) waits.
        let (root, report) = try await translate(titles, during: request) { try Self.set($0, "b.title", "de", "Mensch", state: state) }
        #expect(try unit(root, "a.title") == StringUnit(state: "needs_review", value: "T Open"))
        #expect(try unit(root, "b.title") == StringUnit(state: state, value: "Mensch"))
        #expect(report.translated == 1 && report.failed.isEmpty)
        #expect(report.warnings.count == 1 && report.warnings[0].contains("b.title [de]"))
        #expect(try fingerprint(root, "b.title") == nil)
    }

    @Test func unrelatedEditsSurviveAndTheRunContinues() async throws {
        let (root, report) = try await translate(titles) { root in
            try Self.set(root, "c.new", "en", "Added in Xcode")
            try Self.set(root, "a.title", "fr", "Ouvrir")
            try Self.update(root) { catalog in
                var entry = catalog.entry("b.title")!
                entry.comment = "Edited comment"
                catalog.setEntry("b.title", entry)
            }
        }
        #expect(report.translated == 2)
        #expect(report.warnings.isEmpty && report.failed.isEmpty)
        #expect(try unit(root, "c.new", "en")?.value == "Added in Xcode")
        #expect(try unit(root, "a.title", "fr")?.value == "Ouvrir")
        #expect(try catalog(root).entry("b.title")?.comment == "Edited comment")
        #expect(try unit(root, "b.title")?.value == "T Close")
    }

    @Test func changedSourceTextIsNotGivenTheOldTranslation() async throws {
        let (root, report) = try await translate(["a.title": TestSupport.manual("Open")]) { try Self.set($0, "a.title", "en", "Delete") }
        #expect(try unit(root, "a.title") == nil)
        #expect(report.translated == 0)
        #expect(report.failed.map(\.key) == ["a.title"])
        #expect(report.failed.first?.reason.contains("source text changed") == true)
        #expect(try fingerprint(root, "a.title") == nil)
    }

    @Test func removedAndUntranslatableKeysAreNotBroughtBack() async throws {
        let (root, report) = try await translate(titles, batchSize: 10) { root in
            try Self.update(root) { catalog in
                catalog.setEntry("a.title", nil)
                var entry = catalog.entry("b.title")!
                entry.shouldTranslate = false
                catalog.setEntry("b.title", entry)
            }
        }
        #expect(try catalog(root).keys == ["b.title"])
        #expect(try unit(root, "b.title") == nil)
        #expect(report.translated == 0 && report.failed.isEmpty)
        #expect(report.warnings.count == 2)
    }

    @Test func emptyPlaceholdersAddedByXcodeAreStillFilled() async throws {
        let (root, report) = try await translate(["a.title": TestSupport.manual("Open")]) { try Self.set($0, "a.title", "de", "", state: "new") }
        #expect(try unit(root, "a.title") == StringUnit(state: "needs_review", value: "T Open"))
        #expect(report.warnings.isEmpty)
    }

    /// One device case was written before the next request saw the source edit.
    @Test(arguments: [false, true])
    func halfTranslatedKeyBecomesStaleWhenItsSourceChanges(dropsReply: Bool) async throws {
        let (root, report) = try await translate(["a.hint": Self.device()], during: 2, dropsReply: dropsReply) {
            try Self.changeSource($0, "a.hint", device: "iphone", to: "Touch")
        }
        #expect(report.translated == 1 && report.failed.count == 1)
        try await expectMissingAndStale(root)
    }

    func expectMissingAndStale(_ root: URL) async throws {
        let next = try await TranslationEngine(project: Project.discover(root: root)).run(TranslateOptions(dryRun: true), model: nil)
        #expect(next.units?.map(\.reason).sorted() == ["missing", "stale"])
    }

    @Test(arguments: [true, false]) func clearedTranslationIsNotFilledAgain(removed: Bool) async throws {
        // Broken specifiers make the machine draft planned for retranslation.
        let strings = ["a.count": TestSupport.manual("%lld files", translations: ["de": TestSupport.unit("Dateien", state: "needs_review")])]
        let (root, report) = try await translate(strings) { root in
            if removed {
                try Self.update(root) { catalog in
                    var entry = catalog.entry("a.count")!
                    entry.setLocalization("de", nil)
                    catalog.setEntry("a.count", entry)
                }
            } else {
                try Self.set(root, "a.count", "de", "", state: "new")
            }
        }
        #expect(report.translated == 0 && report.warnings.count == 1)
        let expected = removed ? nil : StringUnit(state: "new", value: "")
        #expect(try unit(root, "a.count") == expected)
    }

    @Test func sourceAndTranslationEditedTogetherIsKeptAndReported() async throws {
        let (root, report) = try await translate(["a.title": TestSupport.manual("Open")]) { root in
            try Self.set(root, "a.title", "en", "Delete")
            try Self.set(root, "a.title", "de", "Löschen")
        }
        #expect(try unit(root, "a.title") == StringUnit(state: "translated", value: "Löschen"))
        #expect(report.failed.map(\.key) == ["a.title"])
    }

    @Test func changedSourceLanguageStopsTheWrite() async throws {
        let (root, report) = try await translate(["Open": [String: Any]()]) { try Self.update($0) { $0.sourceLanguage = "de" } }
        #expect(try unit(root, "Open") == nil)
        #expect(report.failed.map(\.key) == ["Open"])
    }

    @Test func catalogReplacedByAnOutsideSymlinkStopsTheRun() async throws {
        let outside = try TestSupport.makeProject(["Other.xcstrings": TestSupport.catalogJSON(["a.title": TestSupport.manual("Open")])]).appendingPathComponent("Other.xcstrings")
        let before = try Data(contentsOf: outside)
        let (root, report) = try await translate(["a.title": TestSupport.manual("Open")]) { root in
            let url = root.appendingPathComponent(Self.path)
            try FileManager.default.removeItem(at: url)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: outside)
        }
        #expect(report.translated == 0 && report.aborted?.contains("outside the project") == true)
        #expect(try Data(contentsOf: outside) == before)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: root.appendingPathComponent(Self.path).path) == outside.path)
    }

    /// `edit` runs during a request while b.title has an approved translation of an older source.
    func translateNextToStaleKey(_ edit: @escaping @Sendable (URL) throws -> Void) async throws -> (root: URL, report: TranslateReport) {
        let strings = titles.merging(["b.title": TestSupport.manual("Close", translations: ["de": TestSupport.unit("Alt")])]) { _, stale in stale }
        return try await translate(strings, baseline: ("b.title", "older-source"), edit: edit)
    }

    @Test func deletedFingerprintsStopTheRun() async throws {
        let (root, report) = try await translateNextToStaleKey { try FileManager.default.removeItem(at: FingerprintStore.path(root: $0)) }
        #expect(report.translated == 0 && report.aborted?.contains("fingerprints.json was removed") == true)
        #expect(try unit(root, "a.title") == nil)
        // Not recreated without the history that marks b.title as stale.
        #expect(!FileManager.default.fileExists(atPath: FingerprintStore.path(root: root).path))
    }

    @Test func stateFolderReplacedByASymlinkStopsTheRun() async throws {
        let outside = try TestSupport.makeProject(["fingerprints.json": #"{"catalogs":{},"version":1}"#])
        let (root, report) = try await translateNextToStaleKey { root in
            let folder = root.appendingPathComponent(".l10n-agent")
            try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("moved"))
            try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: outside)
        }
        #expect(report.translated == 0 && report.aborted?.contains("another place") == true)
        #expect(try unit(root, "a.title") == nil)
        #expect(try String(contentsOf: outside.appendingPathComponent("fingerprints.json"), encoding: .utf8) == #"{"catalogs":{},"version":1}"#)
    }

    @Test func catalogFolderRedirectedInsideTheProjectStopsTheRun() async throws {
        let (root, report) = try await translate(["a.title": TestSupport.manual("Open")]) { root in
            // Another catalog with the same key, also without a translation.
            try FileManager.default.copyItem(at: root.appendingPathComponent("App"), to: root.appendingPathComponent("Other"))
            try FileManager.default.moveItem(at: root.appendingPathComponent("App"), to: root.appendingPathComponent("Moved"))
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("App"), withDestinationURL: root.appendingPathComponent("Other"))
        }
        #expect(report.translated == 0 && report.aborted?.contains("another place") == true)
        for folder in ["Other", "Moved"] {
            #expect(try StringCatalog.load(root.appendingPathComponent("\(folder)/Localizable.xcstrings")).entry("a.title")?.localization("de") == nil)
        }
    }

    /// A catalog folder that was a symlink all along keeps working, batch after batch.
    @Test func symlinkedCatalogFolderTranslatesAllBatches() async throws {
        let strings = ["a.title": TestSupport.manual("Open"), "b.title": TestSupport.manual("Close"), "c.title": TestSupport.manual("Save")]
        let root = try TestSupport.makeProject([".l10n-agent.yml": "locales: [de]\ncatalog: \(Self.path)\n", "Real/Localizable.xcstrings": TestSupport.catalogJSON(strings)])
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("App"), withDestinationURL: root.appendingPathComponent("Real"))
        let model = ScriptedChatModel { _, _ in Self.answer }
        // Discovery finds only `Real`; name the catalog by its path through the symlink.
        let found = try Project.discover(root: root)
        let project = Project(root: found.root, config: found.config, catalogURLs: [found.root.appendingPathComponent(Self.path)], swiftFiles: [], xcode: found.xcode)
        let report = try await TranslationEngine(project: project).run(TranslateOptions(batchSize: 1), model: model)
        #expect(report.aborted == nil && report.failed.isEmpty && report.translated == 3)
        #expect(try fingerprint(root, "c.title") != nil, "recorded for the path through the symlink")
    }

    /// b.title is approved but stale. It is gone or malformed during one batch and back in the next.
    @Test(arguments: [nil, #"{"extractionState":"manual"}"#, #"{"localizations":{"de":"x"}}"#, #"{"localizations":"x"}"#])
    func staleTranslationThatDisappearsForAMomentStaysStale(_ interim: String?) async throws {
        let strings = ["a.title": TestSupport.manual("Open"), "b.title": TestSupport.manual("Close"), "c.title": TestSupport.manual("Save")]
        let root = try fixture(strings)
        try Self.set(root, "b.title", "de", "Alt")
        try Self.record(root, "b.title", "older-source")
        let original = try #require(try catalog(root).entry("b.title"))
        let replacement = try interim.map { CatalogEntry(raw: try #require(try JSONParser.parse($0).objectValue)) }
        let calls = Counter()
        let model = ScriptedChatModel { _, _ in
            let first = await calls.next() == 1
            try Self.update(root) { $0.setEntry("b.title", first ? replacement : original) }
            return Self.answer
        }
        let report = try await run(root, model: model)
        #expect(report.translated == 2 && report.aborted == nil)
        #expect(try unit(root, "b.title") == StringUnit(state: "translated", value: "Alt"))
        #expect(try fingerprint(root, "b.title") == "older-source")
        let lint = try Linter(project: try Project.discover(root: root)).run(LintOptions(rules: ["L10N103"]))
        #expect(lint.diagnostics.map(\.key) == ["b.title"])
    }

    /// Malformed values are someone's edit too, even if they do not read as a translation.
    @Test(arguments: [
        #"{"localizations":{"de":{"stringUnit":"Mensch"}}}"#, #"{"localizations":{"de":"Mensch"}}"#, #"{"localizations":"Mensch"}"#,
        #"{"localizations":{"de":{"stringUnit":{"state":"new","value":5}}}}"#,
    ])
    func malformedTranslationIsKept(_ json: String) async throws {
        let edited = try #require(try JSONParser.parse(json).objectValue)
        let (root, report) = try await translate(["Open": [String: Any]()]) { root in try Self.update(root) { $0.setEntry("Open", CatalogEntry(raw: edited)) } }
        #expect(try catalog(root).entry("Open")?.raw == edited)
        #expect(report.translated == 0 && report.warnings.count == 1)
        #expect(try fingerprint(root, "Open") == nil)
    }

    /// A state folder that was a symlink all along keeps working.
    @Test func symlinkedStateFolderStillWorks() async throws {
        let root = try fixture(["a.title": TestSupport.manual("Open")])
        let state = try TestSupport.makeProject([".keep": ""])
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(".l10n-agent"), withDestinationURL: state)
        let model = ScriptedChatModel { _, _ in Self.answer }
        let report = try await run(root, model: model)
        #expect(report.translated == 1 && report.aborted == nil)
        #expect(FileManager.default.fileExists(atPath: state.appendingPathComponent("fingerprints.json").path))
    }

    /// Marking the key Don't Translate mid-run cannot clear a stale approved case.
    @Test func staleApprovedPartIsNotRestampedByOtherEdits() async throws {
        let source = ["iphone": "Tap", "mac": "Click", "other": "Press"]
        let device = variationEntry("device", source, german: ["other": TestSupport.unit("Alt")])
        let (root, report) = try await translate(["a.hint": device], during: 2, baseline: ("a.hint", "old-source")) { root in
            try Self.update(root) { catalog in
                var entry = catalog.entry("a.hint")!
                entry.shouldTranslate = false
                catalog.setEntry("a.hint", entry)
            }
        }
        #expect(report.translated == 1 && report.warnings.count == 1)
        #expect(try fingerprint(root, "a.hint") == "old-source")
    }

    static func device(_ translations: [String: [String: Any]] = [:]) -> [String: Any] {
        variationEntry("device", ["iphone": "Tap", "mac": "Click"], german: translations)
    }

    static func changeSource(_ root: URL, _ key: String, device: String, to value: String) throws {
        try update(root) { catalog in
            var entry = catalog.entry(key)!
            var source = entry.localization("en")!
            source.setUnit(StringUnit(state: "translated", value: value), at: ["variations", "device", device])
            entry.setLocalization("en", source)
            catalog.setEntry(key, entry)
        }
    }

    /// The source changes while a later, unrelated key is translated.
    @Test func partlyTranslatedKeyRemembersItsSource() async throws {
        let root = try fixture(["a.hint": Self.device(), "b.title": TestSupport.manual("Close")])
        let model = ScriptedChatModel { _, user in
            if user.contains("Click") { return Self.noAnswer }
            if user.contains("Close") { try Self.changeSource(root, "a.hint", device: "iphone", to: "Touch") }
            return Self.answer
        }
        let report = try await run(root, model: model)
        #expect(report.translated == 2 && report.failed.count == 1)
        try await expectMissingAndStale(root)
    }

    @Test func fingerprintChangedForTheKeyInFlightIsKept() async throws {
        let (root, report) = try await translate(["a.hint": Self.device(["mac": TestSupport.unit("Klicken")])]) {
            try Self.record($0, "a.hint", "from-git")
        }
        #expect(report.translated == 1)
        #expect(try fingerprint(root, "a.hint") == "from-git")
    }

    @Test(arguments: [true, false])
    func sourceChangeKeepsFingerprintsFromElsewhere(imported: Bool) async throws {
        let translations = imported ? [:] : ["other": TestSupport.unit("Alt")]
        let (root, report) = try await translate(
            ["a.hint": Self.device(translations)], during: 2,
            baseline: imported ? nil : ("a.hint", "old-source")
        ) { root in
            try Self.changeSource(root, "a.hint", device: "iphone", to: "Touch")
            if imported { try Self.record(root, "a.hint", "from-git") }
        }
        #expect(report.translated == 1 && report.failed.count == 1)
        #expect(try fingerprint(root, "a.hint") == (imported ? "from-git" : "old-source"))
    }

    @Test func emptyApprovedValueIsAnEdit() async throws {
        let (root, report) = try await translate(["a.title": TestSupport.manual("Open")]) { try Self.set($0, "a.title", "de", "") }
        #expect(try unit(root, "a.title") == StringUnit(state: "translated", value: ""))
        #expect(report.translated == 0 && report.warnings.count == 1)
        #expect(try fingerprint(root, "a.title") == nil)
    }

    @Test(arguments: [true, false]) func editsAreReportedWhenTheModelFails(source: Bool) async throws {
        let (_, report) = try await translate(["a.title": TestSupport.manual("Open")], dropsReply: true) {
            try Self.set($0, "a.title", source ? "en" : "de", "Edited")
        }
        if source {
            #expect(report.failed.count == 1 && report.failed[0].reason.contains("source text changed"))
        } else {
            #expect(report.failed.isEmpty && report.warnings.count == 1)
        }
    }

    /// Both device cases are written by the same run: its own first write is not an outside edit.
    @Test func ownWritesAreNotMistakenForEdits() async throws {
        let (root, report) = try await translate(["a.hint": Self.device()], during: 2) { try Self.set($0, "z.other", "en", "Other") }
        #expect(report.translated == 2 && report.warnings.isEmpty && report.failed.isEmpty)
        #expect(try unit(root, "z.other", "en")?.value == "Other")
        #expect(try fingerprint(root, "a.hint") != nil)
    }

    @Test(arguments: [true, false]) func unreadableCatalogStopsTheRunAndIsLeftAlone(deleted: Bool) async throws {
        let (root, report) = try await translate(titles, during: 2) { root in
            let url = root.appendingPathComponent(Self.path)
            if deleted { try FileManager.default.removeItem(at: url) } else { try Data("<<<<<<< HEAD".utf8).write(to: url) }
        }
        #expect(report.translated == 1)
        #expect(report.aborted?.contains("Localizable.xcstrings") == true)
        #expect(report.failed.map(\.key) == ["b.title"])
        let url = root.appendingPathComponent(Self.path)
        if deleted {
            #expect(!FileManager.default.fileExists(atPath: url.path))
        } else {
            #expect(try String(contentsOf: url, encoding: .utf8) == "<<<<<<< HEAD")
        }
    }

    @Test func fingerprintsRecordedDuringTheRunAreKept() async throws {
        let strings = ["a.title": TestSupport.manual("Open"), "b.title": TestSupport.manual("Close", translations: ["de": TestSupport.unit("Zu")])]
        let (root, report) = try await translate(strings) { try Self.record($0, "b.title", "from-git") }
        #expect(report.translated == 1)
        #expect(try fingerprint(root, "b.title") == "from-git")
        #expect(try fingerprint(root, "a.title") != nil)
    }
}
