import Foundation
import Testing

@testable import L10nCore

@Suite("Fixer")
struct FixerTests {
    @Test func planProposesKeysCommentsAndReplacements() throws {
        let project = try Project.discover(root: try TestSupport.copyFixture("SampleApp"))
        let plan = try Fixer(project: project).plan()
        func item(_ file: String, _ line: Int) -> FixItem? { plan.items.first { $0.file.hasSuffix(file) && $0.line == line } }

        let welcome = try #require(item("ContentView.swift", 14))
        #expect(welcome.key == "content.welcomeBack")
        #expect(welcome.replacement == "Text(.contentWelcomeBack)")
        #expect(welcome.migrateFrom == "Welcome back")
        #expect(welcome.status == .ready)

        let hello = try #require(item("ContentView.swift", 15))
        #expect(hello.status == .ready, "name is declared as String in ContentView")
        #expect(hello.sourceValue == "Hello, %@!")
        #expect(hello.replacement == "Text(.contentHello(name))")

        let save = try #require(item("ContentView.swift", 19))
        #expect(save.key == "content.saveChanges.button")
        #expect(save.replacement == "String(localized: .contentSaveChangesButton)")
        #expect(save.comment == "Button title in ContentView.")

        // "Cancel" in two screens shares one common key.
        let cancels = plan.items.filter { $0.sourceValue == "Cancel" }
        #expect(cancels.count == 2)
        #expect(Set(cancels.map(\.key)) == ["common.cancel.button"])

        // Existing manual key with the same text and a clean symbol is reused.
        #expect(item("ContentView.swift", 21)?.reusesExistingKey == false, "settings.darkMode collides with settings.dark_mode")

        let concatenation = try #require(item("ContentView.swift", 25))
        #expect(concatenation.rule == Rules.concatenation.id)
        #expect(concatenation.replacement == "String(localized: .contentGreeting(name))")
    }

    @Test func applyRewritesCodeAndCatalogAndIsIdempotent() throws {
        let root = try TestSupport.copyFixture("SampleApp")
        let project = try Project.discover(root: root)
        let fixer = Fixer(project: project)
        let plan = try fixer.plan()
        let result = try fixer.apply(plan, includeReview: true)
        #expect(result.skipped.isEmpty, "\(result.skipped)")
        #expect(result.filesChanged == ["SampleApp/ContentView.swift", "SampleApp/SettingsViewController.swift", "SampleApp/Tab.swift"])

        let catalog = try StringCatalog.load(root.appendingPathComponent("SampleApp/Localizable.xcstrings"))
        let welcome = try #require(catalog.entry("content.welcomeBack"))
        #expect(welcome.isManual)
        #expect(welcome.localization("en")?.stringUnit == StringUnit(state: "translated", value: "Welcome back"))
        #expect(welcome.localization("de")?.stringUnit?.value == "Willkommen zurück", "translations migrate from the text key")
        #expect(catalog.entry("Welcome back")?.isStale == true)
        #expect(catalog.entry("content.hello")?.comment == "Text in ContentView. %@ is name.")

        let content = try String(contentsOf: root.appendingPathComponent("SampleApp/ContentView.swift"), encoding: .utf8)
        #expect(content.contains("Text(.contentWelcomeBack)"))
        #expect(content.contains("Button(String(localized: .contentSaveChangesButton)) { save() }"))
        #expect(content.contains("Text(verbatim: \"Build 42\")"))

        // Re-planning finds nothing left to fix.
        let again = try Fixer(project: try Project.discover(root: root)).plan()
        #expect(again.items.isEmpty, "\(again.items.map(\.original))")
        let lint = try Linter(project: try Project.discover(root: root)).run(LintOptions(rules: ["L10N001", "L10N002", "L10N003"]))
        #expect(lint.diagnostics.isEmpty)
    }

