import Foundation
import Testing

@testable import L10nCore

/// `translator.provider: apple` (on-device FoundationModels). The real model is never
/// called: availability and the generation backend are injected.
@Suite("Apple FoundationModels provider")
struct AppleFoundationModelTests {
    func decode(_ yaml: String) throws -> TranslatorConfig {
        try L10nConfig.load(root: try TestSupport.makeProject([".l10n-agent.yml": yaml])).translator
    }

    @Test func appleConfigNeedsNoBaseURLOrModelAndDefaultsToSmallBatches() throws {
        let config = try decode("translator: { provider: apple }\n")
        #expect(config.provider == .apple)
        #expect(config.model == nil)
        #expect(config.baseURL == "")
        #expect(config.batchSize == 8)
        #expect(try decode("translator: { provider: apple, batchSize: 3 }\n").batchSize == 3)
        // Other providers keep their defaults.
        #expect(try decode("translator: { provider: ollama }\n").batchSize == 20)
        #expect(try decode("translator: { provider: openai }\n").batchSize == 20)
        #expect(TranslatorConfig().batchSize == 20)
        #expect(TranslatorConfig(provider: .apple).batchSize == 8)
    }

    @Test func appleIsNeverRemote() async {
        #expect(await !ChatModelFactory.isRemote(TranslatorConfig(provider: .apple), model: AppleFoundationChatModel.modelName))
        #expect(await !ChatModelFactory.isRemote(TranslatorConfig(provider: .apple, baseURL: "https://api.example.com"), model: "x:cloud"))
        #expect(await !ChatModelFactory.isRemote(TranslatorConfig(provider: .apple, baseURL: "https://api.example.com", allowRemote: true), model: "m"))
    }

    @Test func factoryBuildsTheAppleModelWithoutABaseURL() throws {
        let config = TranslatorConfig(provider: .apple, baseURL: "not a url")
        let model = try ChatModelFactory.makeApple(config, modelOverride: nil, availability: .available)
        #expect(model.name == AppleFoundationChatModel.modelName)
        #expect(try ChatModelFactory.makeApple(config, modelOverride: AppleFoundationChatModel.modelName, availability: .available).name == AppleFoundationChatModel.modelName)

        #expect(throws: L10nError.self) { try ChatModelFactory.makeApple(config, modelOverride: nil, availability: .appleIntelligenceNotEnabled) }
        // A different model name is a mistake, not something to ignore silently.
        #expect(throws: L10nError.self) { try ChatModelFactory.makeApple(config, modelOverride: "qwen3", availability: .available) }
        #expect(throws: L10nError.self) { try ChatModelFactory.makeApple(TranslatorConfig(provider: .apple, model: "qwen3"), modelOverride: nil, availability: .available) }
    }

