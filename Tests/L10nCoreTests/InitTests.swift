import Foundation
import Testing
import os

@testable import L10nCore

/// `init` is run again to change the model or to pick up a teammate's checkout: it must not
/// approve anything, replace a config it did not see, or leave half of its files behind.
@Suite struct InitTests {
    let path = "App/Localizable.xcstrings"
    let config = "locales: [de, fr]\ntranslator: { model: \"mine\" }\n"

    func catalog(title: String, french: String? = nil) -> String {
        var translations = ["de": TestSupport.unit("Willkommen")]
        if let french { translations["fr"] = TestSupport.unit(french) }
        return TestSupport.catalogJSON(["home.title": TestSupport.manual(title, translations: translations)])
    }

    func write(_ text: String, to path: String, in root: URL) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent(path))
    }

    /// Runs `init` without asking the machine's own Ollama or Apple model.
    func initialize(_ root: URL, force: Bool = false, duringProbe: () throws -> Void = {}) async throws -> InitResult {
        try await InitCommand.run(
            root: root, model: nil, force: force, allowRemote: false,
            installedModels: { _ in
                try duringProbe()
                return []
            }, appleAvailable: { true })
    }

    func staleLocales(_ root: URL) throws -> [String] {
        try Linter(project: try Project.discover(root: root)).run(LintOptions(rules: ["L10N103"], code: false)).diagnostics.flatMap { $0.locales ?? [] }.sorted()
    }

    /// Every file below `root` except the project lock, with its bytes.
    func snapshot(_ root: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: root.path) where path != ".l10n-agent/lock" {
            let url = root.appendingPathComponent(path)
            if !url.hasDirectoryPath, let data = try? Data(contentsOf: url) { files[path] = data }
        }
        return files
    }

    @Test(arguments: [false, true])
    func rerunKeepsStaleFindingsAndSeedsOnlyNewTranslations(force: Bool) async throws {
        let root = try TestSupport.makeProject([".l10n-agent.yml": config, path: catalog(title: "Welcome")])
        #expect(try await initialize(root).baselined == 1)
        #expect(try snapshot(root)[".l10n-agent/.gitignore"] == Data("lock\n".utf8))
        let approved = try FingerprintStore.load(root: root).fingerprint(catalog: path, key: "home.title", locale: "de")

        // The source changes, and a translation the store does not know yet is added.
        try write(catalog(title: "Goodbye", french: "Au revoir"), to: path, in: root)
        #expect(try staleLocales(root) == ["de"])
        let catalogBytes = try Data(contentsOf: root.appendingPathComponent(path))

        let result = try await initialize(root, force: force)
        #expect(result.createdConfig == force)
        #expect(result.baselined == 1, "only the new French translation")
        #expect(try staleLocales(root) == ["de"], "nobody reviewed the German translation")
        let store = try FingerprintStore.load(root: root)
        #expect(store.fingerprint(catalog: path, key: "home.title", locale: "de") == approved)
        #expect(store.fingerprint(catalog: path, key: "home.title", locale: "fr") != nil)
        #expect(try Data(contentsOf: root.appendingPathComponent(path)) == catalogBytes)

        // Accepting stays the explicit way to clear the finding.
        #expect(try TranslationEngine(project: try Project.discover(root: root)).accept(keys: nil, locales: nil) == 1)
        #expect(try staleLocales(root).isEmpty)
    }

    @Test(arguments: [false, true])
    func configWrittenDuringTheModelProbeIsReplacedOnlyWithForce(force: Bool) async throws {
        let root = try TestSupport.makeProject([path: catalog(title: "Welcome")])
        let configURL = root.appendingPathComponent(L10nConfig.fileName)
        let result = try await initialize(root, force: force) { try Data(config.utf8).write(to: configURL) }
        #expect(result.createdConfig == force)
        #expect((try String(contentsOf: configURL, encoding: .utf8) == config) == !force)
        #expect(result.notes.contains { $0.contains("already exists") } == !force)
        #expect(result.baselined == 1)
    }

    @Test func createNeverReplacesAFileAndIsUndone() throws {
        let root = try TestSupport.makeProject(["kept.txt": "theirs"])
        var transaction = FileTransaction()
        #expect(try !transaction.create(Data("ours".utf8), at: root.appendingPathComponent("kept.txt")))
        #expect(try transaction.create(Data("ours".utf8), at: root.appendingPathComponent("new/file.txt")))
        #expect(try snapshot(root) == ["kept.txt": Data("theirs".utf8), "new/file.txt": Data("ours".utf8)], "no temporary file stays")
        transaction.rollBack()
        #expect(try snapshot(root) == ["kept.txt": Data("theirs".utf8)])
    }

    @Test func rollBackLeavesFilesOthersChanged() throws {
        let root = try TestSupport.makeProject(["replaced.txt": "old", "deleted.txt": "old", "ours.txt": "old"])
        func url(_ name: String) -> URL { root.appendingPathComponent(name) }
        var transaction = FileTransaction()
        for name in ["replaced.txt", "deleted.txt", "ours.txt"] { try transaction.write(Data("new".utf8), to: url(name)) }
        #expect(try transaction.create(Data("new".utf8), at: url("created.txt")))
        try write("theirs", to: "replaced.txt", in: root)
        try write("theirs", to: "created.txt", in: root)
        try FileManager.default.removeItem(at: url("deleted.txt"))
        transaction.rollBack()
        #expect(try snapshot(root).mapValues { String(decoding: $0, as: UTF8.self) } == ["replaced.txt": "theirs", "created.txt": "theirs", "ours.txt": "old"])
    }

    @Test func runReturnsValueAndKeepsWritesOnSuccess() throws {
        let root = try TestSupport.makeProject(["kept.txt": "theirs"])
        let result = try FileTransaction.run { transaction in
            try transaction.write(Data("ours".utf8), to: root.appendingPathComponent("kept.txt"))
            _ = try transaction.create(Data("new".utf8), at: root.appendingPathComponent("new/file.txt"))
            return 42
        }
        #expect(result == 42)
        #expect(try snapshot(root) == ["kept.txt": Data("ours".utf8), "new/file.txt": Data("new".utf8)])
    }

    @Test func runRollsBackAndRethrowsOnFailure() throws {
        struct TestError: Error, Equatable {}
        let root = try TestSupport.makeProject(["kept.txt": "theirs"])
        do {
            _ = try FileTransaction.run { transaction in
                try transaction.write(Data("ours".utf8), to: root.appendingPathComponent("kept.txt"))
                _ = try transaction.create(Data("new".utf8), at: root.appendingPathComponent("new/file.txt"))
                throw TestError()
            }
            Issue.record("FileTransaction.run did not rethrow")
        } catch let error as TestError {
            #expect(error == TestError())
        }
        #expect(try snapshot(root) == ["kept.txt": Data("theirs".utf8)], "new file removed, existing file restored")
    }

    @Test func failedReplacementOfALinkedConfigLeavesNothingBehind() async throws {
        let root = try TestSupport.makeProject([path: catalog(title: "Welcome"), "shared.yml": config])
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent(".l10n-agent.yml").path, withDestinationPath: "shared.yml")
        let before = try snapshot(root)
        await #expect(throws: (any Error).self) { _ = try await initialize(root, force: true) }
        #expect(try snapshot(root) == before)
        // Without --force a linked config is a config like any other.
        #expect(try await !initialize(root).createdConfig)
    }

    @Test func onlyOneOfSeveralCreatorsWins() throws {
        let root = try TestSupport.makeProject([:])
        for round in 0..<20 {
            let url = root.appendingPathComponent("race-\(round)")
            let wins = OSAllocatedUnfairLock<[Int]>(initialState: [])
            DispatchQueue.concurrentPerform(iterations: 8) { index in
                if (try? AtomicFile.create(Data("\(index)".utf8), at: url)) == true { wins.withLock { $0.append(index) } }
            }
            let winners = wins.withLock { $0 }
            #expect(winners.count == 1)
            #expect(try String(contentsOf: url, encoding: .utf8) == winners.first.map(String.init))
        }
    }

    @Test func malformedCatalogIsRefusedBeforeAnythingElse() async throws {
        let root = try TestSupport.makeProject([path: "{ broken"])
        await #expect(throws: L10nError.self) {
            _ = try await initialize(root) { Issue.record("the catalogs were not validated first") }
        }
        #expect(try snapshot(root) == [path: Data("{ broken".utf8)])
    }

    /// The catalogs were fine before the model probe, so this failure comes after the config is written.
    @Test(arguments: [false, true])
    func failureAfterTheConfigIsWrittenRestoresIt(force: Bool) async throws {
        var files = [path: catalog(title: "Welcome")]
        if force { files[".l10n-agent.yml"] = config }
        let root = try TestSupport.makeProject(files)
        await #expect(throws: L10nError.self) {
            _ = try await initialize(root, force: force) { try write("{ broken", to: path, in: root) }
        }
        files[path] = "{ broken"
        #expect(try snapshot(root) == files.mapValues { Data($0.utf8) })
    }

    @Test(arguments: [false, true])
    func failedInitLeavesEveryFileAsItWas(hasConfig: Bool) async throws {
        var files = [path: catalog(title: "Welcome"), ".l10n-agent/fingerprints.json": "{}"]
        if hasConfig { files[".l10n-agent.yml"] = config }
        let root = try TestSupport.makeProject(files)
        let before = try snapshot(root)
        await #expect(throws: L10nError.self) { _ = try await initialize(root, force: true) }
        #expect(try snapshot(root) == before)
    }
}