    @Test func selectedSkippedFindingKeepsOnlyItsFileHash() throws {
        let source = #"let title: LocalizedStringKey = "Raw""#
        let root = try TestSupport.makeProject([
            "App/Localizable.xcstrings": TestSupport.catalogJSON([:]),
            "App/Title.swift": source,
            "App/Other.swift": #"let label = Text("Save changes")"#,
        ])
        let fixer = Fixer(project: try Project.discover(root: root))
        let all = try fixer.plan()
        #expect(all.files.count == 2)
        let skipped = try #require(all.items.first { $0.status == .skipped })
        let selected = try fixer.plan(findingIDs: [skipped.id])
        #expect(selected.items.map(\.id) == [skipped.id])
        #expect(selected.files == ["App/Title.swift": Hashing.sha256(source)])
    }

    @Test func applyRefusesChangedFiles() throws {
        let root = try TestSupport.copyFixture("SampleApp")
        let project = try Project.discover(root: root)
        let plan = try Fixer(project: project).plan()
        let file = root.appendingPathComponent("SampleApp/Tab.swift")
        try (String(contentsOf: file, encoding: .utf8) + "\n// edited\n").write(to: file, atomically: true, encoding: .utf8)
        #expect(throws: L10nError.self) { try Fixer(project: project).apply(plan) }
    }

    @Test func editedPlanKeysAreValidated() throws {
        let root = try TestSupport.copyFixture("SampleApp")
        let project = try Project.discover(root: root)
        var plan = try Fixer(project: project).plan(files: ["SampleApp/Tab.swift"])
        #expect(plan.items.count == 2)
        // `var title: String` is found by its name only, so the agent confirms both items.
        #expect(plan.items.allSatisfy { $0.status == .needsReview })
        plan.items[0].status = .ready
        plan.items[1].status = .ready
        plan.items[0].key = "Bad Key"
        plan.items[1].key = "tabs.profile.title"
        let result = try Fixer(project: project).apply(plan)
        #expect(result.skipped[plan.items[0].id]?.contains("segments") == true)
        #expect(result.applied == [plan.items[1].id])
        let tab = try String(contentsOf: root.appendingPathComponent("SampleApp/Tab.swift"), encoding: .utf8)
        #expect(tab.contains("return String(localized: .tabsProfileTitle)"))
        #expect(tab.contains("return \"Home\""))
    }

