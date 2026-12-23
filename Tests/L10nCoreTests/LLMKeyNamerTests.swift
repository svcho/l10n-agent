import Foundation
import Testing

@testable import L10nCore

@Suite("LLMKeyNamer")
struct LLMKeyNamerTests {
    @Test func preservesDoNotTranslateAndSkippedItems() async throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "codeStyle: symbols\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON([:]),
            "App/ContentView.swift": """
            import SwiftUI
            struct ContentView: View {
                let count: Int
                let title: LocalizedStringKey = "Raw"
                var body: some View {
                    VStack {
                        Text("Save changes")
                        Text("\\(count)")
                    }
                }
            }
            """,
        ])
        let project = try Project.discover(root: root)
        let fixer = Fixer(project: project)
        let plan = try fixer.plan()

        let ready = try #require(plan.items.first { $0.sourceValue == "Save changes" })
        let doNotTranslate = try #require(plan.items.first { $0.doNotTranslate == true })
        let skipped = try #require(plan.items.first { $0.status == .skipped })

        let calls = CallLog()
        let model = ScriptedChatModel(name: "stub") { _, user in
            await calls.append(user)
            return """
                {"keys":[
                    {"id":"\(ready.id)","key":"content.saveAction.label","comment":"Save action label."},
                    {"id":"\(doNotTranslate.id)","key":"content.shouldNotRename","comment":"Should be ignored."},
                    {"id":"\(skipped.id)","key":"content.skippedShouldNotRename","comment":"Should be ignored."}
                ]}
                """
        }

        let improved = try await LLMKeyNamer(project: project, model: model).improve(plan)
        let prompts = await calls.prompts
        #expect(prompts.count == 1)
        #expect(prompts[0].contains(ready.id))
        #expect(!prompts[0].contains(doNotTranslate.id))
        #expect(!prompts[0].contains(skipped.id))

        let improvedReady = try #require(improved.items.first { $0.id == ready.id })
        #expect(improvedReady.key == "content.saveAction.label")
        #expect(improvedReady.comment == "Save action label.")
        #expect(improvedReady.replacement == "Text(.contentSaveActionLabel)")

        let improvedDoNotTranslate = try #require(improved.items.first { $0.id == doNotTranslate.id })
        #expect(improvedDoNotTranslate.key == doNotTranslate.key)
        #expect(improvedDoNotTranslate.replacement == doNotTranslate.original)
        #expect(improvedDoNotTranslate.doNotTranslate == true)

        let improvedSkipped = try #require(improved.items.first { $0.id == skipped.id })
        #expect(improvedSkipped.status == .skipped)
        #expect(improvedSkipped.key == skipped.key)
        #expect(improvedSkipped.replacement == skipped.replacement)

        let applied = try fixer.apply(improved)
        #expect(applied.applied.contains(ready.id))
        #expect(applied.applied.contains(doNotTranslate.id))
        #expect(applied.skipped[ready.id] == nil)
        #expect(applied.skipped[doNotTranslate.id] == nil)
    }

    @Test func rejectsSymbolCollisionWithExistingCatalogKey() async throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "codeStyle: symbols\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON([
                "settings.dark_mode": TestSupport.manual("Dark Mode")
            ]),
            "App/SettingsView.swift": #"struct SettingsView: View { var body: some View { Text("Appearance") } }"#,
        ])
        let project = try Project.discover(root: root)
        let fixer = Fixer(project: project)
        let plan = try fixer.plan()
        let item = try #require(plan.items.first)
        let originalKey = item.key

        let model = ScriptedChatModel(name: "stub") { _, _ in
            #"{"keys":[{"id":"\#(item.id)","key":"settings.darkMode","comment":"Appearance heading."}]}"#
        }

        let improved = try await LLMKeyNamer(project: project, model: model).improve(plan)
        let updated = try #require(improved.items.first)
        #expect(updated.key == originalKey, "settings.darkMode collides with existing manual key settings.dark_mode")
        #expect(updated.comment == "Appearance heading.")

        let applied = try fixer.apply(improved)
        #expect(applied.applied == [item.id])
        #expect(applied.skipped.isEmpty)
    }

    private func sampleProjectSettings() throws -> String {
        let path = TestSupport.fixturesURL.appendingPathComponent("SampleApp/SampleApp.xcodeproj/project.pbxproj")
        return try String(contentsOf: path, encoding: .utf8)
    }

    @Test func honorsPerFileUsesSymbolsAndCatalogScoping() async throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": """
            codeStyle: auto
            keys:
              minDepth: 1
            """,
            "Demo.xcodeproj/project.pbxproj": try sampleProjectSettings(),
            "App/Localizable.xcstrings": TestSupport.catalogJSON([
                "home_title": TestSupport.manual("Home")
            ]),
            "App/Settings.xcstrings": TestSupport.catalogJSON([:]),
            "App/AppView.swift": """
            import SwiftUI
            struct AppView: View {
                var body: some View {
                    VStack {
                        Text("Profile")
                        Text("Settings", tableName: "Settings")
                    }
                }
            }
            """,
            "Packages/Kit/Package.swift": "",
            "Packages/Kit/Sources/Kit/Resources/Localizable.xcstrings": TestSupport.catalogJSON([:]),
            "Packages/Kit/Sources/Kit/KitView.swift": #"struct KitView: View { var body: some View { Text("Widget") } }"#,
        ])
        let project = try Project.discover(root: root)
        let fixer = Fixer(project: project)
        let plan = try fixer.plan()

        let appProfile = try #require(plan.items.first { $0.sourceValue == "Profile" })
        let appSettings = try #require(plan.items.first { $0.sourceValue == "Settings" })
        let kitWidget = try #require(plan.items.first { $0.sourceValue == "Widget" })

        let model = ScriptedChatModel(name: "stub") { _, _ in
            """
            {"keys":[
                {"id":"\(appProfile.id)","key":"self","comment":"Reserved symbol in symbol-generating app target."},
                {"id":"\(appSettings.id)","key":"home.title","comment":"Different catalog should not clash with Localizable home_title."},
                {"id":"\(kitWidget.id)","key":"self","comment":"Literal-only package file allows reserved symbol name."}
            ]}
            """
        }

        let improved = try await LLMKeyNamer(project: project, model: model).improve(plan)
        let updatedAppProfile = try #require(improved.items.first { $0.id == appProfile.id })
        let updatedAppSettings = try #require(improved.items.first { $0.id == appSettings.id })
        let updatedKitWidget = try #require(improved.items.first { $0.id == kitWidget.id })

        #expect(updatedAppProfile.key == appProfile.key, "reserved Swift symbol must be rejected for symbol-generating file")
        #expect(updatedAppSettings.key == "home.title", "different catalog must not collide with Localizable.xcstrings")
        #expect(updatedKitWidget.key == "self", "Swift package target uses literals, not symbols")
        #expect(updatedKitWidget.replacement.contains(#"String(localized: "self""#))

        let applied = try fixer.apply(improved)
        #expect(applied.skipped.isEmpty, "\(applied.skipped)")
    }

    @Test func literalFileDoesNotClashWithSymbolConsumerInSharedCatalog() async throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": """
            codeStyle: auto
            catalogRoutes:
              - files: "**"
                catalog: App/Localizable.xcstrings
            """,
            "Demo.xcodeproj/project.pbxproj": try sampleProjectSettings(),
            "App/Localizable.xcstrings": TestSupport.catalogJSON([:]),
            "App/AppView.swift": #"struct AppView: View { var body: some View { Text("Account summary") } }"#,
            "Packages/Kit/Package.swift": "",
            "Packages/Kit/Sources/Kit/KitView.swift": #"struct KitView: View { var body: some View { Text("Widget caption") } }"#,
        ])
        let project = try Project.discover(root: root)
        let fixer = Fixer(project: project)
        let plan = try fixer.plan()

        let appItem = try #require(plan.items.first { $0.file.hasSuffix("AppView.swift") })
        let kitItem = try #require(plan.items.first { $0.file.hasSuffix("KitView.swift") })
        #expect(project.usesSymbols(for: root.appendingPathComponent(appItem.file)))
        #expect(!project.usesSymbols(for: root.appendingPathComponent(kitItem.file)))
        #expect(appItem.catalog == kitItem.catalog)

        let model = ScriptedChatModel(name: "stub") { _, _ in
            """
            {"keys":[
                {"id":"\(appItem.id)","key":"account.summary.title","comment":"Account summary heading."},
                {"id":"\(kitItem.id)","key":"account.summaryTitle","comment":"Collides with account.summary.title symbol."}
            ]}
            """
        }

        let improved = try await LLMKeyNamer(project: project, model: model).improve(plan)
        let updatedApp = try #require(improved.items.first { $0.id == appItem.id })
        let updatedKit = try #require(improved.items.first { $0.id == kitItem.id })

        #expect(updatedApp.key == "account.summary.title")
        #expect(updatedKit.key == kitItem.key, "literal-file key must not collide with a symbol-file key in the same catalog")

        let applied = try fixer.apply(improved)
        #expect(applied.skipped.isEmpty, "\(applied.skipped)")
    }

    @Test func preservesReusesExistingKeyAndDistinctScopeGroups() async throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "codeStyle: symbols\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON([
                "settings.exportArchive.button": TestSupport.manual("Export archive")
            ]),
            "App/SettingsView.swift": #"struct SettingsView: View { var body: some View { Button("Export archive") {} } }"#,
            "App/ProfileView.swift": """
            import SwiftUI
            struct ProfileView: View {
                var body: some View {
                    VStack {
                        Button("Export archive") {}
                        Button("Export archive") {}
                    }
                }
            }
            """,
            "App/SummaryView.swift": #"struct SummaryView: View { var body: some View { Button("Export archive") {} } }"#,
        ])
        let project = try Project.discover(root: root)
        let fixer = Fixer(project: project)
        let plan = try fixer.plan()

        let settingsExport = try #require(plan.items.first { $0.file.hasSuffix("SettingsView.swift") })
        let profileExports = plan.items.filter { $0.file.hasSuffix("ProfileView.swift") }
        let summaryExport = try #require(plan.items.first { $0.file.hasSuffix("SummaryView.swift") })
        #expect(settingsExport.reusesExistingKey)
        #expect(settingsExport.key == "settings.exportArchive.button")
        #expect(profileExports.count == 2)
        #expect(profileExports.allSatisfy { !$0.reusesExistingKey && $0.key == profileExports[0].key })
        #expect(!summaryExport.reusesExistingKey)
        #expect(summaryExport.key != profileExports[0].key)

        // The model proposes the same key for both ProfileView and SummaryView (different scopes).
        // ProfileView (sorted first) takes it for both items in its group; SummaryView must keep its own distinct key.
        let model = ScriptedChatModel(name: "stub") { _, _ in
            """
            {"keys":[
                {"id":"\(profileExports[0].id)","key":"profile.downloadArchive.button","comment":"Primary export button."},
                {"id":"\(profileExports[1].id)","key":"profile.confirmArchive.button","comment":"Secondary export button."},
                {"id":"\(summaryExport.id)","key":"profile.downloadArchive.button","comment":"Summary export button."}
            ]}
            """
        }

        let improved = try await LLMKeyNamer(project: project, model: model).improve(plan)
        let updatedSettings = try #require(improved.items.first { $0.id == settingsExport.id })
        let updatedProfile0 = try #require(improved.items.first { $0.id == profileExports[0].id })
        let updatedProfile1 = try #require(improved.items.first { $0.id == profileExports[1].id })
        let updatedSummary = try #require(improved.items.first { $0.id == summaryExport.id })

        #expect(updatedSettings.key == "settings.exportArchive.button")
        #expect(updatedSettings.reusesExistingKey)
        #expect(updatedProfile0.key == "profile.downloadArchive.button")
        #expect(updatedProfile1.key == "profile.downloadArchive.button", "items from the same Fixer.plan group keep sharing one key")
        #expect(updatedProfile1.comment == "Secondary export button.")
        #expect(updatedSummary.key == summaryExport.key, "distinct scope groups must not collapse even when they share text")
        #expect(updatedSummary.comment == "Summary export button.")

        let applied = try fixer.apply(improved)
        #expect(applied.skipped.isEmpty, "\(applied.skipped)")
    }

    @Test func nfcAndNfdKeysRespectByteIdentityAndSymbolCollisions() throws {
        let nfcKey = "profile.caf\u{00E9}"
        let nfdKey = "profile.cafe\u{0301}"
        #expect(ByteKey(nfcKey) != ByteKey(nfdKey))

        // Direct validator check: distinct UTF-8 bytes with the same bare symbol collide.
        let catalogRoot = try TestSupport.makeProject([
            "Localizable.xcstrings": TestSupport.catalogJSON([
                nfcKey: TestSupport.manual("Coffee")
            ])
        ])
        let catalog = try StringCatalog.load(catalogRoot.appendingPathComponent("Localizable.xcstrings"))
        #expect(SymbolNaming.manualKeySymbolIssue(for: nfcKey, in: catalog) == nil)
        #expect(SymbolNaming.manualKeySymbolIssue(for: nfdKey, in: catalog) == .collision(existingKey: nfcKey))
        #expect(SymbolNaming.manualKeySymbolIssue(for: nfdKey, in: nil, additionalKeys: [ByteKey(nfcKey)]) == .collision(existingKey: nfcKey))

        // A Swift dictionary would collapse the two canonically equivalent spellings.
        let bothKeysCatalog = """
            {"sourceLanguage":"en","version":"1.1","strings":{
                "\(nfcKey)":{"extractionState":"manual","localizations":{"en":{"stringUnit":{"state":"translated","value":"Coffee"}}}},
                "\(nfdKey)":{"extractionState":"manual","localizations":{"en":{"stringUnit":{"state":"translated","value":"Espresso"}}}}
            }}
            """
        for style in ["symbols", "literal"] {
            let root = try TestSupport.makeProject([
                ".l10n-agent.yml": "codeStyle: \(style)\n",
                "App/Localizable.xcstrings": bothKeysCatalog,
                "App/ProfileView.swift": #"Text("Espresso")"#,
            ])
            let fixer = Fixer(project: try Project.discover(root: root))
            var plan = try fixer.plan()
            try #require(plan.items.count == 1)
            plan.items[0].key = nfdKey
            let result = try fixer.apply(plan)
            if style == "symbols" {
                #expect(result.skipped[plan.items[0].id]?.contains("same Swift symbol") == true)
            } else {
                #expect(result.applied == [plan.items[0].id])
            }
        }
    }
}
