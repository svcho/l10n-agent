import Foundation
import Testing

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
        #expect(try await InitCommand.run(root: root, model: "none").baselined == 1)
        let approved = try FingerprintStore.load(root: root).fingerprint(catalog: path, key: "home.title", locale: "de")

        // The source changes, and a translation the store does not know yet is added.
        try write(catalog(title: "Goodbye", french: "Au revoir"), to: path, in: root)
        #expect(try staleLocales(root) == ["de"])
        let catalogBytes = try Data(contentsOf: root.appendingPathComponent(path))

        let result = try await InitCommand.run(root: root, model: "none", force: force)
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
        let result = try await InitCommand.run(
            root: root, model: nil, force: force, allowRemote: false,
            appleAvailable: {
                try? Data(config.utf8).write(to: configURL)
                return true
            })
        #expect(result.createdConfig == force)
        #expect((try String(contentsOf: configURL, encoding: .utf8) == config) == !force)
        #expect(result.notes.contains { $0.contains("already exists") } == !force)
        #expect(result.baselined == 1)
    }

    @Test(arguments: [false, true])
    func failedInitLeavesEveryFileAsItWas(hasConfig: Bool) async throws {
        var files = [path: catalog(title: "Welcome"), ".l10n-agent/fingerprints.json": "{}"]
        if hasConfig { files[".l10n-agent.yml"] = config }
        let root = try TestSupport.makeProject(files)
        let before = try snapshot(root)
        await #expect(throws: L10nError.self) { _ = try await InitCommand.run(root: root, model: "none", force: true) }
        #expect(try snapshot(root) == before)
    }
}