    @Test func literalStyleWithoutSymbols() throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "codeStyle: literal\n",
            "App/Settings.xcstrings": TestSupport.catalogJSON([:]),
            "App/View.swift": """
            import UIKit
            final class ProfileView {
                func update(user: User) {
                    label.text = "Hello \\(user.name)"
                    other.text = "Saved \\"draft\\"\\n"
                }
            }
            """,
        ])
        let project = try Project.discover(root: root)
        let plan = try Fixer(project: project).plan()
        #expect(plan.codeStyle == "literal")
        #expect(
            plan.items.map(\.replacement) == [
                #"String(localized: "profile.hello.label", defaultValue: "Hello \(user.name)", table: "Settings", comment: "Label in ProfileView.update(user:). %@ is user.name.")"#,
                #"String(localized: "profile.savedDraft.label", defaultValue: "Saved \"draft\"\n", table: "Settings", comment: "Label in ProfileView.update(user:).")"#,
            ])
        _ = try Fixer(project: project).apply(plan, includeReview: true)
        let catalog = try StringCatalog.load(root.appendingPathComponent("App/Settings.xcstrings"))
        #expect(catalog.entry("profile.savedDraft.label")?.localization("en")?.stringUnit?.value == "Saved \"draft\"\n")
    }

    @Test(.enabled(if: TestSupport.hasXcstringstool && TestSupport.hasIOSSimulatorSDK))
    func fixedSampleAppTypeChecksAgainstGeneratedSymbols() throws {
        let root = try TestSupport.copyFixture("SampleApp")
        // Remove the deliberate symbol collision so Xcode can generate symbols.
        var catalog = try StringCatalog.load(root.appendingPathComponent("SampleApp/Localizable.xcstrings"))
        catalog.setEntry("settings.dark_mode", nil)
        try catalog.write()

        let project = try Project.discover(root: root)
        let result = try Fixer(project: project).apply(try Fixer(project: project).plan(), includeReview: true)
        #expect(result.skipped.isEmpty, "\(result.skipped)")

        let generated = root.appendingPathComponent("Generated")
        try FileManager.default.createDirectory(at: generated, withIntermediateDirectories: true)
        let (genStatus, genOutput) = TestSupport.shell([
            "xcrun", "xcstringstool", "generate-symbols", root.appendingPathComponent("SampleApp/Localizable.xcstrings").path, "-o", generated.path, "-l", "swift",
        ])
        #expect(genStatus == 0, "\(genOutput)")

        let sources = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("SampleApp").path)
            .filter { $0.hasSuffix(".swift") }.map { root.appendingPathComponent("SampleApp/\($0)").path }
        let (status, output) = TestSupport.shell(
            ["xcrun", "--sdk", "iphonesimulator", "swiftc", "-typecheck", "-target", "arm64-apple-ios17.0-simulator", "-module-name", "SampleApp"] + sources + [
                generated.appendingPathComponent("GeneratedStringSymbols_Localizable.swift").path
            ])
        #expect(status == 0, "\(output)")
    }

    /// `fix --ids` refuses finding IDs that no current finding has, naming each unknown
    /// one, even next to valid ones. `fix --files` refuses nonexistent paths likewise.
    @Test func planValidatesFindingIDsAndPaths() throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "codeStyle: literal\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON([:]),
            "App/View.swift": "import UIKit\nfunc a() { label.text = \"Shown text\" }\n",
            "App/Lookup.swift": #"let value = String(localized: "absent.key")"#,
            "App/Other.swift": "import UIKit\nfunc b() { label.text = \"More text\" }\n",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try Project.discover(root: root)
        let fixer = Fixer(project: project)

        // Plan without filters to get the current finding IDs.
        let all = try fixer.plan()
        #expect(all.items.count == 2)
        let validID = try #require(all.items.first).id

        // Unknown finding IDs are refused, naming each one, even next to valid ones.
        #expect(
            throws: L10nError.invalidArgument("Unknown finding ID(s): \"L10N001-deadbeef\". Run `lint --format json` to list current IDs.")
        ) { try fixer.plan(findingIDs: ["L10N001-deadbeef"]) }
        #expect(
            throws: L10nError.invalidArgument("Unknown finding ID(s): \"L10N001-aaaaaaaa\", \"L10N001-bbbbbbbb\". Run `lint --format json` to list current IDs.")
        ) { try fixer.plan(findingIDs: [validID, "L10N001-aaaaaaaa", "L10N001-bbbbbbbb"]) }

        // A real lint ID can refer to a finding the fixer cannot handle.
        let report = try Linter(project: project).run()
        let lookup = try #require(report.diagnostics.first { $0.rule == "L10N004" })
        #expect(try fixer.plan(findingIDs: [validID, lookup.id]).items.map(\.id) == [validID])
        #expect(
            throws: L10nError.invalidArgument("Unknown finding ID(s): \"nope\". Run `lint --format json` to list current IDs.")
        ) { try fixer.plan(findingIDs: [validID, lookup.id, "nope"]) }

        // A valid finding ID works.
        let selected = try fixer.plan(findingIDs: [validID])
        #expect(selected.items.map(\.id) == [validID])

        // Nonexistent file paths are refused, naming each one.
        #expect(
            throws: L10nError.invalidArgument("Path(s) not found: \"App/Missing.swift\"")
        ) { try fixer.plan(files: ["App/Missing.swift"]) }
        #expect(
            throws: L10nError.invalidArgument("Path(s) not found: \"Nope.swift\"")
        ) { try fixer.plan(files: ["App/View.swift", "Nope.swift"]) }

        // Existing paths that select no scannable Swift file are allowed.
        let withSkipped = try fixer.plan(files: ["App/View.swift", "App/Localizable.xcstrings"])
        #expect(withSkipped.items.allSatisfy { $0.file == "App/View.swift" })
    }
}
