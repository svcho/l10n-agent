import Foundation
import Testing

@testable import L10nCore

@Suite("Linter")
struct LinterTests {
    @Test func ruleConfigurationAndSuppression() throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "rules: { L10N001: error, missing-comment: off }\nsemanticKeys: false\nlocales: [de]\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON(["Hello": [:]]),
            "App/View.swift": """
            import UIKit
            func a() {
                label.text = "Shown text"
                // l10n-agent:ignore L10N001
                label.text = "Ignored text"
                label.text = "Also ignored" // l10n-agent:ignore
                label.title = "Other rule only" // l10n-agent:ignore L10N003
                Text("Key text")
            }
            """,
        ])
        let report = try Linter(project: try Project.discover(root: root)).run()
        let code = report.diagnostics.filter { $0.file.hasSuffix(".swift") }
        #expect(code.map(\.message).contains { $0.contains("Shown text") })
        #expect(code.map(\.message).contains { $0.contains("Other rule only") })
        #expect(!code.map(\.message).contains { $0.contains("Ignored text") || $0.contains("Also ignored") })
        #expect(!code.contains { $0.rule == Rules.textAsKey.id }, "semanticKeys: false disables L10N002")
        #expect(code.allSatisfy { $0.severity == .error })
        #expect(!report.diagnostics.contains { $0.rule == Rules.missingComment.id })
        #expect(report.diagnostics.first { $0.rule == Rules.missingTranslation.id }?.locales == ["de"])
    }

    @Test func ruleSelectionsThatNameNoRuleAreRefused() throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [de]\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON(["home.title": TestSupport.manual("Home")]),
            "App/View.swift": "import UIKit\nfunc a() { label.text = \"Shown text\" }\n",
        ])
        let project = try Project.discover(root: root)
        func lint(_ rules: Set<String>) throws -> [String] { try Linter(project: project).run(LintOptions(rules: rules)).diagnostics.map(\.rule).sorted() }
        func planned(_ rules: Set<String>) throws -> [String] { try Fixer(project: project).plan(rules: rules).items.map(\.rule) }

        // An unknown name next to a valid one is refused too: a gate must not check less than it was told to.
        for (rules, unknown) in [(["L10N0101"], "\"L10N0101\""), (["l10n001"], "\"l10n001\""), (["L10N101", "stale", "gone"], "\"gone\", \"stale\""), (["L10N001", ""], "\"\"")]
            as [(Set<String>, String)]
        {
            let expected = L10nError.invalidArgument("Unknown rule(s): \(unknown). `l10n-agent rules` lists the rule IDs and names.")
            #expect(throws: expected) { try lint(rules) }
            #expect(throws: expected) { try planned(rules) }
        }
        let empty = L10nError.invalidArgument("The rule selection is empty; name at least one rule, or leave it out for the default.")
        #expect(throws: empty) { try lint([]) }
        #expect(throws: empty) { try planned([]) }
        #expect(throws: empty) { try lint([""]) }

        #expect(try lint(["L10N101", "unlocalized-string"]) == ["L10N001", "L10N101"])
        #expect(try planned(["unlocalized-string"]) == ["L10N001"])
        // `fix` can be given the rules of a `lint` run, but not only ones it cannot fix.
        #expect(try planned(["L10N001", "L10N101"]) == ["L10N001"])
        #expect(
            throws: L10nError.invalidArgument("`fix` cannot fix L10N004, missing-translation; it handles L10N001, L10N002, L10N003, L10N006.")
        ) { try planned(["L10N004", "missing-translation"]) }
    }

    @Test func ruleNamesMayBeSeparatedByCommasOrSpaces() {
        #expect(Rules.names(in: ["L10N001,L10N101", "glossary, L10N004 L10N006", "L10N002,"]) == ["L10N001", "L10N101", "glossary", "L10N004", "L10N006", "L10N002"])
        #expect(Rules.names(in: ["L10N001", ",", "L10N002"]) == ["L10N001", "L10N002"])
        #expect(Rules.names(in: [" , "]).isEmpty)
        // `--rules L10N001 "$UNSET"` must not check less than it was told to.
        #expect(Rules.names(in: ["L10N001", " "]) == ["L10N001", ""])
    }

    @Test func doctorNamesRuleSettingsWithoutEffect() throws {
        let typo = try TestSupport.project([:], config: "rules: { L10N0101: error, glosary: off, L10N105: off, unused-key: warning }\n")
        #expect(DoctorCommand.ruleSettingsDetail(typo)?.contains("\"L10N0101\", \"glosary\"") == true)
        #expect(DoctorCommand.ruleSettingsDetail(try TestSupport.project([:], config: "rules: { L10N105: off, unused-key: warning }\n")) == nil)
    }

    @Test func staleTranslationsFromFingerprints() throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [de]\n",
            "Localizable.xcstrings": TestSupport.catalogJSON([
                "home.title": TestSupport.manual("Home", translations: ["de": TestSupport.unit("Start")])
            ]),
        ])
        var project = try Project.discover(root: root)
        #expect(try TranslationEngine(project: project).accept(keys: nil, locales: nil) == 1)
        #expect(try Linter(project: project).run().diagnostics.allSatisfy { $0.rule != Rules.staleTranslation.id })

        // Edit the source text: the German translation is now stale.
        var catalog = try StringCatalog.load(root.appendingPathComponent("Localizable.xcstrings"))
        var entry = catalog.entry("home.title")!
        entry.setLocalization("en", LocalizationNode(unit: StringUnit(state: "translated", value: "Home screen")))
        catalog.setEntry("home.title", entry)
        try catalog.write()
        project = try Project.discover(root: root)
        let stale = try Linter(project: project).run().diagnostics.filter { $0.rule == Rules.staleTranslation.id }
        #expect(stale.map(\.locales) == [["de"]])

        // Editing only the comment does not make translations stale.
        _ = try TranslationEngine(project: project).accept(keys: nil, locales: nil)
        entry = try StringCatalog.load(root.appendingPathComponent("Localizable.xcstrings")).entry("home.title")!
        entry.comment = "Changed comment"
        catalog = try StringCatalog.load(root.appendingPathComponent("Localizable.xcstrings"))
        catalog.setEntry("home.title", entry)
        try catalog.write()
        #expect(try Linter(project: try Project.discover(root: root)).run().diagnostics.allSatisfy { $0.rule != Rules.staleTranslation.id })
    }

    /// A config that lists a locale twice trapped `status` on a duplicate dictionary key and
    /// doubled the locales in `lint` and `doctor`. It counts once, in first-occurrence order.
    @Test func repeatedConfiguredLocalesCountOnce() throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [ja, en, de, ja, de]\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON(["home.title": TestSupport.manual("Home")]),
        ])
        let project = try Project.discover(root: root)
        #expect(project.targetLocales(catalogs: try project.loadCatalogs()) == ["ja", "de"])

        let status = try StatusCommand.run(project: project)
        #expect(status.targetLocales == ["ja", "de"])
        #expect(status.catalogs.map { $0.locales.map(\.locale) } == [["ja", "de"]])

        let missing = try Linter(project: project).run().diagnostics.filter { $0.rule == Rules.missingTranslation.id }
        #expect(missing.map(\.locales) == [["ja", "de"]])
        #expect(missing.first?.message == "Key \"home.title\" is missing translations for ja, de")
    }

    @Test func configRejectsUnknownKeys() throws {
        let root = try TestSupport.makeProject([".l10n-agent.yml": "locale: [de]\n"])
        #expect(throws: L10nError.self) { try Project.discover(root: root) }
    }

    @Test func keyPolicy() {
        let policy = KeyPolicy(style: .dottedCamel, scopes: ["settings", "common"])
        #expect(policy.violations(for: "settings.darkMode.toggle").isEmpty)
        #expect(!policy.violations(for: "settings.dark_mode").isEmpty)
        #expect(!policy.violations(for: "profile.title").isEmpty)
        #expect(!policy.violations(for: "settings").isEmpty)
        #expect(!policy.violations(for: "settings.a.b.c.d").isEmpty)
        #expect(!KeyPolicy(style: .dottedLower).violations(for: "a.darkMode").isEmpty)
        #expect(KeyPolicy(style: .dottedSnake).violations(for: "a.dark_mode").isEmpty)
    }

    @Test func incompleteLocalizationsStillCheckPopulatedLeaves() throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": """
            locales: [de, pl]
            glossary:
              Account:
                de: Konto
            """,
            "Localizable.xcstrings": TestSupport.catalogJSON([
                "inbox.items": [
                    "localizations": [
                        "en": ["variations": ["plural": ["one": TestSupport.unit("%lld item"), "other": TestSupport.unit("%lld items")]]],
                        "pl": [
                            "variations": [
                                "plural": [
                                    "one": TestSupport.unit("%@ element"),
                                    "few": TestSupport.unit("", state: "new"),
                                    "other": TestSupport.unit(#"{"text":"%lld elementy"}"#, state: "needs_review"),
                                ]
                            ]
                        ],
                    ]
                ],
                "account.notice": [
                    "localizations": [
                        "en": ["variations": ["device": ["iphone": TestSupport.unit("Open Account on iPhone"), "mac": TestSupport.unit("Open Account on Mac")]]],
                        "de": ["variations": ["device": ["iphone": TestSupport.unit("Open Account on iPhone")]]],
                    ]
                ],
                "shared.files": [
                    "localizations": [
                        "en": TestSupport.counted("%1$@ shared %2$#@COUNT@", forms: ["one": "%arg file", "other": "%arg files"]),
                        "de": TestSupport.counted("%1$@ hat %2$#@COUNT@ geteilt", index: 1, format: "d", forms: ["one": "%arg Datei"]),
                    ]
                ],
                "empty.only": TestSupport.manual(
                    "Open Account %lld",
                    translations: [
                        "de": TestSupport.unit("", state: "new")
                    ]),
            ]),
        ])

        // Record stale fingerprints for account.notice (partially translated) and empty.only (no populated leaves).
        var store = try FingerprintStore.load(root: root)
        store.set(catalog: "Localizable.xcstrings", key: "account.notice", locale: "de", fingerprint: "old-fingerprint")
        store.set(catalog: "Localizable.xcstrings", key: "empty.only", locale: "de", fingerprint: "old-fingerprint")
        try store.save()

        let project = try Project.discover(root: root)
        let report = try Linter(project: project).run()
        func findings(_ rule: RuleInfo, key: String) -> [Diagnostic] {
            report.diagnostics.filter { $0.rule == rule.id && $0.key == key }
        }

        // Plural key missing few/many still reports L10N101, L10N104 (on one), L10N113 (on other), and L10N102.
        #expect(findings(Rules.missingTranslation, key: "inbox.items").first?.locales?.contains("pl") == true)
        let plFormat = findings(Rules.formatMismatch, key: "inbox.items")
        #expect(plFormat.count == 1 && plFormat.first?.locales == ["pl"] && plFormat.first?.message.contains("plural.one") == true)
        let plWrapped = findings(Rules.malformedTranslation, key: "inbox.items")
        #expect(plWrapped.count == 1 && plWrapped.first?.locales == ["pl"] && plWrapped.first?.message.contains("plural.other") == true)
        #expect(findings(Rules.needsReview, key: "inbox.items").first?.locales == ["pl"])

        // Device key missing mac still checks populated iphone for glossary, untranslated copy, and staleness.
        #expect(findings(Rules.missingTranslation, key: "account.notice").first?.locales?.contains("de") == true)
        #expect(findings(Rules.glossary, key: "account.notice").map(\.locales) == [["de"]])
        #expect(findings(Rules.untranslatedCopy, key: "account.notice").map(\.locales) == [["de"]])
        #expect(findings(Rules.staleTranslation, key: "account.notice").map(\.locales) == [["de"]])

        // Incomplete substitution still reports substitution argNum/formatSpecifier mismatch.
        #expect(findings(Rules.missingTranslation, key: "shared.files").first?.locales?.contains("de") == true)
        #expect(findings(Rules.formatMismatch, key: "shared.files").count == 1)
        #expect(findings(Rules.formatMismatch, key: "shared.files").first?.message.contains("%#@COUNT@") == true)

        // Empty/new-only localization reports only L10N101 (no spurious format/glossary/stale/review findings).
        #expect(findings(Rules.missingTranslation, key: "empty.only").first?.locales?.contains("de") == true)
        #expect(findings(Rules.formatMismatch, key: "empty.only").isEmpty)
        #expect(findings(Rules.glossary, key: "empty.only").isEmpty)
        #expect(findings(Rules.staleTranslation, key: "empty.only").isEmpty)
        #expect(findings(Rules.needsReview, key: "empty.only").isEmpty)
        #expect(findings(Rules.malformedTranslation, key: "empty.only").isEmpty)
        #expect(findings(Rules.untranslatedCopy, key: "empty.only").isEmpty)

        // Filtering to L10N104 / failing on errors catches format mismatches on incomplete localizations.
        let errorsOnly = try Linter(project: project).run(LintOptions(rules: ["L10N104"]))
        #expect(errorsOnly.summary.errors == 2)
        #expect(errorsOnly.exitCode(failOn: .error) == 1)
    }

    /// `lint --files` and `fix --files` refuse every nonexistent path, naming each one,
    /// even next to valid ones. Paths that exist but select no scannable Swift file
    /// (excluded files, non-Swift files, empty folders) are allowed and counted as
    /// skipped. Relative, `./`, absolute and folder paths all work.
    @Test func fileSelectionValidatesPaths() throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [de]\nexclude: [\"App/Helper.swift\"]\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON(["home.title": TestSupport.manual("Home")]),
            "App/View.swift": "import UIKit\nfunc a() { label.text = \"Shown text\" }\n",
            "App/Helper.swift": "import UIKit\nfunc b() { label.text = \"More text\" }\n",
            "App/notes.txt": "not swift\n",
            "Resources/logo.png": "fake png\n",
            "EmptyFolder/.gitkeep": "",
            "Suite.swift": "import XCTest",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try Project.discover(root: root)
        let linter = Linter(project: project)

        #expect(try project.selectSwiftFiles(["Suite.swift"]).skippedPaths(in: project) == ["Suite.swift"])
        #expect(try project.selectSwiftFiles(["."]).files.count == 2)

        // Nonexistent paths are refused, naming each one, even next to valid ones.
        #expect(
            throws: L10nError.invalidArgument("Path(s) not found: \"App/Missing.swift\"")
        ) { try project.selectSwiftFiles(["App/Missing.swift"]) }
        #expect(
            throws: L10nError.invalidArgument("Path(s) not found: \"Nope.swift\", \"AlsoMissing.swift\"")
        ) { try project.selectSwiftFiles(["App/View.swift", "Nope.swift", "AlsoMissing.swift"]) }

        // A path outside the project root is refused too.
        #expect(throws: L10nError.self) { try project.selectSwiftFiles(["../../etc/passwd"]) }

        // Valid paths work: relative, ./, absolute, and folder forms.
        let relative = try project.selectSwiftFiles(["App/View.swift"])
        #expect(relative.files.map { project.relativePath($0) } == ["App/View.swift"])
        #expect(try relative.skippedPaths(in: project).isEmpty)

        let dotSlash = try project.selectSwiftFiles(["./App/View.swift"])
        #expect(dotSlash.files.map { project.relativePath($0) } == ["App/View.swift"])

        let absolute = try project.selectSwiftFiles([root.appendingPathComponent("App/View.swift").path])
        #expect(absolute.files.map { project.relativePath($0) } == ["App/View.swift"])

        let folder = try project.selectSwiftFiles(["App"])
        #expect(folder.files.map { project.relativePath($0) } == ["App/View.swift"])

        // Existing paths that select no scannable Swift file are skipped, not refused:
        // a non-Swift file, a folder with only non-Swift files, an empty folder, and
        // a Swift file excluded by the config.
        let mixed = try project.selectSwiftFiles(["App/View.swift", "App/notes.txt", "Resources", "EmptyFolder", "App/Helper.swift"])
        #expect(mixed.files.map { project.relativePath($0) } == ["App/View.swift"])
        #expect(Set(try mixed.skippedPaths(in: project)) == ["App/notes.txt", "Resources", "EmptyFolder", "App/Helper.swift"])

        // Running lint with a nonexistent path throws before producing a report.
        #expect(throws: L10nError.self) {
            try linter.run(LintOptions(files: ["App/Missing.swift"]))
        }

        // Running lint with skipped paths succeeds and scans only the valid files.
        let report = try linter.run(LintOptions(files: ["App/View.swift", "App/notes.txt", "EmptyFolder"]))
        #expect(report.summary.swiftFiles == 1)
        let codeDiagnostics = report.diagnostics.filter { $0.file.hasSuffix(".swift") }
        #expect(codeDiagnostics.allSatisfy { $0.file == "App/View.swift" })
    }
}
