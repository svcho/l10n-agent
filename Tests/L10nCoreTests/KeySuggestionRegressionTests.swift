import Foundation
import Testing

@testable import L10nCore

/// Regression tests pinning the key selection `Fixer.plan` must keep while computing
/// manual keys, source matches and symbol names once per catalog instead of per finding:
/// code-point minimum reuse, canonical (String ==) source matching, exact-byte key
/// comparisons, symbol collisions (catalog and planned, mixed styles included) and
/// prefix following all stay as they were.
@Suite("Key suggestion regressions")
struct KeySuggestionRegressionTests {
    private func makePlan(catalog: String, files: [String: String], config: String) throws -> FixPlan {
        var all = [
            ".l10n-agent.yml": config,
            "App/Localizable.xcstrings": catalog,
        ]
        for (path, content) in files { all[path] = content }
        let root = try TestSupport.makeProject(all)
        return try Fixer(project: Project.discover(root: root)).plan()
    }

    /// Of several manual keys with the same text, the code-point minimum is reused,
    /// in literal and symbol style alike.
    @Test func reusePicksCodePointMinimumKey() throws {
        let catalog = TestSupport.catalogJSON([
            "common.num2": TestSupport.manual("Same"),
            "common.num10": TestSupport.manual("Same"),
        ])
        let files = ["App/Grid.swift": "import SwiftUI\nstruct Grid: View { var body: some View { Text(\"Same\") } }\n"]
        for style in ["literal", "symbols"] {
            let plan = try makePlan(catalog: catalog, files: files, config: "codeStyle: \(style)\n")
            let item = try #require(plan.items.first { $0.sourceValue == "Same" })
            #expect(item.key == "common.num10", "style \(style)")
            #expect(item.reusesExistingKey, "style \(style)")
        }
    }

    /// Source values compare with Swift String == (canonical), so a precomposed
    /// literal reuses a key whose stored value is decomposed. The two canonically
    /// equal keys generate the same symbol, so symbol style refuses the reuse.
    @Test func reuseMatchesSourceValueCanonically() throws {
        let catalog = """
            {
              "sourceLanguage" : "en",
              "strings" : {
                "common.caf\u{00E9}" : {
                  "extractionState" : "manual",
                  "localizations" : { "en" : { "stringUnit" : { "state" : "translated", "value" : "Cafe\u{0301}" } } }
                },
                "common.cafe\u{0301}" : {
                  "extractionState" : "manual",
                  "localizations" : { "en" : { "stringUnit" : { "state" : "translated", "value" : "Other" } } }
                }
              },
              "version" : "1.1"
            }
            """
        let files = ["App/Grid.swift": "import SwiftUI\nstruct Grid: View { var body: some View { Text(\"Caf\u{00E9}\") } }\n"]

        let literal = try makePlan(catalog: catalog, files: files, config: "codeStyle: literal\n")
        let reused = try #require(literal.items.first { $0.sourceValue == "Caf\u{00E9}" })
        #expect(ByteKey(reused.key) == ByteKey("common.caf\u{00E9}"))
        #expect(reused.reusesExistingKey)

        let symbols = try makePlan(catalog: catalog, files: files, config: "codeStyle: symbols\n")
        let fresh = try #require(symbols.items.first { $0.sourceValue == "Caf\u{00E9}" })
        #expect(fresh.key == "grid.cafe")
        #expect(!fresh.reusesExistingKey)
    }

    /// Two manual keys that generate the same symbol (mixed camel/snake style) are
    /// reused in literal style but not where the file's rewrites use symbols.
    @Test func symbolCollisionBlocksReuseOnlyWhereSymbolsAreGenerated() throws {
        let catalog = TestSupport.catalogJSON([
            "settings.darkMode": TestSupport.manual("Dark mode"),
            "settings.dark_mode": TestSupport.manual("Dark mode"),
        ])
        let files = [
            "App/Settings.swift": """
            import SwiftUI
            struct SettingsView: View {
                var body: some View { Toggle(\"Dark mode\", isOn: .constant(true)) }
            }
            """
        ]

        let literal = try makePlan(catalog: catalog, files: files, config: "codeStyle: literal\n")
        let reused = try #require(literal.items.first { $0.sourceValue == "Dark mode" })
        #expect(reused.key == "settings.darkMode")
        #expect(reused.reusesExistingKey)

        let symbols = try makePlan(catalog: catalog, files: files, config: "codeStyle: symbols\n")
        let fresh = try #require(symbols.items.first { $0.sourceValue == "Dark mode" })
        #expect(fresh.key == "settings.darkMode.toggle")
        #expect(!fresh.reusesExistingKey)
    }

