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

    @Test func unavailableReasonsBecomeSpecificTranslatorErrors() throws {
        let cases: [(AppleFoundationAvailability, String)] = [
            (.deviceNotEligible, "deviceNotEligible"),
            (.appleIntelligenceNotEnabled, "System Settings > Apple Intelligence"),
            (.modelNotReady, "modelNotReady"),
            (.unsupportedOS("15.5"), "needs macOS 26 or later"),
            (.frameworkUnavailable, "without the FoundationModels framework"),
            (.other("futureReason"), "futureReason"),
        ]
        for (availability, expected) in cases {
            do {
                _ = try AppleFoundationChatModel(temperature: 0.2, availability: availability, backend: { _, _, _ in "" })
                Issue.record("expected \(availability) to throw")
            } catch let L10nError.translator(message) {
                #expect(message.contains(expected), "\(message)")
                #expect(message.contains("provider"), "names the alternative: \(message)")
            }
        }
        #expect(AppleFoundationAvailability.available.unavailableMessage == nil)
    }

    @Test func factoryBuildsTheAppleModelWithoutABaseURL() async throws {
        let config = TranslatorConfig(provider: .apple, baseURL: "not a url")
        let model = try ChatModelFactory.makeApple(config, modelOverride: nil, availability: .available)
        #expect(model.name == AppleFoundationChatModel.modelName)
        #expect(try ChatModelFactory.makeApple(config, modelOverride: AppleFoundationChatModel.modelName, availability: .available).name == AppleFoundationChatModel.modelName)

        #expect(throws: L10nError.self) { try ChatModelFactory.makeApple(config, modelOverride: nil, availability: .appleIntelligenceNotEnabled) }
        // A different model name is a mistake, not something to ignore silently.
        #expect(throws: L10nError.self) { try ChatModelFactory.makeApple(config, modelOverride: "qwen3", availability: .available) }
        #expect(throws: L10nError.self) { try ChatModelFactory.makeApple(TranslatorConfig(provider: .apple, model: "qwen3"), modelOverride: nil, availability: .available) }
    }

    @Test func factoryMatchesThisMachinesAvailability() async throws {
        let config = TranslatorConfig(provider: .apple)
        switch AppleFoundationChatModel.currentAvailability() {
        case .available:
            #expect(try await ChatModelFactory.make(config).name == AppleFoundationChatModel.modelName)
        default:
            await #expect(throws: L10nError.self) { _ = try await ChatModelFactory.make(config) }
            #expect(await TranslationEngine.refusal(config) != nil)
        }
    }

    @Test func completePassesEachRequestToTheBackend() async throws {
        let calls = Calls()
        let model = try AppleFoundationChatModel(temperature: 0.3, availability: .available) { system, user, temperature in
            await calls.append("\(system)|\(user)|\(temperature)")
            return "{\"1\": \"Hallo\"}"
        }
        #expect(try await model.complete(system: "sys", user: "one") == "{\"1\": \"Hallo\"}")
        _ = try await model.complete(system: "sys", user: "two")
        // A fresh request each time; the rules are also repeated in the prompt.
        #expect(await calls.values == ["sys|sys\n\nInput:\none|0.3", "sys|sys\n\nInput:\ntwo|0.3"])
    }

    @Test func doctorDescribesAppleWithoutAnEmptyURL() {
        let detail = DoctorCommand.translatorDetail(TranslatorConfig(provider: .apple), model: AppleFoundationChatModel.modelName, remote: false)
        #expect(detail == "apple (on-device FoundationModels), model apple-foundation-model, local only")
        #expect(!detail.contains(" at "))
    }

    @Test func appleConfigTemplateRoundTrips() throws {
        let template = InitCommand.configTemplate(sourceLanguage: "en", locales: ["de"], catalog: nil, provider: .apple, model: nil)
        let root = try TestSupport.makeProject([".l10n-agent.yml": template])
        let config = try L10nConfig.load(root: root)
        #expect(config.translator.provider == .apple)
        #expect(config.translator.batchSize == 8)
        #expect(config.translator.model == nil)
        #expect(config.translator.allowRemote == false)
        #expect(config.locales == ["de"])

        let ollama = try L10nConfig.load(
            root: try TestSupport.makeProject([".l10n-agent.yml": InitCommand.configTemplate(sourceLanguage: "en", locales: [], catalog: nil, model: "qwen3")]))
        #expect(ollama.translator.provider == .ollama)
        #expect(ollama.translator.model == "qwen3")
        #expect(ollama.translator.batchSize == 20)
    }

    @Test func initFallsBackToAppleOnlyWithoutAnOllamaModel() async throws {
        // Nothing listens on port 9, so the Ollama probe finds no model.
        let files = [".l10n-agent.yml": "translator: { baseURL: \"http://127.0.0.1:9\" }\n", "App/Localizable.xcstrings": TestSupport.catalogJSON([:])]

        let apple = try TestSupport.makeProject(files)
        let result = try await InitCommand.run(root: apple, model: nil, force: true, allowRemote: false, appleAvailable: { true })
        #expect(try L10nConfig.load(root: apple).translator.provider == .apple)
        #expect(result.notes.contains { $0.contains("provider: apple") })

        let unavailable = try TestSupport.makeProject(files)
        let fallback = try await InitCommand.run(root: unavailable, model: nil, force: true, allowRemote: false, appleAvailable: { false })
        #expect(try L10nConfig.load(root: unavailable).translator.provider == .ollama)
        #expect(fallback.notes.contains { $0.contains("No local Ollama model found. Install one") })

        // A local Ollama model (here given explicitly) still takes precedence.
        let ollama = try TestSupport.makeProject(files)
        _ = try await InitCommand.run(root: ollama, model: "qwen3", force: true, allowRemote: false, appleAvailable: { true })
        let config = try L10nConfig.load(root: ollama).translator
        #expect(config.provider == .ollama)
        #expect(config.model == "qwen3")
    }

    /// Answers every item of a request with "[locale] text", like a model that does translate.
    fileprivate static func echoBackend(calls: Calls) -> AppleFoundationChatModel.Backend {
        { system, prompt, _ in
            await calls.append(prompt)
            let locale = system.firstMatch(of: /\(([a-zA-Z-]+)\)\./).map { String($0.1) } ?? "?"
            let input = prompt.components(separatedBy: "Input:\n").last ?? ""
            let request = try JSONSerialization.jsonObject(with: Data(input.utf8)) as! [String: Any]
            let translations: [[String: Any]] = (request["items"] as! [[String: Any]]).map { item in
                ["id": item["id"] as! String, "text": "[\(locale)] \(item["text"] as? String ?? "")"]
            }
            return String(decoding: try JSONSerialization.data(withJSONObject: ["translations": translations]), as: UTF8.self)
        }
    }

    /// The live model answered Swahili requests in English instead of refusing. Unsupported
    /// locales are checked up front: reported by name, never requested, never written.
    @Test func unsupportedTargetLocalesAreSkippedAndReported() async throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [de, sw, fr]\ntranslator: { provider: apple }\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON(["home.title": TestSupport.manual("Home"), "home.done": TestSupport.manual("Done")]),
        ])
        let project = try Project.discover(root: root)
        let calls = Calls()
        let model = try AppleFoundationChatModel(temperature: 0.2, availability: .available, backend: Self.echoBackend(calls: calls), localeSupport: { $0 != "sw" })
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)

        #expect(report.translated == 4)
        #expect(report.perLocale == ["de": 2, "fr": 2])
        #expect(report.failed.count == 2)
        #expect(report.failed.allSatisfy { $0.locale == "sw" && $0.reason.contains("Swahili (sw)") && $0.reason.contains("nothing was written") })
        #expect(report.warnings.count == 1)
        #expect(report.warnings.first?.contains("Swahili (sw): skipped 2 string(s); nothing was written for it.") == true)
        #expect(report.aborted == nil)
        #expect(await calls.values.count == 2)
        #expect(await calls.values.allSatisfy { !$0.contains("Swahili") })

        let catalog = try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings"))
        #expect(catalog.entry("home.title")?.localization("sw") == nil)
        #expect(catalog.entry("home.done")?.localization("sw") == nil)
        #expect(catalog.entry("home.title")?.localization("de")?.stringUnit?.value == "[de] Home")
        #expect(catalog.entry("home.title")?.localization("fr")?.stringUnit?.value == "[fr] Home")
        let fingerprints = try FingerprintStore.load(root: root)
        #expect(fingerprints.fingerprint(catalog: "App/Localizable.xcstrings", key: "home.title", locale: "sw") == nil)
        #expect(fingerprints.fingerprint(catalog: "App/Localizable.xcstrings", key: "home.title", locale: "de") != nil)
    }

    /// Round-2 review: an approved Swahili value gained a fingerprint (baseline adoption)
    /// although the CLI said nothing was written. Unsupported locales are resolved before
    /// planning; their catalog values and fingerprints stay exactly as they were.
    @Test func unsupportedLocaleStateIsLeftUntouched() async throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [de, sw]\ntranslator: { provider: apple }\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON([
                "home.title": TestSupport.manual("Home", translations: ["sw": TestSupport.unit("Nyumbani")]),
                "home.back": TestSupport.manual("Back", translations: ["sw": TestSupport.unit("Rudi")]),
                "home.done": TestSupport.manual("Done"),
                "home.gone": TestSupport.manual("Gone"),
            ]),
        ])
        let path = "App/Localizable.xcstrings"
        // A stale approved value and an orphaned fingerprint (no sw localization) are kept too.
        var seeded = try FingerprintStore.load(root: root)
        seeded.set(catalog: path, key: "home.back", locale: "sw", fingerprint: "stale")
        seeded.set(catalog: path, key: "home.gone", locale: "sw", fingerprint: "orphan")
        try seeded.save()
        let catalogURL = root.appendingPathComponent(path)
        let before = try StringCatalog.load(catalogURL)
        let swBefore = before.keys.map { ($0, before.entry($0)?.localization("sw")?.raw) }
        let project = try Project.discover(root: root)
        let calls = Calls()
        let model = try AppleFoundationChatModel(temperature: 0.2, availability: .available, backend: Self.echoBackend(calls: calls), localeSupport: { $0 != "sw" })

        func swFingerprints() throws -> [String?] {
            let store = try FingerprintStore.load(root: root)
            return ["home.title", "home.back", "home.done", "home.gone"].map { store.fingerprint(catalog: path, key: $0, locale: "sw") }
        }
        #expect(try swFingerprints() == [nil, "stale", nil, "orphan"])

        let dryRun = try await TranslationEngine(project: project).run(TranslateOptions(dryRun: true), model: model)
        #expect(dryRun.planned > 0)
        #expect(try swFingerprints() == [nil, "stale", nil, "orphan"])

        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
        #expect(report.perLocale == ["de": 4])
        #expect(report.warnings.first?.contains("Swahili (sw): skipped 2 string(s); nothing was written for it.") == true)
        #expect(Set(report.failed.filter { $0.locale == "sw" }.map(\.key)) == ["home.done", "home.gone"])
        #expect(await calls.values.allSatisfy { !$0.contains("Swahili") })
        #expect(try swFingerprints() == [nil, "stale", nil, "orphan"])
        let after = try StringCatalog.load(catalogURL)
        for (key, raw) in swBefore {
            #expect(after.entry(key)?.localization("sw")?.raw == raw, "\(key)")
        }
        #expect(after.entry("home.title")?.localization("sw")?.stringUnit?.value == "Nyumbani")
        #expect(after.entry("home.title")?.localization("sw")?.stringUnit?.state == "translated")
        #expect(try FingerprintStore.load(root: root).fingerprint(catalog: path, key: "home.title", locale: "de") != nil)
    }

    /// Round-2 review: an oversized German item aborted generation before Swahili was
    /// reported. The unsupported locale is reported first, whatever happens to the others.
    @Test func unsupportedLocaleIsReportedEvenWhenAnotherLocaleAborts() async throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [de, sw]\ntranslator: { provider: apple }\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON(["home.title": TestSupport.manual("Home"), "home.done": TestSupport.manual("Done")]),
        ])
        let project = try Project.discover(root: root)
        let model = try AppleFoundationChatModel(
            temperature: 0.2, availability: .available,
            backend: { _, _, _ in
                throw L10nError.translator("The on-device Apple model's context window (about 4K tokens, prompt included) was exceeded.")
            }, localeSupport: { $0 != "sw" })
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
        #expect(report.aborted?.contains("context window") == true)
        #expect(report.translated == 0)
        #expect(report.warnings.first?.contains("Swahili (sw): skipped 2 string(s); nothing was written for it.") == true)
        #expect(report.failed.filter { $0.locale == "sw" }.count == 2)
        #expect(report.failed.filter { $0.locale == "de" }.allSatisfy { $0.reason.hasPrefix("not attempted") })
        let catalog = try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings"))
        #expect(catalog.entry("home.title")?.localization("sw") == nil)
        #expect(catalog.entry("home.title")?.localization("de") == nil)
    }

    /// `--locale sw sw` (or a config listing a locale twice) trapped on a duplicate dictionary
    /// key. Repeated locales count once: one warning, one German batch request
    /// for both strings (unsupported Swahili gets none), no crash.
    @Test func repeatedLocalesCountOnce() async throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [de, sw, de, sw]\ntranslator: { provider: apple }\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON(["home.title": TestSupport.manual("Home"), "home.done": TestSupport.manual("Done")]),
        ])
        let project = try Project.discover(root: root)
        let calls = Calls()
        let model = try AppleFoundationChatModel(temperature: 0.2, availability: .available, backend: Self.echoBackend(calls: calls), localeSupport: { $0 != "sw" })
        let dryRun = try await TranslationEngine(project: project).run(TranslateOptions(locales: ["sw", "de", "sw", "de"], dryRun: true), model: model)
        #expect(dryRun.planned == 4)
        for options in [TranslateOptions(locales: ["sw", "sw", "de", "de"]), TranslateOptions()] {
            let report = try await TranslationEngine(project: project).run(options, model: model)
            #expect(report.warnings.filter { $0.contains("Swahili (sw)") }.count == 1, "\(report.warnings)")
            #expect(report.failed.filter { $0.locale == "sw" }.count == 2)
        }
        // The first run translated German once; the second had nothing left to do there.
        let catalog = try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings"))
        #expect(catalog.entry("home.title")?.localization("de")?.stringUnit?.state == "needs_review")
        #expect(catalog.entry("home.title")?.localization("sw") == nil)
        #expect(await calls.values.count == 1)
    }

    @Test func unsupportedSourceLanguageSkipsEveryLocale() async throws {
        let model = try AppleFoundationChatModel(temperature: 0.2, availability: .available, backend: { _, _, _ in "" }, localeSupport: { $0 != "sw" })
        #expect(model.unsupportedLanguageReason(source: "en", target: "de") == nil)
        let target = try #require(model.unsupportedLanguageReason(source: "en", target: "sw"))
        #expect(target.contains("does not support Swahili (sw)") && target.contains("provider ollama or openai"))
        let source = try #require(model.unsupportedLanguageReason(source: "sw", target: "de"))
        #expect(source.contains("source language Swahili (sw)"))
        #expect(DoctorCommand.languageSupportDetail(model, sourceLanguage: "en", locales: ["de", "fr"]) == nil)
        #expect(
            DoctorCommand.languageSupportDetail(model, sourceLanguage: "en", locales: ["de", "sw"])?.contains(
                "skip these locales and write nothing for them: Apple's on-device model does not support Swahili (sw).") == true)
        // Other providers never claim to know.
        #expect(ScriptedChatModel { _, _ in "" }.unsupportedLanguageReason(source: "en", target: "sw") == nil)
    }
}

private actor Calls {
    var values: [String] = []
    func append(_ value: String) { values.append(value) }
}
