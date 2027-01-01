import Foundation
import Testing

@testable import L10nCore

/// Fake model: answers each item with a deterministic transformation of the masked text.
struct EchoTranslator {
    var transform: @Sendable (_ locale: String, _ text: String) -> String
    var formsTransform: (@Sendable (_ locale: String, _ categories: [String], _ forms: [String: String]) -> [String: String])?

    func model() -> ScriptedChatModel {
        ScriptedChatModel(name: "echo") { system, user in
            let locale = system.firstMatch(of: /\(([a-zA-Z-]+)\)\./).map { String($0.1) } ?? "?"
            let request = try JSONSerialization.jsonObject(with: Data(user.utf8)) as! [String: Any]
            let items = request["items"] as! [[String: Any]]
            let translations: [[String: Any]] = items.map { item in
                let id = item["id"] as! String
                if let forms = item["forms"] as? [String: String], let categories = item["categories"] as? [String] {
                    let result = formsTransform?(locale, categories, forms) ?? Dictionary(uniqueKeysWithValues: categories.map { ($0, "[\(locale)] " + (forms["other"] ?? "")) })
                    return ["id": id, "forms": result]
                }
                return ["id": id, "text": transform(locale, item["text"] as! String)]
            }
            let data = try JSONSerialization.data(withJSONObject: ["translations": translations])
            return "<think>planning…</think>```json\n" + String(decoding: data, as: UTF8.self) + "\n```"
        }
    }
}

actor CallLog {
    var prompts: [String] = []
    func append(_ prompt: String) { prompts.append(prompt) }
}

func variationEntry(_ kind: String, _ source: [String: String], german: [String: [String: Any]] = [:]) -> [String: Any] {
    var localizations = ["en": ["variations": [kind: source.mapValues { TestSupport.unit($0) }]]]
    if !german.isEmpty { localizations["de"] = ["variations": [kind: german]] }
    return ["extractionState": "manual", "localizations": localizations]
}