    /// A planned key collides by generated symbol with an earlier planned key whose
    /// style differs (camel prefix followed from sibling keys, snake slug from the
    /// policy), so the later finding gets a numbered key. Literal style, which never
    /// checks symbols, keeps the plain key.
    @Test func plannedSymbolCollisionAcrossMixedStyles() throws {
        let catalog = TestSupport.catalogJSON([
            "mac.settings.hotkey": TestSupport.manual("Hotkey"),
            "mac.settings.brightness": TestSupport.manual("Brightness"),
            "mac.volume": TestSupport.manual("Volume"),
            "mac.brightness": TestSupport.manual("Brightness level"),
        ])
        let files = [
            "App/Panels.swift": """
            import SwiftUI
            struct PanelA: View {
                let hotkey = String(localized: "mac.settings.hotkey")
                let brightness = String(localized: "mac.settings.brightness")
                var body: some View { Text(\"Dark mode\") }
            }
            struct PanelB: View {
                let volume = String(localized: "mac.volume")
                let brightness = String(localized: \"mac.brightness\")
                var body: some View { Text(\"Settings dark mode\") }
            }
            """
        ]

        let symbols = try makePlan(
            catalog: catalog, files: files, config: "codeStyle: symbols\nkeys:\n  style: dotted.snake\n")
        let first = try #require(symbols.items.first { $0.sourceValue == "Dark mode" })
        #expect(first.key == "mac.settings.dark_mode")
        let second = try #require(symbols.items.first { $0.sourceValue == "Settings dark mode" })
        #expect(second.key == "mac.settings_dark_mode2")

        let literal = try makePlan(
            catalog: catalog, files: files, config: "codeStyle: literal\nkeys:\n  style: dotted.snake\n")
        let secondLiteral = try #require(literal.items.first { $0.sourceValue == "Settings dark mode" })
        #expect(secondLiteral.key == "mac.settings_dark_mode")
    }

    /// With no sibling keys to follow, a dominant first segment of the catalog's
    /// manual keys prefixes the new key under the type-derived scope.
    @Test func dominantFirstSegmentPrefixesNewKeys() throws {
        let catalog = TestSupport.catalogJSON([
            "app.a": TestSupport.manual("A"),
            "app.b": TestSupport.manual("B"),
            "app.c": TestSupport.manual("C"),
            "app.d": TestSupport.manual("D"),
            "app.e": TestSupport.manual("E"),
        ])
        let files = ["App/Home.swift": "import SwiftUI\nstruct HomeView: View { var body: some View { Text(\"Fresh text\") } }\n"]
        let plan = try makePlan(catalog: catalog, files: files, config: "codeStyle: literal\n")
        let item = try #require(plan.items.first { $0.sourceValue == "Fresh text" })
        #expect(item.key == "app.home.freshText")
    }

    /// Only manual keys are reuse candidates; an extracted key with the same text
    /// stays untouched and a fresh key is planned.
    @Test func nonManualKeysAreNotReused() throws {
        let catalog = TestSupport.catalogJSON([
            "common.ignored": TestSupport.entry(["en": TestSupport.unit("Ignored")], manual: false)
        ])
        let files = ["App/Grid.swift": "import SwiftUI\nstruct Grid: View { var body: some View { Text(\"Ignored\") } }\n"]
        let plan = try makePlan(catalog: catalog, files: files, config: "codeStyle: literal\n")
        let item = try #require(plan.items.first { $0.sourceValue == "Ignored" })
        #expect(item.key == "grid.ignored")
        #expect(!item.reusesExistingKey)
    }

    /// Error descriptions follow the catalog's error scope when at least three
    /// manual keys start with it.
    @Test func errorScopeFollowsCatalogErrorKeys() throws {
        let catalog = TestSupport.catalogJSON([
            "error.a": TestSupport.manual("A"),
            "error.b": TestSupport.manual("B"),
            "error.c": TestSupport.manual("C"),
        ])
        let files = [
            "App/Errors.swift": """
            import Foundation
            func makeError() -> NSError {
                NSError(domain: "com.example", code: 1, userInfo: [NSLocalizedDescriptionKey: "Something failed"])
            }
            """
        ]
        let plan = try makePlan(catalog: catalog, files: files, config: "codeStyle: literal\n")
        let item = try #require(plan.items.first { $0.api.hasPrefix("userInfo[") })
        #expect(item.key == "error.somethingFailed.message")
        #expect(item.status == .needsReview)
    }

    /// keysBySymbol keeps the first key in catalog (Xcode) order when two manual keys
    /// generate the same symbol, and the followed prefix reflects that choice. Xcode
    /// order sorts `a.b_c` before `a.b.c` (ICU collation), so `.aBC` resolves to
    /// `a.b_c` and the shared prefix with `a.b.x` stops at `a`.
    @Test func keysBySymbolKeepsFirstKeyInCatalogOrder() throws {
        let catalog = TestSupport.catalogJSON([
            "a.b_c": TestSupport.manual("V1"),
            "a.b.c": TestSupport.manual("V2"),
            "a.b.x": TestSupport.manual("V3"),
        ])
        let files = [
            "App/Profile.swift": """
            import SwiftUI
            struct ProfileView: View {
                let first = Text(.aBC)
                let second = Text(.aBX)
                var body: some View { Text(\"Hello\") }
            }
            """
        ]
        let plan = try makePlan(catalog: catalog, files: files, config: "codeStyle: symbols\n")
        let item = try #require(plan.items.first { $0.sourceValue == "Hello" })
        #expect(item.key == "a.hello")
    }
}
