import Foundation
import Testing

@testable import L10nCore

/// Regression tests for the findings of the pangi rerun (R1–R11).
@Suite("Rerun regressions")
struct RerunRegressionTests {
    func lint(_ root: URL, rules: Set<String>) throws -> [Diagnostic] {
        try Linter(project: try Project.discover(root: root)).run(LintOptions(rules: rules)).diagnostics
    }

    @Test func unusedKeysAreCountedPerTarget() throws {
        let root = try TestSupport.makeProject([
            "App/Localizable.xcstrings": TestSupport.catalogJSON(["common.em.dash": TestSupport.manual("—")]),
            "App/Settings.swift": "func f() { _ = String(localized: \"common.em.dash\") }\n",
            "Widget/Localizable.xcstrings": TestSupport.catalogJSON(["common.em.dash": TestSupport.manual("—")]),
            "Widget/W.swift": "func g() {}\n",
        ])
        #expect(try lint(root, rules: ["L10N106"]).map(\.file) == ["Widget/Localizable.xcstrings"])
    }

    @Test func renameRefusesKeysUsedAsPlainOrBuiltStrings() throws {
        let files = [
            "App/Localizable.xcstrings": TestSupport.catalogJSON([
                "color.name.blue": TestSupport.manual("Blue", translations: ["de": TestSupport.unit("Blau")]),
                "onboarding.step1": TestSupport.manual("Welcome", translations: ["de": TestSupport.unit("Willkommen")]),
            ]),
            "Widget/Localizable.xcstrings": TestSupport.catalogJSON(["color.name.blue": TestSupport.manual("Blue")]),
            "App/Edit.swift": """
            func f(name: String) -> String { NSLocalizedString(name, comment: "Color") }
            func step(_ n: Int) -> String { NSLocalizedString("onboarding.step\\(n)", comment: "") }
            """,
            "Shared/Package.swift": "// swift-tools-version: 6.0\n",
            "Shared/Sources/Shared/Colors.swift": "let colors = [(\"#0055CC\", \"color.name.blue\")]\n",
        ]
        let root = try TestSupport.makeProject(files)
        let project = try Project.discover(root: root)
        #expect(try lint(root, rules: ["L10N106"]).isEmpty, "the shared package keeps the key live in both targets")
        let data = try KeysCommand.rename(project: project, from: "color.name.blue", to: "color.name.azure", catalog: "App/Localizable.xcstrings", updateCode: true)
        #expect(data.renamed.isEmpty)
        #expect(data.rejected["color.name.blue"]?.contains("Shared/Sources/Shared/Colors.swift:1") == true)
        let built = try KeysCommand.rename(project: project, from: "onboarding.step1", to: "onboarding.welcome", updateCode: true)
        #expect(built.rejected["onboarding.step1"]?.contains("App/Edit.swift:2") == true)
        // The translations stay, and remove still sees the key as used.
        #expect(
            try KeysCommand.remove(project: try Project.discover(root: root), keys: ["color.name.blue", "onboarding.step1"], catalog: "App/Localizable.xcstrings").removed.isEmpty)
        let catalog = try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings"))
        #expect(catalog.entry("color.name.blue")?.localization("de")?.stringUnit?.value == "Blau")
    }

    @Test func lookupsInsideInterpolationsCountAsUses() throws {
        let lookup = #"let title = "\(NSLocalizedString("home.sub", comment: ""))!""#
        func project(_ source: String) throws -> (root: URL, project: Project) {
            let root = try TestSupport.makeProject([
                "App/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub", translations: ["de": TestSupport.unit("Unter")])]),
                "App/V.swift": source,
            ])
            return (root, try Project.discover(root: root))
        }
        func rename(_ project: Project, updateCode: Bool) throws -> KeyChangeResult {
            try KeysCommand.rename(project: project, from: "home.sub", to: "home.subtitle", updateCode: updateCode)
        }
        // Code that lint skips would break on a missing key too.
        for source in [lookup, "#if DEBUG\n" + lookup + "\n#endif", "#Preview {\n" + lookup + "\nText(title)\n}"] {
            let (root, app) = try project(source)
            #expect(try rename(app, updateCode: false).rejected["home.sub"]?.contains("--update-code") == true, "\(source)")
            #expect(try rename(app, updateCode: true).filesChanged == ["App/V.swift"], "\(source)")
            #expect(try String(contentsOf: root.appendingPathComponent("App/V.swift"), encoding: .utf8) == source.replacingOccurrences(of: "home.sub", with: "home.subtitle"))
            #expect(try lint(root, rules: ["L10N004", "L10N106"]).isEmpty)
        }

        // Plain and built strings refuse the rename, however the literal is spelled.
        for source in [
            #"let a = "\(load("home.sub"))!""#, #"let a = "\(load("home.\(name)"))!""#, #"let a = "\(load("\u{68}ome.sub"))!""#,
            #"let a = "home.sub" as Custom.LocalizedStringKey"#, #"let a = load("h\u{6f}me.s\(n)")"#, #"let a = load("home." + name)"#, #"let a = load("ho" + "me." + "sub")"#,
            #"let a = "\(Text(name ?? "home.sub"))""#, #"let a = "\(Text("home.sub", format: style))""#, #"let a = "\(PDF.Text("home.sub"))""#,
            #"let a = "\(registry.badge("home.sub"))""#, #"let a = "\(Swift.String(localized: "home.sub", from: registry))""#,
            #"extension String { init(localized id: String) { self = id } }; let a = "\(Swift.String(localized: "home.sub"))""#,
            "extension String {\n#if os(macOS)\ninit(localized id: String) { self = id }\n#endif\n}\n" + #"let a = "\(Swift.String(localized: "home.sub"))""#,
            #"extension Text { init(_ id: String, table: RemoteTable) {} }; let a = "\(SwiftUI.Text("home.sub", table: .ui))""#,
            #"let a = "\(Foundation.LocalizedStringResource("home.sub") { "registry:" + $0 })""#,
            #"typealias ID = String; extension Text { init(_ id: ID) {} }; let a = "\(Text("home.sub"))""#,
            #"extension String { init(localized id: String, flags: Int...) { self = id } }; let a = "\(Swift.String(localized: "home.sub"))""#,
            #"extension StringProtocol { init(localized id: String) { self.init(id)! } }; let a = "\(Swift.String(localized: "home.sub"))""#,
            #"extension String { init(localized id: Character) { self.init(id) } }; let a = "\(Swift.String(localized: "home.sub"))""#,
            #"extension String { init(localized id: AttributedString) { self = "" } }; let a = "\(Swift.String(localized: "home.sub"))""#,
            #"enum API { typealias URL = String }; extension String { init(localized id: API.URL) { self = id } }; let a = "\(Swift.String(localized: "home.sub"))""#,
            #"typealias Caption = SwiftUI.Text; extension `Caption` { init(_ id: String) {} }; let a = "\(SwiftUI.Text("home.sub"))""#,
            #"extension URL: @retroactive ExpressibleByStringLiteral {}; extension String { init(localized id: URL) { self = "" } }; let a = "\(Swift.String(localized: "home.sub"))""#,
            #"extension String { init(`localized` id: String, `table`: String) { self = id } }; let a = "\(Swift.String(localized: "home.sub", table: "Localizable"))""#,
            #"typealias LocalizedStringKey = String; let a = "\({ () -> String in let key: LocalizedStringKey = "home.sub"; return key }())""#,
            #"enum SwiftUI { static func Text(_ id: String) -> String { id } }; let a = "\(SwiftUI.Text("home.sub"))""#,
            #"func f(key: LocalizedStringKey?, other: String?) -> String { { [key = other] in "\(Text(key ?? "home.sub"))" }() }"#,
            #"func f(key: LocalizedStringKey?) { { [key = load()] in show("\(Text(key ?? "home.sub"))") }() }"#,
            "func f(key: LocalizedStringKey?) {\n#if DEBUG\nlet key: String? = nil\n#endif\n" + #"show("\(Text(key ?? "home.sub"))") }"#,
            #"struct A { let newValue: LocalizedStringKey?; var b: String? { willSet { show("\(Text(newValue ?? "home.sub"))") } } }"#,
            #"struct A { let oldValue: LocalizedStringKey?; var b: String? { didSet { show("\(Text(oldValue ?? "home.sub"))") } } }"#,
            #"func f(raw: String?) { if let key: LocalizedStringKey = load(), let key = raw { show("\(Text(flag ? key : "home.sub"))") } }"#,
            #"extension String { init<each T>(localized id: String, _ args: repeat each T) { self = id } }; let a = "\(Swift.String(localized: "home.sub"))""#,
            #"struct A { let `newValue`: LocalizedStringKey?; var b: String? { willSet { show("\(Text(`newValue` ?? "home.sub"))") } } }"#,
            #"typealias Fallback<Value> = String?; func f(key: Fallback<LocalizedStringKey>) { show("\(Text(key ?? "home.sub"))") }"#,
            #"struct A { let key: LocalizedStringKey?; func f() { func g() { show("\(Text(key ?? "home.sub"))") }; let key: String? = nil; g() } }"#,
            #"extension CustomLocalizedStringResourceConvertible { init(_ id: String, bundle: Bundle) {} }; let a = "\(LocalizedStringResource("home.sub", bundle: Bundle.main))""#,
            #"extension Text: @retroactive Identifiable {}; extension Identifiable { init(_ id: String) {} }; let a = "\(SwiftUI.Text("home.sub"))""#,
            #"protocol Row: Identifiable {}; extension Text: Row {}; extension Identifiable { init(_ id: String) {} }; let a = "\(SwiftUI.Text("home.sub"))""#,
            #"struct A { typealias Optional<T> = Swift.Optional<String>; func f(key: Optional<LocalizedStringKey>) { show("\(Text(key ?? "home.sub"))") } }"#,
            #"let a = "\(String(localized: "home.sub", table: name))""#,
            #"protocol Row where Self: Identifiable {}; extension Text: Row {}; extension Identifiable { init(_ id: String) {} }; let a = "\(SwiftUI.Text("home.sub"))""#,
            #"let a = "\(NSLocalizedString("home.sub", bundle: featureBundle, comment: ""))""#,
            #"func ?? (a: LocalizedStringResource?, b: String) -> String { b }; func f(key: LocalizedStringResource?) { show("\(Text(key ?? "home.sub"))") }"#,
            #"let a = Text("Open \(Text(LocalizedStringKey("home.sub"), tableName: "Settings"))")"#, #"let a = "\(show(LocalizedStringKey("home.sub")))""#,
            #"enum Bundle { static let main = Picker.bundle }; let a = "\(String(localized: "home.sub", bundle: Bundle.main))""#,
            #"struct A { let key: LocalizedStringKey?; subscript(key: String?) -> String { "\(Text(key ?? "home.sub"))" } }"#,
            #"func f(key: LocalizedStringKey?) { if let key = load(), "\(Text(key ?? "home.sub"))" == id {} }"#,
            #"extension Text: @retroactive CustomStringConvertible {}; extension CustomStringConvertible where (Self) == (SwiftUI.Text) { init(_ id: String) { self.init(verbatim: id) } }; let a = "\(SwiftUI.Text("home.sub"))""#,
            #"extension Text: @retroactive CustomStringConvertible {}; extension CustomStringConvertible where Self == SwiftUI.Text { init(_ id: String) { self.init(verbatim: id) } }; let a = "\(SwiftUI.Text("home.sub"))""#,
            #"extension Text: @retroactive CustomStringConvertible {}; extension CustomStringConvertible { init(_ id: String) where Self: Sendable & View { self = make(id) } }; let a = "\(SwiftUI.Text("home.sub"))""#,
            #"typealias Route = URL; extension Route: @retroactive ExpressibleByStringLiteral {}; extension String { init(localized id: URL) { self = "" } }; let a = "\(Swift.String(localized: "home.sub"))""#,
            #"enum SwiftUI { typealias LocalizedStringKey = String }; func f(key: SwiftUI.LocalizedStringKey?) { let a = "\(Text(key ?? "home.sub"))" }"#,
            #"let Text: (String) -> String = { $0 }; let a = "\(Text("home.sub"))""#,
            #"typealias LocalizedStringKey = String; func Text(_ id: LocalizedStringKey) -> String { id }; let a = "\(Text("home.sub"))""#,
            "#if DEBUG\n" + #"let a = Text(name ?? "home.sub")"# + "\n#endif", "#Preview { Badge().badge(\"home.sub\") }",
            #"func string(forKey: LocalizedStringKey) {}; let a = "\(store.string(forKey: "home.sub"))""#,
            #"let a = load(("ho" as String) + "me.sub")"#,
            #"let a = load(("ho") + ("me" + ".s") + name)"#, #"let a = load(("ho" + "me") + ".sub")"#,
            "let a = load(\"\"\"\n    ho\\\n    me.sub\n    \"\"\")",
        ] {
            let (root, app) = try project(source)
            let result = try rename(app, updateCode: true)
            #expect(result.rejected["home.sub"]?.contains("plain or built string") == true, "\(source)")
            #expect(try String(contentsOf: root.appendingPathComponent("App/V.swift"), encoding: .utf8) == source)
        }
    }

    @Test(arguments: [
        "#if DEBUG\nlet a = \"\\(String(localized: \"Cancel\"))!\"\n#endif\n", "#Preview { Text(\"Cancel\") }\n",
        "import XCTest\nlet a = String(localized: \"Cancel\")\n",
        "let a = \"\\(String(localized: \"Cancel\" as String.LocalizationValue))!\"\n", "let a = Button(\"Cancel\" as LocalizedStringKey) {}\n",
        "let a = String(localized: \"Cancel\" as String /* c */ . LocalizationValue)\n", "let a = \"Cancel\" as LocalizedStringResource\n",
        "let a: String.LocalizationValue = \"Cancel\"\n", "@Parameter(title: \"Cancel\") var a: Int\n", "let a = String(localized: #\"Cancel\"#)\n",
        "let a = field(defaultValue: \"Cancel\")\n", "let a = String(defaultValue: \"Cancel\")\n", "let a = \"\\(load(\"Ca\" + (\"ncel\")))\"\n",
        "let a = \"\\(NSLocalizedString(try \"Ca\" + \"n\" + suffix(), comment: \"\"))\"\n", "let a = load(await (\"Ca\" + try \"n\") + suffix())\n",
        "let a = \"\\(NSLocalizedString((\"Ca\" as String?)! + \"ncel\", comment: \"\"))\"\n", "let a = Text(1, comment: \"Cancel\")\n",
        "let a = Text(\"common.one\", comment: \"Cancel\")\n", "let a = load(\"Can\" + \"cel\")\n",
        "let a = NSLocalizedString(\"Can\".self + \"cel\", comment: \"\")\n",
        "let a = load(\"Ca\\(\"ncel\")\")\n", "let a = load(\"C\\((\"a\" as String) + \"n\")\" + suffix)\n",
        "extension String { init(store: Bundle = .main, localized id: String, defaultValue: String) { self = store.load(defaultValue) } }\nlet a = String(localized: \"server.cancel\", defaultValue: \"Cancel\")\n",
        "func String(localized: String, defaultValue: String, from: Bundle) {}\nlet a = \"\\(String(localized: \"remote.id\", defaultValue: \"Cancel\", from: .main))\"\n",
        "func String(localized: String, defaultValue: String) {}\nlet a = String(localized: \"remote.id\", defaultValue: \"Cancel\")\n",
        "extension LocalizedStringResource { init(_ id: StaticString, `defaultValue`: String) { self = load(defaultValue) } }\nlet a = LocalizedStringResource(\"server.cancel\", defaultValue: \"Cancel\")\n",
        "private let String = Translator()\nlet a = String(localized: \"legacy.cancel\", defaultValue: \"Cancel\")\n",
        "typealias Alias = String\nextension Alias { init(localized key: String, defaultValue: String, store: Bundle) { self = store.load(defaultValue) } }\nlet a = String(localized: \"server.cancel\", defaultValue: \"Can\\(suffix)\", store: .main)\n",
        "let a = NSLocalizedString(\"server.cancel\", defaultValue: \"Cancel\")\n",
        "extension String { init(localized key: String, defaultValue: String) { self = load(defaultValue) } }\nlet a = String(localized: \"server.cancel\", defaultValue: \"Cancel\")\n",
        "let a = \"\\(load((\"Ca\" as String) + (\"nc\" as String) + \"el\"))\"\n",
        "let a = load(\"Can\\(suffix)\")\n",
        "let a = load(\"Can\\(suffix + )\")\n",
    ])
    func fixKeepsTextKeysUsedInCodeItCannotRewriteLive(skipped: String) throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "codeStyle: literal\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON(["Cancel": TestSupport.entry(["de": TestSupport.unit("Abbrechen")], manual: false)]),
            "App/A.swift": "import SwiftUI\nlet button = Text(\"Cancel\")\n",
            "App/B.swift": skipped,
        ])
        let project = try Project.discover(root: root)
        let result = try Fixer(project: project).apply(try Fixer(project: project).plan())
        #expect(result.filesChanged == ["App/A.swift"], "\(skipped) is not rewritten")
        #expect(try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings")).entry("Cancel")?.isStale == false)
        #expect(try KeysCommand.remove(project: project, keys: ["Cancel"]).removed.isEmpty)
    }

    @Test(arguments: [
        ("exclude: [\"Legacy/**\"]", "Legacy"), ("include: [\"App/**\"]", "Legacy"), ("keys:\n  dynamicPrefixes: [\"Ca\"]", "Legacy"), ("", "build"), ("", ".generated"),
    ])
    func staleMarkingCoversFilteredFilesAndDynamicPrefixes(config: String, folder: String) throws {
        let use = config.hasPrefix("keys") ? "let a = load(name)\n" : "let a = String(localized: \"Cancel\")\n"
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "codeStyle: literal\n\(config)\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON(["Cancel": TestSupport.entry(["de": TestSupport.unit("Abbrechen")], manual: false)]),
            "App/A.swift": "import SwiftUI\nlet button = Text(\"Cancel\")\n",
            "\(folder)/B.swift": use,
        ])
        let project = try Project.discover(root: root)
        #expect(try Fixer(project: project).apply(try Fixer(project: project).plan()).filesChanged == ["App/A.swift"])
        #expect(try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings")).entry("Cancel")?.isStale == false)
    }

    @Test func renameCountsLetterlessAndGuessedLookups() throws {
        let root = try TestSupport.makeProject([
            "App/Localizable.xcstrings": TestSupport.catalogJSON([
                "123": TestSupport.manual("123"), "%lld": TestSupport.entry(["en": TestSupport.unit("%lld")], manual: false),
                "%lld of": TestSupport.manual("%lld of"),
            ]),
            "App/V.swift": #"""
            let a = "\(String(localized: "123"))"
            let b = Text("Version \(Text("\(item.size)"))")
            let c = "\(item.size) of" as LocalizedStringResource
            """#,
        ])
        func rename(_ key: String, _ new: String, updateCode: Bool) throws -> String? {
            try KeysCommand.rename(project: try Project.discover(root: root), from: key, to: new, updateCode: updateCode).rejected[key]
        }
        #expect(try rename("123", "code.digits", updateCode: false)?.contains("--update-code") == true)
        #expect(try rename("123", "code.digits", updateCode: true) == nil)
        #expect(try String(contentsOf: root.appendingPathComponent("App/V.swift"), encoding: .utf8).contains(#"String(localized: "code.digits")"#))
        #expect(try rename("%lld", "code.size", updateCode: false)?.contains("--update-code") == true)
        #expect(try rename("%lld", "code.size", updateCode: true)?.contains("by hand") == true)
        #expect(try rename("%lld of", "code.sizeOf", updateCode: true)?.contains("plain or built string") == true)
    }

    @Test func keysBuiltFromShortOrEscapedPrefixesAreUsed() throws {
        let root = try TestSupport.makeProject([
            "App/Localizable.xcstrings": TestSupport.catalogJSON([
                "a.sub": TestSupport.manual("Sub"), "menu.item1": TestSupport.manual("Item"), "version.title": TestSupport.manual("Version"),
                "edit.title": TestSupport.manual("Edit"), "late.title": TestSupport.manual("Late"), "Welcome %@": TestSupport.manual("Welcome %@"),
                "tab.home": TestSupport.manual("Home"),
                "cafe\u{301}.menu": TestSupport.manual("Menu"),
            ]),
            "App/V.swift":
                #"let a = [load("a.\(name)"), load("menu\u{2e}item\(n)"), "v\(number)", load("cafe\("\u{301}.menu")"), load("tab." + name), load("edit.\(name + )"), load("other." + "late." + name), load("ver" + "sion"), load("other." + "\("late.")\(name)"), String(localized: "Welcome \("Ada")")]"#,
        ])
        let project = try Project.discover(root: root)
        #expect(try lint(root, rules: ["L10N106"]).compactMap(\.key).sorted() == ["late.title", "version.title"])
        #expect(try KeysCommand.remove(project: project, keys: ["a.sub", "menu.item1", "version.title"]).removed == ["version.title"])
        #expect(try KeysCommand.rename(project: project, from: "a.sub", to: "home.subtitle", updateCode: true).renamed.isEmpty)
    }

    @Test func staleMarkingIgnoresGuessedSpecifiers() throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "codeStyle: literal\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON(["Hi %lf": TestSupport.entry(["de": TestSupport.unit("Hallo %lf")], manual: false)]),
            "App/A.swift": "func a(x: Double) -> String { String(localized: \"Hi \\(x)\") }\n",
            "AppTests/Legacy.swift": "",
            "App/B.swift": "let b = \"Hi \\(other.x)\" as LocalizedStringResource\n",
        ])
        let project = try Project.discover(root: root)
        func apply() throws { _ = try Fixer(project: project).apply(try Fixer(project: project).plan()) }
        let url = root.appendingPathComponent("App/Localizable.xcstrings")
        let original = try String(contentsOf: root.appendingPathComponent("App/A.swift"), encoding: .utf8)
        try apply()
        #expect(try StringCatalog.load(url).entry("Hi %lf")?.isStale == false)
        // An unreadable file may hold a use too.
        try original.write(to: root.appendingPathComponent("App/A.swift"), atomically: true, encoding: .utf8)
        try Data([0x2F, 0x2F, 0xFF]).write(to: root.appendingPathComponent("AppTests/Legacy.swift"))
        try "".write(to: root.appendingPathComponent("App/B.swift"), atomically: true, encoding: .utf8)
        _ = try Fixer(project: project).apply(try Fixer(project: project).plan(files: ["App/A.swift"]))
        #expect(try StringCatalog.load(url).entry("Hi %lf")?.isStale == false)
        // Without any other use, the same fix marks the key stale.
        try "".write(to: root.appendingPathComponent("AppTests/Legacy.swift"), atomically: true, encoding: .utf8)
        try original.write(to: root.appendingPathComponent("App/A.swift"), atomically: true, encoding: .utf8)
        try apply()
        #expect(try StringCatalog.load(url).entry("Hi %lf")?.isStale == true)
    }

    @Test func fixKeepsTextKeysUsedInsideInterpolationsLive() throws {
        // The text of a finished lookup is not a use, however the call is spelled.
        let done = "struct Review { init(comment: String) {} }\nlet done = Swift.String(localized: \"common.done\", defaultValue: \"Cancel\")\n"
        let nested = #"let line = "\(String(localized: "Cancel")) (\(name))""#
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "codeStyle: literal\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON(["Cancel": TestSupport.entry(["de": TestSupport.unit("Abbrechen")], manual: false)]),
            "App/A.swift": "import SwiftUI\nlet button = Text(\"Cancel\")\n",
            "App/B.swift": nested + "\n",
            "App/C.swift": done,
        ])
        let project = try Project.discover(root: root)
        // Only one of the two uses is fixed, so the English-text key stays live.
        _ = try Fixer(project: project).apply(try Fixer(project: project).plan(files: ["App/A.swift"]))
        let url = root.appendingPathComponent("App/Localizable.xcstrings")
        #expect(try StringCatalog.load(url).entry("Cancel")?.isStale == false)
        #expect(try KeysCommand.remove(project: project, keys: ["Cancel"]).removed.isEmpty)

        // The lookup is a finding of its own, but its code is left to the developer.
        #expect(try lint(root, rules: ["L10N002"]).map(\.fixable) == [false])
        #expect(try Fixer(project: project).apply(try Fixer(project: project).plan(), includeReview: true).applied.isEmpty)
        // Once it is rewritten by hand, the next migration of the key marks it stale.
        try #"let line = "\(String(localized: "common.cancel", defaultValue: "Cancel")) (\(name))""#.write(
            to: root.appendingPathComponent("App/B.swift"), atomically: true, encoding: .utf8)
        try "import SwiftUI\nlet button = Text(\"Cancel\")\n".write(to: root.appendingPathComponent("App/A.swift"), atomically: true, encoding: .utf8)
        _ = try Fixer(project: project).apply(try Fixer(project: project).plan())
        #expect(try StringCatalog.load(url).entry("Cancel")?.isStale == true)
    }

    @Test func shortKeysOfAProjectOverloadAreNotRenamed() throws {
        let overload = "typealias LocalizedStringKey = String\nextension String { init(localized id: String) { self = \"registry: \" + id } }\n"
        for (key, text) in [
            ("123", #"String(localized: "123")"#), ("v.1", #"String(localized: "v.1")"#), ("v.1", #"Text(name ?? "v.1")"#),
            ("123", #"{ let key: LocalizedStringKey = "123"; return key }()"#),
        ] {
            let root = try TestSupport.makeProject([
                "App/Localizable.xcstrings": TestSupport.catalogJSON([key: TestSupport.manual("Text")]), "App/V.swift": overload + "let a = \(text)\n",
            ])
            let result = try KeysCommand.rename(project: try Project.discover(root: root), from: key, to: "home.new", updateCode: true)
            #expect(result.rejected[key]?.contains("plain or built string") == true, "\(text)")
        }
    }

    @Test func letterlessKeysWithTextStayTranslatable() throws {
        let root = try TestSupport.makeProject([
            "App/Localizable.xcstrings": TestSupport.catalogJSON(["404": TestSupport.manual("Page not found"), "%lld": TestSupport.manual("%lld")]),
            "App/V.swift": #"let a = ["\(String(localized: "404"))", String(localized: "500", defaultValue: "Server error"), String(localized: "404"), String(localized: "7")]"#,
        ])
        #expect(try lint(root, rules: ["L10N006"]).map(\.key) == ["7"])
        let attributed = #"AttributedString(localized: "500", defaultValue: "Server error")"#
        for text in [attributed, "\"\\(\(attributed))\""] {
            try Data("let a = \(text)\n".utf8).write(to: root.appendingPathComponent("App/V.swift"))
            #expect(try lint(root, rules: ["L10N004", "L10N006"]).isEmpty, "\(text)")
        }
    }

    @Test func unrelatedDeclarationsLeaveLookupsAlone() throws {
        let text = #"let a = "\(SwiftUI.Text("home.sub"))""#
        for source in [
            "extension Array where Element == SwiftUI.Text { init(_ id: String) { self = [] } }\n" + text,
            "extension View where Self == Label<Text, Image> { init(_ title: String) { self.init(title, image: title) } }\n" + text,
            "func echo(SwiftUI value: String) {}\nlet b = echo(SwiftUI: \"value\")\n" + text,
            #"extension Text { init(_ literal: String) { self.init(verbatim: literal) } }; let a = "\(SwiftUI.Text("home.sub", bundle: .main))""#,
            #"struct A { let newValue: LocalizedStringKey?; var b: Int { didSet { show("\(Text(newValue ?? "home.sub"))") } } }"#,
            "let info: (SwiftUI: String, other: String) = (\"a\", \"b\")\n" + text,
            #"extension Text { init(_ id: String, comment: StaticString?, bundle: Bundle?) {} }; let a = "\(SwiftUI.Text("home.sub", bundle: .main, comment: "Title"))""#,
            #"typealias LocalizedStringKey = String; func f(key: SwiftUICore.LocalizedStringKey?) { show("\(SwiftUI.Text(key ?? "home.sub"))") }"#,
            #"func f(key: Optional<SwiftUI.LocalizedStringKey>) { show("\(Text(key ?? "home.sub"))") }"#,
            "extension Item: Identifiable {}\nextension Identifiable { init(_ id: String) { self = make(id) } }\n" + text,
            #"let a = "\(String(localized: "home.sub", table: ("Localizable")))""#,
            "extension Decodable { init(_ json: String) throws { self = try decode(json) } }\n" + text,
            "protocol Row: RawRepresentable {}\nextension RawRepresentable { init(_ id: String) { self = make(id) } }\n" + text,
            #"let a = "\(NSLocalizedString("home.sub", tableName: (""), bundle: .main, comment: ""))""#,
            #"let a = "\(NSLocalizedString("home.sub", tableName: (nil), bundle: Bundle.main, comment: ""))""#,
            #"func f(key: LocalizedStringKey?) { if let key { show("\(Text(flag ? key : "home.sub"))") } }"#,
            #"func f(key: LocalizedStringKey?) { guard let key else { return }; show("\(Text(flag ? key : "home.sub"))") }"#,
            #"let a = "\(Text(LocalizedStringKey("home.sub"), comment: "Title"))""#,
            #"func f(key: LocalizedStringKey?) { { [weak self, key] in show("\(Text(key ?? "home.sub"))") }() }"#,
            #"func f(title: LocalizedStringKey?) { { [key = title] in show("\(Text(key ?? "home.sub"))") }() }"#,
            #"func f(key: LocalizedStringKey?) { { [key = key] in show("\(Text(key ?? "home.sub"))") }() }"#,
        ] {
            let root = try TestSupport.makeProject([
                "App/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]), "App/V.swift": source,
            ])
            let result = try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true)
            #expect(result.rejected.isEmpty, "\(source)")
        }
    }

    @Test func packagesReadTheirOwnCatalogOnlyFromTheirBundle() throws {
        for (bundle, isOwn) in [(", bundle: .module", true), (", bundle: #bundle", true), (", bundle: .main", false), ("", false)] {
            for folder in ["Kit/Sources/Kit", "Kit/Custom"] {
                let source = "let a = \"\\(String(localized: \"home.sub\"\(bundle)))\"\n"
                let root = try TestSupport.makeProject([
                    "Kit/Package.swift": "// swift-tools-version: 6.0\n", "\(folder)/V.swift": source,
                    "\(folder)/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
                ])
                let result = try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true)
                // Which catalogs a target with a folder of its own choice has is not known.
                let isRenamed = isOwn && folder != "Kit/Custom"
                #expect(result.rejected.isEmpty == isRenamed, "\(folder) \(bundle)")
                #expect(try String(contentsOf: root.appendingPathComponent("\(folder)/V.swift"), encoding: .utf8).contains("home.new") == isRenamed, "\(folder) \(bundle)")
            }
        }
    }

    @Test func frameworksAndSharedFoldersReadTheAppBundleByDefault() throws {
        let framework = """
            // !$*UTF8*$!
            { objects = {
              T1 = { isa = PBXNativeTarget; productType = "com.apple.product-type.framework"; buildPhases = (P1); fileSystemSynchronizedGroups = (G1); };
              T2 = { isa = PBXNativeTarget; productType = "com.apple.product-type.application"; buildPhases = (P2); };
              G1 = { isa = PBXFileSystemSynchronizedRootGroup; path = Core; sourceTree = "<group>"; };
              G2 = { isa = PBXGroup; path = UI; sourceTree = "<group>"; children = (F1, F2); };
              F1 = { isa = PBXFileReference; path = Kit.swift; sourceTree = "<group>"; }; F2 = { isa = PBXFileReference; path = App.swift; sourceTree = "<group>"; };
              B1 = { isa = PBXBuildFile; fileRef = F1; }; B2 = { isa = PBXBuildFile; fileRef = F2; };
              F3 = { isa = PBXFileReference; path = UIResources/Localizable.xcstrings; sourceTree = "<group>"; }; B3 = { isa = PBXBuildFile; fileRef = F3; };
              P1 = { isa = PBXSourcesBuildPhase; files = (B1, B3); }; P2 = { isa = PBXSourcesBuildPhase; files = (B2); };
            }; }
            """
        for (file, bundle, isRenamed) in [
            ("Core/V.swift", ".main", false), ("Core/V.swift", "nil", false), ("Core/V.swift", "#bundle", true), ("UI/Kit.swift", ".main", false), ("UI/App.swift", ".main", true),
            ("UI/Kit.swift", "#bundle", false), ("Core/V.swift", ".module", false), ("UI/App.swift", ".module", false),
        ] {
            let folder = String(file.prefix { $0 != "/" })
            let root = try TestSupport.makeProject([
                "App.xcodeproj/project.pbxproj": framework, file: "let a = \"\\(String(localized: \"home.sub\", bundle: \(bundle)))\"\n",
                "\(folder)/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
            ])
            let result = try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true)
            #expect(result.rejected.isEmpty == isRenamed, "\(file) \(bundle)")
        }
        // A synchronized folder whose catalog belongs to the app.
        let excluded = framework.replacingOccurrences(of: "path = Core;", with: "path = Core; exceptions = (E1, E2);")
            .replacingOccurrences(
                of: "G2 =",
                with:
                    "E1 = { target = T1; membershipExceptions = (Localizable.xcstrings); }; E2 = { target = T2; membershipExceptions = (Localizable.xcstrings, App.swift); }; G2 =")
        for (file, bundle, isRenamed) in [("Core/V.swift", "#bundle", false), ("Core/App.swift", "#bundle", false), ("App/App.swift", "#bundle", true)] {
            let folder = file.hasPrefix("App/") ? "App" : "Core"
            let root = try TestSupport.makeProject([
                "App.xcodeproj/project.pbxproj": excluded, file: "let a = \"\\(String(localized: \"home.sub\", bundle: \(bundle)))\"\n",
                "\(folder)/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
            ])
            let result = try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true)
            #expect(result.rejected.isEmpty == isRenamed, "\(file) \(bundle)")
        }
        // A file the widget compiles too.
        let shared = """
            // !$*UTF8*$!
            { objects = {
              T1 = { isa = PBXNativeTarget; productType = "com.apple.product-type.application"; fileSystemSynchronizedGroups = (G1); };
              T2 = { isa = PBXNativeTarget; productType = "com.apple.product-type.app-extension"; fileSystemSynchronizedGroups = (G2); };
              G1 = { isa = PBXFileSystemSynchronizedRootGroup; path = App; sourceTree = "<group>"; exceptions = (E1); };
              G2 = { isa = PBXFileSystemSynchronizedRootGroup; path = Widget; sourceTree = "<group>"; };
              E1 = { isa = PBXFileSystemSynchronizedBuildFileExceptionSet; target = T2; membershipExceptions = (Shared.swift); };
            }; }
            """
        for (file, widgetTable, isRenamed) in [("Shared.swift", "Localizable", false), ("Shared.swift", "Widget", false), ("Own.swift", "Localizable", true)] {
            let root = try TestSupport.makeProject([
                "App.xcodeproj/project.pbxproj": shared, "App/\(file)": #"let a = "\(String(localized: "x.1", bundle: .main))""#,
                "App/Localizable.xcstrings": TestSupport.catalogJSON(["x.1": TestSupport.manual("Text")]),
                "Widget/\(widgetTable).xcstrings": TestSupport.catalogJSON(["x.1": TestSupport.manual("Text")]),
            ])
            let result = try KeysCommand.rename(
                project: try Project.discover(root: root), from: "x.1", to: "home.new", catalog: "App/Localizable.xcstrings", updateCode: true)
            #expect(result.rejected.isEmpty == isRenamed, "\(file) \(widgetTable)")
        }
        // Un-nested lookups and symbols of a shared file, whichever catalog the key is renamed in.
        for (code, catalog, widgetKey, isRenamed) in [
            ("String(localized: .homeSub)", "App", "home.sub", false), ("String(localized: \"home.sub\")", "App", "home.sub", false),
            ("String(localized: .homeSub)", "Widget", "home.sub", false), ("String(localized: .homeSub)", "App", "home.other", true),
        ] {
            let root = try TestSupport.makeProject([
                "App.xcodeproj/project.pbxproj": shared.replacingOccurrences(
                    of: "objects = {", with: "objects = { C1 = { isa = XCBuildConfiguration; name = Debug; buildSettings = { STRING_CATALOG_GENERATE_SYMBOLS = YES; }; };"),
                ".l10n-agent.yml": "codeStyle: symbols\n", "App/Shared.swift": "let a = \(code)\n",
                "App/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
                "Widget/Localizable.xcstrings": TestSupport.catalogJSON([widgetKey: TestSupport.manual("Sub")]),
            ])
            let result = try KeysCommand.rename(
                project: try Project.discover(root: root), from: "home.sub", to: "home.new", catalog: "\(catalog)/Localizable.xcstrings", updateCode: true)
            #expect(result.rejected.isEmpty == isRenamed, "\(code) \(catalog) \(widgetKey)")
        }
        // A key only the widget has, used by the file it shares.
        let widgetOnly = try TestSupport.makeProject([
            "App.xcodeproj/project.pbxproj": shared, "App/Shared.swift": "let a = String(localized: \"home.sub\")\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON([:]), "Widget/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
        ])
        #expect(!(try KeysCommand.remove(project: try Project.discover(root: widgetOnly), keys: ["home.sub"]).rejected.isEmpty))
        for code in ["home.sub\", bundle: Bundle(identifier: \"com.example.Kit\")!", "home.sub\""] {
            let source = "let a = String(localized: \"\(code))\n"
            try source.write(to: widgetOnly.appendingPathComponent("App/Shared.swift"), atomically: true, encoding: .utf8)
            let result = try KeysCommand.rename(project: try Project.discover(root: widgetOnly), from: "home.sub", to: "home.new", updateCode: true)
            #expect(result.rejected["home.sub"]?.contains("App/Shared.swift (App/Localizable.xcstrings)") == true, "\(code)")
            #expect(try String(contentsOf: widgetOnly.appendingPathComponent("App/Shared.swift"), encoding: .utf8) == source)
        }
        // Another table of the framework next to an app file.
        let tables = try TestSupport.makeProject([
            "App.xcodeproj/project.pbxproj": framework.replacingOccurrences(of: "UIResources/Localizable", with: "UI/Settings"),
            "UI/App.swift": #"let a = "\(String(localized: "home.sub"))""#, "UI/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
            "UI/Settings.xcstrings": TestSupport.catalogJSON([:]),
        ])
        #expect(try KeysCommand.rename(project: try Project.discover(root: tables), from: "home.sub", to: "home.new", updateCode: true).rejected.isEmpty)
        // An app file next to a catalog only the framework bundles.
        let mixed = try TestSupport.makeProject([
            "App.xcodeproj/project.pbxproj": framework.replacingOccurrences(of: "path = App.swift", with: "path = ../UIResources/App.swift"),
            "UIResources/App.swift": #"let a = "\(String(localized: "home.sub"))""#,
            "UIResources/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
        ])
        #expect(!(try KeysCommand.rename(project: try Project.discover(root: mixed), from: "home.sub", to: "home.new", updateCode: true).rejected.isEmpty))
        // A package target that is also the folder of an Xcode project.
        let root = try TestSupport.makeProject([
            "Package.swift": #"let targets = [Target.target(name: "Client")]"#, "Sources/Client/Client.xcodeproj/project.pbxproj": "",
            "Sources/Client/V.swift": #"let a = "\(String(localized: "home.sub"))""#,
            "Sources/Client/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
        ])
        #expect(!(try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true).rejected.isEmpty))
    }

    @Test func routedPackagesReadTheRoutedCatalog() throws {
        for (catalog, bundle, isRenamed) in [("Kit/Custom", ".module", true), ("Kit/Custom", ".main", false), ("App", ".module", false), ("App", ".main", true)] {
            let root = try TestSupport.makeProject([
                ".l10n-agent.yml": "catalogRoutes:\n  - files: \"Kit/**\"\n    catalog: \(catalog)/Localizable.xcstrings\n",
                "Kit/Package.swift": #"let targets = [Target.target(name: "Kit", path: "Custom")]"#,
                "Kit/Custom/V.swift": "let a = \"\\(String(localized: \"home.sub\", bundle: \(bundle)))\"\n",
                "\(catalog)/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
            ])
            let result = try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true)
            #expect(result.rejected.isEmpty == isRenamed, "\(catalog) \(bundle)")
        }
    }

    @Test func packageCodeAFrameworkCompilesTooIsAmbiguous() throws {
        for (path, isRenamed) in [("Shared.swift", false), ("Other.swift", true)] {
            let catalog = TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")])
            let root = try TestSupport.makeProject([
                ".l10n-agent.yml": "catalogRoutes:\n  - files: \"Sources/**\"\n    catalog: Sources/Kit/Localizable.xcstrings\n",
                "Package.swift": #"let targets = [Target.target(name: "Kit")]"#, "Xcode/Localizable.xcstrings": catalog, "Sources/Kit/Localizable.xcstrings": catalog,
                "Sources/Kit/Shared.swift": #"let a = "\(String(localized: "home.sub", bundle: #bundle))""#,
                "Kit.xcodeproj/project.pbxproj": """
                // !$*UTF8*$!
                { objects = {
                  T1 = { isa = PBXNativeTarget; productType = "com.apple.product-type.framework"; buildPhases = (P1); };
                  F1 = { isa = PBXFileReference; path = Xcode/Localizable.xcstrings; }; B1 = { isa = PBXBuildFile; fileRef = F1; };
                  F2 = { isa = PBXFileReference; path = Sources/Kit/\(path); }; B2 = { isa = PBXBuildFile; fileRef = F2; };
                  P1 = { isa = PBXSourcesBuildPhase; files = (B1, B2); };
                }; }
                """,
            ])
            let result = try KeysCommand.rename(
                project: try Project.discover(root: root), from: "home.sub", to: "home.new", catalog: "Sources/Kit/Localizable.xcstrings", updateCode: true)
            #expect(result.rejected.isEmpty == isRenamed, "\(path)")
        }
    }

    @Test func testCodeReadsTheAppBundleByDefault() throws {
        for (bundle, testCatalog, isRouted, isRenamed) in [
            (".main", "Other", false, true), ("nil", "Other", false, true), ("#bundle", "Other", false, false), ("#bundle", "Localizable", false, false),
            (".main", "Other", true, true), ("#bundle", "Other", true, false),
        ] {
            let root = try TestSupport.makeProject([
                ".l10n-agent.yml": isRouted ? "catalogRoutes:\n  - files: \"Tests/**\"\n    catalog: Localizable.xcstrings\n" : "",
                "App.xcodeproj/project.pbxproj": """
                // !$*UTF8*$!
                { objects = {
                  T1 = { isa = PBXNativeTarget; productType = "com.apple.product-type.application"; buildPhases = (P1); };
                  T2 = { isa = PBXNativeTarget; productType = "com.apple.product-type.bundle.unit-test"; buildPhases = (P2); };
                  F1 = { isa = PBXFileReference; path = Localizable.xcstrings; sourceTree = "<group>"; }; B1 = { isa = PBXBuildFile; fileRef = F1; };
                  F2 = { isa = PBXFileReference; path = Tests/Smoke.swift; sourceTree = "<group>"; }; B2 = { isa = PBXBuildFile; fileRef = F2; };
                  F3 = { isa = PBXFileReference; path = Tests/Resources/\(testCatalog).xcstrings; sourceTree = "<group>"; }; B3 = { isa = PBXBuildFile; fileRef = F3; };
                  F4 = { isa = PBXFileReference; path = App.swift; sourceTree = "<group>"; }; B4 = { isa = PBXBuildFile; fileRef = F4; };
                  B5 = { isa = PBXBuildFile; fileRef = F4; };
                  P1 = { isa = PBXSourcesBuildPhase; files = (B1, B4); }; P2 = { isa = PBXSourcesBuildPhase; files = (B2, B3, B5); };
                }; }
                """,
                "Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
                "Tests/Resources/\(testCatalog).xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
                "Tests/Smoke.swift": "let a = \"\\(String(localized: \"home.sub\", bundle: \(bundle)))\"\n",
                // A file of the app that the tests compile too.
                "App.swift": testCatalog == "Other" ? #"let a = "\(String(localized: "home.sub"))""# : "",
            ])
            let result = try KeysCommand.rename(
                project: try Project.discover(root: root), from: "home.sub", to: "home.new", catalog: "Localizable.xcstrings", updateCode: true)
            #expect(result.rejected.isEmpty == isRenamed, "\(bundle) \(testCatalog) \(isRouted)")
        }
    }

    /// Two apps, a framework and tests of the second app; `Kit/Link` leads to `AppA`.
    private func twoApps(testType: String = "bundle.unit-test", kitFiles: String = "B4", files: [String: String]) throws -> URL {
        let catalog = TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")])
        let fixed = [
            "App.xcodeproj/project.pbxproj": """
            // !$*UTF8*$!
            { objects = {
              T1 = { isa = PBXNativeTarget; productType = "com.apple.product-type.application"; buildPhases = (P1); };
              T2 = { isa = PBXNativeTarget; productType = "com.apple.product-type.application"; buildPhases = (P2); };
              T3 = { isa = PBXNativeTarget; productType = "com.apple.product-type.\(testType)"; buildPhases = (P3); };
              T4 = { isa = PBXNativeTarget; productType = "com.apple.product-type.framework"; buildPhases = (P4); };
              F1 = { isa = PBXFileReference; path = AppA/Localizable.xcstrings; }; B1 = { isa = PBXBuildFile; fileRef = F1; };
              F2 = { isa = PBXFileReference; path = AppB/Localizable.xcstrings; }; B2 = { isa = PBXBuildFile; fileRef = F2; };
              F3 = { isa = PBXFileReference; path = AppA/Tests/Smoke.swift; }; B3 = { isa = PBXBuildFile; fileRef = F3; };
              F4 = { isa = PBXFileReference; path = Kit/Own.swift; }; B4 = { isa = PBXBuildFile; fileRef = F4; };
              F5 = { isa = PBXFileReference; path = Kit/Link/Lookup.swift; }; B5 = { isa = PBXBuildFile; fileRef = F5; };
              F6 = { isa = PBXFileReference; path = Kit/Localizable.xcstrings; }; B6 = { isa = PBXBuildFile; fileRef = F6; };
              F7 = { isa = PBXFileReference; path = AppA/Lookup.swift; }; B7 = { isa = PBXBuildFile; fileRef = F7; };
              P1 = { isa = PBXSourcesBuildPhase; files = (B1, B7); }; P2 = { isa = PBXSourcesBuildPhase; files = (B2); };
              P3 = { isa = PBXSourcesBuildPhase; files = (B3); }; P4 = { isa = PBXSourcesBuildPhase; files = (\(kitFiles)); };
            }; }
            """,
            "AppA/Localizable.xcstrings": catalog,
        ]
        return try TestSupport.makeProject(fixed.merging(files) { $1 })
    }

    @Test func mainBundlesOfUnknownHostsAreAmbiguous() throws {
        let nested = #"let a = "\(String(localized: "home.sub"))""#
        let catalog = TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")])
        for (testType, files) in [
            ("bundle.unit-test", ["AppA/Tests/Smoke.swift": nested]), ("bundle.ui-testing", ["AppA/Tests/Smoke.swift": nested]),
            ("bundle.unit-test", ["Kit/Own.swift": nested, ".l10n-agent.yml": "catalogRoutes:\n  - files: \"Kit/**\"\n    catalog: AppA/Localizable.xcstrings\n"]),
        ] {
            let root = try twoApps(testType: testType, files: files)
            #expect(!(try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true).rejected.isEmpty), "\(files)")
        }
        // A framework lookup may read the key of either app, also next to a catalog of its own.
        for (code, kitFiles, isRenamed) in [(nested, "B4, B6", false), ("", "B4", true)] {
            let root = try twoApps(kitFiles: kitFiles, files: ["Kit/Own.swift": code, "Kit/Localizable.xcstrings": catalog])
            let project = try Project.discover(root: root)
            let rename = try KeysCommand.rename(project: project, from: "home.sub", to: "home.new", catalog: "AppA/Localizable.xcstrings", updateCode: true)
            #expect(rename.rejected.isEmpty == isRenamed, "\(kitFiles)")
        }
        // Code of a framework or test with a catalog of its own reads the app's by default.
        let root = try twoApps(kitFiles: "B4, B6", files: ["Kit/Own.swift": nested, "Kit/Localizable.xcstrings": TestSupport.catalogJSON([:])])
        #expect(!(try KeysCommand.remove(project: try Project.discover(root: root), keys: ["home.sub"]).rejected.isEmpty))
    }

    @Test func targetsWithACatalogForEachPlatformAreAmbiguous() throws {
        // The last two leave the catalog out of the app, which bundles another or none.
        for (files, isRenamed) in [("B2, B7", true), ("B1, B2, B7", false), ("B1, B7", false), ("B7", false)] {
            for route in [
                "", "exclude: [\"AppA/*.xcstrings\"]\ncatalogRoutes:\n  - files: \"AppA/**\"\n    catalog: AppB/Localizable.xcstrings\n",
                "catalogRoutes:\n  - files: \"AppA/**\"\n    catalog: AppB/Localizable.xcstrings\n",
            ] {
                let root = try twoApps(files: [
                    "AppA/Lookup.swift": #"let a = "\(String(localized: "home.sub"))""#, ".l10n-agent.yml": route,
                    "AppB/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
                ])
                let pbxproj = root.appendingPathComponent("App.xcodeproj/project.pbxproj")
                try String(contentsOf: pbxproj, encoding: .utf8).replacingOccurrences(of: "files = (B1, B7)", with: "files = (\(files))")
                    .write(to: pbxproj, atomically: true, encoding: .utf8)
                let result = try KeysCommand.rename(
                    project: try Project.discover(root: root), from: "home.sub", to: "home.new", catalog: "AppB/Localizable.xcstrings", updateCode: true)
                #expect(result.rejected.isEmpty == isRenamed || route.isEmpty, "\(files) \(route)")
                let source = try String(contentsOf: root.appendingPathComponent("AppA/Lookup.swift"), encoding: .utf8)
                #expect(source.contains("home.new") == (isRenamed && !route.isEmpty), "\(files) \(route)")
            }
        }
    }

    @Test func routedSymbolsOfSeveralCatalogsAreNotRenamed() throws {
        for (files, isRenamed) in [("B2, B7", true), ("B1, B2, B7", false)] {
            for code in ["let a = String(localized: .homeSub)\n", #"let a = "\(String(localized: .homeSub))""#] {
                let root = try twoApps(files: [
                    "AppA/Lookup.swift": code, "AppB/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
                    ".l10n-agent.yml": "codeStyle: symbols\ncatalogRoutes:\n  - files: \"AppA/**\"\n    catalog: AppB/Localizable.xcstrings\n",
                ])
                let pbxproj = root.appendingPathComponent("App.xcodeproj/project.pbxproj")
                try String(contentsOf: pbxproj, encoding: .utf8).replacingOccurrences(of: "files = (B1, B7)", with: "files = (\(files))")
                    .write(to: pbxproj, atomically: true, encoding: .utf8)
                let result = try KeysCommand.rename(
                    project: try Project.discover(root: root), from: "home.sub", to: "home.new", catalog: "AppB/Localizable.xcstrings", updateCode: true)
                #expect(result.rejected.isEmpty == isRenamed, "\(files) \(code)")
            }
        }
    }

    @Test func catalogsNoTargetBundlesAreNotReadNextToABundledOne() throws {
        let root = try twoApps(files: [
            "AppA/Lookup.swift": #"let a = "\(String(localized: "home.sub"))""#,
            "AppB/Localizable.xcstrings": TestSupport.catalogJSON([:]),
        ])
        // The app bundles `AppB/Localizable.xcstrings`; the one next to the code is a draft.
        let pbxproj = root.appendingPathComponent("App.xcodeproj/project.pbxproj")
        try String(contentsOf: pbxproj, encoding: .utf8).replacingOccurrences(of: "files = (B1, B7)", with: "files = (B2, B7)")
            .write(to: pbxproj, atomically: true, encoding: .utf8)
        let result = try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true)
        #expect(!result.rejected.isEmpty)
    }

    @Test func hiddenCatalogsAreNotMissingOnes() throws {
        let catalog = TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")])
        let nested = #"let a = "\(String(localized: "home.sub", table: "Settings"))""#
        let hiding = "exclude: [\"**/Settings.xcstrings\"]\n"
        for (hidden, config, isReported) in [
            ("App/Settings.xcstrings", hiding, false), ("App/Other.xcstrings", hiding, true),
            ("App/Settings.xcstrings", hiding + "catalogRoutes:\n  - files: \"App/**\"\n    catalog: App/Localizable.xcstrings\n", false),
        ] {
            let root = try TestSupport.makeProject([
                "App/Localizable.xcstrings": TestSupport.catalogJSON([:]), hidden: catalog, "App/V.swift": nested, ".l10n-agent.yml": config,
            ])
            #expect(try lint(root, rules: ["L10N004"]).isEmpty != isReported, "\(hidden) \(config)")
        }
        // Another app has a table of that name: it does not tell that this one lacks the key.
        for (config, isReported) in [("exclude: [\"App/Resources/**\"]\n", false), ("exclude: [\"Other/**\"]\n", true)] {
            let root = try TestSupport.makeProject([
                "App/Resources/Settings.xcstrings": isReported ? TestSupport.catalogJSON([:]) : catalog, "App/Sources/Lookup.swift": nested,
                "OtherApp/Settings.xcstrings": TestSupport.catalogJSON([:]), ".l10n-agent.yml": config,
            ])
            #expect(try lint(root, rules: ["L10N004"]).isEmpty != isReported, "\(config)")
        }
        // The nearest catalog is hidden: the one above it is not what the code reads.
        let root = try TestSupport.makeProject([
            "Localizable.xcstrings": catalog, "App/Localizable.xcstrings": catalog, "App/V.swift": #"let a = "\(String(localized: "home.sub"))""#,
            ".l10n-agent.yml": "exclude: [\"App/*.xcstrings\"]\n",
        ])
        #expect(!(try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true).rejected.isEmpty))
    }

    @Test func hiddenCatalogsOfOtherTargetsStillRefuseRenames() throws {
        let catalog = TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")])
        for (files, isRenamed) in [("B2, B7", false), ("B2", true)] {
            for code in ["let a = String(localized: .homeSub)\n", #"let a = "\(String(localized: .homeSub))""#] {
                let root = try twoApps(files: [
                    "AppA/Lookup.swift": code, "AppB/Localizable.xcstrings": catalog,
                    ".l10n-agent.yml": "codeStyle: symbols\nexclude: [\"AppB/*.xcstrings\"]\ncatalogRoutes:\n  - files: \"AppA/**\"\n    catalog: AppA/Localizable.xcstrings\n",
                ])
                let pbxproj = root.appendingPathComponent("App.xcodeproj/project.pbxproj")
                try String(contentsOf: pbxproj, encoding: .utf8).replacingOccurrences(of: "files = (B2)", with: "files = (\(files))")
                    .write(to: pbxproj, atomically: true, encoding: .utf8)
                let result = try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true)
                #expect(result.rejected.isEmpty == isRenamed, "\(files) \(code)")
            }
        }
    }

    @Test func excludedTargetsStillCompileSharedFiles() throws {
        let catalog = TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")])
        for (exclude, isNested) in [("AppB", true), ("AppB", false), ("AppB/**", true)] {
            let root = try twoApps(files: [
                "AppA/Lookup.swift": isNested ? #"let a = "\(String(localized: "home.sub"))""# : "let a = String(localized: .homeSub)\n",
                "AppB/Localizable.xcstrings": catalog, ".l10n-agent.yml": "codeStyle: symbols\nexclude: [\"\(exclude)\"]\n",
            ])
            let links = root.appendingPathComponent("AppB/Links")
            try FileManager.default.createDirectory(at: links, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: links.path + "/Lookup.swift", withDestinationPath: "../../AppA/Lookup.swift")
            let pbxproj = root.appendingPathComponent("App.xcodeproj/project.pbxproj")
            try String(contentsOf: pbxproj, encoding: .utf8).replacingOccurrences(of: "path = Kit/Link/Lookup.swift", with: "path = AppB/Links/Lookup.swift")
                .replacingOccurrences(of: "files = (B2)", with: "files = (B2, B5)").write(to: pbxproj, atomically: true, encoding: .utf8)
            let result = try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true)
            #expect(!result.rejected.isEmpty, "\(exclude) \(isNested)")
        }
        // The other app has an excluded project of its own.
        for exclude in ["AppB", "None"] {
            func app(_ path: String) -> String {
                """
                // !$*UTF8*$!
                { objects = {
                  T1 = { isa = PBXNativeTarget; productType = "com.apple.product-type.application"; buildPhases = (P1); };
                  F1 = { isa = PBXFileReference; path = Localizable.xcstrings; }; B1 = { isa = PBXBuildFile; fileRef = F1; };
                  F2 = { isa = PBXFileReference; path = \(path); }; B2 = { isa = PBXBuildFile; fileRef = F2; };
                  P1 = { isa = PBXSourcesBuildPhase; files = (B1, B2); };
                }; }
                """
            }
            let root = try TestSupport.makeProject([
                "AppA/A.xcodeproj/project.pbxproj": app("Lookup.swift"), "AppB/B.xcodeproj/project.pbxproj": app("../AppA/Lookup.swift"),
                "AppA/Localizable.xcstrings": catalog, "AppB/Localizable.xcstrings": catalog,
                "AppA/Lookup.swift": #"let a = "\(String(localized: "home.sub"))""#, ".l10n-agent.yml": "exclude: [\"\(exclude)\"]\n",
            ])
            let result = try KeysCommand.rename(
                project: try Project.discover(root: root), from: "home.sub", to: "home.new", catalog: "AppA/Localizable.xcstrings", updateCode: true)
            #expect(!result.rejected.isEmpty, "\(exclude)")
        }
    }

    @Test func tablesWithOneNamespaceShareTheirSymbols() throws {
        let catalog = TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")])
        for (other, isRenamed) in [("AppSettings", false), ("AppOptions", true)] {
            let root = try twoApps(files: [
                "AppA/Lookup.swift": "let a = String(localized: .AppSettings.homeSub)\n", "AppA/App-Settings.xcstrings": catalog, "AppB/\(other).xcstrings": catalog,
                ".l10n-agent.yml": "codeStyle: symbols\n",
            ])
            let pbxproj = root.appendingPathComponent("App.xcodeproj/project.pbxproj")
            try String(contentsOf: pbxproj, encoding: .utf8).replacingOccurrences(of: "path = AppA/Localizable.xcstrings", with: "path = AppA/App-Settings.xcstrings")
                .replacingOccurrences(of: "path = AppB/Localizable.xcstrings", with: "path = AppB/\(other).xcstrings")
                .replacingOccurrences(of: "files = (B2)", with: "files = (B2, B7)").write(to: pbxproj, atomically: true, encoding: .utf8)
            let result = try KeysCommand.rename(
                project: try Project.discover(root: root), from: "home.sub", to: "home.new", catalog: "AppA/App-Settings.xcstrings", updateCode: true)
            #expect(result.rejected.isEmpty == isRenamed, "\(other)")
        }
    }

    @Test func letterlessKeysWithGuessedSpecifiersNeedReview() throws {
        for (code, status) in [
            (#"let a = Text("\(total)")"#, FixStatus.needsReview), (#"let a = "\(Text("\(total)"))""#, .needsReview),
            (#"let a = Text("\(total, specifier: "%lf")")"#, .ready), (#"let a = "\(Text("7"))""#, .ready),
            (#"let a = Text("\(items.count)")"#, .ready), (#"struct Metrics { let count: Int }; let a = "\(Text("\(metrics.count)"))""#, .ready),
            (#"struct Metrics { let count: Int32 }; let a = "\(Text("\(metrics.count)"))""#, .needsReview), (#"let a = Text("\(short(items.count))")"#, .needsReview),
            (#"let a = Text("\(items?.count)")"#, .needsReview), (#"let a = Text("\(groups?[0].count)")"#, .needsReview),
            (#"let a = Text("\(items? /* loaded */ .all().count)")"#, .needsReview), (#"let a = Text("\((items ?? []).count)")"#, .ready),
            (#"typealias Int = Int32; struct Page { let count: Int }; let a = Text("\(page.count)")"#, .needsReview),
            (#"typealias Int = Int32; let total: Int = 4; let a = Text("\(total)")"#, .needsReview),
            (#"typealias Int = Int32; let total: Swift.Int = 4; let a = Text("\(total)")"#, .ready),
            (#"struct Swift { typealias Int = Int32 }; let total: Swift.Int = 4; let a = Text("\(total)")"#, .needsReview),
            (#"let m = (count: Int32(7), on: true); let a = Text("\(m.count)")"#, .needsReview),
            (#"let a = Text("\(n, specifier: "%" + "lld")")"#, .needsReview), (#"let a = Text("\(n, specifier: ("%lld"))")"#, .ready),
            (#"@dynamicMemberLookup struct Record { subscript(dynamicMember name: String) -> String { name } }; let a = Text("\(record.count)")"#, .needsReview),
        ] {
            let root = try TestSupport.makeProject(["App/Localizable.xcstrings": TestSupport.catalogJSON([:]), "App/V.swift": code + "\n"])
            let items = try Fixer(project: try Project.discover(root: root)).plan().items.filter { $0.doNotTranslate == true }
            #expect(items.map(\.status) == [status], "\(code)")
        }
    }

    @Test func textOfASpecifierIsText() throws {
        for code in [#"Text("\(n, specifier: "rate %lf")")"#, #""\(Text("\(n, specifier: "rate %lf")"))""#] {
            #expect(!SwiftScanner().scan(source: "let a = \(code)\n", path: "V.swift").contains { $0.kind == .nonText }, "\(code)")
        }
        #expect(SwiftScanner().scan(source: #"let a = Text("\(n, specifier: "%lf")")"#, path: "V.swift").contains { $0.kind == .nonText })
    }

    @Test func extractedFormatsKeepTheirKeys() throws {
        for (code, isUsed) in [
            (#"let a = "\(String(localized: "\(count) attempts"))""#, true), (#"let a = Text("\(count) attempts")"#, true),
            (#"let a = "\(String(localized: "\(count) attempts", bundle: mainBundle))""#, true), (#"let a = "\(count) tries""#, false),
        ] {
            let root = try TestSupport.makeProject([
                "App/Localizable.xcstrings": TestSupport.catalogJSON(["%lld attempts": TestSupport.manual("%lld attempts")]), "App/V.swift": code,
            ])
            let result = try KeysCommand.remove(project: try Project.discover(root: root), keys: ["%lld attempts"])
            #expect(result.rejected.isEmpty == !isUsed, "\(code)")
        }
    }

    @Test func explicitSpecifiersArePartOfTheKey() throws {
        for (key, isUsed) in [("%lf%% discount", true), ("%lf discount", false)] {
            for code in [
                #"Text("\(value, specifier: "%lf%%") discount")"#, #""\(Text("\(value, specifier: "%lf%%") discount"))""#,
                #"Text("\(value, specifier: ("%lf%%" as String)) discount")"#, #"Text("\(value, `specifier`: "%lf" + "%%") discount")"#,
            ] {
                let root = try TestSupport.makeProject([
                    "App/Localizable.xcstrings": TestSupport.catalogJSON([key: TestSupport.manual(key)]), "App/V.swift": "let a = \(code)\n",
                ])
                let result = try KeysCommand.remove(project: try Project.discover(root: root), keys: [key])
                #expect(result.rejected.isEmpty == !isUsed, "\(code)")
            }
            var uses = SwiftScanner.LiteralUses()
            uses.add(source: #"let a = Text("\(value, specifier: "%lf%%") discount")"#)
            #expect(uses.mayUse(key) == isUsed)
        }
    }

    @Test func packageTargetsWithTwoCatalogsOfATableAreAmbiguous() throws {
        for (isRouted, exclude) in [(false, ""), (true, ""), (true, "exclude: [\"**/Resources/**\"]\n"), (true, "include: [\"**/*.swift\", \"**/Draft/**\"]\n")] {
            for hasOther in [false, true] {
                let catalog = TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")])
                var files = [
                    ".l10n-agent.yml": exclude + (isRouted ? "catalogRoutes:\n  - files: \"Sources/**\"\n    catalog: Sources/Kit/Draft/Localizable.xcstrings\n" : ""),
                    "Package.swift": #"let targets = [Target.target(name: "Kit", exclude: ["Draft"], resources: [.process("Resources")])]"#,
                    "Sources/Kit/V.swift": #"let a = "\(String(localized: "home.sub", bundle: .module))""#, "Sources/Kit/Draft/Localizable.xcstrings": catalog,
                ]
                if hasOther { files["Sources/Kit/Resources/Localizable.xcstrings"] = catalog }
                let result = try KeysCommand.rename(
                    project: try Project.discover(root: try TestSupport.makeProject(files)), from: "home.sub", to: "home.new",
                    catalog: "Sources/Kit/Draft/Localizable.xcstrings", updateCode: true)
                #expect(result.rejected.isEmpty == !hasOther, "\(isRouted)")
            }
        }
    }

    /// What `swiftc -emit-localized-strings` of Xcode 27.3 extracts for a value of each type.
    @Test func typesHaveTheSpecifierXcodeExtracts() {
        for (types, specifier) in [
            (["Int", "Int64"], "%lld"), (["Int32", "Int16", "Int8"], "%d"), (["UInt", "UInt64"], "%llu"), (["UInt32", "UInt16", "UInt8"], "%u"),
            (["Double", "CGFloat"], "%lf"), (["Float"], "%f"), (["String", "Substring"], "%@"),
        ] {
            for type in types { #expect(PlaceholderGuess.guess("value", declaredType: type) == .init(specifier: specifier, confident: true), "\(type)") }
        }
        for code in [#"Text("\(level)")"#, #""\(String(localized: "\(level)"))""#] {
            let sites = SwiftScanner().scan(source: "func label(_ level: Int16) { let a = \(code) }\n", path: "V.swift")
            #expect(sites.map(\.key) == ["%d"], "\(code)")
        }
    }

    @Test func literalsInKeysHaveTheSpecifierXcodeExtracts() {
        for (value, specifier) in [
            ("42", "%lld"), ("(42)", "%lld"), ("1_000", "%lld"), ("0x20", "%lld"), ("-7", "%lld"), ("2.5", "%lf"), ("-(2.5)", "%lf"), ("1e3", "%lf"), (#""a""#, "%@"),
            (#""abc".count"#, "%lld"), ("(items.count /* loaded */)", "%lld"), ("items?.count", "%lld"), (#""a" + name"#, "%@"),
        ] {
            #expect(PlaceholderGuess.guess(value) == .init(specifier: specifier, confident: true), "\(value)")
        }
    }

    @Test func catalogsInFoldersOfInnerTargetsMayBelongToTheOuterOne() throws {
        let catalog = TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")])
        for (path, isRenamed) in [("Sources/A/Feature", false), ("Sources/B", true)] {
            let root = try TestSupport.makeProject([
                "Package.swift": "let targets = [Target.target(name: \"A\", path: \"Sources/A\"), .target(name: \"B\", path: \"\(path)\")]",
                "Sources/A/V.swift": #"let a = "\(String(localized: "home.sub", bundle: .module))""#, "Sources/A/Localizable.xcstrings": catalog,
                "\(path)/Localizable.xcstrings": catalog, ".l10n-agent.yml": "exclude: [\"\(path)/*.xcstrings\"]\n",
            ])
            let result = try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true)
            #expect(result.rejected.isEmpty == isRenamed, "\(path)")
        }
    }

    @Test func bundleAccessorsOfTheProjectMayLeadElsewhere() throws {
        let catalog = TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")])
        for (declaration, isRenamed) in [
            ("extension LocalizedStringResource.BundleDescription { static var module: Self { .atURL(Shared.url) } }", false),
            ("typealias ResourceBundle = LocalizedStringResource.BundleDescription\nextension ResourceBundle { static var module: ResourceBundle { Shared.bundle } }", false),
            ("protocol Resources {}\nextension Resources { static var module: Bundle { Shared.bundle } }", false),
            ("extension Bundle { static let module = Shared.bundle }", false), ("struct Plan { static let module = 1 }", true),
            ("extension View { struct Plan { static let module = plan } }", true),
            ("extension Color { static let module = Color(\"Module\") }", true),
        ] {
            let root = try TestSupport.makeProject([
                "Package.swift": #"let targets = [Target.target(name: "Feature"), .target(name: "Shared")]"#, "Sources/Feature/Module.swift": declaration,
                "Sources/Feature/V.swift": #"let a = "\(LocalizedStringResource("home.sub", bundle: .module))""#,
                "Sources/Feature/Localizable.xcstrings": catalog, "Sources/Shared/Localizable.xcstrings": catalog,
            ])
            let result = try KeysCommand.rename(
                project: try Project.discover(root: root), from: "home.sub", to: "home.new", catalog: "Sources/Feature/Localizable.xcstrings", updateCode: true)
            #expect(result.rejected.isEmpty == isRenamed, "\(declaration)")
        }
        for (declaration, isRenamed) in [
            ("extension LocalizedStringResource.BundleDescription { static var module: Self { .atURL(Shared.url) } }", true),
            ("extension Bundle { static let module = Shared.bundle }", false),
            ("extension NSObjectProtocol where Self == Bundle { static var module: Bundle { Shared.bundle } }", false),
            ("extension Optional where Wrapped == Bundle { static var module: Optional<Bundle> { Shared.bundle } }", false),
            ("typealias Maybe<T> = Optional<T>\nextension Maybe where Wrapped == Bundle { static var module: Maybe<Bundle> { Shared.bundle } }", false),
        ] {
            let root = try TestSupport.makeProject([
                "Package.swift": #"let targets = [Target.target(name: "Feature")]"#, "Sources/Feature/Module.swift": declaration, "Sources/Feature/Localizable.xcstrings": catalog,
                "Sources/Feature/V.swift": #"let a = "\(String(localized: "home.sub", bundle: .module))""#,
            ])
            let result = try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true)
            #expect(result.rejected.isEmpty == isRenamed, "\(declaration)")
        }
    }

    @Test func frameworksMayShareTheCatalogOfTheirOnlyApp() throws {
        for (appFiles, bundle, isReported) in [("B6", "", true), ("B6", ", bundle: #bundle", true), ("B1", "", false), ("B1", ", bundle: #bundle", true)] {
            let root = try twoApps(
                kitFiles: "B4, B6",
                files: [
                    "Kit/Own.swift": "let a = \"\\(String(localized: \"home.missing\"\(bundle)))\"", "Kit/Localizable.xcstrings": TestSupport.catalogJSON([:]),
                ])
            let pbxproj = root.appendingPathComponent("App.xcodeproj/project.pbxproj")
            try String(contentsOf: pbxproj, encoding: .utf8).replacingOccurrences(of: "files = (B1, B7)", with: "files = (\(appFiles))")
                .replacingOccurrences(of: "files = (B2)", with: "files = (\(appFiles))").write(to: pbxproj, atomically: true, encoding: .utf8)
            #expect(try lint(root, rules: ["L10N004"]).isEmpty != isReported, "\(appFiles) \(bundle)")
        }
    }

    @Test func frameworksReadTheCatalogOnlyTheirAppBundles() throws {
        for (hasOtherApp, bundle, isLookup) in [(false, "", true), (false, ", bundle: #bundle", false), (true, "", false)] {
            let root = try twoApps(files: [
                "Kit/Own.swift": "let a = \"\\(String(localized: \"home.missing\"\(bundle))) \\(String(localized: \"home.sub\"\(bundle)))\""
            ])
            let pbxproj = root.appendingPathComponent("App.xcodeproj/project.pbxproj")
            if !hasOtherApp {
                try String(contentsOf: pbxproj, encoding: .utf8).replacingOccurrences(of: "files = (B2)", with: "files = (B1)")
                    .write(to: pbxproj, atomically: true, encoding: .utf8)
            }
            #expect(try lint(root, rules: ["L10N004"]).map(\.key) == (isLookup ? ["home.missing"] : []), "\(hasOtherApp) \(bundle)")
            let result = try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true)
            #expect(result.rejected.isEmpty == isLookup, "\(hasOtherApp) \(bundle)")
        }
    }

    @Test func explicitMembersCountWhateverAFolderLeavesOut() {
        let targets = XcodeSettings.targets(
            pbxproj: """
                // !$*UTF8*$!
                { objects = {
                  T1 = { isa = PBXNativeTarget; productType = "com.apple.product-type.app-extension"; buildPhases = (P1); fileSystemSynchronizedGroups = (G1); };
                  G1 = { isa = PBXFileSystemSynchronizedRootGroup; path = Widget; exceptions = (E1); };
                  E1 = { target = T1; membershipExceptions = (Localizable.xcstrings, Draft.xcstrings); };
                  F1 = { isa = PBXFileReference; path = Widget/Localizable.xcstrings; }; B1 = { isa = PBXBuildFile; fileRef = F1; };
                  P1 = { isa = PBXResourcesBuildPhase; files = (B1); };
                }; }
                """, projectDirectory: URL(fileURLWithPath: "/p"))
        #expect(targets[0].contains(URL(fileURLWithPath: "/p/Widget/Localizable.xcstrings")))
        #expect(!targets[0].contains(URL(fileURLWithPath: "/p/Widget/Draft.xcstrings")))
    }

    @Test func manifestsForSwiftVersionsMustAgree() throws {
        let catalog = TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")])
        for (version, isRenamed) in [
            (#"Target.target(name: "Kit", path: "Sources", sources: ["Kit"], resources: [.process("OtherResources")])"#, false), (#"Target.target(name: "Kit")"#, true),
        ] {
            let root = try TestSupport.makeProject([
                "Package.swift": #"let targets = [Target.target(name: "Kit")]"#, "Package@swift-6.0.swift": "let targets = [\(version)]",
                "Sources/Kit/V.swift": #"let a = "\(String(localized: "home.sub", bundle: .module))""#, "Sources/Kit/Localizable.xcstrings": catalog,
                "Sources/OtherResources/Localizable.xcstrings": catalog,
            ])
            let result = try KeysCommand.rename(
                project: try Project.discover(root: root), from: "home.sub", to: "home.new", catalog: "Sources/Kit/Localizable.xcstrings", updateCode: true)
            #expect(result.rejected.isEmpty == isRenamed, "\(version)")
        }
    }

    @Test func hostCatalogsStayProtectedWhateverElseReadsAFile() throws {
        let nested = #"let a = "\(String(localized: "home.sub"))""#
        let empty = TestSupport.catalogJSON([:])
        let routed = "catalogRoutes:\n  - files: \"Kit/**\"\n    catalog: Kit/Localizable.xcstrings\n"
        for (kitFiles, files) in [
            // A helper of unit and UI tests, one of an app and the tests of another, and a routed framework.
            ("B4", ["AppA/Tests/Smoke.swift": nested, "AppA/Tests/Localizable.xcstrings": empty]),
            ("B4, B6", ["Kit/Own.swift": nested, "Kit/Localizable.xcstrings": empty, ".l10n-agent.yml": routed]),
        ] {
            let root = try twoApps(kitFiles: kitFiles, files: files)
            let pbxproj = root.appendingPathComponent("App.xcodeproj/project.pbxproj")
            let shared = "T5 = { isa = PBXNativeTarget; productType = \"com.apple.product-type.bundle.ui-testing\"; buildPhases = (P3); };"
            for text in [shared, shared.replacingOccurrences(of: "bundle.ui-testing", with: "application"), ""] {
                try String(contentsOf: pbxproj, encoding: .utf8).replacingOccurrences(of: "objects = {", with: "objects = { " + text)
                    .write(to: pbxproj, atomically: true, encoding: .utf8)
                let project = try Project.discover(root: root)
                #expect(!(try KeysCommand.remove(project: project, keys: ["home.sub"], catalog: "AppA/Localizable.xcstrings").rejected.isEmpty), "\(kitFiles) \(text)")
                let result = try KeysCommand.rename(
                    project: project, from: "home.sub", to: "home.new", catalog: "AppA/Localizable.xcstrings", updateCode: true)
                #expect(!result.rejected.isEmpty, "\(kitFiles) \(text)")
            }
        }
        // A file of an app that the tests of another app compile too, whatever its route says.
        for (code, isRouted) in [(nested, true), (nested, false)] {
            let catalog = TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")])
            let root = try twoApps(
                files: [
                    "AppA/Lookup.swift": code, "AppB/Localizable.xcstrings": catalog,
                    ".l10n-agent.yml": isRouted ? "catalogRoutes:\n  - files: \"AppA/**\"\n    catalog: AppA/Localizable.xcstrings\n" : "",
                ])
            for isTested in [false, true] {
                let pbxproj = root.appendingPathComponent("App.xcodeproj/project.pbxproj")
                if isTested {
                    try String(contentsOf: pbxproj, encoding: .utf8).replacingOccurrences(of: "files = (B3)", with: "files = (B3, B7)")
                        .write(to: pbxproj, atomically: true, encoding: .utf8)
                }
                let result = try KeysCommand.rename(
                    project: try Project.discover(root: root), from: isTested ? "home.new" : "home.sub", to: isTested ? "home.last" : "home.new",
                    catalog: "AppA/Localizable.xcstrings", updateCode: true)
                #expect(result.rejected.isEmpty == !isTested, "\(isRouted)")
            }
        }
        // The widget of `App/Shared.swift` keeps its key when the app's is renamed, route or not.
        let widget = try twoApps(
            kitFiles: "B7, B6",
            files: [
                "AppA/Lookup.swift": nested, ".l10n-agent.yml": "catalogRoutes:\n  - files: \"AppA/**\"\n    catalog: AppA/Localizable.xcstrings\n",
                "Kit/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
            ])
        let pbxproj = widget.appendingPathComponent("App.xcodeproj/project.pbxproj")
        for tests in ["B3", "B3, B7"] {
            try String(contentsOf: pbxproj, encoding: .utf8).replacingOccurrences(of: "type.framework", with: "type.app-extension")
                .replacingOccurrences(of: "files = (B3)", with: "files = (\(tests))").write(to: pbxproj, atomically: true, encoding: .utf8)
            let project = try Project.discover(root: widget)
            #expect(!(try KeysCommand.remove(project: project, keys: ["home.sub"], catalog: "Kit/Localizable.xcstrings").rejected.isEmpty))
            #expect(
                !(try KeysCommand.rename(project: project, from: "home.sub", to: "home.new", catalog: "AppA/Localizable.xcstrings", updateCode: true).rejected.isEmpty))
            #expect(
                !(try KeysCommand.rename(project: project, from: "home.sub", to: "home.new", catalog: "Kit/Localizable.xcstrings", updateCode: true).rejected.isEmpty))
        }
        // A framework routed to the app's catalog keeps the keys of its own.
        let own = try twoApps(
            kitFiles: "B4, B6",
            files: [
                "Kit/Own.swift": "let a = String(localized: \"home.sub\", bundle: #bundle)\n", "AppA/Localizable.xcstrings": empty,
                ".l10n-agent.yml": routed.replacingOccurrences(of: "catalog: Kit", with: "catalog: AppA"),
                "Kit/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
            ])
        #expect(!(try KeysCommand.remove(project: try Project.discover(root: own), keys: ["home.sub"]).rejected.isEmpty))
        // The route still settles lookups of the catalog it names.
        let root = try twoApps(
            kitFiles: "B4, B6",
            files: [
                "Kit/Own.swift": "let a = String(localized: \"home.sub\", bundle: #bundle)\n", ".l10n-agent.yml": routed,
                "Kit/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
            ])
        let result = try KeysCommand.rename(
            project: try Project.discover(root: root), from: "home.sub", to: "home.new", catalog: "Kit/Localizable.xcstrings", updateCode: true)
        #expect(result.rejected.isEmpty)
        // A package target in a folder of its own choice reads the app's catalog by default too.
        let package = try TestSupport.makeProject([
            "App/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]), "Kit/Package.swift": "",
            "Kit/Custom/V.swift": nested, "Kit/Custom/Localizable.xcstrings": empty,
        ])
        #expect(!(try KeysCommand.remove(project: try Project.discover(root: package), keys: ["home.sub"]).rejected.isEmpty))
    }

    @Test func filesCompiledThroughASymlinkBelongToThatTargetToo() throws {
        for (kitFiles, isChained, isRenamed) in [("B4", false, true), ("B5, B6", false, false), ("B4", true, true), ("B5, B6", true, false)] {
            let root = try twoApps(
                kitFiles: kitFiles,
                files: [
                    "AppA/Lookup.swift": #"let a = "\(String(localized: "home.sub", bundle: #bundle /* own */ ()))""#,
                    "Kit/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
                ])
            if isChained {
                // `Kit/Link/Inner/Lookup.swift` → `Bridge/Inner/Lookup.swift` → `AppA/Lookup.swift`.
                let pbxproj = root.appendingPathComponent("App.xcodeproj/project.pbxproj")
                try String(contentsOf: pbxproj, encoding: .utf8).replacingOccurrences(of: "Kit/Link/", with: "Kit/Link/Inner/")
                    .write(to: pbxproj, atomically: true, encoding: .utf8)
                try FileManager.default.createDirectory(at: root.appendingPathComponent("Bridge"), withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("Bridge/Inner").path, withDestinationPath: "../AppA")
            }
            try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("Kit/Link").path, withDestinationPath: isChained ? "../Bridge" : "../AppA")
            let result = try KeysCommand.rename(
                project: try Project.discover(root: root), from: "home.sub", to: "home.new", catalog: "AppA/Localizable.xcstrings", updateCode: true)
            #expect(result.rejected.isEmpty == isRenamed, "\(kitFiles)")
        }
    }

    @Test func numbersInsideInterpolationsAreText() {
        for number in ["1e309", "1e300", "-1e309", "1e-300"] {
            var uses = SwiftScanner.LiteralUses()
            uses.add(source: "let a = \"\\(\(number) as Decimal) \\(\(number) as NSNumber) \\(\(number) as Float)\"")
            #expect(!uses.mayUse("home.sub"))
        }
        for (literal, isUse) in [
            (#""\(404) Not Found""#, true), (#""\(4_04) Not Found""#, true), (#""\((404)) Not Found""#, true), (#""\((404).self) Not Found""#, true),
            (#""\(404 as Int) Not Found""#, true), (#""\((404 as Int?)!) Not Found""#, true), (#""\((404 as Double?)!) Not Found""#, false),
            (#""\(404 as Int?) Not Found""#, false), (#""\((404 as Optional<Int>)!) Not Found""#, true), (#""\((404 as Int?).self!) Not Found""#, true),
            (#""\(404 as Double) Not Found""#, false),
            (#""\(4 + 4) Not Found""#, false), (#""\(405) Not Found""#, false),
        ] {
            var uses = SwiftScanner.LiteralUses()
            uses.add(source: "let a = NSLocalizedString(\(literal), comment: \"\")")
            #expect(uses.mayUse("404 Not Found") == isUse, "\(literal)")
        }
        var uses = SwiftScanner.LiteralUses()
        uses.add(source: #"let a = "\(4 + 4)4 Not Found""#)
        #expect(!uses.mayUse("444 Not Found"))
        for (value, text) in [
            ("1.5", "1.5"), ("-2", "-2"), ("true", "true"), ("2 as Double", "2.0"), ("2 as Float", "2.0"), ("2 as Swift.Double", "2.0"), ("2 as Swift.Int", "2"),
            ("1 as Swift . Float", "1.0"), ("0xFFFF_FFFF_FFFF_FFFF as UInt64", "18446744073709551615"), ("0b101", "5"), ("1.0 as Decimal", "1"), ("1.5 as NSNumber", "1.5"),
            ("0.0000001 as NSNumber", "1e-07"), ("12 as Decimal", "12"), ("true as NSNumber", "1"), ("-0 as Double", "0.0"), ("-0.0", "-0.0"), ("404 as Int?", "Optional(404)"),
            ("2 as Optional<Double>", "Optional(2.0)"), ("(404 as Int??)!", "Optional(404)"),
            (#""a" as String?"#, #"Optional("a")"#), (#"("a" as String?)!"#, "a"),
            (#""a" as String??"#, #"Optional(Optional("a"))"#), (#"("a" as Optional<String?>)!"#, #"Optional("a")"#), (#"("a" as String??)!!"#, "a"),
            (#""a" as Any?"#, #"Optional("a")"#), ("404 as Any?", "Optional(404)"), (#"("a" as String?) as Any?"#, #"Optional("a")"#), ("((2 as Double??)!)!", "2.0"),
            (#""a" as NSString?"#, "Optional(a)"), (#"("a" as NSString) as Any?"#, "Optional(a)"), ("2.0 as AnyObject?", "Optional(2)"),
            (#"("a" as NSString) as String?"#, #"Optional("a")"#), (#"("a" as Any) as? String"#, #"Optional("a")"#), (#"("a" as Any) as! String"#, "a"),
            ("(404 as Any) as? Int", "Optional(404)"), ("(true as Any) as? Bool", "Optional(true)"),
            ("(true as NSNumber) as? Bool", "Optional(true)"), ("(true as NSNumber) as? Int", "Optional(1)"), ("(404 as NSNumber) as? Double", "Optional(404.0)"),
            ("(1.5 as NSNumber) as? Float", "Optional(1.5)"), ("(9_007_199_254_740_993 as NSNumber) as? Int", "Optional(9007199254740993)"),
            (#"try? "a" as NSString"#, "Optional(a)"), ("try? 404 as Double", "Optional(404.0)"),
            (#"try? "a""#, #"Optional("a")"#), (#"try? "a" + "b""#, #"Optional("ab")"#), (#"try? ("a" as String?)"#, #"Optional("a")"#), ("try? 4", "Optional(4)"),
            (#"(try? "a")!"#, "a"), (#"try! "a""#, "a"), (#"("a" as String?) as? String"#, #"Optional("a")"#),
            (#"("a" as String) as NSString?"#, "Optional(a)"),
            (#""a" as NSString"#, "a"),
            ("404 as Int as Any", "404"), ("2 as Double as Any?", "Optional(2.0)"), (#""a" as NSString as Any?"#, "Optional(a)"), ("try! 404", "404"),
            ("await 404 as Double", "404.0"), ("unsafe 404", "404"), ("+1", "1"), ("+1 as Double", "1.0"), ("-(-1 as Int)", "1"), ("-(-1.5 as Double)", "1.5"),
            ("1 as Int8 as? Int8", "Optional(1)"), ("1 as Int8 as Any as? Int8", "Optional(1)"), ("-(1 as Int8) as? Int8", "Optional(-1)"),
            ("try await 404 as Int?", "Optional(404)"),
            (#"("a" + "b") as String?"#, #"Optional("ab")"#), ("true.self as NSNumber", "1"),
            ("-9007199254740993 as NSNumber", "-9007199254740993"),
        ] {
            var uses = SwiftScanner.LiteralUses()
            uses.add(source: "let a = \"\\(\(value)) items\"")
            #expect(uses.mayUse("\(text) items"), "\(value)")
        }
        for (value, key) in [(#"try? "Cancel \(x)""#, #"Optional("Cancel it") items"#), (#""Cancel \(x)" as String?"#, #"Optional("Cancel it") items"#)] {
            var uses = SwiftScanner.LiteralUses()
            uses.add(source: "let a = \"\\(\(value)) items\"")
            #expect(uses.mayUse(key), "\(value)")
        }
    }

    @Test func packageTargetsReadOnlyTheirOwnCatalog() throws {
        for (targets, catalog, isRouted, isRenamed) in [
            (#".target(name: "A", path: "Sources/G/A"), .target(name: "B", path: "Sources/G/B")"#, "B", true, false),
            (#".target(name: "A", path: "Sources/G/A"), .target(name: "B", path: "Sources/G/B")"#, "B", false, false),
            (#".target(name: "A", path: "Sources/G/A"), .target(name: "B", path: "Sources/G/B")"#, "A/Resources", true, true),
            (#".target(name: "A", path: "Sources/G/A"), .target(name: "B", path: "Sources/G/B")"#, "A/Resources", false, true),
            (#".target(name: "G")"#, "B", true, true), (#".target(name: "G")"#, "B", false, true), (#".target(name: "G", path: folder)"#, "B", true, false),
            (#".target(name: "G"), .target(name: "B", path: folder)"#, "B", true, false), ("", "B", true, false), ("", "B", false, true),
            (#".target(name: "G", exclude: ["B"]), .target(name: "B", path: "Sources/G/" + "B")"#, "B", false, false),
            (#".target(name: "A", path: "Sources/G", sources: ["A"]), .target(name: "B", path: "Sources/G", sources: ["B"])"#, "B", true, false),
            (#".target(name: "A", path: "Sources/G", sources: ["A"]), .target(name: "B", path: "Sources/G", sources: ["B"])"#, "B", false, false),
            (#".target(name: a, path: "Sources/G", sources: ["A"]), .target(name: b, path: "Sources/G", sources: ["B"])"#, "B", true, false),
            (#".target(name: "G"), .target(name: "A", path: "Sources/G/A", exclude: ["F"])"#, "A/F", true, false),
            (#".target(name: "G"), .target(name: "Other", dependencies: [.target(name: "G")])"#, "B", false, true),
        ] {
            let root = try TestSupport.makeProject([
                ".l10n-agent.yml": isRouted ? "catalogRoutes:\n  - files: \"Sources/**\"\n    catalog: Sources/G/\(catalog)/Localizable.xcstrings\n" : "",
                "Package.swift": "let targets: [Target] = [\(targets)]", "Sources/G/A/V.swift": #"let a = "\(String(localized: "home.sub", bundle: .module))""#,
                "Sources/G/\(catalog)/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
            ])
            let result = try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true)
            #expect(result.rejected.isEmpty == isRenamed, "\(targets) \(catalog) \(isRouted)")
        }
    }

    @Test func routesDecideByTheOwnerOfTheTable() throws {
        let pbxproj = """
            // !$*UTF8*$!
            { objects = {
              T1 = { isa = PBXNativeTarget; productType = "com.apple.product-type.framework"; buildPhases = (P1); fileSystemSynchronizedGroups = (G1); };
              T2 = { isa = PBXNativeTarget; productType = "com.apple.product-type.application"; buildPhases = (P2); };
              G1 = { isa = PBXFileSystemSynchronizedRootGroup; path = Core; sourceTree = "<group>"; };
              F1 = { isa = PBXFileReference; path = Shared/Settings.xcstrings; sourceTree = "<group>"; }; B1 = { isa = PBXBuildFile; fileRef = F1; };
              F2 = { isa = PBXFileReference; path = Shared/Localizable.xcstrings; sourceTree = "<group>"; }; B2 = { isa = PBXBuildFile; fileRef = F2; };
              P1 = { isa = PBXResourcesBuildPhase; files = (B1); }; P2 = { isa = PBXResourcesBuildPhase; files = (B2); };
            }; }
            """
        for (table, bundle, isRenamed) in [
            ("Localizable", "#bundle", false), ("Localizable", ".main", true), ("Settings", "#bundle", true), ("Settings", ".main", false),
        ] {
            let root = try TestSupport.makeProject([
                ".l10n-agent.yml": "catalogRoutes:\n  - files: \"Core/**\"\n    catalog: Shared/Localizable.xcstrings\n", "App.xcodeproj/project.pbxproj": pbxproj,
                "Core/V.swift": "let a = \"\\(String(localized: \"home.sub\", table: \"\(table)\", bundle: \(bundle)))\"\n",
                "Shared/\(table).xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
                "Shared/\(table == "Settings" ? "Localizable" : "Settings").xcstrings": TestSupport.catalogJSON([:]),
            ])
            let result = try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true)
            #expect(result.rejected.isEmpty == isRenamed, "\(table) \(bundle)")
        }
        // The catalog of another package.
        let packages = try TestSupport.makeProject([
            ".l10n-agent.yml": "catalogRoutes:\n  - files: \"KitA/**\"\n    catalog: KitB/Localizable.xcstrings\n", "KitA/Package.swift": "", "KitB/Package.swift": "",
            "KitA/V.swift": #"let a = "\(String(localized: "home.sub", bundle: .module))""#,
            "KitB/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
        ])
        #expect(!(try KeysCommand.rename(project: try Project.discover(root: packages), from: "home.sub", to: "home.new", updateCode: true).rejected.isEmpty))
    }

    @Test func qualifiedBundlesAreTheSystems() throws {
        for isDeclared in [false, true] {
            let root = try TestSupport.makeProject([
                "App/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
                "App/Macros.swift": isDeclared ? #"@freestanding(expression) macro bundle() -> Bundle = #externalMacro(module: "Macros", type: "BundleMacro")"# : "",
                "App/V.swift": #"let a = "\(String(localized: "home.sub", bundle: #bundle))""#,
            ])
            let result = try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true)
            #expect(result.rejected.isEmpty == !isDeclared)
        }
        for (declaration, isRenamed) in [("Bundle", true), ("Foundation", false)] {
            let root = try TestSupport.makeProject([
                "App/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
                "App/V.swift": "enum \(declaration) {}\nlet a = \"\\(String(localized: \"home.sub\", bundle: Foundation.Bundle.main))\"\n",
            ])
            let result = try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true)
            #expect(result.rejected.isEmpty == isRenamed, "\(declaration)")
        }
    }

    @Test func renameRefusesSymbolsAnotherCatalogGeneratesToo() throws {
        for (other, isRenamed) in [("homeSub", false), ("home.other", true)] {
            let root = try TestSupport.makeProject([
                "App.xcodeproj/project.pbxproj": "STRING_CATALOG_GENERATE_SYMBOLS = YES;\n",
                "FeatureA/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
                "FeatureB/Localizable.xcstrings": TestSupport.catalogJSON([other: TestSupport.manual("Sub")]),
                "Sources/V.swift": "let a = String(localized: .homeSub)\n",
            ])
            let result = try KeysCommand.rename(
                project: try Project.discover(root: root), from: "home.sub", to: "home.new", catalog: "FeatureA/Localizable.xcstrings", updateCode: true)
            #expect(result.rejected.isEmpty == isRenamed, "\(other)")
            #expect(try String(contentsOf: root.appendingPathComponent("Sources/V.swift"), encoding: .utf8).contains(".homeNew") == isRenamed, "\(other)")
        }
    }

    @Test func packagesNextToAnXcodeProjectAreKnownByTheirManifest() throws {
        for (manifest, path, isPackage) in [
            (#".target(name: "Kit", path: "Custom")"#, "Custom/V.swift", true), (#".target(name: "Kit", path: "./Custom/")"#, "App/V.swift", false),
            (#".target(name: "Kit")"#, "Sources/Kit/V.swift", true), (#".target(name: "Kit")"#, "Sources/App/V.swift", false),
            (#".target(name: "Kit", path: folder)"#, "App/V.swift", true), ("", "App/V.swift", false),
            (#".target(name: "Kit", path: "Versioned")"#, "App/V.swift", false), ("", "Version6/V.swift", true),
        ] {
            let root = try TestSupport.makeProject([
                "Package.swift": "let package = Package(name: \"Kit\", targets: [\(manifest)])\n", path: "",
                "Package@swift-6.0.swift": #"let targets = [Target.target(name: "Kit", path: "Version6")]"#,
            ])
            let folders = PackageTarget.targetFolders(manifest: root.appendingPathComponent("Package.swift"), root: root).flatMap(\.self)
            #expect(PackageTarget.contains(path, in: folders) == isPackage, "\(manifest) \(path)")
        }
    }

    @Test func renameRefusesFilesThatSeveralCatalogsMayServe() throws {
        for (other, isRenamed) in [("home.sub", false), ("home.new", false), ("home.other", true)] {
            let root = try TestSupport.makeProject([
                "FeatureA/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
                "FeatureB/Localizable.xcstrings": TestSupport.catalogJSON([other: TestSupport.manual("Sub")]),
                "Sources/V.swift": #"let a = "\(String(localized: "home.sub"))""#,
            ])
            let result = try KeysCommand.rename(
                project: try Project.discover(root: root), from: "home.sub", to: "home.new", catalog: "FeatureA/Localizable.xcstrings", updateCode: true)
            #expect(result.rejected.isEmpty == isRenamed)
            #expect(isRenamed || result.rejected["home.sub"]?.contains("Sources/V.swift (FeatureB/Localizable.xcstrings)") == true)
        }
    }

    @Test func shortKeysOfOtherBundlesAreNoLookups() throws {
        for key in ["404", "x.1"] {
            for (code, isRenamed) in [("bundle: featureBundle", false), ("table: name", false), ("bundle: .main", true), ("bundle: .module", false)] {
                let root = try TestSupport.makeProject([
                    "App/Localizable.xcstrings": TestSupport.catalogJSON([key: TestSupport.manual("Text")]), "App/V.swift": "let a = String(localized: \"\(key)\", \(code))\n",
                ])
                let result = try KeysCommand.rename(project: try Project.discover(root: root), from: key, to: "home.new", updateCode: true)
                #expect(result.rejected.isEmpty == isRenamed, "\(key) \(code)")
            }
        }
    }

    @Test func aDefaultValueAnywhereKeepsALetterlessKeyTranslatable() throws {
        let root = try TestSupport.makeProject([
            "App/Localizable.xcstrings": TestSupport.catalogJSON([:]),
            "App/A.swift": #"let a = "\(String(localized: "404", defaultValue: "Page not found"))""#,
            "App/B.swift": #"let b = ["\(String(localized: "404"))", String(localized: "404"), String(localized: "7")]"#,
            "App/C.swift":
                #"let c = [String(localized: ("500"), defaultValue: "Server error"), String(localized: "500"), track("7", value: 1)]; let d: Option = .init("7", defaultValue: "x"); let e: LocalizedStringResource = .init("8", defaultValue: "x"); let f = [Text("8"), Text("9"), Text("10")]"#,
            "App/E.swift": #"typealias Copy = LocalizedStringResource; let h: Copy = .init("9", defaultValue: "x"); let i = Copy("10", defaultValue: "x")"#,
            "App/F.swift":
                #"typealias Message = String; let j: String = .init(localized: "11", defaultValue: "x"); let k = Message(localized: "12", defaultValue: "x"); let l = LocalizedStringResource("13" as StaticString, defaultValue: "x"); let m = AttributedString(localized: ("14" as String.LocalizationValue), defaultValue: "x"); let n = [Text("11"), Text("12"), Text("13")]"#,
            "App/G.swift":
                #"let o = String(localized: isMissing ? "14" : isOld ? "15" as StaticString : "16", defaultValue: "x"); let p = [Text("14"), Text("15"), "\(Text("16"))"]"#,
            "App/D.swift": #"let g = ["\(NSLocalizedString("\(code)", comment: ""))", NSLocalizedString("\(code)", comment: "")]"#,
        ])
        #expect(try lint(root, rules: ["L10N006"]).map(\.key) == ["7"])
    }

    @Test func filesThatSeeNoCatalogCountForEveryCatalog() throws {
        for code in [#"let a = String(localized: "home.sub", bundle: feature)"#, #"let a = "\(String(localized: "home.sub", bundle: feature))""#] {
            let root = try TestSupport.makeProject([
                "App/App.xcodeproj/project.pbxproj": """
                // !$*UTF8*$!
                { objects = {
                  T1 = { isa = PBXNativeTarget; productType = "com.apple.product-type.application"; buildPhases = (P1); };
                  F1 = { isa = PBXFileReference; path = V.swift; }; B1 = { isa = PBXBuildFile; fileRef = F1; };
                  F2 = { isa = PBXFileReference; path = ../Resources/Localizable.xcstrings; }; B2 = { isa = PBXBuildFile; fileRef = F2; };
                  P1 = { isa = PBXSourcesBuildPhase; files = (B1, B2); };
                }; }
                """,
                "App/V.swift": code, "Resources/Localizable.xcstrings": TestSupport.catalogJSON([:]),
                "Framework/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
            ])
            let project = try Project.discover(root: root)
            #expect(try lint(root, rules: ["L10N106"]).isEmpty, "\(code)")
            #expect(try KeysCommand.remove(project: project, keys: ["home.sub"]).removed.isEmpty, "\(code)")
        }
    }

    @Test func symbolRewritesNeedArgumentsTheSymbolTakes() throws {
        for (type, isReady) in [("Int", true), ("CGFloat", true), ("Swift.UInt32", true), ("UInt8", false), ("Int64", false), ("Swift.Int16", false), ("Substring", false)] {
            for style in ["symbols", "literal"] {
                let root = try TestSupport.makeProject([
                    ".l10n-agent.yml": "codeStyle: \(style)\n", "App/Localizable.xcstrings": TestSupport.catalogJSON([:]),
                    "App/V.swift": "import SwiftUI\nfunc row(_ value: \(type)) -> Text { Text(\"Level \\(value) reached\") }\n",
                ])
                let project = try Project.discover(root: root)
                var plan = try Fixer(project: project).plan()
                #expect(plan.items.map(\.status) == [isReady || style == "literal" ? .ready : .skipped], "\(type) \(style)")
                plan.items[0].status = .ready
                #expect(try Fixer(project: project).apply(plan).applied.isEmpty == (!isReady && style == "symbols"), "\(type) \(style)")
            }
        }
    }

    @Test func interpolatedVersionsAreNoText() throws {
        let root = try TestSupport.makeProject([
            "App/Localizable.xcstrings": TestSupport.catalogJSON([:]), "App/V.swift": #"let a = [Text("v\(major).\(minor)"), Text("v.1")]"#,
        ])
        #expect(try lint(root, rules: ["L10N002", "L10N003", "L10N004"]).map(\.key) == ["v.1"])
    }

    @Test func doNotTranslateMarksOnlyTheTableTheCodeReads() throws {
        let errors = TestSupport.catalogJSON(["404": TestSupport.manual("Page not found")])
        for config in ["", "catalog: App/Errors.xcstrings\n"] {
            let root = try TestSupport.makeProject([
                ".l10n-agent.yml": config, "App/Errors.xcstrings": errors, "App/V.swift": "import SwiftUI\nlet a = Text(\"404\")\n",
            ])
            let fixer = Fixer(project: try Project.discover(root: root))
            var plan = try fixer.plan()
            #expect(plan.items.map(\.catalog) == ["App/Localizable.xcstrings"])
            plan.items[0].catalog = "App/Errors.xcstrings"
            #expect(try fixer.apply(plan).applied.isEmpty)
            _ = try fixer.apply(try fixer.plan())
            #expect(try String(contentsOf: root.appendingPathComponent("App/Errors.xcstrings"), encoding: .utf8) == errors)
            #expect(try lint(root, rules: ["L10N006"]).isEmpty)
        }
        // The route of the file decides, not the default catalog.
        for code in ["let a = Text(\"404\")\n", "let a = Text(\"Count \\(Text(\"404\"))\")\n"] {
            let root = try TestSupport.makeProject([
                ".l10n-agent.yml": "catalog: App/Localizable.xcstrings\ncatalogRoutes:\n  - files: \"Widget/**\"\n    catalog: Widget/Localizable.xcstrings\n",
                "App/Localizable.xcstrings": TestSupport.catalogJSON([:]), "Widget/Localizable.xcstrings": TestSupport.catalogJSON([:]), "Widget/V.swift": code,
            ])
            let fixer = Fixer(project: try Project.discover(root: root))
            _ = try fixer.apply(try fixer.plan(rules: ["L10N006"]))
            #expect(try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings")).keys.isEmpty, "\(code)")
            #expect(try lint(root, rules: ["L10N006"]).isEmpty, "\(code)")
        }
        // A plan never hides text the key gained since.
        let root = try TestSupport.makeProject([
            "App/Localizable.xcstrings": TestSupport.catalogJSON([:]), "App/V.swift": "import SwiftUI\nlet a = Text(\"404\")\n",
        ])
        let plan = try Fixer(project: try Project.discover(root: root)).plan()
        #expect(plan.items.map(\.status) == [.ready])
        try errors.write(to: root.appendingPathComponent("App/Localizable.xcstrings"), atomically: true, encoding: .utf8)
        #expect(try Fixer(project: try Project.discover(root: root)).apply(plan).applied.isEmpty)
    }

    @Test func computedTablesAndBundlesAreNotMarked() throws {
        let approved = TestSupport.catalogJSON(["404": ["localizations": ["de": TestSupport.unit("404")]]])
        for (arguments, isMarked) in [
            ("tableName: table, comment: \"\"", false), ("bundle: feature, comment: \"\"", false), ("tableName: nil, bundle: .main, comment: \"\"", true), ("comment: \"\"", true),
        ] {
            let root = try TestSupport.makeProject([
                "App/Localizable.xcstrings": approved, "App/Errors.xcstrings": approved, "App/V.swift": "let a = NSLocalizedString(\"404\", \(arguments))\n",
            ])
            let fixer = Fixer(project: try Project.discover(root: root))
            var plan = try fixer.plan()
            #expect(plan.items.map(\.status) == [isMarked ? .ready : .skipped], "\(arguments)")
            plan.items[0].status = .ready
            #expect(try fixer.apply(plan).applied.isEmpty != isMarked, "\(arguments)")
            #expect(try String(contentsOf: root.appendingPathComponent("App/Localizable.xcstrings"), encoding: .utf8) == approved || isMarked, "\(arguments)")
            #expect(try lint(root, rules: ["L10N006"]).count == (isMarked ? 0 : 1), "\(arguments)")
            try TestSupport.catalogJSON(["404": ["shouldTranslate": false]]).write(to: root.appendingPathComponent("App/Errors.xcstrings"), atomically: true, encoding: .utf8)
            #expect(try lint(root, rules: ["L10N006"]).isEmpty, "marked by hand in its catalog")
        }
    }

    @Test func catalogsTheFileDoesNotSeeMayBeItsOwn() throws {
        let catalog = TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub"), "404": ["shouldTranslate": false], "405": ["shouldTranslate": false]])
        let app = """
            // !$*UTF8*$!
            { objects = {
              T1 = { isa = PBXNativeTarget; productType = "com.apple.product-type.application"; buildPhases = (P1); };
              F1 = { isa = PBXFileReference; path = V.swift; }; B1 = { isa = PBXBuildFile; fileRef = F1; };
              F2 = { isa = PBXFileReference; path = ../Resources/Localizable.xcstrings; }; B2 = { isa = PBXBuildFile; fileRef = F2; };
              P1 = { isa = PBXSourcesBuildPhase; files = (B1, B2); };
            }; }
            """
        func code(_ bundle: String) -> String {
            #"let a = "\(String(localized: "404"\#(bundle))) \(String(localized: "home.sub"\#(bundle)))"; let b = String(localized: "405"\#(bundle))"#
        }
        for files in [
            ["App/App.xcodeproj/project.pbxproj": app, "App/V.swift": code(""), "Resources/Localizable.xcstrings": catalog],
            ["App/App.xcodeproj/project.pbxproj": "", "App/V.swift": code(""), "Resources/Localizable.xcstrings": catalog],
            [
                "Package.swift": #"let targets = [Target.target(name: "Kit", path: "Sources")]"#, "Sources/Feature/V.swift": code(", bundle: .module"),
                "Sources/Resources/Localizable.xcstrings": catalog,
            ],
        ] {
            let root = try TestSupport.makeProject(files)
            #expect(try lint(root, rules: ["L10N004", "L10N006"]).isEmpty, "\(files.keys)")
            let fixer = Fixer(project: try Project.discover(root: root))
            #expect(try fixer.apply(try fixer.plan(rules: ["L10N006"])).catalogsChanged.isEmpty, "\(files.keys)")
        }
        // Another target's catalog does not hide a missing key.
        let root = try TestSupport.makeProject([
            "Package.swift": #"let targets = [Target.target(name: "A"), Target.target(name: "B")]"#, "Sources/A/V.swift": code(", bundle: .module"),
            "Sources/B/Localizable.xcstrings": catalog,
        ])
        #expect(try lint(root, rules: ["L10N004"]).map(\.key) == ["home.sub"])
    }

    @Test func typedResourcesReadTheAppsCatalog() throws {
        let code = #"let a: LocalizedStringResource = "404"; func d() -> LocalizedStringResource { "407" }"#
        for (files, isMarked) in [
            (
                ["Package.swift": #"let targets = [Target.target(name: "Kit")]"#, "Sources/Kit/Localizable.xcstrings": TestSupport.catalogJSON([:]), "Sources/Kit/V.swift": code],
                false
            ),
            (["App/Localizable.xcstrings": TestSupport.catalogJSON([:]), "App/V.swift": code], true),
        ] {
            let fixer = Fixer(project: try Project.discover(root: try TestSupport.makeProject(files)))
            #expect(try fixer.plan().items.map(\.status) == (isMarked ? [.ready, .ready] : [.skipped, .skipped]))
        }
    }

    @Test func signedNumbersKeepTheirSpecifier() {
        for (value, specifier) in [("+1", "%lld"), ("+1.0", "%lf"), ("-1", "%lld")] {
            #expect(PlaceholderGuess.guess(value) == .init(specifier: specifier, confident: true), "\(value)")
        }
    }

    @Test func marksGoOnlyIntoTheCatalogTheCallReads() throws {
        let empty = TestSupport.catalogJSON([:])
        func check(_ root: URL, catalog: String?, _ note: String) throws {
            let fixer = Fixer(project: try Project.discover(root: root))
            var plan = try fixer.plan(rules: ["L10N006"])
            #expect(plan.items.map(\.status) == [catalog == nil ? .skipped : .ready], "\(note)")
            for index in plan.items.indices { plan.items[index].status = .ready }
            #expect(try fixer.apply(plan).catalogsChanged == (catalog.map { [$0] } ?? []), "\(note)")
        }
        for (bundle, catalog) in [(", bundle: .main", nil), ("", nil), (", bundle: #bundle", "Kit/Localizable.xcstrings")] {
            for config in ["", "catalog: AppA/Localizable.xcstrings\n"] {
                let root = try twoApps(
                    kitFiles: "B4, B6",
                    files: [".l10n-agent.yml": config, "Kit/Own.swift": #"let a = String(localized: "404"\#(bundle))"#, "Kit/Localizable.xcstrings": empty])
                try check(root, catalog: catalog, "framework \(bundle) \(config)")
            }
        }
        for (bundle, catalog) in [(".main", nil), (".module", "Sources/Kit/Localizable.xcstrings")] {
            let root = try TestSupport.makeProject([
                "Package.swift": #"let targets = [Target.target(name: "Kit")]"#, "Sources/Kit/Localizable.xcstrings": empty,
                "Sources/Kit/V.swift": #"let a = String(localized: "404", bundle: \#(bundle))"#,
            ])
            try check(root, catalog: catalog, "package \(bundle)")
        }
        for (accessor, catalog) in [("", "App/Localizable.xcstrings"), ("extension Bundle { static let main = Bundle() }\n", nil)] {
            let root = try TestSupport.makeProject([
                "App/Localizable.xcstrings": empty, "App/V.swift": accessor + #"let a = String(localized: "404", bundle: .main)"#,
            ])
            try check(root, catalog: catalog, "app \(accessor)")
        }
    }

    @Test func manifestsOutsideTheProjectAreNotRead() throws {
        let outside = try TestSupport.makeProject(["Package.swift": #"let targets = [Target.target(name: "Kit", path: "Custom")]"#])
        for name in ["Package.swift", "Package@swift-6.0.swift"] {
            let root = try TestSupport.makeProject(["App/V.swift": "", "Package.swift": #"let targets = [Target.target(name: "Kit", path: "Custom")]"#])
            let link = root.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside.appendingPathComponent("Package.swift"))
            let folders = PackageTarget.targetFolders(manifest: root.appendingPathComponent("Package.swift"), root: root)
            #expect(folders.contains([PackageTarget.Folder()]), "\(name): unknown, not read")
        }
    }

    @Test func alternativesWithCustomInterpolationsMayBeStrings() throws {
        let format = "extension String.StringInterpolation { mutating func appendInterpolation(_ value: Double, format: String) {} }\n"
        for (other, extra, isRenamed) in [
            (#""\(uppercase: user)""#, "", false), (#""\(date, style: .date)""#, "", true), (#""Hi \(user)""#, "", false), (#""Hi \(user)""#, "let user: String\n", true),
            (#""Is \(isOn)""#, "let isOn: Bool\n", false), (#""\(items.count) items""#, "", true), (#""Price \(price, format: "%.2f")""#, format, false),
            (#""Price \(price, format: .number)""#, "", true), (#""Price \(price, "USD")""#, "", false),
        ] {
            let root = try TestSupport.makeProject([
                "App/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
                "App/V.swift": "\(extra)let a = Text(\"\\(Text(flag ? \"home.sub\" : \(other)))\")\n",
            ])
            let result = try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true)
            #expect(result.rejected.isEmpty == isRenamed, "\(other)")
        }
        let root = try TestSupport.makeProject([
            "App/Localizable.xcstrings": TestSupport.catalogJSON([:]),
            "App/V.swift": format + #"let a = Text("\(Text(flag ? "Free" : "Price \(price, format: "%.2f")"))")"#,
        ])
        #expect(try lint(root, rules: ["L10N002"]).map(\.key) == [], "neither branch is surely a lookup")
        for (declaration, reported) in [
            ("", ["Costs %@"]), ("extension String.StringInterpolation { mutating func appendInterpolation(_ money: Money, digits: Int = 2) {} }\n", []),
        ] {
            let root = try TestSupport.makeProject([
                "App/Localizable.xcstrings": TestSupport.catalogJSON([:]), "App/V.swift": declaration + #"let a = Text("\(Text("Costs \(price)"))")"#,
            ])
            #expect(try lint(root, rules: ["L10N002"]).compactMap(\.key) == reported)
        }
    }

    @Test func xcodeProjectsOutsideTheRootAreNotRead() throws {
        let pbxproj = """
            // !$*UTF8*$!
            { objects = {
              T1 = { isa = PBXNativeTarget; productType = "com.apple.product-type.framework"; buildPhases = (P1); };
              F1 = { isa = PBXFileReference; path = ../App/V.swift; }; B1 = { isa = PBXBuildFile; fileRef = F1; };
              P1 = { isa = PBXSourcesBuildPhase; files = (B1); };
            }; }
            """
        let outside = try TestSupport.makeProject(["project.pbxproj": pbxproj])
        for (config, isLinked) in [("exclude: [\"Outer\"]\n", true), ("", true), ("exclude: [\"Outer\"]\n", false)] {
            let root = try TestSupport.makeProject([
                ".l10n-agent.yml": config, "App/Localizable.xcstrings": TestSupport.catalogJSON([:]), "App/V.swift": "", "Outer/Other.xcodeproj/project.pbxproj": pbxproj,
            ])
            if isLinked {
                let file = root.appendingPathComponent("Outer/Other.xcodeproj/project.pbxproj")
                try FileManager.default.removeItem(at: file)
                try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside.appendingPathComponent("project.pbxproj"))
            }
            #expect(try Project.discover(root: root).xcode.targets.isEmpty == isLinked, "\(config) \(isLinked)")
        }
    }

    @Test func attributedLookupsKeepTheirComments() throws {
        for code in [#"let a = AttributedString(localized: "home.a", comment: "Title")"#, #"let a = "\(AttributedString(localized: "home.a", comment: "Title"))""#] {
            let root = try TestSupport.makeProject(["App/en.lproj/Localizable.strings": "\"home.a\" = \"A\";\n", "App/V.swift": code])
            _ = try MigrateCommand.run(project: try Project.discover(root: root), apply: true)
            #expect(try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings")).entry("home.a")?.comment == "Title", "\(code)")
        }
    }

    @Test func backtickedModulesQualifyLookups() throws {
        for call in [#"`Foundation`.NSLocalizedString("home.sub", comment: "")"#, #"`SwiftUI`.Text("home.sub")"#] {
            for text in [call, "\"\\(\(call))\""] {
                let root = try TestSupport.makeProject([
                    "App/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]), "App/V.swift": "let a = \(text)\n",
                ])
                let result = try KeysCommand.rename(project: try Project.discover(root: root), from: "home.sub", to: "home.new", updateCode: true)
                #expect(result.rejected.isEmpty, "\(text)")
                #expect(try String(contentsOf: root.appendingPathComponent("App/V.swift"), encoding: .utf8).contains(#""home.new""#), "\(text)")
            }
        }
    }

    @Test func longConcatenationsStayFast() {
        let source = "let a = " + (0..<3000).map { "\"part\($0)\"" }.joined(separator: " + ") + " + name"
        let start = ContinuousClock.now
        let index = ProjectIndex.build(sources: [source])
        #expect(index.prefixKeys.count == 1)
        #expect(ContinuousClock.now - start < .seconds(5), "one pass per chain, not per literal")
    }

    @Test func unreadableFilesMakeNestedCallsAmbiguous() throws {
        let root = try TestSupport.makeProject([
            "App/Localizable.xcstrings": TestSupport.catalogJSON([:]), "App/V.swift": #"let a = "\(String(localized: "home.sub"))""#, "App/Other.swift": "",
        ])
        #expect(try lint(root, rules: ["L10N004"]).count == 1)
        try Data([0x2F, 0x2F, 0xFF]).write(to: root.appendingPathComponent("App/Other.swift"))
        #expect(!ProjectIndex.build(files: [root.appendingPathComponent("App/V.swift")]).hasUnreadDeclarations)
        #expect(ProjectIndex.build(files: [root.appendingPathComponent("App/Other.swift")]).hasUnreadDeclarations)
    }

    @Test func excludedFilesStillDeclareOverloads() throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "exclude: [\"Generated/**\"]\n", "App/Localizable.xcstrings": TestSupport.catalogJSON(["home.sub": TestSupport.manual("Sub")]),
            "App/V.swift": #"let a = "\(Swift.String(localized: "home.sub"))""#,
            "Generated/Adapter.swift": "extension String { init(localized key: String) { self = \"registry: \" + key } }\n",
        ])
        let project = try Project.discover(root: root)
        #expect(try KeysCommand.rename(project: project, from: "home.sub", to: "home.new", updateCode: true).rejected["home.sub"]?.contains("App/V.swift:1") == true)
    }

    @Test(arguments: [("symbols", 0), ("literal", 1)])
    func symbolFixesSkipFormattedInterpolations(style: String, applied: Int) throws {
        let source = #"let a = String(localized: "Total \(sum, format: .number)")"# + "\n"
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "codeStyle: \(style)\n", "App/Localizable.xcstrings": TestSupport.catalogJSON([:]), "App/A.swift": source,
        ])
        let fixer = Fixer(project: try Project.discover(root: root))
        var plan = try fixer.plan()
        #expect(plan.items.map(\.status) == [applied == 0 ? .skipped : .needsReview])
        plan.items[0].status = .ready  // an edited plan does not get around it
        #expect(try fixer.apply(plan, includeReview: true).applied.count == applied)
        let fixed = try String(contentsOf: root.appendingPathComponent("App/A.swift"), encoding: .utf8)
        #expect(applied == 0 ? fixed == source : fixed.contains(#"defaultValue: "Total \(sum, format: .number)""#), "\(fixed)")
    }

    @Test func fixingAStringKeepsTheLookupsInsideIt() throws {
        let source = #"let a = String(localized: "Tap \(String(localized: "Cancel")) to stop")"#
        let root = try TestSupport.literalApp(file: "App/A.swift", source: source)
        let project = try Project.discover(root: root)
        let result = try Fixer(project: project).apply(try Fixer(project: project).plan(), includeReview: true)
        #expect(result.applied.count == 1 && result.skipped.values.allSatisfy { $0.contains("rewrite manually") })
        let fixed = try String(contentsOf: root.appendingPathComponent("App/A.swift"), encoding: .utf8)
        #expect(fixed.contains(#"defaultValue: "Tap \(String(localized: "Cancel")) to stop""#), "\(fixed)")
    }

    @Test func bulkRemovalPreservesRequestOrderAndRejectsRepeats() throws {
        let keys = (0..<40).map { "item.\($0)" }
        let root = try TestSupport.makeProject([
            "Localizable.xcstrings": TestSupport.catalogJSON(Dictionary(uniqueKeysWithValues: keys.map { ($0, TestSupport.manual("Item")) }))
        ])
        let project = try Project.discover(root: root)
        let requested = Array(keys.prefix(20).reversed())
        let result = try KeysCommand.remove(project: project, keys: requested + [keys[0]], catalog: "Localizable.xcstrings")
        #expect(result.removed == requested)
        #expect(result.rejected[keys[0]] == "not found in Localizable.xcstrings")
        let remaining = try StringCatalog.load(root.appendingPathComponent("Localizable.xcstrings"))
        #expect(Set(remaining.keys) == Set(keys.dropFirst(20)))
    }

    @Test func statusChecksOnlyRecordedFingerprintsPerLocale() throws {
        let root = try TestSupport.makeProject([
            "Localizable.xcstrings": TestSupport.catalogJSON([
                "item.title": TestSupport.manual("Title", translations: ["de": TestSupport.unit("Titel"), "fr": TestSupport.unit("Titre"), "es": TestSupport.unit("Título")])
            ])
        ])
        let project = try Project.discover(root: root)
        let entry = try #require(try project.loadCatalogs().first?.entry("item.title"))
        let hash = FingerprintStore.sourceFingerprint(entry.sourceNode(key: "item.title", sourceLanguage: "en"))
        var store = try FingerprintStore.load(root: root)
        store.set(catalog: "Localizable.xcstrings", key: "item.title", locale: "de", fingerprint: "old")
        store.set(catalog: "Localizable.xcstrings", key: "item.title", locale: "fr", fingerprint: hash)
        try store.save()
        let status = try #require(try StatusCommand.run(project: project).catalogs.first)
        #expect(Dictionary(uniqueKeysWithValues: status.locales.map { ($0.locale, $0.stale) }) == ["de": 1, "fr": 0, "es": 0])
    }

    @Test func keysRemoveRefusesReferencedKeys() throws {
        let root = try TestSupport.makeProject([
            "App/Localizable.xcstrings": TestSupport.catalogJSON([
                "dead.key": TestSupport.manual("Dead", translations: ["de": TestSupport.unit("Tot")]),
                "live.key": TestSupport.manual("Live"),
            ]),
            ".l10n-agent/fingerprints.json": #"{"catalogs":{"App/Localizable.xcstrings":{"dead.key":{"de":"abc"}}},"version":1}"#,
            "App/V.swift": "func f() { _ = String(localized: \"live.key\") }\n",
        ])
        let project = try Project.discover(root: root)
        let result = try KeysCommand.remove(project: project, keys: ["dead.key", "live.key", "missing.key"])
        #expect(result.removed == ["dead.key"])
        #expect(result.rejected["live.key"]?.contains("still referenced") == true)
        #expect(result.rejected["missing.key"] == "not found in any readable catalog")
        let catalog = try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings"))
        #expect(catalog.keys == ["live.key"])
        #expect(try FingerprintStore.load(root: root).fingerprint(catalog: "App/Localizable.xcstrings", key: "dead.key", locale: "de") == nil)
        #expect(try KeysCommand.remove(project: project, keys: ["live.key"], force: true).removed == ["live.key"])
    }

    @Test func keysRenameMovesTranslationsFingerprintsAndCode() throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "codeStyle: symbols\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON([
                "deeplink.message.and_more": TestSupport.manual("and more", translations: ["de": TestSupport.unit("und mehr")]),
                "other.key": TestSupport.manual("Other"),
            ]),
            ".l10n-agent/fingerprints.json": #"{"catalogs":{"App/Localizable.xcstrings":{"deeplink.message.and_more":{"de":"abc"}}},"version":1}"#,
            "App/V.swift": """
            import SwiftUI
            func f() -> String { NSLocalizedString("deeplink.message.and_more", comment: "") }
            struct V: View { var body: some View { Text(.deeplinkMessageAndMore) } }
            """,
        ])
        let project = try Project.discover(root: root)
        #expect(try KeysCommand.rename(project: project, from: "deeplink.message.and_more", to: "other.key").rejected.values.first?.contains("already exists") == true)
        #expect(try KeysCommand.rename(project: project, from: "deeplink.message.and_more", to: "Bad Key").rejected.values.first?.contains("segments") == true)

        // While code uses the key, a rename without --update-code is refused (code would
        // point at a missing key, and a later remove could delete its translations).
        let refused = try KeysCommand.rename(project: project, from: "deeplink.message.and_more", to: "deeplink.message.andMore")
        #expect(refused.renamed.isEmpty)
        #expect(refused.rejected.values.first?.contains("2 reference(s) in code") == true)

        let renamed = try KeysCommand.rename(project: project, from: "deeplink.message.and_more", to: "deeplink.message.andMore", updateCode: true)
        #expect(renamed.filesChanged == ["App/V.swift"])
        let code = try String(contentsOf: root.appendingPathComponent("App/V.swift"), encoding: .utf8)
        #expect(code.contains("NSLocalizedString(\"deeplink.message.andMore\"") && code.contains("Text(.deeplinkMessageAndMore)"))
        let catalog = try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings"))
        #expect(catalog.entry("deeplink.message.andMore")?.localization("de")?.stringUnit == StringUnit(state: "translated", value: "und mehr"))
        #expect(catalog.entry("deeplink.message.and_more") == nil)
        #expect(try FingerprintStore.load(root: root).fingerprint(catalog: "App/Localizable.xcstrings", key: "deeplink.message.andMore", locale: "de") == "abc")
    }

    @Test func errorMessagesUseTheErrorScopeAndWholePhrases() throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "codeStyle: literal\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON([
                "error.unknown": TestSupport.manual("Unknown"),
                "error.network": TestSupport.manual("Network"),
                "error.storage": TestSupport.manual("Storage"),
            ]),
            "App/AppDelegate.swift": """
            final class AppDelegate {
                func currentModelContext() throws {
                    throw NSError(domain: "app", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "Model container not yet initialized", "debug": "internal detail here",
                    ])
                }
                func networkError() -> NSError {
                    NSError(domain: "app", code: 1, userInfo: [NSLocalizedDescriptionKey: "error.network"])
                }
            }
            """,
        ])
        let diagnostics = try lint(root, rules: ["L10N001"])
        #expect(diagnostics.contains { $0.message.contains("is a catalog key") })
        let plan = try Fixer(project: try Project.discover(root: root)).plan()
        #expect(plan.items.map(\.key) == ["error.modelContainerNotInitialized.message"], "the negation is kept")
        // R11: whether the error is shown cannot be seen, so it needs review.
        #expect(plan.items.first?.status == .needsReview)
        #expect(plan.items.first?.reason?.contains("NSError message") == true)
    }

    @Test func statusReportsKeysWithoutText() throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [de]\n",
            "L.xcstrings": TestSupport.catalogJSON([
                "a.title": TestSupport.manual("A title", translations: ["de": TestSupport.unit("A Titel")]),
                "common.dash": TestSupport.manual("—"),
                "%lld": ["shouldTranslate": false],
            ]),
        ])
        let report = try StatusCommand.run(project: try Project.discover(root: root))
        #expect(report.catalogs[0].withoutText == 1 && report.catalogs[0].doNotTranslate == 1)
        #expect(StatusCommand.text(report).contains("(3 keys, 2 manual; 1 without text and 1 don't translate not counted)"))
    }

    @Test(arguments: ["missing", "partial", "complete"])
    func statusAndLintCountEveryDeviceVariant(translation: String) async throws {
        // The fixture sorts keys. Put the only text on the first device in the partial case.
        let forms = translation == "partial" ? ["applewatch": "%lld items", "other": "%lld"] : ["applewatch": "%lld", "other": "%lld items"]
        let english = TestSupport.variation("device", forms)
        var nodes = ["en": english]
        if translation == "partial" { nodes["de"] = TestSupport.variation("device", ["applewatch": "%lld Artikel"]) }
        if translation == "complete" { nodes["de"] = TestSupport.variation("device", ["applewatch": "%lld", "other": "%lld Artikel"]) }
        let project = try TestSupport.project([
            "inventory.items": TestSupport.entry(nodes, manual: false),
            "inventory.symbols": TestSupport.entry(["en": TestSupport.variation("device", ["applewatch": "%lld", "other": "•"])], manual: false),
            "inventory.excluded": ["shouldTranslate": false],
            "inventory.stale": ["extractionState": "stale"],
        ])
        let status = try StatusCommand.run(project: project)
        let catalog = try #require(status.catalogs.first)
        let de = try #require(catalog.locales.first)
        let complete = translation == "complete"
        #expect(catalog.keys == 4 && catalog.withoutText == 1 && catalog.doNotTranslate == 1)
        #expect(de.total == 1 && de.needsReview == 0)
        #expect(de.missing == (complete ? 0 : 1) && de.approved == (complete ? 1 : 0))
        #expect(StatusCommand.below(status, percent: 100) == (complete ? [] : ["L.xcstrings de 0%"]))
        let findings = try lint(project.root, rules: ["L10N101", "L10N106", "L10N112"])
        #expect(findings.filter { $0.rule == "L10N106" }.map(\.key) == ["inventory.stale"])
        #expect(findings.filter { $0.rule == "L10N112" }.isEmpty)
        let missing = findings.filter { $0.rule == "L10N101" }
        #expect(missing.map(\.key) == (complete ? [] : ["inventory.items"]))
        #expect(missing.allSatisfy { $0.locales == ["de"] })

        let dryRun = try await TranslationEngine(project: project).run(TranslateOptions(dryRun: true), model: nil)
        #expect(dryRun.failed.isEmpty)
        let variants = ["missing": ["applewatch", "other"], "partial": ["other"], "complete": []]
        #expect(dryRun.units?.map(\.path) == variants[translation]?.map { ["variations", "device", $0] })
        #expect(dryRun.units?.allSatisfy { $0.key == "inventory.items" && $0.locale == "de" } == true)
    }

    @Test func statusAndLintCountPluralFormsWithText() async throws {
        let forms = ["one": "%lld", "other": "%lld items"]
        let project = try TestSupport.project([
            "%lld items": TestSupport.entry(["en": TestSupport.variation("plural", forms)], manual: false)
        ])
        let report = try StatusCommand.run(project: project)
        let de = try #require(report.catalogs.first?.locales.first { $0.locale == "de" })
        #expect(de.total == 1 && de.missing == 1)

        let findings = try Linter(project: project).run(LintOptions(rules: ["L10N101", "L10N112"], code: false)).diagnostics
        // The key "%lld items" would get an L10N112 hint without the variation guard.
        #expect(findings.filter { $0.rule == "L10N101" }.map(\.key) == ["%lld items"])
        #expect(findings.filter { $0.rule == "L10N101" }.first?.locales == ["de"])
        #expect(findings.filter { $0.rule == "L10N112" }.isEmpty)

        let dryRun = try await TranslationEngine(project: project).run(TranslateOptions(dryRun: true), model: nil)
        let unit = try #require(dryRun.units?.first)
        #expect(dryRun.planned == 1)
        #expect(unit.key == "%lld items" && unit.locale == "de")
        #expect(unit.path == [])
        #expect(unit.sourceForms == forms)
        #expect(unit.categories == ["one", "other"])
    }

    @Test func positionalSubstitutionNamesAreNotText() async throws {
        let node = TestSupport.substitution(
            "COUNT", forms: ["one": "%arg", "other": "%arg"],
            node: TestSupport.variation("device", ["applewatch": "%lld", "other": "%1$#@COUNT@"]))
        let project = try TestSupport.project(["inventory.count": TestSupport.entry(["en": node], manual: false)])
        let catalog = try #require(try StatusCommand.run(project: project).catalogs.first)
        #expect(catalog.withoutText == 1)
        #expect(StatusCommand.below(try StatusCommand.run(project: project), percent: 100).isEmpty)
        let findings = try Linter(project: project).run(LintOptions(rules: ["L10N101"], code: false)).diagnostics
        #expect(findings.isEmpty)

        let dryRun = try await TranslationEngine(project: project).run(TranslateOptions(dryRun: true), model: nil)
        #expect(dryRun.failed.isEmpty)
        #expect(dryRun.planned == 0)
        #expect(dryRun.units == [])
    }

    @Test func deviceVariantsCheckRootSubstitutions() async throws {
        let device = TestSupport.variation("device", ["applewatch": "%#@items@", "other": "%#@items@"])
        let forms = ["one": "%arg item", "other": "%arg items"]
        let project = try TestSupport.project([
            "inventory.items": TestSupport.entry([
                "en": TestSupport.substitution("items", forms: forms, node: device),
                "de": TestSupport.substitution("items", forms: ["other": "%arg Artikel"], node: device),
            ])
        ])
        let report = try StatusCommand.run(project: project)
        let de = try #require(report.catalogs.first?.locales.first { $0.locale == "de" })
        #expect(de.total == 1 && de.missing == 1 && de.approved == 0 && de.percentComplete == 0)
        #expect(StatusCommand.below(report, percent: 100) == ["L.xcstrings de 0%"])
        let missing = try Linter(project: project).run(LintOptions(rules: ["L10N101"], code: false)).diagnostics
        #expect(missing.map(\.key) == ["inventory.items"])
        #expect(missing.first?.locales == ["de"])

        let dryRun = try await TranslationEngine(project: project).run(TranslateOptions(dryRun: true), model: nil)
        #expect(dryRun.failed.isEmpty)
        #expect(dryRun.planned == 1)
        let unit = try #require(dryRun.units?.first)
        #expect(unit.catalog == "L.xcstrings")
        #expect(unit.key == "inventory.items" && unit.locale == "de")
        #expect(unit.path == ["substitutions", "items"])
        #expect(unit.categories == ["one"])
        #expect(unit.reason == "missing")
        #expect(unit.sourceForms == forms)
    }

    @Test func statusAndLintFallBackToTheKeyForEmptySources() async throws {
        let project = try TestSupport.project([
            "inventory.empty": ["localizations": ["en": [:]]],
            "inventory.blank": ["localizations": ["en": TestSupport.unit("")]],
            "%lld items": [:],
        ])
        let report = try StatusCommand.run(project: project)
        let catalog = try #require(report.catalogs.first)
        #expect(catalog.withoutText == 1)
        let de = try #require(catalog.locales.first { $0.locale == "de" })
        #expect(de.total == 2 && de.missing == 2)

        let findings = try Linter(project: project).run(LintOptions(rules: ["L10N101", "L10N112"], code: false)).diagnostics
        let missing = findings.filter { $0.rule == "L10N101" }
        #expect(missing.map(\.key) == ["%lld items", "inventory.empty"])
        #expect(missing.allSatisfy { $0.locales == ["de"] })
        #expect(findings.filter { $0.rule == "L10N112" }.map(\.key) == ["%lld items"])

        let dryRun = try await TranslationEngine(project: project).run(TranslateOptions(dryRun: true), model: nil)
        #expect(dryRun.planned == 1)
        #expect(dryRun.units?.map(\.key) == ["%lld items"])
    }

    @Test func migrationUsesCodeAndSectionComments() throws {
        let english = """
            /* pangiMac — English */

            /* Settings */

            "settings.title" = "Settings";
            "settings.lock" = "Lock";
            /* Shown above the list. */
            "settings.header" = "Header";
            "settings.footer" = "Footer";

            "settings.version" = "Version";
            """
        let root = try TestSupport.makeProject([
            "App/en.lproj/Localizable.strings": english,
            "App/V.swift": "func f() -> String { NSLocalizedString(\"settings.lock\", comment: \"Button that locks the app now.\") }\n",
        ])
        _ = try MigrateCommand.run(project: try Project.discover(root: root), apply: true)
        let catalog = try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings"))
        #expect(catalog.entry("settings.title")?.comment == "Settings", "the file title is skipped, the section applies")
        #expect(catalog.entry("settings.lock")?.comment == "Button that locks the app now.", "code comments beat section comments")
        #expect(catalog.entry("settings.header")?.comment == "Shown above the list.")
        #expect(catalog.entry("settings.footer")?.comment == "Shown above the list.", "a comment heads its block of entries")
        #expect(catalog.entry("settings.version")?.comment == "Settings", "after a blank line the section applies again")
    }

    @Test func filesOfTestTargetsAreNotScanned() throws {
        let pbxproj = """
            // !$*UTF8*$!
            {
                archiveVersion = 1;
                objectVersion = 77;
                objects = {
                    G1 = { isa = PBXFileSystemSynchronizedRootGroup; path = AppTests; sourceTree = "<group>"; };
                    G2 = { isa = PBXFileSystemSynchronizedRootGroup; path = App; sourceTree = "<group>"; };
                    T1 = { isa = PBXNativeTarget; name = AppTests; productType = "com.apple.product-type.bundle.unit-test"; fileSystemSynchronizedGroups = (G1); };
                    T2 = { isa = PBXNativeTarget; name = App; productType = "com.apple.product-type.application"; fileSystemSynchronizedGroups = (G2); };
                };
                rootObject = P1;
            }
            """
        let root = try TestSupport.makeProject([
            "App.xcodeproj/project.pbxproj": pbxproj,
            "AppTests/Polling.swift": "final class Poller { func f() { label.text = \"Waiting for sync\" } }\n",
            "AppTests/Route.swift": "let a = Text(name ?? \"route.old\")\n",
            "App/V.swift": "final class Screen { func f() { label.text = \"Shown for sure\" } }\n",
            "Localizable.xcstrings": TestSupport.catalogJSON(["route.old": TestSupport.manual("Route")]),
        ])
        let project = try Project.discover(root: root)
        #expect(project.xcode.testFolders.map(\.lastPathComponent) == ["AppTests"])
        #expect(try lint(root, rules: ["L10N001"]).map(\.file) == ["App/V.swift"])
        #expect(DoctorCommand.swiftFilesDetail(project) == "1 Swift file(s) scanned (2 test or generated file(s) skipped)")
        // `keys rename` reads them, but does not rewrite text that may be shown as it is.
        #expect(try KeysCommand.rename(project: project, from: "route.old", to: "route.new", updateCode: true).rejected["route.old"]?.contains("plain or built string") == true)
    }

    @Test func wrappedTranslationsAreReported() async throws {
        #expect(FormatParity.wrapperProblem(source: "An error occurred: %@", target: #"{"text":"Ein Fehler: %@"}"#) != nil)
        #expect(FormatParity.wrapperProblem(source: "[beta] Feature", target: "[Beta] Funktion") == nil, "brackets in prose are fine")
        #expect(FormatParity.wrapperProblem(source: "Hello", target: "```\nHallo\n```") != nil)
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [de]\n",
            "L.xcstrings": TestSupport.catalogJSON([
                "error.unknown": TestSupport.manual("An error occurred: %@", translations: ["de": TestSupport.unit(#"{"text":"Ein Fehler ist aufgetreten: %@"}"#)])
            ]),
        ])
        let findings = try lint(root, rules: ["L10N113"])
        #expect(findings.map(\.key) == ["error.unknown"] && findings.first?.severity == .warning)

        // translate rejects such model output and retries.
        let model = EchoTranslator(transform: { _, text in #"{"text":"\#(text)"}"# }).model()
        let fresh = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [de]\ntranslator: { maxRetries: 0 }\n", "L.xcstrings": TestSupport.catalogJSON(["a.title": TestSupport.manual("Hello")]),
        ])
        let report = try await TranslationEngine(project: try Project.discover(root: fresh)).run(TranslateOptions(), model: model)
        #expect(report.translated == 0)
        #expect(report.failed.first?.reason.contains("JSON value") == true)
    }

    @Test func replacingApprovedTranslationsIsExplicit() throws {
        let project = try TestSupport.project([
            "error.unknown": TestSupport.manual("An error occurred: %@", translations: ["de": TestSupport.unit(#"{"text":"Ein Fehler ist aufgetreten: %@"}"#)]),
            "kept.title": TestSupport.manual("Hello", translations: ["de": TestSupport.unit("Hallo")]),
        ])
        let engine = TranslationEngine(project: project)
        let same = ProvidedTranslation(key: "kept.title", locale: "de", value: "Hallo")
        let unchanged = try engine.applyProvided([same], replaceApproved: true)
        #expect(unchanged.translated == 0 && unchanged.failed.isEmpty && unchanged.warnings.first?.contains("left as is") == true)
        #expect(try project.loadCatalogs().first?.entry("kept.title")?.localization("de")?.stringUnit?.state == "translated")

        let fix = ProvidedTranslation(key: "error.unknown", locale: "de", value: "Ein Fehler ist aufgetreten: %@")
        let refused = try engine.applyProvided([fix])
        #expect(refused.failed.first?.reason.contains("--replace-approved") == true)
        let replaced = try engine.applyProvided([fix], replaceApproved: true)
        #expect(replaced.translated == 1 && replaced.warnings.first?.contains("needs review again") == true)
        let unit = try project.loadCatalogs().first?.entry("error.unknown")?.localization("de")?.stringUnit
        #expect(unit == StringUnit(state: "needs_review", value: "Ein Fehler ist aufgetreten: %@"))
        // Still validated: a broken replacement is refused.
        #expect(try engine.applyProvided([ProvidedTranslation(key: "error.unknown", locale: "de", value: "Fehler")], replaceApproved: true).failed.count == 1)
    }

    @Test func renameKeepsTheSourceTextOfExtractedKeys() throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "codeStyle: literal\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON(["Hello world": ["localizations": ["de": TestSupport.unit("Hallo Welt")]]]),
            "App/V.swift": "import SwiftUI\nstruct V: View { var body: some View { Text(\"Hello world\") } }\n",
        ])
        let result = try KeysCommand.rename(project: try Project.discover(root: root), from: "Hello world", to: "home.greeting", updateCode: true)
        #expect(result.renamed == ["Hello world": "home.greeting"])
        let entry = try #require(try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings")).entry("home.greeting"))
        #expect(entry.localization("en")?.stringUnit == StringUnit(state: "translated", value: "Hello world"))
        #expect(entry.isManual && entry.localization("de")?.stringUnit?.value == "Hallo Welt")
        #expect(try String(contentsOf: root.appendingPathComponent("App/V.swift"), encoding: .utf8).contains("Text(\"home.greeting\")"))
    }

    @Test func renameOnlyTouchesLocalizationLookups() throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "codeStyle: symbols\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON(["title": TestSupport.manual("Title")]),
            "App/Settings.xcstrings": TestSupport.catalogJSON(["title": TestSupport.manual("Settings title")]),
            "App/V.swift": """
            import SwiftUI
            struct V: View {
                var body: some View {
                    VStack {
                        Text(.title).font(.title)
                        Text(.Settings.title)
                        Button(String(localized: "title")) {}
                    }
                }
            }
            """,
        ])
        let result = try KeysCommand.rename(project: try Project.discover(root: root), from: "title", to: "home.title", catalog: "App/Localizable.xcstrings", updateCode: true)
        #expect(result.renamed == ["title": "home.title"], "\(result.rejected)")
        let code = try String(contentsOf: root.appendingPathComponent("App/V.swift"), encoding: .utf8)
        #expect(code.contains("Text(.homeTitle).font(.title)"), "only the lookup changes, not .font(.title)")
        #expect(code.contains("Text(.Settings.title)"), "another table's symbol stays")
        #expect(code.contains("String(localized: \"home.title\")"))

        // A plain string equal to the key keeps it alive for L10N106 and keys remove, so the
        // rename is refused rather than stranding it.
        let plain = try TestSupport.makeProject([
            ".l10n-agent.yml": "codeStyle: symbols\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON(["title": TestSupport.manual("Title")]),
            "App/V.swift": "import SwiftUI\nstruct V: View { var body: some View { Button(String(localized: \"title\")) { print(\"title\") } } }\n",
        ])
        let refused = try KeysCommand.rename(project: try Project.discover(root: plain), from: "title", to: "home.title", updateCode: true)
        #expect(refused.renamed.isEmpty && refused.rejected["title"]?.contains("App/V.swift:2") == true)
        #expect(try String(contentsOf: plain.appendingPathComponent("App/V.swift"), encoding: .utf8).contains("String(localized: \"title\")"), "nothing was rewritten")
    }

    @Test func removeRefusesBuildAndExtractedKeys() throws {
        let root = try TestSupport.makeProject([
            "App/InfoPlist.xcstrings": TestSupport.catalogJSON([
                "NSCameraUsageDescription": TestSupport.manual("Scan codes", translations: ["de": TestSupport.unit("Codes scannen")])
            ]),
            "App/Localizable.xcstrings": TestSupport.catalogJSON([
                "%lld items": ["localizations": ["de": TestSupport.unit("%lld Einträge")]],
                "Old text": ["extractionState": "stale", "localizations": ["de": TestSupport.unit("Alter Text")]],
            ]),
            "App/Broken.xcstrings": "{ not json",
            "App/V.swift": "import SwiftUI\nstruct V: View { let n: Int; var body: some View { Text(\"\\(n) items\") } }\n",
        ])
        let before = try Data(contentsOf: root.appendingPathComponent("App/InfoPlist.xcstrings"))
        let result = try KeysCommand.remove(project: try Project.discover(root: root), keys: ["NSCameraUsageDescription", "%lld items", "Old text"])
        #expect(result.removed == ["Old text"], "only the stale key can go; a malformed unrelated catalog does not block it")
        #expect(result.rejected["NSCameraUsageDescription"]?.contains("used by the build") == true)
        #expect(result.rejected["%lld items"]?.contains("extracts this key") == true)
        #expect(result.catalogsChanged == ["App/Localizable.xcstrings"])
        #expect(try Data(contentsOf: root.appendingPathComponent("App/InfoPlist.xcstrings")) == before, "untouched catalogs are not rewritten")
    }

    @Test func nestedTestGroupsResolveThroughTheirParents() {
        let pbxproj = """
            {
                objects = {
                    M = { isa = PBXGroup; children = (TG, G2); sourceTree = "<group>"; };
                    TG = { isa = PBXGroup; children = (G1); path = Tests; sourceTree = "<group>"; };
                    G1 = { isa = PBXFileSystemSynchronizedRootGroup; path = App; sourceTree = "<group>"; };
                    G2 = { isa = PBXFileSystemSynchronizedRootGroup; path = App; sourceTree = "<group>"; };
                    G3 = { isa = PBXFileSystemSynchronizedRootGroup; path = Shared; sourceTree = SOURCE_ROOT; exceptions = (E1); };
                    E1 = { isa = PBXFileSystemSynchronizedBuildFileExceptionSet; target = T2; };
                    T1 = { isa = PBXNativeTarget; productType = "com.apple.product-type.bundle.unit-test"; fileSystemSynchronizedGroups = (G1, G3); };
                    T2 = { isa = PBXNativeTarget; productType = "com.apple.product-type.application"; fileSystemSynchronizedGroups = (G2); };
                    P = { isa = PBXProject; mainGroup = M; };
                };
            }
            """
        let folders = XcodeSettings.testFolders(pbxproj: pbxproj, projectDirectory: URL(fileURLWithPath: "/repo"))
        #expect(folders.map(\.path) == ["/repo/Tests/App"], "the nested group resolves under Tests; Shared gives files to the app")
    }

    @Test func migrationSkipsHeadersAndPrefersCodeOverBlockComments() throws {
        let english = """
            /* Copyright 2024 Acme Inc. */

            /* Toolbar */
            "toolbar.add" = "Add";
            "toolbar.edit" = "Edit";
            """
        let root = try TestSupport.makeProject([
            "App/en.lproj/Localizable.strings": english,
            "App/V.swift": "func f() -> String { NSLocalizedString(\"toolbar.edit\", comment: \"Edits the selected account.\") }\n",
            "Other/W.swift": "func g() -> String { NSLocalizedString(\"toolbar.add\", comment: \"Another target's comment\") }\n",
        ])
        _ = try MigrateCommand.run(project: try Project.discover(root: root), apply: true)
        let catalog = try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings"))
        #expect(catalog.entry("toolbar.add")?.comment == "Toolbar", "the copyright header is not a section; other targets' code does not count")
        #expect(catalog.entry("toolbar.edit")?.comment == "Edits the selected account.", "code comments beat block comments")
    }
}
