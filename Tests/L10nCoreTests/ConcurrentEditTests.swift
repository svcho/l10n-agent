import Foundation
import Testing

@testable import L10nCore

/// Xcode does not take the project lock: catalogs can change while `translate` waits for the model.
@Suite("Catalog edits during translate")
struct ConcurrentEditTests {
    static let path = "App/Localizable.xcstrings"

    /// Translates with `edit` running on disk during the given request (1-based).
    func translate(
        _ strings: [String: Any], locales: String = "de", batchSize: Int = 1, during request: Int = 1, edit: @escaping @Sendable (URL) throws -> Void
    ) async throws -> (root: URL, report: TranslateReport) {
        let root = try TestSupport.makeProject([".l10n-agent.yml": "locales: [\(locales)]\n", Self.path: TestSupport.catalogJSON(strings)])
        let echo = EchoTranslator(
            transform: { _, text in "T " + text }, formsTransform: { _, categories, _ in Dictionary(uniqueKeysWithValues: categories.map { ($0, "⟦1⟧ \($0)") }) }
        ).model()
        let calls = CallLog()
        let model = ScriptedChatModel { system, user in
            await calls.append(user)
            if await calls.prompts.count == request { try edit(root) }
            return try await echo.complete(system: system, user: user)
        }
        let report = try await TranslationEngine(project: try Project.discover(root: root)).run(TranslateOptions(batchSize: batchSize), model: model)
        return (root, report)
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

    @Test(arguments: ["translated", "needs_review", "new"]) func translationsWrittenDuringTheRunAreKept(state: String) async throws {
        // Request 1 translates a.title; b.title is still planned when the human fills it in.
        let strings = ["a.title": TestSupport.manual("Open"), "b.title": TestSupport.manual("Close")]
        let (root, report) = try await translate(strings) { try Self.set($0, "b.title", "de", "Mensch", state: state) }
        #expect(try unit(root, "a.title") == StringUnit(state: "needs_review", value: "T Open"))
        #expect(try unit(root, "b.title") == StringUnit(state: state, value: "Mensch"))
        #expect(report.translated == 1)
        #expect(report.failed.isEmpty)
        #expect(report.warnings.count == 1 && report.warnings[0].contains("b.title [de]"))
        #expect(try fingerprint(root, "b.title") == nil)
    }

    @Test func approvalOfTheStringInFlightIsKept() async throws {
        let (root, report) = try await translate(["a.title": TestSupport.manual("Open")]) { try Self.set($0, "a.title", "de", "Öffnen") }
        #expect(try unit(root, "a.title") == StringUnit(state: "translated", value: "Öffnen"))
        #expect(report.translated == 0)
    }

    @Test func unrelatedEditsSurviveAndTheRunContinues() async throws {
        let strings = ["a.title": TestSupport.manual("Open"), "b.title": TestSupport.manual("Close")]
        let (root, report) = try await translate(strings) { root in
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
        let strings = ["a.title": TestSupport.manual("Open"), "b.title": TestSupport.manual("Close")]
        let (root, report) = try await translate(strings, batchSize: 10) { root in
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

    /// A key split over two batches (device cases): the second case is skipped after the source
    /// changed, so the first case must be stale on the next run instead of being adopted.
    @Test func halfTranslatedKeyBecomesStaleWhenItsSourceChanges() async throws {
        let device: [String: Any] = [
            "extractionState": "manual",
            "localizations": ["en": ["variations": ["device": ["iphone": TestSupport.unit("Tap"), "mac": TestSupport.unit("Click")]]]],
        ]
        let (root, report) = try await translate(["a.hint": device], during: 2) { root in
            try Self.update(root) { catalog in
                var entry = catalog.entry("a.hint")!
                var source = entry.localization("en")!
                source.setUnit(StringUnit(state: "translated", value: "Touch"), at: ["variations", "device", "iphone"])
                entry.setLocalization("en", source)
                catalog.setEntry("a.hint", entry)
            }
        }
        #expect(report.translated == 1 && report.failed.count == 1)
        let next = try await TranslationEngine(project: try Project.discover(root: root)).run(TranslateOptions(dryRun: true), model: nil)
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
        #expect(try unit(root, "a.count")?.value ?? "" == "")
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
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [de]\n",
            Self.path: TestSupport.catalogJSON(["a.title": TestSupport.manual("Open"), "b.title": TestSupport.manual("Close")]),
        ])
        try Self.set(root, "b.title", "de", "Alt")
        var store = try FingerprintStore.load(root: root)
        store.set(catalog: Self.path, key: "b.title", locale: "de", fingerprint: "older-source")
        try store.save()
        let model = ScriptedChatModel { _, _ in
            try edit(root)
            return #"{"translations":[{"id":"1","text":"Neu"}]}"#
        }
        let report = try await TranslationEngine(project: try Project.discover(root: root)).run(TranslateOptions(), model: model)
        return (root, report)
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
        let model = ScriptedChatModel { _, _ in #"{"translations":[{"id":"1","text":"Neu"}]}"# }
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
        let root = try TestSupport.makeProject([".l10n-agent.yml": "locales: [de]\n", Self.path: TestSupport.catalogJSON(strings)])
        try Self.set(root, "b.title", "de", "Alt")
        var store = try FingerprintStore.load(root: root)
        store.set(catalog: Self.path, key: "b.title", locale: "de", fingerprint: "older-source")
        try store.save()
        let original = try #require(try catalog(root).entry("b.title"))
        let replacement = try interim.map { CatalogEntry(raw: try #require(try JSONParser.parse($0).objectValue)) }
        let calls = CallLog()
        let model = ScriptedChatModel { _, user in
            await calls.append(user)
            let first = await calls.prompts.count == 1
            try Self.update(root) { $0.setEntry("b.title", first ? replacement : original) }
            return #"{"translations":[{"id":"1","text":"Neu"}]}"#
        }
        let report = try await TranslationEngine(project: try Project.discover(root: root)).run(TranslateOptions(batchSize: 1), model: model)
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
        let root = try TestSupport.makeProject([".l10n-agent.yml": "locales: [de]\n", Self.path: TestSupport.catalogJSON(["a.title": TestSupport.manual("Open")])])
        let state = try TestSupport.makeProject([".keep": ""])
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(".l10n-agent"), withDestinationURL: state)
        let model = ScriptedChatModel { _, _ in #"{"translations":[{"id":"1","text":"Neu"}]}"# }
        let report = try await TranslationEngine(project: try Project.discover(root: root)).run(TranslateOptions(), model: model)
        #expect(report.translated == 1 && report.aborted == nil)
        #expect(FileManager.default.fileExists(atPath: state.appendingPathComponent("fingerprints.json").path))
    }

    /// The model fails on the second device case.
    @Test func halfTranslatedKeyBecomesStaleWhenTheOtherHalfFails() async throws {
        let device: [String: Any] = [
            "extractionState": "manual",
            "localizations": ["en": ["variations": ["device": ["iphone": TestSupport.unit("Tap"), "mac": TestSupport.unit("Click")]]]],
        ]
        let root = try TestSupport.makeProject([".l10n-agent.yml": "locales: [de]\n", Self.path: TestSupport.catalogJSON(["a.hint": device])])
        let model = ScriptedChatModel { _, user in
            if user.contains("Tap") { return #"{"translations":[{"id":"1","text":"Tippen"}]}"# }
            try Self.update(root) { catalog in
                var entry = catalog.entry("a.hint")!
                var source = entry.localization("en")!
                source.setUnit(StringUnit(state: "translated", value: "Touch"), at: ["variations", "device", "iphone"])
                entry.setLocalization("en", source)
                catalog.setEntry("a.hint", entry)
            }
            return #"{"translations":[]}"#
        }
        let report = try await TranslationEngine(project: try Project.discover(root: root)).run(TranslateOptions(batchSize: 1), model: model)
        #expect(report.translated == 1 && report.failed.count == 1)
        let next = try await TranslationEngine(project: try Project.discover(root: root)).run(TranslateOptions(dryRun: true), model: nil)
        #expect(next.units?.map(\.reason).sorted() == ["missing", "stale"])
    }

    /// An approved device case stays stale when its key is only marked *Don't translate* mid-run.
    @Test func staleApprovedPartIsNotRestampedByOtherEdits() async throws {
        let device: [String: Any] = [
            "extractionState": "manual",
            "localizations": [
                "en": ["variations": ["device": ["iphone": TestSupport.unit("Tap"), "mac": TestSupport.unit("Click"), "other": TestSupport.unit("Press")]]],
                "de": ["variations": ["device": ["other": TestSupport.unit("Alt")]]],
            ],
        ]
        let root = try TestSupport.makeProject([".l10n-agent.yml": "locales: [de]\n", Self.path: TestSupport.catalogJSON(["a.hint": device])])
        var store = try FingerprintStore.load(root: root)
        store.set(catalog: Self.path, key: "a.hint", locale: "de", fingerprint: "old-source")
        try store.save()
        let model = ScriptedChatModel { _, user in
            if !user.contains("Tap") {
                try Self.update(root) { catalog in
                    var entry = catalog.entry("a.hint")!
                    entry.shouldTranslate = false
                    catalog.setEntry("a.hint", entry)
                }
            }
            return #"{"translations":[{"id":"1","text":"Neu"}]}"#
        }
        let report = try await TranslationEngine(project: try Project.discover(root: root)).run(TranslateOptions(batchSize: 1), model: model)
        #expect(report.translated == 1 && report.warnings.count == 1)
        #expect(try fingerprint(root, "a.hint") == "old-source")
    }

    static func device(_ translations: [String: [String: Any]] = [:]) -> [String: Any] {
        var localizations: [String: Any] = ["en": ["variations": ["device": ["iphone": TestSupport.unit("Tap"), "mac": TestSupport.unit("Click")]]]]
        if !translations.isEmpty { localizations["de"] = ["variations": ["device": translations]] }
        return ["extractionState": "manual", "localizations": localizations]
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
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [de]\n", Self.path: TestSupport.catalogJSON(["a.hint": Self.device(), "b.title": TestSupport.manual("Close")]),
        ])
        let model = ScriptedChatModel { _, user in
            if user.contains("Click") { return #"{"translations":[]}"# }
            if user.contains("Close") { try Self.changeSource(root, "a.hint", device: "iphone", to: "Touch") }
            return #"{"translations":[{"id":"1","text":"Neu"}]}"#
        }
        let report = try await TranslationEngine(project: try Project.discover(root: root)).run(TranslateOptions(batchSize: 1), model: model)
        #expect(report.translated == 2 && report.failed.count == 1)
        let next = try await TranslationEngine(project: try Project.discover(root: root)).run(TranslateOptions(dryRun: true), model: nil)
        #expect(next.units?.map(\.reason).sorted() == ["missing", "stale"])
    }

    @Test func fingerprintChangedForTheKeyInFlightIsKept() async throws {
        let (root, report) = try await translate(["a.hint": Self.device(["mac": TestSupport.unit("Klicken")])]) { root in
            var store = try FingerprintStore.load(root: root)
            store.set(catalog: Self.path, key: "a.hint", locale: "de", fingerprint: "from-git")
            try store.save()
        }
        #expect(report.translated == 1)
        #expect(try fingerprint(root, "a.hint") == "from-git")
    }

    /// The second device case is in flight when the source changes. `recorded` is the fingerprint
    /// before the run; `fromGit` arrives together with the new source.
    func splitKey(recorded: String?, fromGit: String?, translations: [String: [String: Any]] = [:]) async throws -> URL {
        let root = try TestSupport.makeProject([".l10n-agent.yml": "locales: [de]\n", Self.path: TestSupport.catalogJSON(["a.hint": Self.device(translations)])])
        func record(_ value: String) throws {
            var store = try FingerprintStore.load(root: root)
            store.set(catalog: Self.path, key: "a.hint", locale: "de", fingerprint: value)
            try store.save()
        }
        if let recorded { try record(recorded) }
        let calls = CallLog()
        let model = ScriptedChatModel { _, user in
            await calls.append(user)
            if await calls.prompts.count == 2 {
                try Self.changeSource(root, "a.hint", device: "iphone", to: "Touch")
                if let fromGit {
                    var store = try FingerprintStore.load(root: root)
                    store.set(catalog: Self.path, key: "a.hint", locale: "de", fingerprint: fromGit)
                    try store.save()
                }
            }
            return #"{"translations":[{"id":"1","text":"Neu"}]}"#
        }
        let report = try await TranslationEngine(project: try Project.discover(root: root)).run(TranslateOptions(batchSize: 1), model: model)
        #expect(report.translated == 1 && report.failed.count == 1)
        return root
    }

    @Test func sourceChangeKeepsFingerprintsFromElsewhere() async throws {
        #expect(try fingerprint(await splitKey(recorded: nil, fromGit: "from-git"), "a.hint") == "from-git")
        // An older fingerprint still marks other parts of the key as stale.
        let other = ["other": TestSupport.unit("Alt")]
        #expect(try fingerprint(await splitKey(recorded: "old-source", fromGit: nil, translations: other), "a.hint") == "old-source")
    }

    @Test func emptyApprovedValueIsAnEdit() async throws {
        let (root, report) = try await translate(["a.title": TestSupport.manual("Open")]) { try Self.set($0, "a.title", "de", "") }
        #expect(try unit(root, "a.title") == StringUnit(state: "translated", value: ""))
        #expect(report.translated == 0 && report.warnings.count == 1)
        #expect(try fingerprint(root, "a.title") == nil)
    }

    @Test(arguments: [true, false]) func editsAreReportedWhenTheModelFails(source: Bool) async throws {
        let root = try TestSupport.makeProject([".l10n-agent.yml": "locales: [de]\n", Self.path: TestSupport.catalogJSON(["a.title": TestSupport.manual("Open")])])
        let model = ScriptedChatModel { _, _ in
            try Self.set(root, "a.title", source ? "en" : "de", "Edited")
            return #"{"translations":[]}"#
        }
        let report = try await TranslationEngine(project: try Project.discover(root: root)).run(TranslateOptions(batchSize: 1), model: model)
        if source {
            #expect(report.failed.count == 1 && report.failed[0].reason.contains("source text changed"))
        } else {
            #expect(report.failed.isEmpty && report.warnings.count == 1)
        }
    }

    /// Both device cases are written by the same run: its own first write is not an outside edit.
    @Test func ownWritesAreNotMistakenForEdits() async throws {
        let device: [String: Any] = [
            "extractionState": "manual",
            "localizations": ["en": ["variations": ["device": ["mac": TestSupport.unit("Click"), "iphone": TestSupport.unit("Tap")]]]],
        ]
        let (root, report) = try await translate(["a.hint": device], during: 2) { try Self.set($0, "z.other", "en", "Other") }
        #expect(report.translated == 2 && report.warnings.isEmpty && report.failed.isEmpty)
        #expect(try unit(root, "z.other", "en")?.value == "Other")
        #expect(try fingerprint(root, "a.hint") != nil)
    }

    @Test(arguments: [true, false]) func unreadableCatalogStopsTheRunAndIsLeftAlone(deleted: Bool) async throws {
        let strings = ["a.title": TestSupport.manual("Open"), "b.title": TestSupport.manual("Close")]
        let (root, report) = try await translate(strings, during: 2) { root in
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
        let (root, report) = try await translate(strings) { root in
            var store = try FingerprintStore.load(root: root)
            store.set(catalog: Self.path, key: "b.title", locale: "de", fingerprint: "from-git")
            try store.save()
        }
        #expect(report.translated == 1)
        #expect(try fingerprint(root, "b.title") == "from-git")
        #expect(try fingerprint(root, "a.title") != nil)
    }
}
