import Foundation
import Testing

@testable import L10nCore

/// Fake model: answers each item with a deterministic transformation of the masked text.
struct EchoTranslator {
    var transform: @Sendable (_ locale: String, _ text: String) -> String
    var formsTransform: (@Sendable (_ locale: String, _ categories: [String], _ forms: [String: String]) -> [String: String])?

    func model(calls: CallLog? = nil) -> ScriptedChatModel {
        ScriptedChatModel(name: "echo") { system, user in
            await calls?.append(user)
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

@Suite("Translation engine")
struct TranslationTests {
    func project(_ strings: [String: Any], config: String = "locales: [de, pl]\n") throws -> (URL, Project) {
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
        let (root, project) = try project([
            "files.shared": TestSupport.manual("%@ shared %lld files", comment: "%@ is a name"),
            "inbox.unread": [
                "extractionState": "manual",
                "localizations": ["en": ["variations": ["plural": ["one": TestSupport.unit("%lld unread"), "other": TestSupport.unit("%lld unread")]]]],
            ],
            "home.title": TestSupport.manual("Home", translations: ["de": TestSupport.unit("Start")]),
            "brand": ["shouldTranslate": false, "localizations": ["en": TestSupport.unit("Acme")]],
        ])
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

    @Test func retriesInvalidItemsWithFeedback() async throws {
        let (root, project) = try project(["greet": TestSupport.manual("Hello %@")], config: "locales: [de]\n")
        let log = CallLog()
        let attempts = Counter()
        let model = ScriptedChatModel(name: "flaky") { _, user in
            await log.append(user)
            let attempt = await attempts.next()
            let text = attempt == 1 ? "Hallo" : "Hallo ⟦1⟧"  // first answer drops the placeholder
            return #"{"translations":[{"id":"1","text":"\#(text)"}]}"#
        }
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
        #expect(report.translated == 1)
        #expect(await log.prompts.count == 2)
        #expect(await log.prompts[1].contains("feedback"))
        #expect(try catalog(root).entry("greet")?.localization("de")?.stringUnit?.value == "Hallo %@")
    }

    @Test func givesUpAfterRetriesAndReportsFailure() async throws {
        let (root, project) = try project(["greet": TestSupport.manual("Hello %@")], config: "locales: [de]\ntranslator: { maxRetries: 1 }\n")
        let model = ScriptedChatModel { _, _ in "not json at all" }
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
        #expect(report.translated == 0)
        #expect(report.failed.first?.reason.contains("missing argument 1") == true, "a bare reply is used as text, then rejected for the missing placeholder")
        #expect(try catalog(root).entry("greet")?.localization("de") == nil)
    }

    @Test func staleNeedsReviewIsRetranslatedButApprovedIsNot() async throws {
        let (root, project) = try project(
            [
                "a.machine": TestSupport.manual("Old A", translations: ["de": TestSupport.unit("Alt A", state: "needs_review")]),
                "b.human": TestSupport.manual("Old B", translations: ["de": TestSupport.unit("Alt B", state: "translated")]),
            ], config: "locales: [de]\n")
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
        let (root, project) = try project([
            "files.shared": TestSupport.manual("%@ shared %lld files"),
            "inbox.unread": [
                "extractionState": "manual",
                "localizations": ["en": ["variations": ["plural": ["one": TestSupport.unit("%lld unread"), "other": TestSupport.unit("%lld unread")]]]],
            ],
            "approved": TestSupport.manual("Done", translations: ["de": TestSupport.unit("Fertig")]),
        ])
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
            ], config: "locales: [de]\n")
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
                "inbox.unread": [
                    "extractionState": "manual",
                    "localizations": ["en": ["variations": ["plural": ["one": TestSupport.unit("%lld unread message"), "other": TestSupport.unit("%lld unread messages")]]]],
                ]
            ], config: "locales: [de]\n")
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
            ], config: "locales: [de]\n")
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

    @Test func brokenMachineTranslationsAreRepairedButApprovedOnesAreNot() async throws {
        let (root, project) = try project(
            [
                "files.machine": TestSupport.manual("%1$@ shared %2$lld files", translations: ["ja": TestSupport.unit("%@さんが%@ファイル", state: "needs_review")]),
                "files.human": TestSupport.manual("%1$@ shared %2$lld files", translations: ["ja": TestSupport.unit("%@さんが%@ファイル", state: "translated")]),
            ], config: "locales: [ja]\n")
        let planned = try await TranslationEngine(project: project).run(TranslateOptions(dryRun: true), model: nil)
        #expect(planned.units?.map(\.key) == ["files.machine"])
        #expect(planned.units?.first?.reason == "invalid")

        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: EchoTranslator(transform: { _, _ in "⟦1⟧さんが⟦2⟧個のファイルを共有しました" }).model())
        #expect(report.translated == 1)
        let result = try catalog(root)
        #expect(result.entry("files.machine")?.localization("ja")?.stringUnit?.value == "%1$@さんが%2$lld個のファイルを共有しました")
        #expect(result.entry("files.human")?.localization("ja")?.stringUnit?.value == "%@さんが%@ファイル")
    }

    @Test func malformedMachineTranslationsAreRepairedButApprovedOnesAreNot() async throws {
        let (root, project) = try project(
            [
                "plain.machine": TestSupport.manual(
                    "Hello",
                    translations: [
                        "de": TestSupport.unit(#"{"text":"Hallo"}"#, state: "needs_review")
                    ]),
                "plain.human": TestSupport.manual(
                    "Hello",
                    translations: [
                        "de": TestSupport.unit(#"{"text":"Hallo"}"#, state: "translated")
                    ]),
                "device.machine": [
                    "extractionState": "manual",
                    "comment": "Device action",
                    "localizations": [
                        "en": [
                            "variations": [
                                "device": [
                                    "iphone": TestSupport.unit("Tap"),
                                    "mac": TestSupport.unit("Click"),
                                ]
                            ]
                        ],
                        "de": [
                            "variations": [
                                "device": [
                                    "iphone": TestSupport.unit("Tippen", state: "translated"),
                                    "mac": TestSupport.unit("```\nKlicken\n```", state: "needs_review"),
                                ]
                            ]
                        ],
                    ],
                ],
                "plural.machine": [
                    "extractionState": "manual",
                    "comment": "Item count",
                    "localizations": [
                        "en": [
                            "variations": [
                                "plural": [
                                    "one": TestSupport.unit("%lld item"),
                                    "other": TestSupport.unit("%lld items"),
                                ]
                            ]
                        ],
                        "de": [
                            "variations": [
                                "plural": [
                                    "one": TestSupport.unit("%lld Element", state: "translated"),
                                    "other": TestSupport.unit(#"{"text":"%lld Elemente"}"#, state: "needs_review"),
                                ]
                            ]
                        ],
                    ],
                ],
                "plural.partial": [
                    "extractionState": "manual",
                    "comment": "Partial plural",
                    "localizations": [
                        "en": [
                            "variations": [
                                "plural": [
                                    "one": TestSupport.unit("%lld file"),
                                    "other": TestSupport.unit("%lld files"),
                                ]
                            ]
                        ],
                        "de": [
                            "variations": [
                                "plural": [
                                    "one": TestSupport.unit("", state: "new"),
                                    "other": TestSupport.unit("```\n%lld Dateien\n```", state: "needs_review"),
                                ]
                            ]
                        ],
                    ],
                ],
            ], config: "locales: [de]\n")

        let planned = try await TranslationEngine(project: project).run(TranslateOptions(dryRun: true), model: nil)
        let byKey = Dictionary(uniqueKeysWithValues: (planned.units ?? []).map { ($0.key, $0) })
        #expect(Set(byKey.keys) == ["plain.machine", "device.machine", "plural.machine", "plural.partial"])
        #expect(byKey["plain.machine"]?.reason == "invalid")
        #expect(byKey["device.machine"]?.reason == "invalid")
        #expect(byKey["device.machine"]?.path == ["variations", "device", "mac"])
        #expect(byKey["plural.machine"]?.reason == "invalid")
        #expect(byKey["plural.machine"]?.categories == ["other"])
        #expect(byKey["plural.partial"]?.reason == "missing")
        #expect(byKey["plural.partial"]?.categories == ["one", "other"])

        let model = EchoTranslator(transform: { _, text in
            switch text {
            case "Hello": "Hallo"
            case "Click": "Klicken"
            default: text
            }
        }).model()

        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
        #expect(report.translated == 4)
        #expect(report.failed.isEmpty)

        let result = try catalog(root)
        #expect(result.entry("plain.machine")?.localization("de")?.stringUnit == StringUnit(state: "needs_review", value: "Hallo"))
        #expect(result.entry("plain.human")?.localization("de")?.stringUnit == StringUnit(state: "translated", value: #"{"text":"Hallo"}"#))
        let deviceDE = result.entry("device.machine")?.localization("de")?.variations["device"]
        #expect(deviceDE?["iphone"]?.stringUnit == StringUnit(state: "translated", value: "Tippen"))
        #expect(deviceDE?["mac"]?.stringUnit == StringUnit(state: "needs_review", value: "Klicken"))
        let pluralDE = result.entry("plural.machine")?.localization("de")?.variations["plural"]
        #expect(pluralDE?["one"]?.stringUnit == StringUnit(state: "translated", value: "%lld Element"))
        #expect(pluralDE?["other"]?.stringUnit == StringUnit(state: "needs_review", value: "[de] %lld items"))
        let partialDE = result.entry("plural.partial")?.localization("de")?.variations["plural"]
        #expect(partialDE?["one"]?.stringUnit == StringUnit(state: "needs_review", value: "[de] %lld files"))
        #expect(partialDE?["other"]?.stringUnit == StringUnit(state: "needs_review", value: "[de] %lld files"))

        // After repair, only the untouched approved entry still triggers L10N113.
        let remainingWrapped = try Linter(project: try Project.discover(root: root)).run(LintOptions(rules: ["L10N113"]))
        #expect(remainingWrapped.diagnostics.map(\.key) == ["plain.human"])
    }

    @Test func refusesRemoteEndpointsByDefault() async throws {
        await #expect(throws: L10nError.self) {
            _ = try await ChatModelFactory.make(TranslatorConfig(provider: .openai, baseURL: "https://api.example.com", model: "x"))
        }
    }

    @Test func parsesLenientResponses() {
        let parsed = TranslationEngine.parseResponse(
            "<think>hmm {no}</think>Sure! ```json\n{\"translations\":[{\"id\":1,\"text\":\"a\"},{\"id\":\"2\",\"forms\":{\"one\":\"b\"}}]}\n```")
        #expect(parsed["1"] == .text("a"))
        #expect(parsed["2"] == .forms(["one": "b"]))

        let unit = TranslationUnit(id: "37", catalog: "c", key: "k", locale: "de", path: [], source: "Hello", sourceForms: nil, categories: nil, comment: nil, reason: "missing")
        // Single item: a bare string, an unlabeled answer, a lone off-numbered id or a lone form is still used.
        #expect(TranslationEngine.parseResponse(#"{"translations":[{"id":"37","text":"Hallo"}]}"#, expecting: [unit])["1"] == .text("Hallo"))
        #expect(TranslationEngine.parseResponse(#"{"translations":[{"text":"Hallo"}]}"#, expecting: [unit])["1"] == .text("Hallo"))
        #expect(TranslationEngine.parseResponse("```\n\"Hallo\"\n```", expecting: [unit])["1"] == .text("Hallo"))
        #expect(TranslationEngine.parseResponse(#"{"id":"1","forms":{"other":"Hallo"}}"#, expecting: [unit])["1"] == .text("Hallo"))
        // Several items: ids must match.
        #expect(TranslationEngine.parseResponse(#"{"translations":[{"id":"37","text":"Hallo"}]}"#, expecting: [unit, unit])["1"] == nil)
    }

    @Test func pluralItemsPreferFormsOverAnExtraText() {
        let plain = TranslationUnit(
            id: "a", catalog: "c", key: "k", locale: "de", path: [], source: "Dark mode", sourceForms: nil, categories: nil, comment: nil, reason: "missing")
        let plural = TranslationUnit(
            id: "b", catalog: "c", key: "n", locale: "de", path: [], source: nil, sourceForms: ["one": "%lld file", "other": "%lld files"], categories: ["one", "other"],
            comment: "Badge", reason: "missing")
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
        let plain = TranslationUnit(
            id: "a", catalog: "c", key: "k", locale: "de", path: [], source: "Dark mode", sourceForms: nil, categories: nil, comment: nil, reason: "missing")
        let plural = TranslationUnit(
            id: "b", catalog: "c", key: "n", locale: "de", path: [], source: nil, sourceForms: ["one": "%lld file", "other": "%lld files"], categories: ["one", "other"],
            comment: nil, reason: "missing")
        let units = [plain, plural]
        let bad = ["-9223372036854775808", "9223372036854775807", "9223372036854775808", "-99999999999999999999", "0", "-1", "3", "+1", "01", "1.0", "1e0", "Infinity"]
        for id in bad {
            for literal in [#""\#(id)""#, id] {
                let reply = #"{"translations":[{"id":\#(literal),"text":"Dunkel","forms":{"one":"a","other":"b"}}]}"#
                let parsed = TranslationEngine.parseResponse(reply, expecting: units)
                #expect(parsed["1"] == nil && parsed["2"] == nil, "id \(literal)")
            }
        }
        // Int.min and Int.max next to valid ids: the numbering cannot be trusted, so nothing is used.
        let mixed =
            #"{"translations":[{"id":-9223372036854775808,"forms":{"one":"x","other":"y"}},{"id":9223372036854775807,"text":"z"},{"id":"1","text":"Dunkel"},{"id":2,"forms":{"one":"⟦1⟧ Datei","other":"⟦1⟧ Dateien"}}]}"#
        let parsed = TranslationEngine.parseReply(mixed, expecting: units)
        #expect(parsed.results.isEmpty)
        #expect(parsed.rejection?.contains("ids that were not in the request") == true)
        // Without the junk ids the same answers are used.
        let clean = TranslationEngine.parseResponse(#"{"translations":[{"id":"1","text":"Dunkel"},{"id":2,"forms":{"one":"⟦1⟧ Datei","other":"⟦1⟧ Dateien"}}]}"#, expecting: units)
        #expect(clean["1"] == .text("Dunkel"))
        #expect(clean["2"] == .forms(["one": "⟦1⟧ Datei", "other": "⟦1⟧ Dateien"]))
    }

    /// A model that shifts its numbering ("2", "3" for items 1 and 2) would otherwise write
    /// item 1's translation into item 2. Unlabeled answers next to labeled ones are just as
    /// ambiguous in a batch.
    @Test func shiftedOrUnlabeledIdsInABatchDiscardTheReply() {
        let first = TranslationUnit(id: "a", catalog: "c", key: "k", locale: "de", path: [], source: "Open", sourceForms: nil, categories: nil, comment: nil, reason: "missing")
        let second = TranslationUnit(id: "b", catalog: "c", key: "l", locale: "de", path: [], source: "Close", sourceForms: nil, categories: nil, comment: nil, reason: "missing")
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

    /// Single-item requests (retries, batch size 1) accept id "1" with one consistent answer,
    /// one unlabeled answer, or a lone off-numbered id answered consistently. Extra, mixed or
    /// conflicting ids are a failed answer, never a fallback.
    @Test func singleItemRepliesAcceptOnlyOneConsistentAnswer() {
        let unit = TranslationUnit(id: "a", catalog: "c", key: "k", locale: "de", path: [], source: "Open", sourceForms: nil, categories: nil, comment: nil, reason: "missing")
        let rejected = [
            // Round-2 review: conflicting id 1 plus an unrelated id 2 wrote id 2's text.
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":"1","text":"Auf"},{"id":"2","text":"Schließen"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":"1","text":"Auf"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":"1","text":"Auf"},{"text":"Zu"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":"2","text":"Schließen"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":"2","text":"Öffnen"}]}"#,
            #"{"translations":[{"id":"1"},{"id":"2","text":"Öffnen"}]}"#,
            // Off-numbered ids are accepted only alone and consistent.
            #"{"translations":[{"id":"2","text":"Öffnen"},{"id":"3","text":"Öffnen"}]}"#,
            #"{"translations":[{"id":"2","text":"Öffnen"},{"id":"2","text":"Auf"}]}"#,
            #"{"translations":[{"id":"2","text":"Öffnen"},{"text":"Öffnen"}]}"#,
            #"{"translations":[{"id":true,"text":"Öffnen"}]}"#,
            #"{"translations":[{"id":"2"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":"0","text":"Null"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":-1,"text":"Minus"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":-9223372036854775808,"text":"x"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":9223372036854775808,"text":"x"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":"01","text":"Öffnen"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":"2"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"text":"Auf"}]}"#,
            #"{"translations":[{"text":"Öffnen"},{"text":"Auf"}]}"#,
            // JSON that parsed is never reread as a bare-text answer.
            #"Sure: {"id":"2"} Öffnen"#,
            // PR #9 review: with both containers, "items" is not read, so an off-numbered
            // answer in "translations" is not the only answer and never wins.
            #"{"translations":[{"id":"2","text":"Schließen"}],"items":[{"id":"1","text":"Öffnen"}]}"#,
            #"{"items":[{"id":"1","text":"Öffnen"}],"translations":[{"id":"2","text":"Schließen"}]}"#,
            #"{"translations":[{"id":"2","text":"Öffnen"}],"items":[{"id":"3","text":"Öffnen"}]}"#,
            #"{"translations":[{"id":"2","text":"Öffnen"}],"items":[{"id":"2","text":"Öffnen"}]}"#,
            #"{"translations":[{"id":"2","text":"Öffnen"}],"items":[{"text":"Open"}]}"#,
            #"{"translations":[{"id":"2","text":"Öffnen"}],"items":[]}"#,
            // PR #9 review round 3: a top-level answer next to a list is not read either, so the
            // list's off-numbered answer is not the only answer (any key order, either list).
            #"{"id":"1","text":"Öffnen","translations":[{"id":"2","text":"Schließen"}]}"#,
            #"{"translations":[{"id":"2","text":"Schließen"}],"id":"1","text":"Öffnen"}"#,
            #"{"text":"Öffnen","translations":[{"id":"2","text":"Schließen"}]}"#,
            #"{"id":"1","translations":[{"id":"2","text":"Schließen"}]}"#,
            #"{"forms":{"other":"Öffnen"},"translations":[{"id":"2","text":"Schließen"}]}"#,
            #"{"id":"2","text":"Schließen","translations":[{"id":"2","text":"Schließen"}]}"#,
            #"{"id":"1","text":"Öffnen","items":[{"id":"2","text":"Schließen"}]}"#,
            #"{"items":[{"id":"2","text":"Schließen"}],"text":"Öffnen"}"#,
            #"{"id":"1","text":"Öffnen","translations":[{"id":"2","text":"Schließen"}],"items":[{"id":"2","text":"Schließen"}]}"#,
            #"{"items":[{"id":"1","text":"Öffnen"}],"text":"Öffnen","translations":[{"id":"2","text":"Schließen"}]}"#,
            // A top-level off-numbered answer next to a list key that is not a list.
            #"{"id":"2","text":"Schließen","translations":{"id":"1","text":"Öffnen"}}"#,
            #"{"id":"2","text":"Schließen","items":"Öffnen"}"#,
            #"{"id":"2","text":"Schließen","translations":null}"#,
            // List elements the parser skips may hold the real answer.
            #"{"translations":[{"id":"2","text":"Schließen"},"Öffnen"]}"#,
            #"{"translations":[{"id":"2","text":"Schließen"},null]}"#,
            #"{"translations":[{"id":"2","text":"Schließen"},{"translation":"Öffnen"}]}"#,
            #"{"translations":[{"id":"2","text":"Schließen","translations":[{"id":"1","text":"Öffnen"}]}]}"#,
            #"{"items":[{"id":"2","text":"Schließen","items":[{"id":"1","text":"Öffnen"}]}]}"#,
            // Duplicate keys make the JSON invalid instead of hiding one of the answers.
            #"{"id":"2","text":"Schließen","text":"Öffnen"}"#,
            #"{"translations":[{"id":"2","text":"Schließen"}],"translations":[{"id":"1","text":"Öffnen"}]}"#,
            // PR #9 review round 4: an object sliced out of a larger value is not the whole reply,
            // so its off-numbered answer is not the only answer. Top-level arrays:
            #"["Öffnen",{"id":"2","text":"Schließen"}]"#,
            #"[{"id":"2","text":"Schließen"},"Öffnen"]"#,
            #"[{"id":"2","text":"Schließen"}]"#,
            #"[{"translations":[{"id":"2","text":"Schließen"}]},"Öffnen"]"#,
            "```json\n[\"Öffnen\",{\"id\":\"2\",\"text\":\"Schließen\"}]\n```",
            // Concatenated objects.
            #"{"id":"2","text":"Schließen"}{"id":"1","text":"Öffnen"}"#,
            #"{"id":"2","text":"Schließen"} {"id":"2","text":"Schließen"}"#,
            // An object nested in an array inside prose, or next to another value.
            #"Here you go: ["Öffnen", {"id":"2","text":"Schließen"}] Done."#,
            #"Here you go: [{"id":"2","text":"Schließen"}]"#,
            #""Öffnen" {"id":"2","text":"Schließen"}"#,
            #"{"id":"2","text":"Schließen"} ["Öffnen"]"#,
            #"{"id":"2","text":"Schließen"} "Öffnen""#,
            // A combining mark does not hide the array bracket.
            "[\u{301}\"Öffnen\",{\"id\":\"2\",\"text\":\"Schließen\"}]",
        ]
        for reply in rejected {
            #expect(TranslationEngine.parseResponse(reply, expecting: [unit]).isEmpty, "\(reply)")
        }
        let accepted = [
            #"{"translations":[{"id":"1","text":"Öffnen"}]}"#,
            #"{"translations":[{"id":1,"text":"Öffnen"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":1,"text":"Öffnen"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"},{"text":"Öffnen"}]}"#,
            #"{"text":"Öffnen"}"#,
            "Öffnen",
            // A lone off-numbered id: with one item there is nothing it could be shifted to.
            #"{"translations":[{"id":"2","text":"Öffnen"}]}"#,
            #"{"translations":[{"id":17,"text":"Öffnen"}]}"#,
            #"{"translations":[{"id":"1.0","text":"Öffnen"}]}"#,
            #"{"translations":[{"id":-9223372036854775808,"text":"Öffnen"}]}"#,
            #"{"translations":[{"id":"2","text":"Öffnen"},{"id":"2","text":"Öffnen"}]}"#,
            #"Sure: {"id":"2","text":"Öffnen"}"#,
            "```json\n{\"translations\":[{\"id\":\"2\",\"text\":\"Öffnen\"}]}\n```",
            "Sure! ```json\n{\"id\":\"2\",\"text\":\"Öffnen\"}\n```",
            // Id "1" in "translations" is used next to an echoed request "items" list.
            #"{"translations":[{"id":"1","text":"Öffnen"}],"items":[{"id":"1","text":"Öffnen"}]}"#,
            #"{"translations":[{"id":"1","text":"Öffnen"}],"items":[{"id":"1","text":"Open"}]}"#,
            #"{"items":[{"id":"1","text":"Open"}],"translations":[{"id":"1","text":"Öffnen"}]}"#,
            // Id "1" in a list is used next to an echoed top-level item.
            #"{"id":"1","text":"Open","translations":[{"id":"1","text":"Öffnen"}]}"#,
            #"{"items":[{"id":"1","text":"Öffnen"}],"text":"Open"}"#,
            #"{"id":"1","text":"Open","translations":[{"id":"1","text":"Öffnen"}],"items":[{"id":"1","text":"Open"}]}"#,
            #"{"items":[{"id":"2","text":"Öffnen"}]}"#,
            // Id "1" is used as on main, even when its object is sliced out of an array.
            #"[{"id":"1","text":"Öffnen"}]"#,
        ]
        for reply in accepted {
            #expect(TranslationEngine.parseResponse(reply, expecting: [unit]) == ["1": .text("Öffnen")], "\(reply)")
        }
        // The same rules hold for plural items.
        let plural = TranslationUnit(
            id: "b", catalog: "c", key: "n", locale: "de", path: [], source: nil, sourceForms: ["one": "%lld file", "other": "%lld files"], categories: ["one", "other"],
            comment: nil, reason: "missing")
        #expect(
            TranslationEngine.parseResponse(
                #"{"translations":[{"id":"1","forms":{"one":"a","other":"b"}},{"id":"1","forms":{"one":"c","other":"d"}},{"id":"2","forms":{"one":"e","other":"f"}}]}"#,
                expecting: [plural]
            ).isEmpty)
        #expect(
            TranslationEngine.parseResponse(#"{"translations":[{"id":"2","forms":{"one":"e","other":"f"}}]}"#, expecting: [plural]) == ["1": .forms(["one": "e", "other": "f"])])
        #expect(
            TranslationEngine.parseResponse(#"{"translations":[{"id":"2","forms":{"one":"e","other":"f"}},{"id":"3","forms":{"one":"e","other":"f"}}]}"#, expecting: [plural])
                .isEmpty)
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

    /// End to end: item 2 conflicts in the batch, then every retry reply is ambiguous. The
    /// item fails (non-zero exit in the CLI), nothing is written for it, and item 1 is kept.
    @Test func ambiguousRetryRepliesFailTheItem() async throws {
        let retryReplies = [
            #"{"translations":[{"id":"1","text":"Schließen"},{"id":"1","text":"Zu"},{"id":"2","text":"Öffnen"}]}"#,
            #"{"translations":[{"id":"1","text":"Schließen"},{"id":"1","text":"Zu"}]}"#,
            #"{"translations":[{"id":"1","text":"Schließen"},{"id":"2","text":"Öffnen"}]}"#,
            #"{"translations":[{"id":"2","text":"Öffnen"},{"id":"3","text":"Zu"}]}"#,
            #"{"translations":[{"id":"1","text":"Schließen"},{"id":9223372036854775807,"text":"Öffnen"}]}"#,
        ]
        for retry in retryReplies {
            let (root, project) = try project(
                [
                    "a": TestSupport.manual("Open"),
                    "b": TestSupport.manual("Close"),
                ], config: "locales: [de]\ntranslator: { maxRetries: 2 }\n")
            let calls = CallLog()
            let model = ScriptedChatModel { _, user in
                await calls.append(user)
                return user.contains("Open")
                    ? #"{"translations":[{"id":"1","text":"Öffnen"},{"id":"2","text":"Schließen"},{"id":"2","text":"Zu"}]}"#
                    : retry
            }
            let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
            #expect(report.translated == 1, "\(retry)")
            #expect(report.failed.map(\.key) == ["b"], "\(retry)")
            #expect(report.aborted == nil)
            let written = try catalog(root)
            #expect(written.entry("a")?.localization("de")?.stringUnit?.value == "Öffnen")
            #expect(written.entry("b")?.localization("de") == nil, "\(retry)")
            #expect(try FingerprintStore.load(root: root).fingerprint(catalog: "App/Localizable.xcstrings", key: "b", locale: "de") == nil)
            // One batch request plus two single-item retries.
            #expect(await calls.prompts.count == 3)
        }
    }

    /// End to end: the batch reply is discarded for one bad id, and the single-item retry
    /// answers only an off-numbered id. With one item that answer is used.
    @Test func loneOffNumberedIdOnARetryIsUsed() async throws {
        let (root, project) = try project(
            [
                "a": TestSupport.manual("Open"),
                "b": TestSupport.manual("Close"),
            ], config: "locales: [de]\ntranslator: { maxRetries: 2 }\n")
        let calls = CallLog()
        let model = ScriptedChatModel { _, user in
            await calls.append(user)
            if user.contains("Open"), user.contains("Close") {
                return #"{"translations":[{"id":"1","text":"Öffnen"},{"id":"3","text":"Schließen"}]}"#
            }
            return user.contains("Open") ? #"{"translations":[{"id":"1","text":"Öffnen"}]}"# : #"{"translations":[{"id":"2","text":"Schließen"}]}"#
        }
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
        #expect(report.translated == 2)
        #expect(report.failed.isEmpty)
        let written = try catalog(root)
        #expect(written.entry("a")?.localization("de")?.stringUnit?.value == "Öffnen")
        #expect(written.entry("b")?.localization("de")?.stringUnit == StringUnit(state: "needs_review", value: "Schließen"))
        // One discarded batch request plus one single-item request per item.
        #expect(await calls.prompts.count == 3)
    }

    /// PR #9 review: after a discarded batch, a single-item retry answering an off-numbered
    /// id in one answer source and something else in another (id "1" under "items", or a
    /// top-level answer next to "translations") wrote the off-numbered text. The item must
    /// fail, with nothing written and no fingerprint stamped.
    @Test func offNumberedAnswerNextToAnotherAnswerSourceFailsTheRetry() async throws {
        let retryReplies = [
            #"{"translations":[{"id":"2","text":"Schließen"}],"items":[{"id":"1","text":"Öffnen"}]}"#,
            // Round 3, the reviewer's exact reply: the CLI wrote "Schließen" for "Open".
            #"{"id":"1","text":"Öffnen","translations":[{"id":"2","text":"Schließen"}]}"#,
            #"{"translations":[{"id":"2","text":"Schließen"}],"id":"1","text":"Öffnen"}"#,
            #"{"id":"1","text":"Öffnen","items":[{"id":"2","text":"Schließen"}]}"#,
            #"{"id":"1","text":"Öffnen","translations":[{"id":"2","text":"Schließen"}],"items":[{"id":"2","text":"Schließen"}]}"#,
            #"{"translations":[{"id":"2","text":"Schließen"},"Öffnen"]}"#,
            // Round 4, the reviewer's exact reply: a top-level array sliced down to its object.
            #"["Öffnen",{"id":"2","text":"Schließen"}]"#,
        ]
        for retry in retryReplies {
            let (root, project) = try project(
                [
                    "a": TestSupport.manual("Open"),
                    "b": TestSupport.manual("Close"),
                ], config: "locales: [de]\ntranslator: { maxRetries: 2 }\n")
            let calls = CallLog()
            let model = ScriptedChatModel { _, user in
                await calls.append(user)
                if user.contains("Open"), user.contains("Close") {
                    return #"{"translations":[{"id":"1","text":"Öffnen"},{"id":"3","text":"Schließen"}]}"#
                }
                return user.contains("Close") ? #"{"translations":[{"id":"1","text":"Schließen"}]}"# : retry
            }
            let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
            #expect(report.translated == 1, "\(retry)")
            #expect(report.failed.map(\.key) == ["a"], "\(retry)")
            #expect(report.aborted == nil)
            let written = try catalog(root)
            #expect(written.entry("a")?.localization("de") == nil, "\(retry)")
            #expect(written.entry("b")?.localization("de")?.stringUnit == StringUnit(state: "needs_review", value: "Schließen"))
            let fingerprints = try FingerprintStore.load(root: root)
            #expect(fingerprints.fingerprint(catalog: "App/Localizable.xcstrings", key: "a", locale: "de") == nil, "\(retry)")
            #expect(fingerprints.fingerprint(catalog: "App/Localizable.xcstrings", key: "b", locale: "de") != nil)
            // One discarded batch request, two failed retries for "a", one retry for "b".
            #expect(await calls.prompts.count == 4, "\(retry)")
        }
    }

    @Test func conflictingDuplicateIdsAreNotUsed() {
        let first = TranslationUnit(id: "a", catalog: "c", key: "k", locale: "de", path: [], source: "Open", sourceForms: nil, categories: nil, comment: nil, reason: "missing")
        let second = TranslationUnit(id: "b", catalog: "c", key: "l", locale: "de", path: [], source: "Close", sourceForms: nil, categories: nil, comment: nil, reason: "missing")
        let parsed = TranslationEngine.parseResponse(
            #"{"translations":[{"id":"1","text":"Öffnen"},{"id":"2","text":"Schließen"},{"id":"2","text":"Öffnen"}]}"#, expecting: [first, second])
        #expect(parsed["1"] == .text("Öffnen"))
        #expect(parsed["2"] == nil)
        // Repeating the same answer is harmless.
        #expect(TranslationEngine.parseResponse(#"{"translations":[{"id":"1","text":"Öffnen"},{"id":1,"text":"Öffnen"}]}"#, expecting: [first, second])["1"] == .text("Öffnen"))
        // A single expected item answered twice differently is ambiguous too.
        #expect(TranslationEngine.parseResponse(#"{"translations":[{"id":"1","text":"Öffnen"},{"id":"1","text":"Auf"}]}"#, expecting: [first]).isEmpty)
    }

    /// End to end: a multi-item batch whose reply uses Int.min, Int.max, 0, negative and
    /// duplicate ids. The run must not trap; every item fails and nothing is written.
    @Test func badReplyIdsFailItemsInsteadOfCrashing() async throws {
        let (root, project) = try project(
            [
                "a": TestSupport.manual("Open"),
                "b": TestSupport.manual("Close"),
                "c": [
                    "extractionState": "manual",
                    "localizations": ["en": ["variations": ["plural": ["one": TestSupport.unit("%lld file"), "other": TestSupport.unit("%lld files")]]]],
                ],
            ], config: "locales: [de]\ntranslator: { maxRetries: 0 }\n")
        let model = ScriptedChatModel { _, _ in
            #"{"translations":[{"id":-9223372036854775808,"forms":{"one":"x","other":"y"}},{"id":9223372036854775807,"text":"z"},{"id":0,"text":"Null"},{"id":-1,"text":"Minus"},{"id":"2","text":"Schließen"},{"id":"2","text":"Zu"},{"id":"1","text":"Öffnen"}]}"#
        }
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: model)
        // Ids outside the request make the whole reply untrustworthy: every item fails.
        #expect(report.translated == 0)
        #expect(Set(report.failed.map(\.key)) == ["a", "b", "c"])
        #expect(report.failed.allSatisfy { $0.reason.contains("ids that were not in the request") })
        let written = try catalog(root)
        #expect(written.entry("a")?.localization("de") == nil)
        #expect(written.entry("b")?.localization("de") == nil)
        #expect(written.entry("c")?.localization("de") == nil)
    }

    // MARK: Letterless values

    /// Letterless translations are valid: a local emergency number, an emoji, a symbol,
    /// punctuation and a placeholder-only value. Only a copied "..." is rejected.
    @Test func modelRepliesWithoutLettersAreAccepted() async throws {
        let (root, project) = try project(
            [
                "emergency": TestSupport.manual("Emergency number"),
                "love": TestSupport.manual("Love"),
                "next": TestSupport.manual("Next"),
                "wow": TestSupport.manual("Wow"),
                "name": TestSupport.manual("Name: %@"),
                "count": [
                    "extractionState": "manual",
                    "localizations": ["en": ["variations": ["plural": ["one": TestSupport.unit("%lld item"), "other": TestSupport.unit("%lld items")]]]],
                ],
            ], config: "locales: [de]\n")
        let answers = ["Emergency number": "110", "Love": "❤️", "Next": "→", "Wow": "!", "Name: ⟦1⟧": "⟦1⟧"]
        let translator = EchoTranslator(
            transform: { _, text in answers[text] ?? "?" },
            formsTransform: { _, categories, _ in
                Dictionary(uniqueKeysWithValues: categories.map { ($0, "⟦1⟧ ✓") })
            })
        let report = try await TranslationEngine(project: project).run(TranslateOptions(), model: translator.model())
        #expect(report.failed.isEmpty, "\(report.failed)")
        #expect(report.translated == 6)
        let written = try catalog(root)
        #expect(written.entry("emergency")?.localization("de")?.stringUnit?.value == "110")
        #expect(written.entry("love")?.localization("de")?.stringUnit?.value == "❤️")
        #expect(written.entry("next")?.localization("de")?.stringUnit?.value == "→")
        #expect(written.entry("wow")?.localization("de")?.stringUnit?.value == "!")
        #expect(written.entry("name")?.localization("de")?.stringUnit?.value == "%@")
        let forms = written.entry("count")?.localization("de")?.leaves.map(\.unit.value)
        #expect(forms == ["%lld ✓", "%lld ✓"])
    }

    @Test func copiedEllipsisExampleIsRejectedForModelReplies() async throws {
        let (root, project) = try project(
            [
                "greet": TestSupport.manual("Welcome back"),
                "count": [
                    "extractionState": "manual",
                    "localizations": ["en": ["variations": ["plural": ["one": TestSupport.unit("%lld item"), "other": TestSupport.unit("%lld items")]]]],
                ],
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
        let loading = TranslationUnit(
            id: "1", catalog: "c", key: "k", locale: "de", path: [], source: "Loading", sourceForms: nil, categories: nil, comment: nil, reason: "missing")
        #expect(TranslationEngine.copiedReplyExample(.text(" ... "), for: loading) != nil)
        #expect(TranslationEngine.copiedReplyExample(.text("Laden …"), for: loading) == nil)
    }

    /// `set-translation` and MCP `l10n_set_translations` share `applyProvided`: no model-output
    /// heuristics, so letterless values (and letterless sources) are accepted.
    @Test func providedLetterlessValuesAreAccepted() async throws {
        let (root, project) = try project(
            [
                "emergency": TestSupport.manual("Emergency number"),
                "love": TestSupport.manual("Love"),
                "name": TestSupport.manual("Name: %@"),
                "loading": TestSupport.manual("Loading"),
                "badge": TestSupport.manual("%lld"),
                "bullet": TestSupport.manual("•"),
                "count": [
                    "extractionState": "manual",
                    "localizations": ["en": ["variations": ["plural": ["one": TestSupport.unit("%lld item"), "other": TestSupport.unit("%lld items")]]]],
                ],
            ], config: "locales: [de]\n")
        let report = try TranslationEngine(project: project).applyProvided([
            ProvidedTranslation(key: "emergency", locale: "de", value: "110"),
            ProvidedTranslation(key: "love", locale: "de", value: "❤️"),
            ProvidedTranslation(key: "name", locale: "de", value: "%@"),
            ProvidedTranslation(key: "loading", locale: "de", value: "..."),
            ProvidedTranslation(key: "badge", locale: "de", value: "%lld"),
            ProvidedTranslation(key: "bullet", locale: "de", value: "·"),
            ProvidedTranslation(key: "count", locale: "de", forms: ["one": "%lld ✓", "other": "%lld ✓"]),
        ])
        #expect(report.failed.isEmpty, "\(report.failed)")
        #expect(report.translated == 7)
        let written = try catalog(root)
        #expect(written.entry("emergency")?.localization("de")?.stringUnit?.value == "110")
        #expect(written.entry("name")?.localization("de")?.stringUnit?.value == "%@")
        #expect(written.entry("loading")?.localization("de")?.stringUnit?.value == "...")
        #expect(written.entry("badge")?.localization("de")?.stringUnit?.value == "%lld")
        #expect(written.entry("bullet")?.localization("de")?.stringUnit?.value == "·")
        #expect(written.entry("count")?.localization("de")?.leaves.map(\.unit.value) == ["%lld ✓", "%lld ✓"])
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
            ], config: "locales: [de]\n")
        let engine = TranslationEngine(project: project)
        func reason(_ key: String, _ value: String) throws -> String? {
            try engine.applyProvided([ProvidedTranslation(key: key, locale: "de", value: value)]).failed.first?.reason
        }
        let refused: [(String, String, String)] = [
            ("files.shared", "%@ hat %@ Dateien geteilt", "argument 2 is object but the source uses integer"),
            ("files.shared", "%2$@ Dateien von %1$lld", "argument 1 is integer but the source uses object"),
            ("files.shared", "%2$lld Dateien von %@", "mixes positional"),
            ("note", "Hinweis", "missing argument 1"),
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
            ], config: "locales: [de]\n")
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
        let plural: [String: Any] = [
            "extractionState": "manual",
            "localizations": ["en": ["variations": ["plural": ["one": TestSupport.unit("%1$lld file"), "other": TestSupport.unit("%1$lld files")]]]],
        ]
        var legacy = plural
        legacy["localizations"] = [
            "en": ["variations": ["plural": ["one": TestSupport.unit("%1$lld file"), "other": TestSupport.unit("%1$lld files")]]],
            "de": ["variations": ["plural": ["few": TestSupport.unit("%1$lld Dateien (alt)")]]],
        ]
        let (root, project) = try project(["files": plural, "legacy": legacy], config: "locales: [de]\n")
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

    /// Two targets that share `color.name.blue`, plus a second iOS key and a French
    /// translation, so the catalog, key and locale selectors can be told apart.
    func twoCatalogProject() throws -> (URL, Project) {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [de, fr]\n",
            "iOS/Localizable.xcstrings": TestSupport.catalogJSON([
                "color.name.blue": TestSupport.manual("Blue", translations: ["de": TestSupport.unit("Blau"), "fr": TestSupport.unit("Bleu")]),
                "color.name.red": TestSupport.manual("Red", translations: ["de": TestSupport.unit("Rot")]),
            ]),
            "Mac/Localizable.xcstrings": TestSupport.catalogJSON([
                "color.name.blue": TestSupport.manual("Blue", translations: ["de": TestSupport.unit("Blau")])
            ]),
        ])
        return (root, try Project.discover(root: root))
    }

    /// Rewrites the English source of `values`, leaving every translation as written.
    func editSource(_ root: URL, _ path: String, _ values: [String: String]) throws {
        let url = root.appendingPathComponent(path)
        var catalog = try StringCatalog.load(url)
        for (key, value) in values {
            var entry = catalog.entry(key)!
            entry.setLocalization("en", LocalizationNode(unit: StringUnit(state: "translated", value: value)))
            catalog.setEntry(key, entry)
        }
        try catalog.write()
    }

    func bytes(_ root: URL, _ path: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent(path))
    }

    /// `catalog|key|locale` for every fingerprint that differs between two stores.
    func changedFingerprints(_ before: FingerprintStore, _ after: FingerprintStore) -> [String] {
        var changed: [String] = []
        for catalog in Set(before.entries.keys).union(after.entries.keys) {
            let keys = Set(before.entries[catalog].map { Array($0.keys) } ?? []).union(after.entries[catalog].map { Array($0.keys) } ?? [])
            for key in keys {
                let locales = Set(before.entries[catalog]?[key].map { Array($0.keys) } ?? []).union(after.entries[catalog]?[key].map { Array($0.keys) } ?? [])
                for locale in locales where before.entries[catalog]?[key]?[locale] != after.entries[catalog]?[key]?[locale] {
                    changed.append("\(catalog)|\(key.string)|\(locale)")
                }
            }
        }
        return changed.sorted()
    }

    /// L10N103 findings as `file|key|locales`, order-independent.
    func staleFindings(_ project: Project) throws -> Set<String> {
        let report = try Linter(project: project).run(LintOptions(rules: ["L10N103"], code: false))
        return Set(report.diagnostics.map { "\($0.file)|\($0.key ?? "")|\(($0.locales ?? []).joined(separator: ","))" })
    }

    /// Asserts `accept` refuses `catalog` with an `invalidArgument` message that names the selector
    /// and `contains`, and that the refusal leaves `fingerprints.json` byte-identical.
    private func expectRejected(_ catalog: String, contains: String, engine: TranslationEngine, root: URL) throws {
        // Compare the raw file: re-encoding through FingerprintStore could hide a rewrite.
        let before = try Data(contentsOf: FingerprintStore.path(root: root))
        var message: String?
        do {
            _ = try engine.accept(keys: ["color.name.blue"], locales: ["de"], catalog: catalog)
            Issue.record("\(catalog) was accepted")
        } catch let error as L10nError {
            if case .invalidArgument(let text) = error {
                message = text
            } else {
                Issue.record("\(catalog): unexpected \(error)")
            }
        } catch {
            Issue.record("\(catalog): unexpected \(error)")
        }
        #expect(message?.contains(catalog) == true, "\(message ?? "no message")")
        #expect(message?.contains(contains) == true, "\(message ?? "no message")")
        #expect(try Data(contentsOf: FingerprintStore.path(root: root)) == before, "\(catalog) rewrote fingerprints.json")
    }

    @Test func scopedAcceptUpdatesOnlyTheSelectedCatalog() throws {
        let (root, project) = try twoCatalogProject()
        #expect(try TranslationEngine(project: project).accept(keys: nil, locales: nil) == 4)

        try editSource(root, "iOS/Localizable.xcstrings", ["color.name.blue": "Deep Blue", "color.name.red": "Crimson"])
        try editSource(root, "Mac/Localizable.xcstrings", ["color.name.blue": "Deep Blue"])

        // Both targets share the German key; iOS also has a French translation and a second key.
        #expect(
            try staleFindings(project) == [
                "iOS/Localizable.xcstrings|color.name.blue|de,fr",
                "iOS/Localizable.xcstrings|color.name.red|de",
                "Mac/Localizable.xcstrings|color.name.blue|de",
            ])

        let before = try FingerprintStore.load(root: root)
        let iosBytes = try bytes(root, "iOS/Localizable.xcstrings")
        let macBytes = try bytes(root, "Mac/Localizable.xcstrings")

        #expect(try TranslationEngine(project: project).accept(keys: ["color.name.blue"], locales: ["de"], catalog: "iOS/Localizable.xcstrings") == 1)

        let after = try FingerprintStore.load(root: root)
        #expect(changedFingerprints(before, after) == ["iOS/Localizable.xcstrings|color.name.blue|de"])
        let ios = try StringCatalog.load(root.appendingPathComponent("iOS/Localizable.xcstrings"))
        let source = ios.entry("color.name.blue")!.sourceNode(key: "color.name.blue", sourceLanguage: ios.sourceLanguage)
        #expect(after.fingerprint(catalog: "iOS/Localizable.xcstrings", key: "color.name.blue", locale: "de") == FingerprintStore.sourceFingerprint(source))

        // Only the reviewed tuple is cleared: the Mac target, the French translation and the
        // second iOS key still need review.
        #expect(
            try staleFindings(try Project.discover(root: root)) == [
                "iOS/Localizable.xcstrings|color.name.blue|fr",
                "iOS/Localizable.xcstrings|color.name.red|de",
                "Mac/Localizable.xcstrings|color.name.blue|de",
            ])

        // Acceptance records review against the source; Xcode keeps owning the catalogs.
        #expect(try bytes(root, "iOS/Localizable.xcstrings") == iosBytes)
        #expect(try bytes(root, "Mac/Localizable.xcstrings") == macBytes)
    }

    @Test func scopedAcceptIsIdempotentAndEmptyMatchesUpdateNothing() throws {
        let (root, project) = try twoCatalogProject()
        _ = try TranslationEngine(project: project).accept(keys: nil, locales: nil)
        try editSource(root, "iOS/Localizable.xcstrings", ["color.name.blue": "Deep Blue"])
        try editSource(root, "Mac/Localizable.xcstrings", ["color.name.blue": "Deep Blue"])

        let engine = TranslationEngine(project: try Project.discover(root: root))
        #expect(try engine.accept(keys: ["color.name.blue"], locales: ["de"], catalog: "iOS/Localizable.xcstrings") == 1)
        let settled = try FingerprintStore.load(root: root).serialized()
        let iosBytes = try bytes(root, "iOS/Localizable.xcstrings")
        let macBytes = try bytes(root, "Mac/Localizable.xcstrings")

        #expect(try engine.accept(keys: ["color.name.blue"], locales: ["de"], catalog: "iOS/Localizable.xcstrings") == 0)
        #expect(try FingerprintStore.load(root: root).serialized() == settled)
        #expect(try bytes(root, "iOS/Localizable.xcstrings") == iosBytes)
        #expect(try bytes(root, "Mac/Localizable.xcstrings") == macBytes)

        // A valid catalog with no matching key or locale is a successful no-op.
        #expect(try engine.accept(keys: ["color.name.green"], locales: ["de"], catalog: "iOS/Localizable.xcstrings") == 0)
        #expect(try engine.accept(keys: ["color.name.blue"], locales: ["ja"], catalog: "iOS/Localizable.xcstrings") == 0)
        #expect(try FingerprintStore.load(root: root).serialized() == settled)
    }

    @Test func scopedAcceptRejectsPathsThatAreNotDiscoveredCatalogs() throws {
        let (root, project) = try twoCatalogProject()
        _ = try TranslationEngine(project: project).accept(keys: nil, locales: nil)
        try editSource(root, "iOS/Localizable.xcstrings", ["color.name.blue": "Deep Blue"])
        try editSource(root, "Mac/Localizable.xcstrings", ["color.name.blue": "Deep Blue"])

        // A catalog outside the project, reachable through a symlink inside it.
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("l10n-agent-outside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let outsideCatalog = outside.appendingPathComponent("Outside.xcstrings")
        try bytes(root, "iOS/Localizable.xcstrings").write(to: outsideCatalog)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Linked.xcstrings"), withDestinationURL: outsideCatalog)

        let fingerprintBytes = try Data(contentsOf: FingerprintStore.path(root: root))
        let iosBytes = try bytes(root, "iOS/Localizable.xcstrings")
        let macBytes = try bytes(root, "Mac/Localizable.xcstrings")
        let engine = TranslationEngine(project: try Project.discover(root: root))

        // Only nested files share this basename, so the filename is not a full relative path.
        try expectRejected("Localizable.xcstrings", contains: "discovered", engine: engine, root: root)
        try expectRejected("Missing.xcstrings", contains: "discovered", engine: engine, root: root)
        // The selector is checked before it is normalized, so neither a `..` component nor an
        // absolute path can name a discovered catalog by a spelling the project does not use.
        try expectRejected("../Outside.xcstrings", contains: "project-relative", engine: engine, root: root)
        try expectRejected("iOS/../Mac/Localizable.xcstrings", contains: "project-relative", engine: engine, root: root)
        try expectRejected(root.appendingPathComponent("Mac/Localizable.xcstrings").path, contains: "project-relative", engine: engine, root: root)
        try expectRejected("Linked.xcstrings", contains: "outside the project root", engine: engine, root: root)

        #expect(try Data(contentsOf: FingerprintStore.path(root: root)) == fingerprintBytes)
        #expect(try bytes(root, "iOS/Localizable.xcstrings") == iosBytes)
        #expect(try bytes(root, "Mac/Localizable.xcstrings") == macBytes)
    }

    /// `String` comparisons work on grapheme clusters, so a combining mark can hide a `/` or a
    /// `..` component from `hasPrefix`/`split` while the path still standardizes to a
    /// discovered catalog. The guard reads UTF-8 bytes instead.
    @Test func scopedAcceptRejectsParentComponentsHiddenByCombiningMarks() throws {
        let (root, project) = try twoCatalogProject()
        _ = try TranslationEngine(project: project).accept(keys: nil, locales: nil)
        try editSource(root, "iOS/Localizable.xcstrings", ["color.name.blue": "Deep Blue"])
        try editSource(root, "Mac/Localizable.xcstrings", ["color.name.blue": "Deep Blue"])

        // U+0600 is a prepend character: it joins the following `/` into one grapheme cluster,
        // so a `Character` split sees `iOS\u{0600}/..` and misses the `..` component, while
        // standardization is lexical and still resolves the path to the Mac catalog.
        let hiddenParent = "iOS\u{0600}/../Mac/Localizable.xcstrings"
        #expect(hiddenParent.split(separator: "/").map(String.init) == ["iOS\u{0600}/..", "Mac", "Localizable.xcstrings"])
        // A combining mark after the leading `/` hides the slash from `hasPrefix("/")`.
        let hiddenSlash = "/\u{0301}tmp/Localizable.xcstrings"
        #expect(!hiddenSlash.hasPrefix("/"))

        let engine = TranslationEngine(project: project)
        for catalog in [hiddenParent, hiddenSlash] {
            try expectRejected(catalog, contains: "project-relative", engine: engine, root: root)
        }

        // Nothing was acknowledged: both catalogs still report their stale translations.
        #expect(
            try staleFindings(project) == [
                "iOS/Localizable.xcstrings|color.name.blue|de,fr",
                "Mac/Localizable.xcstrings|color.name.blue|de",
            ])
    }

    @Test func scopedAcceptAddressesARootLevelCatalogByFilename() throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [de]\n",
            "Localizable.xcstrings": TestSupport.catalogJSON([
                "color.name.blue": TestSupport.manual("Blue", translations: ["de": TestSupport.unit("Blau")])
            ]),
            "iOS/Localizable.xcstrings": TestSupport.catalogJSON([
                "color.name.blue": TestSupport.manual("Blue", translations: ["de": TestSupport.unit("Blau")])
            ]),
        ])
        #expect(try TranslationEngine(project: try Project.discover(root: root)).accept(keys: nil, locales: nil) == 2)
        try editSource(root, "Localizable.xcstrings", ["color.name.blue": "Deep Blue"])
        try editSource(root, "iOS/Localizable.xcstrings", ["color.name.blue": "Deep Blue"])

        let project = try Project.discover(root: root)
        #expect(try TranslationEngine(project: project).accept(keys: ["color.name.blue"], locales: ["de"], catalog: "Localizable.xcstrings") == 1)
        #expect(try staleFindings(project) == ["iOS/Localizable.xcstrings|color.name.blue|de"])
    }

    @Test func unscopedAcceptAndInitStayProjectWide() async throws {
        let (root, project) = try twoCatalogProject()
        _ = try TranslationEngine(project: project).accept(keys: nil, locales: nil)
        try editSource(root, "iOS/Localizable.xcstrings", ["color.name.blue": "Deep Blue", "color.name.red": "Crimson"])
        try editSource(root, "Mac/Localizable.xcstrings", ["color.name.blue": "Deep Blue"])

        // Key and locale filters still span every catalog when no scope is given.
        #expect(try TranslationEngine(project: try Project.discover(root: root)).accept(keys: ["color.name.blue"], locales: ["de"]) == 2)
        #expect(
            try staleFindings(try Project.discover(root: root)) == [
                "iOS/Localizable.xcstrings|color.name.blue|fr",
                "iOS/Localizable.xcstrings|color.name.red|de",
            ])

        // No filters at all: every matching catalog is updated.
        #expect(try TranslationEngine(project: try Project.discover(root: root)).accept(keys: nil, locales: nil) == 2)
        #expect(try staleFindings(try Project.discover(root: root)).isEmpty)

        // init seeds every catalog when no scope is given.
        let (initRoot, _) = try twoCatalogProject()
        let iosStart = try bytes(initRoot, "iOS/Localizable.xcstrings")
        let macStart = try bytes(initRoot, "Mac/Localizable.xcstrings")
        let result = try await InitCommand.run(root: initRoot)
        #expect(result.baselined == 4)
        let store = try FingerprintStore.load(root: initRoot)
        #expect(store.entries["iOS/Localizable.xcstrings"]?.count == 2)
        #expect(store.entries["Mac/Localizable.xcstrings"]?.count == 1)
        #expect(store.fingerprint(catalog: "iOS/Localizable.xcstrings", key: "color.name.blue", locale: "fr") != nil)
        #expect(try bytes(initRoot, "iOS/Localizable.xcstrings") == iosStart)
        #expect(try bytes(initRoot, "Mac/Localizable.xcstrings") == macStart)
    }
}

actor Counter {
    var value = 0
    func next() -> Int {
        value += 1
        return value
    }
}