@Suite("Translation engine")
struct TranslationTests {
    func project(_ strings: [String: Any], config: String = "locales: [de]\n") throws -> (URL, Project) {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": config,
            "App/Localizable.xcstrings": TestSupport.catalogJSON(strings),
        ])
        return (root, try Project.discover(root: root))
    }

    func catalog(_ root: URL) throws -> StringCatalog {
        try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings"))
    }

    @Test func translatesMissingWithMaskingReorderingAndPlurals() async throws {
        let (root, project) = try project(
            [
                "files.shared": TestSupport.manual("%@ shared %lld files", comment: "%@ is a name"),
                "inbox.unread": variationEntry("plural", ["one": "%lld unread", "other": "%lld unread"]),
                "home.title": TestSupport.manual("Home", translations: ["de": TestSupport.unit("Start")]),
                "brand": ["shouldTranslate": false, "localizations": ["en": TestSupport.unit("Acme")]],
            ], config: "locales: [de, pl]\n")
        let translator = EchoTranslator(
            transform: { locale, text in
                // Move the second token first, as a German translator might.
                text == "⟦1⟧ shared ⟦2⟧ files" ? "⟦2⟧ Dateien von ⟦1⟧ (\(locale))" : "\(text) (\(locale))"
            },
            formsTransform: { locale, categories, _ in
                Dictionary(uniqueKeysWithValues: categories.map { ($0, "⟦1⟧ \($0) \(locale)") })
            })
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: translator.model())
        #expect(report.failed.isEmpty, "\(report.failed)")
        #expect(report.planned == 5)  // files.shared ×2, inbox.unread ×2, home.title for pl
        #expect(report.translated == 5)

        let result = try catalog(root)
        #expect(result.entry("files.shared")?.localization("de")?.stringUnit == StringUnit(state: "needs_review", value: "%2$lld Dateien von %1$@ (de)"))
        let plural = try #require(result.entry("inbox.unread")?.localization("pl"))
        #expect(plural.leaves.map(\.label) == ["plural.few", "plural.many", "plural.one", "plural.other"])
        #expect(plural.leaves.allSatisfy { $0.unit.state == "needs_review" && $0.unit.value.hasPrefix("%lld ") })
        #expect(result.entry("home.title")?.localization("de")?.stringUnit == StringUnit(state: "translated", value: "Start"), "existing translations untouched")
        #expect(result.entry("brand")?.localization("de") == nil)

        // Fingerprints were recorded, so nothing is left to do.
        let second = try await TranslationEngine(project: try Project.discover(root: root)).run(TranslateOptions(dryRun: true), model: nil)
        #expect(second.planned == 0)
        let lint = try Linter(project: try Project.discover(root: root)).run(LintOptions(code: false))
        #expect(!lint.diagnostics.contains { $0.rule == Rules.formatMismatch.id || $0.rule == Rules.missingTranslation.id })
    }

    @Test(arguments: [true, false])
    func retriesInvalidItemsWithFeedback(validRetry: Bool) async throws {
        let (root, project) = try project(["greet": TestSupport.manual("Hello %@")], config: "locales: [de]\ntranslator: { maxRetries: 1 }\n")
        let log = CallLog()
        let model = ScriptedChatModel { _, user in
            await log.append(user)
            return validRetry && user.contains("feedback") ? #"{"id":"1","text":"Hallo ⟦1⟧"}"# : "Hallo"
        }
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
        #expect(await log.prompts.count == 2)
        #expect(await log.prompts.last?.contains("feedback") == true)
        #expect(report.translated == (validRetry ? 1 : 0))
        #expect(report.failed.first?.reason.contains("missing argument 1") == (validRetry ? nil : true))
        #expect(try catalog(root).entry("greet")?.localization("de")?.stringUnit?.value == (validRetry ? "Hallo %@" : nil))
    }

    @Test func staleNeedsReviewIsRetranslatedButApprovedIsNot() async throws {
        let (root, project) = try project(
            [
                "a.machine": TestSupport.manual("Old A", translations: ["de": TestSupport.unit("Alt A", state: "needs_review")]),
                "b.human": TestSupport.manual("Old B", translations: ["de": TestSupport.unit("Alt B", state: "translated")]),
            ])
        _ = try TranslationEngine(project: project).accept(keys: nil, locales: nil)

        var edited = try catalog(root)
        for (key, value) in [("a.machine", "New A"), ("b.human", "New B")] {
            var entry = edited.entry(key)!
            entry.setLocalization("en", LocalizationNode(unit: StringUnit(state: "translated", value: value)))
            edited.setEntry(key, entry)
        }
        try edited.write()

        let report = try await TranslationEngine(project: try Project.discover(root: root)).run(
            TranslateOptions(), model: EchoTranslator(transform: { _, text in "DE " + text }).model())
        #expect(report.translated == 1)
        #expect(report.approvedSkipped.map(\.key) == ["b.human"])
        let result = try catalog(root)
        #expect(result.entry("a.machine")?.localization("de")?.stringUnit?.value == "DE New A")
        #expect(result.entry("b.human")?.localization("de")?.stringUnit == StringUnit(state: "translated", value: "Alt B"))
    }

    @Test func glossaryIsEnforcedThenWarned() async throws {
        let (_, project) = try project(
            ["sync.title": TestSupport.manual("Sync with Acme Cloud")],
            config: """
                locales: [de]
                glossary: { "Acme Cloud": { de: "Acme Cloud" } }
                translator: { maxRetries: 1 }
                """)
        let model = ScriptedChatModel { system, _ in
            #expect(system.contains("- Acme Cloud => Acme Cloud"))
            return #"{"translations":[{"id":"1","text":"Mit Acme Wolke synchronisieren"}]}"#
        }
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
        #expect(report.translated == 1)
        #expect(report.warnings.first?.contains("Glossary") == true)
    }

    @Test func providedTranslationsAreValidated() throws {
        let (root, project) = try project(
            [
                "files.shared": TestSupport.manual("%@ shared %lld files"),
                "inbox.unread": variationEntry("plural", ["one": "%lld unread", "other": "%lld unread"]),
                "approved": TestSupport.manual("Done", translations: ["de": TestSupport.unit("Fertig")]),
            ], config: "locales: [de, pl]\n")
        let report = try TranslationEngine(project: project).applyProvided([
            ProvidedTranslation(key: "files.shared", locale: "de", value: "%2$lld Dateien von %1$@"),
            ProvidedTranslation(key: "files.shared", locale: "pl", value: "%@ udostępnił pliki"),
            ProvidedTranslation(
                key: "inbox.unread", locale: "pl",
                forms: ["one": "%lld nieprzeczytana", "few": "%lld nieprzeczytane", "many": "%lld nieprzeczytanych", "other": "%lld nieprzeczytanej"]),
            ProvidedTranslation(key: "approved", locale: "de", value: "Erledigt"),
            ProvidedTranslation(key: "nope", locale: "de", value: "x"),
        ])
        #expect(report.translated == 2)
        #expect(report.failed.map(\.key) == ["files.shared", "approved", "nope"])
        let result = try catalog(root)
        #expect(result.entry("files.shared")?.localization("de")?.stringUnit?.value == "%2$lld Dateien von %1$@")
        #expect(result.entry("inbox.unread")?.localization("pl")?.leaves.count == 4)
        #expect(result.entry("approved")?.localization("de")?.stringUnit?.value == "Fertig")
    }

    @Test func substitutionsKeepArgumentMetadata() async throws {
        let (root, project) = try project(
            [
                "files.left": [
                    "extractionState": "manual",
                    "localizations": [
                        "en": [
                            "stringUnit": ["state": "translated", "value": "%#@files@ left"],
                            "substitutions": [
                                "files": [
                                    "argNum": 1, "formatSpecifier": "lld",
                                    "variations": ["plural": ["one": TestSupport.unit("%arg file"), "other": TestSupport.unit("%arg files")]],
                                ]
                            ],
                        ]
                    ],
                ]
            ])
        let report = try await TranslationEngine(project: project).run(
            TranslateOptions(), model: EchoTranslator(transform: { _, text in "noch " + text.replacingOccurrences(of: " left", with: "") }).model())
        #expect(report.failed.isEmpty, "\(report.failed)")
        let de = try #require(try catalog(root).entry("files.left")?.localization("de"))
        #expect(de.stringUnit?.value == "noch %#@files@")
        #expect(de.substitutions["files"]?.argNum == 1)
        #expect(de.substitutions["files"]?.formatSpecifier == "lld")
        #expect(de.leaves.count == 3)
    }

    @Test func pluralOtherMustKeepTheCountAndLiteralNumbersAreRejected() async throws {
        let (root, project) = try project(
            [
                "inbox.unread": variationEntry("plural", ["one": "%lld unread message", "other": "%lld unread messages"])
            ])
        let attempts = Counter()
        let model = ScriptedChatModel { _, _ in
            let attempt = await attempts.next()
            // First answer hard-codes "1" and drops the count from "other" (seen with small models).
            let forms =
                attempt == 1
                ? #"{"one":"1 ungelesene Nachricht","other":"1 ungelesene Nachrichten"}"#
                : #"{"one":"⟦1⟧ ungelesene Nachricht","other":"⟦1⟧ ungelesene Nachrichten"}"#
            return #"{"translations":[{"id":"1","forms":\#(forms)}]}"#
        }
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
        #expect(report.translated == 1)
        #expect(await attempts.value == 2)
        let de = try #require(try catalog(root).entry("inbox.unread")?.localization("de"))
        #expect(de.leaves.map(\.unit.value) == ["%lld ungelesene Nachricht", "%lld ungelesene Nachrichten"])
    }

    @Test func mixedUpBatchAnswersAreRetriedIndividually() async throws {
        let (root, project) = try project(
            [
                "a.greeting": TestSupport.manual("Greeting: %@"),
                "b.hello": TestSupport.manual("Hello, %@!"),
            ])
        let log = CallLog()
        let model = ScriptedChatModel { _, user in
            await log.append(user)
            let request = try JSONSerialization.jsonObject(with: Data(user.utf8)) as! [String: Any]
            let items = request["items"] as! [[String: Any]]
            if items.count > 1 {
                // Batched: the model answers both items with the second item's translation.
                return #"{"translations":[{"id":"1","text":"Hallo, ⟦1⟧!"},{"id":"2","text":"Hallo, ⟦1⟧!"}]}"#
            }
            let id = items[0]["id"] as! String
            let text = (items[0]["text"] as! String).hasPrefix("Greeting") ? "Begrüßung: ⟦1⟧" : "Hallo, ⟦1⟧!"
            return #"{"translations":[{"id":"\#(id)","text":"\#(text)"}]}"#
        }
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
        #expect(report.translated == 2)
        #expect(await log.prompts.count == 3)
        let result = try catalog(root)
        #expect(result.entry("a.greeting")?.localization("de")?.stringUnit?.value == "Begrüßung: %@")
        #expect(result.entry("b.hello")?.localization("de")?.stringUnit?.value == "Hallo, %@!")
    }

    // MARK: Content errors vs fatal errors

    /// A batch refused for content reasons (context window, refusal, HTTP 400/413/422) is
    /// isolated into single-item requests even when maxRetries is 0.
    @Test func batchContentErrorIsolatesIntoSinglesEvenWithZeroRetries() async throws {
        let (root, project) = try project(
            [
                "a.one": TestSupport.manual("One"),
                "a.two": TestSupport.manual("Two"),
                "a.three": TestSupport.manual("Three"),
            ],
            config: "locales: [de]\ntranslator: { maxRetries: 0, batchSize: 10 }\n")
        let log = CallLog()
        let model = ScriptedChatModel { _, user in
            await log.append(user)
            let request = try JSONSerialization.jsonObject(with: Data(user.utf8)) as! [String: Any]
            let items = request["items"] as! [[String: Any]]
            if items.count > 1 { throw TranslatorContentError("context window exceeded") }
            let id = items[0]["id"] as! String
            let text = items[0]["text"] as! String
            return #"{"translations":[{"id":"\#(id)","text":"DE \#(text)"}]}"#
        }
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
        #expect(report.translated == 3)
        #expect(report.failed.isEmpty, "\(report.failed)")
        #expect(report.aborted == nil)
        // 1 batch attempt + 3 single-item requests.
        #expect(await log.prompts.count == 4)
        let result = try catalog(root)
        #expect(result.entry("a.one")?.localization("de")?.stringUnit?.value == "DE One")
        #expect(result.entry("a.two")?.localization("de")?.stringUnit?.value == "DE Two")
        #expect(result.entry("a.three")?.localization("de")?.stringUnit?.value == "DE Three")
    }

    /// A single-item content error is recorded with its reason and the run continues with
    /// the remaining strings. A second run plans only the failed string.
    @Test(arguments: [1, 20]) func singleContentErrorIsRecordedAndContinues(batchSize: Int) async throws {
        let (root, project) = try project(
            [
                "a.good": TestSupport.manual("Good"),
                "a.bad": TestSupport.manual("Bad"),
                "a.alsoGood": TestSupport.manual("Also good"),
            ],
            config: "locales: [de]\ntranslator: { maxRetries: 0, batchSize: 1 }\n")
        let model = ScriptedChatModel { _, user in
            let request = try JSONSerialization.jsonObject(with: Data(user.utf8)) as! [String: Any]
            let items = request["items"] as! [[String: Any]]
            let text = items[0]["text"] as! String
            if items.count > 1 || text == "Bad" { throw TranslatorContentError("refused by guardrails") }
            let id = items[0]["id"] as! String
            return #"{"translations":[{"id":"\#(id)","text":"DE \#(text)"}]}"#
        }
        let report = try await TranslationEngine(project: project).run(TranslateOptions(batchSize: batchSize), model: model)
        #expect(report.translated == 2)
        #expect(report.failed.count == 1)
        #expect(report.failed.first?.key == "a.bad")
        #expect(report.failed.first?.reason.contains("refused") == true)
        #expect(report.aborted == nil)
        let result = try catalog(root)
        #expect(result.entry("a.good")?.localization("de")?.stringUnit?.value == "DE Good")
        #expect(result.entry("a.bad")?.localization("de") == nil)
        #expect(result.entry("a.alsoGood")?.localization("de")?.stringUnit?.value == "DE Also good")

        // Second run: only the failed string is planned.
        let second = try await TranslationEngine(project: try Project.discover(root: root)).run(TranslateOptions(dryRun: true), model: nil)
        #expect(second.planned == 1)
        #expect(second.units?.first?.key == "a.bad")
    }

    /// Three consecutive single-item refusals used to stop the run even when only those
    /// strings were refused: one key refused in ar, de and fr aborted before the fourth
    /// locale was ever asked. After the third refusal a short harmless probe through the
    /// unchanged prompt tells content-specific refusals from a model that refuses everything.
    @Test func threeRefusedLocalesDoNotAbortTheFourth() async throws {
        let (root, project) = try project(
            ["greet": TestSupport.manual("Hello")],
            config: "locales: [ar, de, fr, uk]\ntranslator: { maxRetries: 0, batchSize: 1 }\n")
        let model = ScriptedChatModel { system, user in
            let locale = system.firstMatch(of: /\(([a-zA-Z-]+)\)\./).map { String($0.1) } ?? "?"
            let request = try JSONSerialization.jsonObject(with: Data(user.utf8)) as! [String: Any]
            let items = request["items"] as! [[String: Any]]
            let text = items[0]["text"] as! String
            if text == "Hello", locale != "uk" { throw TranslatorContentError("refused in \(locale)") }
            let id = items[0]["id"] as! String
            return #"{"translations":[{"id":"\#(id)","text":"\#(locale): \#(text)"}]}"#
        }
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
        #expect(report.aborted == nil)
        #expect(report.planned == 4)
        #expect(report.translated == 1)
        #expect(report.failed.map(\.locale).sorted() == ["ar", "de", "fr"])
        #expect(report.failed.allSatisfy { $0.reason == "refused in \($0.locale)" })
        let result = try catalog(root)
        #expect(result.entry("greet")?.localization("uk")?.stringUnit?.value == "uk: Hello")
        for locale in ["ar", "de", "fr"] {
            #expect(result.entry("greet")?.localization(locale) == nil)
        }
    }

    /// Refusing the first strings of a plan used to abort the run before a later good key
    /// was ever asked, at any batch size. The probe after the third refusal resets the
    /// streak, so the run reaches the good key.
    @Test(arguments: [1, 20]) func refusalsBeforeAGoodKeyDoNotAbortTheRun(batchSize: Int) async throws {
        let (root, project) = try project(
            [
                "bad.one": TestSupport.manual("Bad one"),
                "bad.three": TestSupport.manual("Bad three"),
                "bad.two": TestSupport.manual("Bad two"),
                "good.key": TestSupport.manual("Good"),
            ],
            config: "locales: [de]\ntranslator: { maxRetries: 0, batchSize: 20 }\n")
        let model = ScriptedChatModel { _, user in
            let request = try JSONSerialization.jsonObject(with: Data(user.utf8)) as! [String: Any]
            let items = request["items"] as! [[String: Any]]
            if items.count > 1 { throw TranslatorContentError("batch too large") }
            let text = items[0]["text"] as! String
            if text.hasPrefix("Bad") { throw TranslatorContentError("refused: \(text)") }
            let id = items[0]["id"] as! String
            return #"{"translations":[{"id":"\#(id)","text":"DE \#(text)"}]}"#
        }
        let report = try await TranslationEngine(project: project).run(TranslateOptions(batchSize: batchSize), model: model)
        #expect(report.aborted == nil)
        #expect(report.translated == 1)
        #expect(report.failed.count == 3)
        #expect(report.failed.allSatisfy { $0.reason.hasPrefix("refused: Bad") })
        #expect(try catalog(root).entry("good.key")?.localization("de")?.stringUnit?.value == "DE Good")
    }

    /// Accepted results from an earlier attempt survive a fatal error on a later retry.
    @Test func fatalErrorDuringRetryPreservesAcceptedResults() async throws {
        let (root, project) = try project(
            [
                "a.one": TestSupport.manual("One"),
                "a.two": TestSupport.manual("Two"),
            ],
            config: "locales: [de]\ntranslator: { maxRetries: 1, batchSize: 10 }\n")
        let callCount = Counter()
        let model = ScriptedChatModel { _, user in
            let call = await callCount.next()
            if call == 1 {
                // First batch: item 1 succeeds, item 2 gets an empty (invalid) answer.
                return #"{"translations":[{"id":"1","text":"DE One"},{"id":"2","text":""}]}"#
            }
            // Retry of item 2: fatal transport error.
            throw L10nError.translator("connection reset")
        }
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
        #expect(report.translated == 1)
        #expect(report.aborted?.contains("connection reset") == true)
        let result = try catalog(root)
        #expect(result.entry("a.one")?.localization("de")?.stringUnit?.value == "DE One")
        #expect(result.entry("a.two")?.localization("de") == nil)
    }

    /// A fatal error reports every unit never sent to the model, across the remaining
    /// batches of the current locale and all later locales.
    @Test func fatalErrorReportsUnattemptedAcrossRemainingBatchesAndLocales() async throws {
        var strings: [String: Any] = [:]
        for i in 1...5 { strings["key.\(i)"] = TestSupport.manual("String \(i)") }
        let (_, project) = try project(strings, config: "locales: [de, fr]\ntranslator: { maxRetries: 0, batchSize: 2 }\n")
        let callCount = Counter()
        let model = ScriptedChatModel { _, user in
            let call = await callCount.next()
            if call == 1 {
                let request = try JSONSerialization.jsonObject(with: Data(user.utf8)) as! [String: Any]
                let items = request["items"] as! [[String: Any]]
                let translations = items.map { item in
                    ["id": item["id"] as! String, "text": "DE " + (item["text"] as! String)]
                }
                let data = try JSONSerialization.data(withJSONObject: ["translations": translations])
                return String(decoding: data, as: UTF8.self)
            }
            throw L10nError.translator("server exploded")
        }
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
        #expect(report.translated == 2)  // First batch of de (key.1, key.2)
        #expect(report.aborted?.contains("server exploded") == true)
        // key.3 and key.4 were sent (the request failed): recorded as failures, not unattempted.
        // Unattempted: key.5 (rest of de) + all 5 fr = 6.
        let notAttempted = report.failed.filter { $0.reason.hasPrefix("not attempted") }
        #expect(notAttempted.count == 6, "\(report.failed)")
        #expect(notAttempted.filter { $0.locale == "de" }.count == 1)
        #expect(notAttempted.filter { $0.locale == "fr" }.count == 5)
    }

    /// After `maxConsecutiveContentErrors` single-item refusals in a row, a probe asks the
    /// model to translate one short harmless item. A model that refuses everything, the probe
    /// included, stops the run after a bounded number of requests, independent of how many
    /// strings are planned; every refusal keeps its exact reason.
    @Test(arguments: [1, 2, 10]) func consecutiveContentErrorsAreBounded(batchSize: Int) async throws {
        var strings: [String: Any] = [:]
        for i in 1...10 { strings["key.\(i)"] = TestSupport.manual("String \(i)") }
        let (_, project) = try project(strings, config: "locales: [de]\ntranslator: { maxRetries: 0, batchSize: 10 }\n")
        let log = CallLog()
        let model = ScriptedChatModel { _, user in
            await log.append(user)
            throw TranslatorContentError("always refused")
        }
        let report = try await TranslationEngine(project: project).run(TranslateOptions(batchSize: batchSize), model: model)
        #expect(report.translated == 0)
        #expect(report.aborted?.contains("7 string(s) not attempted") == true)
        #expect(report.aborted?.contains("harmless probe") == true)
        // One probe request per stop, on top of the refused requests.
        #expect(await log.prompts.count == (batchSize == 1 ? 4 : batchSize == 2 ? 6 : 5))
        let contentFailures = report.failed.filter { !$0.reason.hasPrefix("not attempted") }
        let notAttempted = report.failed.filter { $0.reason.hasPrefix("not attempted") }
        #expect(contentFailures.count == TranslationEngine.maxConsecutiveContentErrors)
        #expect(contentFailures.allSatisfy { $0.reason == "always refused" })
        #expect(notAttempted.count == 10 - TranslationEngine.maxConsecutiveContentErrors)
    }

    /// The probe goes through the unchanged prompt and leaves no trace: no report entry, no
    /// catalog key or value, no fingerprint. Its answer is discarded.
    @Test func probeLeavesNoTraceInReportCatalogOrFingerprints() async throws {
        let (root, project) = try project(
            [
                "bad.one": TestSupport.manual("Bad one"),
                "bad.three": TestSupport.manual("Bad three"),
                "bad.two": TestSupport.manual("Bad two"),
                "good.key": TestSupport.manual("Good"),
            ],
            config: "locales: [de]\ntranslator: { maxRetries: 0, batchSize: 1 }\n")
        let systems = CallLog()
        let users = CallLog()
        let model = ScriptedChatModel { system, user in
            await systems.append(system)
            await users.append(user)
            let request = try JSONSerialization.jsonObject(with: Data(user.utf8)) as! [String: Any]
            let items = request["items"] as! [[String: Any]]
            let text = items[0]["text"] as! String
            if text.hasPrefix("Bad") { throw TranslatorContentError("refused: \(text)") }
            let id = items[0]["id"] as! String
            return #"{"translations":[{"id":"\#(id)","text":"DE \#(text)"}]}"#
        }
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
        #expect(report.aborted == nil)
        #expect(report.planned == 4)
        #expect(report.translated == 1)
        #expect(report.failed.count == 3)
        #expect(report.failed.allSatisfy { $0.reason.hasPrefix("refused: Bad") })
        #expect(report.warnings.isEmpty)

        // 3 refusals + 1 probe + 1 good key; the probe uses the same system prompt.
        let userPrompts = await users.prompts
        let systemPrompts = await systems.prompts
        #expect(userPrompts.count == 5)
        #expect(Set(systemPrompts).count == 1, "the probe uses the unchanged prompt")
        #expect(userPrompts.filter { $0.contains("probe") }.count == 1)

        let result = try catalog(root)
        #expect(result.keys.sorted() == ["bad.one", "bad.three", "bad.two", "good.key"])
        #expect(result.entry("good.key")?.localization("de")?.stringUnit?.value == "DE Good")
        for key in result.keys {
            for leaf in result.entry(key)?.localization("de")?.leaves ?? [] {
                #expect(leaf.unit.value != "DE OK", "the probe answer was discarded")
            }
        }
        let fingerprints = try String(contentsOf: FingerprintStore.path(root: root), encoding: .utf8)
        #expect(!fingerprints.contains("probe"))
    }

    /// A transport error on the probe stops the run immediately, like on any other request.
    @Test func transportErrorOnProbeAbortsImmediately() async throws {
        let (root, project) = try project(
            [
                "bad.one": TestSupport.manual("Bad one"),
                "bad.three": TestSupport.manual("Bad three"),
                "bad.two": TestSupport.manual("Bad two"),
                "good.key": TestSupport.manual("Good"),
            ],
            config: "locales: [de]\ntranslator: { maxRetries: 0, batchSize: 1 }\n")
        let users = CallLog()
        let model = ScriptedChatModel { _, user in
            await users.append(user)
            let request = try JSONSerialization.jsonObject(with: Data(user.utf8)) as! [String: Any]
            let items = request["items"] as! [[String: Any]]
            let text = items[0]["text"] as! String
            if text == "OK" { throw L10nError.translator("connection reset") }
            throw TranslatorContentError("refused: \(text)")
        }
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
        #expect(report.aborted?.contains("connection reset") == true)
        #expect(report.translated == 0)
        // 3 refusals + the probe; the good key is reported as not attempted.
        #expect(await users.prompts.count == 4)
        let notAttempted = report.failed.filter { $0.reason.hasPrefix("not attempted") }
        #expect(notAttempted.map(\.key) == ["good.key"])
        #expect(try catalog(root).entry("good.key")?.localization("de") == nil)
    }

    /// A model that answers only the tiny probe but refuses every real string keeps the run
    /// going through the finite plan: one probe per three refusals, no arbitrary cap blocking
    /// a later good key, and every refusal keeps its exact reason.
    @Test func tinyProbeOnlyResponderRunsThroughTheFinitePlan() async throws {
        var strings: [String: Any] = [:]
        for i in 1...7 { strings["key.\(i)"] = TestSupport.manual("String \(i)") }
        let (root, project) = try project(strings, config: "locales: [de]\ntranslator: { maxRetries: 0, batchSize: 1 }\n")
        let users = CallLog()
        let model = ScriptedChatModel { _, user in
            await users.append(user)
            let request = try JSONSerialization.jsonObject(with: Data(user.utf8)) as! [String: Any]
            let items = request["items"] as! [[String: Any]]
            let text = items[0]["text"] as! String
            if text == "OK" { return #"{"translations":[{"id":"1","text":"OK"}]}"# }
            throw TranslatorContentError("refused: \(text)")
        }
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
        #expect(report.aborted == nil)
        #expect(report.translated == 0)
        #expect(report.failed.count == 7)
        #expect(report.failed.allSatisfy { $0.reason.hasPrefix("refused: String") })
        // 7 refusals + one probe after the 3rd and the 6th refusal.
        #expect(await users.prompts.count == 9)
        #expect(try catalog(root).entry("key.1")?.localization("de") == nil)
    }

    @Test func brokenMachineTranslationsAreRepairedButApprovedOnesAreNot() async throws {
        let (root, project) = try project(
            [
                "files.machine": TestSupport.manual("%1$@ shared %2$lld files", translations: ["ja": TestSupport.unit("%@さんが%@ファイル", state: "needs_review")]),
                "files.wrapped": TestSupport.manual("%1$@ shared %2$lld files", translations: ["ja": TestSupport.unit(#"{"text":"%1$@ %2$lld"}"#, state: "needs_review")]),
                "files.human": TestSupport.manual("%1$@ shared %2$lld files", translations: ["ja": TestSupport.unit("%@さんが%@ファイル", state: "translated")]),
            ], config: "locales: [ja]\n")
        let planned = try await TranslationEngine(project: project).run(TranslateOptions(dryRun: true), model: nil)
        #expect(planned.units?.map(\.key) == ["files.machine", "files.wrapped"])
        #expect(planned.units?.allSatisfy { $0.reason == "invalid" } == true)

        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: EchoTranslator(transform: { _, _ in "⟦1⟧さんが⟦2⟧個のファイルを共有しました" }).model())
        #expect(report.translated == 2)
        let result = try catalog(root)
        for key in ["files.machine", "files.wrapped"] {
            #expect(result.entry(key)?.localization("ja")?.stringUnit?.value == "%1$@さんが%2$lld個のファイルを共有しました")
        }
        #expect(result.entry("files.human")?.localization("ja")?.stringUnit?.value == "%@さんが%@ファイル")
    }

    func plainUnit(_ source: String = "Open", id: String = "a") -> TranslationUnit {
        TranslationUnit(id: id, catalog: "c", key: id, locale: "de", path: [], source: source, sourceForms: nil, categories: nil, comment: nil, reason: "missing")
    }

    var pluralUnit: TranslationUnit {
        TranslationUnit(
            id: "b", catalog: "c", key: "n", locale: "de", path: [], source: nil, sourceForms: ["one": "%lld file", "other": "%lld files"],
            categories: ["one", "other"], comment: nil, reason: "missing")
    }

    @Test func parsesLenientResponses() {
        let parsed = TranslationEngine.parseResponse(
            "<think>hmm {no}</think>Sure! ```json\n{\"translations\":[{\"id\":1,\"text\":\"a\"},{\"id\":\"2\",\"forms\":{\"one\":\"b\"}}]}\n```")
        #expect(parsed["1"] == .text("a"))
        #expect(parsed["2"] == .forms(["one": "b"]))

        let unit = plainUnit("Hello", id: "37")
        // Single item: a bare string, an unlabeled answer, a lone off-numbered id or a lone form is still used.
        #expect(TranslationEngine.parseResponse(#"{"translations":[{"id":"37","text":"Hallo"}]}"#, expecting: [unit])["1"] == .text("Hallo"))
        #expect(TranslationEngine.parseResponse(#"{"translations":[{"text":"Hallo"}]}"#, expecting: [unit])["1"] == .text("Hallo"))
        #expect(TranslationEngine.parseResponse("```\n\"Hallo\"\n```", expecting: [unit])["1"] == .text("Hallo"))
        #expect(TranslationEngine.parseResponse(#"{"id":"1","forms":{"other":"Hallo"}}"#, expecting: [unit])["1"] == .text("Hallo"))
        // Several items: ids must match.
        #expect(TranslationEngine.parseResponse(#"{"translations":[{"id":"37","text":"Hallo"}]}"#, expecting: [unit, unit])["1"] == nil)
    }

    @Test func pluralItemsPreferFormsOverAnExtraText() {
        let plain = plainUnit("Dark mode")
        let plural = pluralUnit
        // Small models add the translated comment as "text" next to the plural forms.
        let reply = #"{"translations":[{"id":"1","text":"Dunkler Modus","forms":["Dark mode"]},{"id":"2","text":"Abzeichen","forms":{"one":"⟦1⟧ Datei","other":"⟦1⟧ Dateien"}}]}"#
        let parsed = TranslationEngine.parseResponse(reply, expecting: [plain, plural])
        #expect(parsed["1"] == .text("Dunkler Modus"))
        #expect(parsed["2"] == .forms(["one": "⟦1⟧ Datei", "other": "⟦1⟧ Dateien"]))
        #expect(
            TranslationEngine.parseResponse(#"{"translations":[{"id":"1","text":"Abzeichen","forms":{"one":"a","other":"b"}}]}"#, expecting: [plural])["1"]
                == .forms(["one": "a", "other": "b"]))
        // A plain item keeps its text even when forms are present.
        #expect(
            TranslationEngine.parseResponse(
                #"{"translations":[{"id":"1","text":"Hallo","forms":{"other":"x"}},{"id":"2","forms":{"one":"a","other":"b"}}]}"#, expecting: [plain, plural])["1"]
                == .text("Hallo"))
    }

    // MARK: Reply ids

    /// Ids come from the model. In a multi-item batch only "1"…"n" map to an item; any other
    /// id (Int.min trapped at `id - 1`) must be ignored without arithmetic on it.
    @Test func parseResponseIgnoresOutOfRangeIdsWithoutTrapping() {
        let plain = plainUnit("Dark mode")
        let plural = pluralUnit
        let units = [plain, plural]
        let bad = ["-9223372036854775808", "9223372036854775807", "9223372036854775808", "-99999999999999999999", "0", "-1", "3", "+1", "01", "1.0", "1e0", "Infinity"]
        for id in bad {
            for literal in [#""\#(id)""#, id] {
                let reply = #"{"translations":[{"id":\#(literal),"text":"Dunkel","forms":{"one":"a","other":"b"}}]}"#
                let parsed = TranslationEngine.parseResponse(reply, expecting: units)
                #expect(parsed["1"] == nil && parsed["2"] == nil, "id \(literal)")
            }
        }
    }

    /// A model that shifts its numbering ("2", "3" for items 1 and 2) would otherwise write
    /// item 1's translation into item 2. Unlabeled answers next to labeled ones are just as
    /// ambiguous in a batch.
    @Test func shiftedOrUnlabeledIdsInABatchDiscardTheReply() {
        let first = plainUnit()
        let second = plainUnit("Close", id: "b")
        for reply in [
            #"{"translations":[{"id":"2","text":"Öffnen"},{"id":"3","text":"Schließen"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"text":"Schließen"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":"2","text":"Schließen"},{"id":"2b"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":true,"text":"Schließen"}]}"#,
            // The single-item fallback never applies to a batch.
            #"{"translations":[{"id":"3","text":"Öffnen"}]}"#,
            #"{"translations":[{"text":"Öffnen"}]}"#,
        ] {
            let parsed = TranslationEngine.parseReply(reply, expecting: [first, second])
            #expect(parsed.results.isEmpty, "\(reply)")
            #expect(parsed.rejection != nil, "\(reply)")
        }
    }

    @Test func conflictingDuplicateIdsAreNotUsed() {
        let first = plainUnit()
        let second = plainUnit("Close", id: "b")
        let parsed = TranslationEngine.parseResponse(
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":"2","text":"Schließen"},{"id":"2","text":"Öffnen"}]}"#, expecting: [first, second])
        #expect(parsed["1"] == .text("Öffnen"))
        #expect(parsed["2"] == nil)
        // Repeating the same answer is harmless.
        #expect(TranslationEngine.parseResponse(#"{"translations":[{"id":"1","text":"Öffnen"},{"id":1,"text":"Öffnen"}]}"#, expecting: [first, second])["1"] == .text("Öffnen"))
    }

    /// Single-item requests (retries, batch size 1) accept id "1" with one consistent answer,
    /// one unlabeled answer, or a lone off-numbered id answered consistently. Extra, mixed or
    /// conflicting ids are a failed answer, never a fallback.
    @Test func singleItemRepliesAcceptOnlyOneConsistentAnswer() {
        let unit = plainUnit()
        let rejected = [
            // Round-2 review: conflicting id 1 plus an unrelated id 2 wrote id 2's text.
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":"1","text":"Auf"},{"id":"2","text":"Schließen"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":"1","text":"Auf"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":"2","text":"Schließen"}]}"#,
            // Off-numbered ids are accepted only alone and consistent.
            #"{"translations":[{"id":"2","text":"Öffnen"},{"id":"3","text":"Öffnen"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":"0","text":"Null"}]}"#,
            #"{"translations":[{"text":"Öffnen"},{"text":"Auf"}]}"#,
            // JSON that parsed is never reread as a bare-text answer.
            #"Sure: {"id":"2"} Öffnen"#,
            // Fallback requires a single answer source.
            #"{"text":"Öffnen","translations":[{"id":"2","text":"Schließen"}]}"#,
            // List elements the parser skips may hold the real answer.
            #"{"translations":[{"id":"2","text":"Schließen"},"Öffnen"]}"#,
            // Duplicate keys make the JSON invalid instead of hiding one of the answers.
            #"{"id":"2","text":"Schließen","text":"Öffnen"}"#,
            // An object sliced out of another JSON value cannot use the fallback.
            #"["Öffnen",{"id":"2","text":"Schließen"}]"#,
            // Concatenated objects.
            #"{"id":"2","text":"Schließen"}{"id":"1","text":"Öffnen"}"#,
        ]
        for reply in rejected {
            #expect(TranslationEngine.parseResponse(reply, expecting: [unit]).isEmpty, "\(reply)")
        }
        let accepted = [
            #"{"translations":[{"id":"1","text":"Öffnen"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":1,"text":"Öffnen"}]}"#,
            #"{"text":"Öffnen"}"#,
            "Öffnen",
            // A lone off-numbered id: with one item there is nothing it could be shifted to.
            #"{"translations":[{"id":"2","text":"Öffnen"}]}"#,
            #"Sure: {"id":"2","text":"Öffnen"}"#,
            "```json\n{\"translations\":[{\"id\":\"2\",\"text\":\"Öffnen\"}]}\n```",
            // Id "1" in "translations" is used next to an echoed request "items" list.
            #"{"translations":[{"id":"1","text":"Öffnen"}],"items":[{"id":"1","text":"Open"}]}"#,
        ]
        for reply in accepted {
            #expect(TranslationEngine.parseResponse(reply, expecting: [unit]) == ["1": .text("Öffnen")], "\(reply)")
        }
        // A rejected single-item reply explains itself for the retry.
        let ambiguous = TranslationEngine.parseReply(#"{"translations":[{"id":"2","text":"Öffnen"},{"id":"3","text":"Öffnen"}]}"#, expecting: [unit])
        #expect(ambiguous.results.isEmpty && ambiguous.rejection?.contains("ids that were not in the request") == true)
    }

    /// Key naming shares the risk: an id answered twice differently keeps the deterministic key.
    @Test func keyNamerIgnoresConflictingIds() {
        let parsed = LLMKeyNamer.parse(#"{"keys":[{"id":"a","key":"home.title"},{"id":"a","key":"settings.title"},{"id":"b","key":"home.done"},{"id":"b","key":"home.done"}]}"#)
        #expect(parsed["a"] == nil)
        #expect(parsed["b"]?.key == "home.done")
    }

    // MARK: Letterless values

    @Test(arguments: [true, false])
    func letterlessTranslationsAreAccepted(provided: Bool) async throws {
        let common = [
            ("emergency", "Emergency number", "110"), ("love", "Love", "❤️"),
            ("next", "Next", "→"), ("name", "Name: %@", "%@"),
        ]
        let suppliedOnly = [("loading", "Loading", "..."), ("badge", "%lld", "%lld"), ("bullet", "•", "·")]
        let cases = common + (provided ? suppliedOnly : [])
        var strings = Dictionary(uniqueKeysWithValues: cases.map { ($0.0, TestSupport.manual($0.1)) })
        strings["count"] = variationEntry("plural", ["one": "%lld item", "other": "%lld items"])
        let (root, project) = try project(strings)
        let engine = TranslationEngine(project: project)
        let report: TranslateReport
        if provided {
            let plain = cases.map { ProvidedTranslation(key: $0.0, locale: "de", value: $0.2) }
            report = try engine.applyProvided(plain + [ProvidedTranslation(key: "count", locale: "de", forms: ["one": "%lld ✓", "other": "%lld ✓"])])
        } else {
            let answers = Dictionary(uniqueKeysWithValues: common.map { ($0.1.replacingOccurrences(of: "%@", with: "⟦1⟧"), $0.2.replacingOccurrences(of: "%@", with: "⟦1⟧")) })
            let translator = EchoTranslator(
                transform: { _, text in answers[text] ?? "?" },
                formsTransform: { _, categories, _ in Dictionary(uniqueKeysWithValues: categories.map { ($0, "⟦1⟧ ✓") }) })
            report = try await engine.run(TranslateOptions(), model: translator.model())
        }
        #expect(report.failed.isEmpty, "\(report.failed)")
        #expect(report.translated == cases.count + 1)
        let written = try catalog(root)
        for (key, _, value) in cases {
            #expect(written.entry(key)?.localization("de")?.stringUnit == StringUnit(state: "needs_review", value: value))
        }
        #expect(written.entry("count")?.localization("de")?.leaves.map(\.unit.value) == ["%lld ✓", "%lld ✓"])
    }

    @Test func copiedEllipsisExampleIsRejectedForModelReplies() async throws {
        let (root, project) = try project(
            [
                "greet": TestSupport.manual("Welcome back"),
                "count": variationEntry("plural", ["one": "%lld item", "other": "%lld items"]),
            ], config: "locales: [de]\ntranslator: { maxRetries: 1 }\n")
        // The model copies the prompt's reply format.
        let model = ScriptedChatModel { _, user in
            switch (user.contains("Welcome"), user.contains("\"forms\"")) {
            case (true, true): #"{"translations":[{"id":"1","text":"..."},{"id":"2","forms":{"one":"…","other":"⟦1⟧ Elemente"}}]}"#
            case (true, false): #"{"translations":[{"id":"1","text":"..."}]}"#
            default: #"{"translations":[{"id":"1","forms":{"one":"⟦1⟧ Element","other":"..."}}]}"#
            }
        }
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
        #expect(report.translated == 0)
        #expect(report.failed.count == 2)
        #expect(report.failed.allSatisfy { $0.reason.contains("\"...\" placeholder") }, "\(report.failed)")
        #expect(try catalog(root).entry("greet")?.localization("de") == nil)
        #expect(try catalog(root).entry("count")?.localization("de") == nil)

        // A source that is itself an ellipsis may keep it.
        let ellipsis = TranslationUnit(
            id: "1", catalog: "c", key: "k", locale: "de", path: ["variations", "device", "mac"], source: "…", sourceForms: nil, categories: nil, comment: nil, reason: "missing")
        #expect(TranslationEngine.copiedReplyExample(.text("..."), for: ellipsis) == nil)
        let loading = plainUnit("Loading", id: "1")
        #expect(TranslationEngine.copiedReplyExample(.text(" ... "), for: loading) != nil)
        #expect(TranslationEngine.copiedReplyExample(.text("Laden …"), for: loading) == nil)
    }

    /// Provided values are checked as written, not masked and rebuilt from the source's
    /// specifiers: a wrong type is refused instead of silently replaced.
    @Test func providedSpecifiersAreCheckedAsWritten() throws {
        let (root, project) = try project(
            [
                "files.shared": TestSupport.manual("%@ shared %lld files"),
                "distance": TestSupport.manual("%.1f km"),
                "note": TestSupport.manual("Note: %@"),
                "repeat": TestSupport.manual("%1$@ (%1$@)"),
                "padded": TestSupport.manual("%*d items"),
                "plain": TestSupport.manual("%d of %d"),
                "widths": TestSupport.manual("%*d / %d"),
                "positional": TestSupport.manual("%1$*2$d / %3$d"),
                "count": TestSupport.manual("%lld files"),
            ])
        let engine = TranslationEngine(project: project)
        func reason(_ key: String, _ value: String) throws -> String? {
            try engine.applyProvided([ProvidedTranslation(key: key, locale: "de", value: value)]).failed.first?.reason
        }
        let refused: [(String, String, String)] = [
            ("files.shared", "%@ hat %@ Dateien geteilt", "argument 2 is object but the source uses integer"),
            ("files.shared", "%2$@ Dateien von %1$lld", "argument 1 is integer but the source uses object"),
            ("files.shared", "%2$lld Dateien von %@", "mixes positional"),
            ("note", "Hinweis", "missing argument 1"),
            ("note", #"{"text":"Hinweis"}"#, "missing argument 1"),
            ("repeat", "%1$d (%1$@)", "argument 1 is %1$d but the source uses %@"),
            ("padded", "%2$*d Einträge", "mixes positional"),
            ("padded", "%1$*2$d Einträge", "with the same arguments"),
            ("positional", "%*d / %d", "with the same arguments"),
            ("widths", "%d / %*d", "in the source's order"),
            ("widths", "%.*d / %d", "in the source's order"),
            ("count", "%hhd Dateien", "argument 1 is %hhd but the source uses %lld"),
            ("count", "%d Dateien", "argument 1 is %d but the source uses %lld"),
            ("count", "%llu Dateien", "argument 1 is %llu but the source uses %lld"),
            ("note", "Hinweis: %99999999999999999999$@", "invalid argument index 99999999999999999999"),
            ("plain", "%*d Stück", "dynamic width"),
            ("note", "```Hinweis: %@```", "code fence"),
            ("note", "   ", "Empty translation"),
        ]
        for (key, value, expected) in refused {
            let message = try #require(try reason(key, value), "\(key): \(value) should be refused")
            #expect(message.contains(expected), "\(message)")
            #expect(!message.contains("⟦") && !message.contains("Problem("), "\(message)")
        }
        #expect(try catalog(root).entry("files.shared")?.localization("de") == nil)

        let accepted: [(String, String)] = [
            ("files.shared", "%2$lld Dateien von %1$@"),
            ("distance", "%.2f km"),
            ("note", "⟦Hinweis⟧ %@"),
            ("repeat", "%1$@ [%1$@]"),
            ("padded", "%*d Einträge"),
            ("plain", "%i von %d"),
            ("widths", "%-*d / %d"),
            ("padded", "%2$*1$d Einträge"),
            ("positional", "%1$-*2$d / %3$d"),
            ("count", "%ld Dateien"),
            ("distance", "%5.2lf km"),
        ]
        for (key, value) in accepted {
            #expect(try reason(key, value) == nil, "\(key): \(value)")
            #expect(try catalog(root).entry(key)?.localization("de")?.stringUnit?.value == value)
        }
    }

    /// Whitespace at the edges comes from the source, and a raw `%` next to specifiers is
    /// escaped (`% s` would be a conversion at runtime); without specifiers it stays as is.
    @Test func providedValuesKeepSourceWhitespaceAndEscapeRawPercents() throws {
        let (root, project) = try project(
            [
                "discount": TestSupport.manual("%lld%% off for %@"),
                "sure": TestSupport.manual("100% sure"),
                "label": TestSupport.manual("Name: "),
            ])
        let report = try TranslationEngine(project: project).applyProvided([
            ProvidedTranslation(key: "discount", locale: "de", value: "%lld %% Rabatt (100% sicher) für %@"),
            ProvidedTranslation(key: "sure", locale: "de", value: "100% sicher"),
            ProvidedTranslation(key: "label", locale: "de", value: "Name:"),
        ])
        #expect(report.failed.isEmpty, "\(report.failed)")
        let written = try catalog(root)
        #expect(written.entry("discount")?.localization("de")?.stringUnit?.value == "%lld %% Rabatt (100%% sicher) für %@")
        #expect(written.entry("sure")?.localization("de")?.stringUnit?.value == "100% sicher")
        #expect(written.entry("label")?.localization("de")?.stringUnit?.value == "Name: ")
    }

    /// Plural forms: names that are not categories of the locale are refused (they would not
    /// be saved), approved categories are ignored first, and a count may not be hard-coded
    /// even when the source's only digit is a positional index.
    @Test func providedPluralFormsAreCheckedPerCategory() throws {
        let source = ["one": "%1$lld file", "other": "%1$lld files"]
        let (root, project) = try project([
            "files": variationEntry("plural", source),
            "legacy": variationEntry("plural", source, german: ["few": TestSupport.unit("%1$lld Dateien (alt)")]),
        ])
        let engine = TranslationEngine(project: project)

        let unknown = try engine.applyProvided([ProvidedTranslation(key: "files", locale: "de", forms: ["one": "%lld Datei", "other": "%lld Dateien", "few": "x", "bogus": "y"])])
        #expect(unknown.failed.first?.reason == "bogus, few are not plural categories of de; use one, other")
        let hardCoded = try engine.applyProvided([ProvidedTranslation(key: "files", locale: "de", forms: ["one": "1 Datei", "other": "%lld Dateien"])])
        #expect(hardCoded.failed.first?.reason.contains("Form one: use a format specifier for the count") == true)
        let mismatch = try engine.applyProvided([ProvidedTranslation(key: "files", locale: "de", value: "%lld Dateien")])
        #expect(mismatch.failed.first?.reason.contains("provide forms for: one, other") == true)
        #expect(try catalog(root).entry("files")?.localization("de") == nil)

        let fingerprints = try FingerprintStore.load(root: root).serialized()
        let kept = try engine.applyProvided([ProvidedTranslation(key: "legacy", locale: "de", forms: ["one": "Eine Datei", "few": "%lld neu", "other": "%lld Dateien"])])
        #expect(kept.failed.isEmpty, "\(kept.failed)")
        let de = try #require(try catalog(root).entry("legacy")?.localization("de"))
        #expect(de.leaves.map(\.unit.value).sorted() == ["%1$lld Dateien (alt)", "%lld Dateien", "Eine Datei"])
        #expect(try FingerprintStore.load(root: root).serialized() == fingerprints, "approved forms were not reviewed")
    }

    // MARK: Catalog scope

    let ios = "iOS/Localizable.xcstrings"
    let mac = "Mac/Localizable.xcstrings"
    let blue = "color.name.blue"
    let red = "color.name.red"

    func twoCatalogProject(first: String? = nil) throws -> Project {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [de, fr]\n",
            first ?? ios: TestSupport.catalogJSON([
                blue: TestSupport.manual("Blue", translations: ["de": TestSupport.unit("Blau"), "fr": TestSupport.unit("Bleu")]),
                red: TestSupport.manual("Red", translations: ["de": TestSupport.unit("Rot")]),
            ]),
            mac: TestSupport.catalogJSON([blue: TestSupport.manual("Blue", translations: ["de": TestSupport.unit("Blau")])]),
        ])
        return try Project.discover(root: root)
    }

    func staleProject(first: String? = nil) throws -> Project {
        let project = try twoCatalogProject(first: first)
        #expect(try TranslationEngine(project: project).accept(keys: nil, locales: nil) == 4)
        for url in project.catalogURLs {
            var catalog = try StringCatalog.load(url)
            for key in catalog.keys {
                var entry = try #require(catalog.entry(key))
                entry.setLocalization("en", LocalizationNode(unit: StringUnit(state: "translated", value: "New " + key)))
                catalog.setEntry(key, entry)
            }
            try catalog.write()
        }
        return try Project.discover(root: project.root)
    }

    func catalogBytes(_ project: Project) throws -> [Data] {
        try project.catalogURLs.map { try Data(contentsOf: $0) }
    }

    func staleFindings(_ project: Project) throws -> Set<String> {
        let report = try Linter(project: project).run(LintOptions(rules: ["L10N103"], code: false))
        return Set(report.diagnostics.map { "\($0.file)|\($0.key ?? "")|\(($0.locales ?? []).joined(separator: ","))" })
    }

    @Test func acceptWithoutACatalogIsProjectWide() throws {
        let project = try staleProject()
        let engine = TranslationEngine(project: project)
        #expect(try engine.accept(keys: [blue], locales: ["de"]) == 2)
        #expect(try staleFindings(project) == ["\(ios)|\(blue)|fr", "\(ios)|\(red)|de"])
        #expect(try engine.accept(keys: nil, locales: nil) == 2)
        #expect(try staleFindings(project).isEmpty)
    }

    @Test(arguments: ["iOS/Localizable.xcstrings", "Localizable.xcstrings"])
    func scopedAcceptIntersectsSelectorsAndOnlyWritesFingerprints(selected: String) throws {
        let project = try staleProject(first: selected)
        let engine = TranslationEngine(project: project)
        let catalogs = try catalogBytes(project)
        let path = FingerprintStore.path(root: project.root)
        var expected = try FingerprintStore.load(root: project.root)
        let catalog = try StringCatalog.load(project.root.appendingPathComponent(selected))
        let entry = try #require(catalog.entry(blue))
        let source = entry.sourceNode(key: blue, sourceLanguage: catalog.sourceLanguage)
        expected.set(catalog: selected, key: blue, locale: "de", fingerprint: FingerprintStore.sourceFingerprint(source))
        #expect(try engine.accept(keys: [blue], locales: ["de"], catalog: selected) == 1)
        let after = try Data(contentsOf: path)
        #expect(after == expected.serialized())
        #expect(try staleFindings(project) == ["\(selected)|\(blue)|fr", "\(selected)|\(red)|de", "\(mac)|\(blue)|de"])

        #expect(try engine.accept(keys: [blue], locales: ["de"], catalog: selected) == 0)
        #expect(try engine.accept(keys: ["missing"], locales: ["de"], catalog: selected) == 0)
        #expect(try engine.accept(keys: [blue], locales: ["ja"], catalog: selected) == 0)
        #expect(try Data(contentsOf: path) == after)
        #expect(try catalogBytes(project) == catalogs)
    }

    @Test func scopedAcceptRejectsInvalidPathsWithoutWriting() throws {
        let project = try staleProject()
        let root = project.root
        let engine = TranslationEngine(project: project)
        let outside = try TestSupport.makeProject(["Outside.xcstrings": TestSupport.catalogJSON([:])])
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Linked.xcstrings"), withDestinationURL: outside.appendingPathComponent("Outside.xcstrings"))
        let path = FingerprintStore.path(root: root)
        let before = try Data(contentsOf: path)
        let catalogs = try catalogBytes(project)
        let rejected = [
            ("Localizable.xcstrings", "discovered"), ("Missing.xcstrings", "discovered"),
            ("../Outside.xcstrings", "project-relative"), ("iOS/../" + mac, "project-relative"),
            (root.appendingPathComponent(mac).path, "project-relative"), ("Linked.xcstrings", "outside the project root"),
            // Combining marks can hide separators from Character-based checks.
            ("iOS\u{0600}/../" + mac, "project-relative"), ("/\u{0301}tmp/Localizable.xcstrings", "project-relative"),
        ]
        for (selector, reason) in rejected {
            do {
                _ = try engine.accept(keys: [blue], locales: ["de"], catalog: selector)
                Issue.record("Accepted \(selector)")
            } catch L10nError.invalidArgument(let message) {
                #expect(message.contains(selector) && message.contains(reason), "\(message)")
            }
            #expect(try Data(contentsOf: path) == before)
        }
        #expect(try catalogBytes(project) == catalogs)
    }

    @Test func translateRefusesACatalogTheProjectDoesNotHave() async throws {
        let project = try twoCatalogProject()
        let engine = TranslationEngine(project: project)
        func planned(_ selectors: [String]) async throws -> Set<String> {
            let report = try await engine.run(TranslateOptions(catalogs: selectors, dryRun: true), model: nil)
            return Set((report.units ?? []).map { "\($0.catalog)|\($0.key)|\($0.locale)" })
        }
        #expect(try await planned([mac]) == ["\(mac)|\(blue)|fr"])
        // Unlike `accept`, a file name selects every catalog of that name.
        #expect(try await planned(["Localizable.xcstrings"]) == ["\(ios)|\(red)|fr", "\(mac)|\(blue)|fr"])

        let catalogs = try catalogBytes(project)
        let model = ScriptedChatModel { _, _ in
            Issue.record("Asked the model")
            return "{}"
        }
        // A wrong name used to select nothing (or only the others) and report success.
        for selectors in [["Mac/Localisable.xcstrings"], [mac, "Missing.xcstrings"], [""]] {
            let error = L10nError.invalidArgument("\"\(selectors.last!)\" is not a String Catalog of this project; it has \(mac), \(ios)")
            await #expect(throws: error) { try await planned(selectors) }
            await #expect(throws: error) { try await engine.run(TranslateOptions(catalogs: selectors), model: model) }
        }
        #expect(try catalogBytes(project) == catalogs)
        #expect(!FileManager.default.fileExists(atPath: FingerprintStore.path(root: project.root).path))
    }

    // MARK: Selector validation

    /// An explicit locale that is not a target locale (the source language included, also next
    /// to valid ones) is refused before the model is asked or the project lock is taken, naming
    /// the bad locale, the target list and how to add a locale.
    @Test func translateRefusesANonTargetLocaleBeforeModelAndLock() async throws {
        let project = try twoCatalogProject()
        let engine = TranslationEngine(project: project)
        let catalogs = try catalogBytes(project)
        let lockPath = project.root.appendingPathComponent(".l10n-agent/lock").path
        let model = ScriptedChatModel { _, _ in
            Issue.record("Asked the model")
            return "{}"
        }
        // Source language, unknown locale, and a bad one next to a valid one.
        let cases: [(locales: [String], bad: String, reason: String)] = [
            (["en"], "en", "source language"),
            (["xx"], "xx", "not a target locale"),
            (["de", "xx"], "xx", "not a target locale"),
            (["en", "de"], "en", "source language"),
        ]
        for (locales, bad, reason) in cases {
            for dryRun in [true, false] {
                do {
                    _ = try await engine.run(TranslateOptions(locales: locales, dryRun: dryRun), model: dryRun ? nil : model)
                    Issue.record("Accepted \(locales) (dryRun: \(dryRun))")
                } catch L10nError.invalidArgument(let message) {
                    #expect(message.contains("\"\(bad)\""), "\(message)")
                    #expect(message.contains(reason), "\(message)")
                    #expect(message.contains("de") && message.contains("fr"), "\(message)")
                    #expect(message.contains("locales:") && message.contains(L10nConfig.fileName), "\(message)")
                }
                #expect(!FileManager.default.fileExists(atPath: lockPath), "lock taken for \(locales)")
            }
        }
        #expect(try catalogBytes(project) == catalogs)
        #expect(!FileManager.default.fileExists(atPath: FingerprintStore.path(root: project.root).path))
    }

    /// A key absent by exact bytes from every selected catalog is refused, naming it, before the
    /// model is asked or anything is written. A key that exists but has no work left stays valid.
    @Test func translateRefusesAMissingKeyBeforeModelAndLock() async throws {
        let project = try twoCatalogProject()
        let engine = TranslationEngine(project: project)
        let catalogs = try catalogBytes(project)
        let lockPath = project.root.appendingPathComponent(".l10n-agent/lock").path
        let model = ScriptedChatModel { _, _ in
            Issue.record("Asked the model")
            return "{}"
        }
        for dryRun in [true, false] {
            do {
                _ = try await engine.run(TranslateOptions(keys: ["no.such.key"], dryRun: dryRun), model: dryRun ? nil : model)
                Issue.record("Accepted missing key (dryRun: \(dryRun))")
            } catch L10nError.invalidArgument(let message) {
                #expect(message.contains("\"no.such.key\""), "\(message)")
                #expect(message.contains("not a key"), "\(message)")
            }
            #expect(!FileManager.default.fileExists(atPath: lockPath))
        }
        await #expect(throws: L10nError.invalidArgument("\"\(red)\" is not a key in any selected catalog")) {
            try await engine.run(TranslateOptions(keys: [blue, red], catalogs: [mac], dryRun: true), model: nil)
        }
        // A key that exists in only one of the selected catalogs is valid.
        let report = try await engine.run(TranslateOptions(keys: [red], dryRun: true), model: nil)
        #expect(report.units?.allSatisfy { $0.key == red } == true)
        // A key that exists but is fully translated (no work left) is valid too.
        let noWork = try await engine.run(TranslateOptions(locales: ["de"], keys: [blue], dryRun: true), model: nil)
        #expect(noWork.planned == 0)
        #expect(try catalogBytes(project) == catalogs)
        #expect(!FileManager.default.fileExists(atPath: FingerprintStore.path(root: project.root).path))
    }

    @Test func translateMatchesKeyBytesExactly() async throws {
        let root = try TestSupport.makeProject([ios: TestSupport.catalogJSON(["café": TestSupport.manual("Coffee")])])
        let engine = TranslationEngine(project: try Project.discover(root: root))
        _ = try await engine.run(TranslateOptions(keys: ["café"], dryRun: true), model: nil)
        let other = "cafe\u{301}"
        await #expect(throws: L10nError.invalidArgument("\"\(other)\" is not a key in any selected catalog")) {
            try await engine.run(TranslateOptions(keys: [other], dryRun: true), model: nil)
        }
    }

    /// Repeated valid locales still count once, and `accept` keeps its lenient reading of
    /// locales (it filters the source language instead of refusing it).
    @Test func repeatedValidLocalesCountOnceAndAcceptStaysLenient() async throws {
        let project = try twoCatalogProject()
        let engine = TranslationEngine(project: project)
        // Repeated valid locales are deduped, not refused.
        let report = try await engine.run(TranslateOptions(locales: ["fr", "fr"], dryRun: true), model: nil)
        #expect(report.planned == 2)
        // `accept` passes locales through `load`, which filters the source language silently.
        _ = try engine.accept(keys: nil, locales: ["en", "de"])
        // A missing key in `accept` is not refused either (it matches nothing).
        _ = try engine.accept(keys: ["no.such.key"], locales: nil)
    }
}

actor Counter {
    var value = 0
    func next() -> Int {
        value += 1
        return value
    }
}