    @Test(arguments: [
        (true, nil as String?, TranslatorConfig.Provider.apple, "provider: apple" as String?),
        (false, nil as String?, .ollama, "No local Ollama model found. Install one"),
        (true, "qwen3", .ollama, nil),
    ])
    func initChoosesTheProvider(appleAvailable: Bool, model: String?, provider: TranslatorConfig.Provider, note: String?) async throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "translator: { baseURL: \"http://127.0.0.1:9\" }\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON([:]),
        ])
        let result = try await InitCommand.run(root: root, model: model, force: true, allowRemote: false, appleAvailable: { appleAvailable })
        let config = try L10nConfig.load(root: root).translator
        #expect(config.provider == provider)
        #expect(config.model == model)
        if let note { #expect(result.notes.contains { $0.contains(note) }) }
    }

    let path = "App/Localizable.xcstrings"
    let swahiliWarning = "Swahili (sw): skipped 2 string(s); nothing was written for it."

    func project(_ strings: [String: Any], locales: String = "de, sw", source: String = "en") throws -> Project {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [\(locales)]\ntranslator: { provider: apple }\n",
            path: TestSupport.catalogJSON(strings, sourceLanguage: source),
        ])
        return try Project.discover(root: root)
    }

    let titles = ["home.title": TestSupport.manual("Home"), "home.done": TestSupport.manual("Done")]

    func model(calls: CallLog, fails: Bool = false) throws -> AppleFoundationChatModel {
        let echo = EchoTranslator(transform: { locale, text in "[\(locale)] \(text)" }).model()
        return try AppleFoundationChatModel(
            temperature: 0.2, availability: .available,
            backend: { system, prompt, _ in
                await calls.append(system)
                // Matches the real bridge: exceededContextWindowSize is a content error.
                if fails { throw TranslatorContentError("context window exceeded") }
                let input = prompt.components(separatedBy: "Input:\n").last ?? ""
                return try await echo.complete(system: system, user: input)
            }, localeSupport: { $0 != "sw" })
    }

    /// Check baseline adoption and pruning alongside missing and approved catalog values.
    @Test func unsupportedLocaleStateIsLeftUntouched() async throws {
        let strings = titles.merging([
            "home.title": TestSupport.manual("Home", translations: ["sw": TestSupport.unit("Nyumbani")]),
            "home.back": TestSupport.manual("Back", translations: ["sw": TestSupport.unit("Rudi")]),
            "home.gone": TestSupport.manual("Gone"),
        ]) { _, replacement in replacement }
        let project = try project(strings, locales: "de, sw, fr")
        let root = project.root
        let url = root.appendingPathComponent(path)
        let before = try StringCatalog.load(url)
        var seeded = try FingerprintStore.load(root: root)
        seeded.set(catalog: path, key: "home.back", locale: "sw", fingerprint: "stale")
        seeded.set(catalog: path, key: "home.gone", locale: "sw", fingerprint: "orphan")
        try seeded.save()

        let calls = CallLog()
        let model = try model(calls: calls)
        let engine = TranslationEngine(project: project)
        for dryRun in [true, false] {
            let report = try await engine.run(TranslateOptions(dryRun: dryRun), model: model)
            let store = try FingerprintStore.load(root: root)
            let after = try StringCatalog.load(url)
            for key in before.keys {
                #expect(store.fingerprint(catalog: path, key: key, locale: "sw") == seeded.fingerprint(catalog: path, key: key, locale: "sw"))
                #expect(after.entry(key)?.localization("sw")?.raw == before.entry(key)?.localization("sw")?.raw)
            }
            if dryRun {
                #expect(report.planned == 10)
                #expect(await calls.prompts.isEmpty)
            } else {
                #expect(report.perLocale == ["de": 4, "fr": 4])
                #expect(report.warnings.count == 1 && report.warnings.first?.hasPrefix(swahiliWarning) == true)
                #expect(Set(report.failed.map(\.key)) == ["home.done", "home.gone"])
                #expect(report.failed.allSatisfy { $0.locale == "sw" && $0.reason.contains("Swahili (sw)") })
                #expect(after.entry("home.title")?.localization("de")?.stringUnit?.value == "[de] Home")
                #expect(store.fingerprint(catalog: path, key: "home.title", locale: "de") != nil)
                #expect(await calls.prompts.count == 2)
                #expect(await calls.prompts.allSatisfy { !$0.contains("Swahili") })
            }
        }
    }

    @Test(arguments: [true, false])
    func repeatedLocalesCountOnce(cli: Bool) async throws {
        let project = try project(titles, locales: "de, sw, de, sw")
        let calls = CallLog()
        let locales = cli ? ["sw", "de", "sw", "de"] : nil
        let report = try await TranslationEngine(project: project).run(TranslateOptions(locales: locales), model: model(calls: calls))
        #expect(report.planned == 4 && report.perLocale == ["de": 2])
        #expect(report.warnings.count == 1 && report.warnings.first?.hasPrefix(swahiliWarning) == true)
        #expect(report.failed.map(\.locale) == ["sw", "sw"])
        #expect(await calls.prompts.count == 1)
    }

    @Test(arguments: ["en", "sw"])
    func unsupportedLocalesAreReportedBeforeRequests(source: String) async throws {
        let strings = source == "en" ? titles : ["Home": [:], "Done": [:]]
        let locales = source == "en" ? "de, sw" : "de, sw, fr"
        let project = try project(strings, locales: locales, source: source)
        let calls = CallLog()
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model(calls: calls, fails: true))
        #expect(report.translated == 0)
        if source == "en" {
            // sw is unsupported and reported before any request. de is supported but every
            // request hits a content error (context window): the batch is isolated into
            // singles, each recorded as a failure, and the run continues without aborting.
            #expect(report.failed.filter { $0.locale == "sw" }.count == 2)
            #expect(report.aborted == nil)
            #expect(report.warnings.count == 1 && report.warnings.first?.hasPrefix(swahiliWarning) == true)
            let deFailures = report.failed.filter { $0.locale == "de" }
            #expect(deFailures.count == 2)
            #expect(deFailures.allSatisfy { $0.reason.contains("context window") })
            // 1 batch request + 2 single-item requests after the batch was refused.
            #expect(await calls.prompts.count == 3)
        } else {
            #expect(report.aborted == nil)
            #expect(report.failed.map(\.locale) == ["de", "de", "fr", "fr"])
            #expect(report.warnings.count == 2)
            #expect(report.warnings.allSatisfy { $0.contains("source language Swahili (sw)") })
            #expect(await calls.prompts.isEmpty)
        }
        let catalog = try StringCatalog.load(project.root.appendingPathComponent(path))
        for key in catalog.keys {
            #expect(catalog.entry(key)?.localization("sw") == nil)
            #expect(catalog.entry(key)?.localization("de") == nil)
            #expect(catalog.entry(key)?.localization("fr") == nil)
        }
    }
}
