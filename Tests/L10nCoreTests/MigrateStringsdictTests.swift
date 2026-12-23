import Foundation
import Testing

@testable import L10nCore

/// `.stringsdict` rules keep reading the same arguments after `migrate`.
@Suite struct MigrateStringsdictTests {
    static func plural(_ other: String, one: String? = nil, type: String = "d") -> [String: Any] {
        var rule: [String: Any] = ["NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": type, "other": other]
        rule["one"] = one
        return rule
    }

    static func node(_ format: String, _ variables: [String: [String: Any]]) throws -> LocalizationNode {
        try StringsDictFile.convert(format: format, rule: variables, key: "k").node
    }

    private func other(_ node: LocalizationNode, _ name: String) -> String? {
        node.substitutions[name]?.variations["plural"]?["other"]?.stringUnit?.value
    }

    @Test func specifiersAfterAVariableGetTheirPosition() throws {
        let after = try Self.node("%#@photos@ by %@", ["photos": Self.plural("%d photos")])
        #expect(after.stringUnit?.value == "%#@photos@ by %2$@")
        #expect(after.substitutions["photos"]?.argNum == 1 && other(after, "photos") == "%arg photos")
        // Already numbered the same way in a catalog: unchanged.
        let before = try Self.node("%@ has %#@photos@", ["photos": Self.plural("%d photos")])
        #expect(before.stringUnit?.value == "%@ has %#@photos@")
        #expect(before.substitutions["photos"]?.argNum == 2)
        // All or none of a text's specifiers are positional.
        #expect(try Self.node("%@: %#@photos@ by %@", ["photos": Self.plural("%d")]).stringUnit?.value == "%1$@: %#@photos@ by %3$@")
        let second = try Self.node("Read %#@pages@", ["pages": Self.plural("%d of %d pages")])
        #expect(other(second, "pages") == "%arg of %2$d pages")
    }

    @Test func nestedVariablesBecomeSubstitutions() throws {
        let node = try Self.node(
            "%#@files@", ["files": Self.plural("%d files in %#@folders@", one: "%d file in %#@folders@"), "folders": Self.plural("%d folders", one: "%d folder")])
        #expect(node.stringUnit?.value == "%#@files@" && node.variations.isEmpty)
        #expect(other(node, "files") == "%arg files in %#@folders@")
        #expect(node.substitutions["folders"]?.argNum == 2 && other(node, "folders") == "%arg folders")
        #expect(node.substitutions["folders"]?.variations["plural"]?["one"]?.stringUnit?.value == "%arg folder")
    }

    @Test func wholeStringRulesStayPlainVariationsWhenXcodeCanInferTheNumber() throws {
        let plain = try Self.node("%#@n@", ["n": Self.plural("%d files", one: "One file")])
        #expect(plain.stringUnit == nil && plain.substitutions.isEmpty)
        #expect(plain.variations["plural"]?["other"]?.stringUnit?.value == "%d files")
        let second = try Self.node("%2$#@n@", ["n": Self.plural("%d files")])
        #expect(second.variations["plural"]?["other"]?.stringUnit?.value == "%2$d files")
        let long = try Self.node("%#@n@", ["n": Self.plural("%ld files", one: "One file", type: "li")])
        #expect(long.substitutions.isEmpty)
        for texts in [Self.plural("Many files", one: "One file"), Self.plural("%ld files", one: "%d file")] {
            let node = try Self.node("%#@n@", ["n": texts])
            #expect(node.stringUnit?.value == "%#@n@" && node.substitutions["n"]?.argNum == 1)
        }
    }

    @Test func rulesACatalogCannotExpressAreRefused() {
        let count = Self.plural("%d")
        let refused: [(String, [String: [String: Any]], String)] = [
            ("%#@a@", ["a": Self.plural("%d in %#@b@")], "defines no b rule"),
            ("%#@a@", ["a": Self.plural("%d in %#@b@"), "b": Self.plural("%d of %#@a@")], "%#@a@ refers to itself"),
            ("%#@a@", ["a": Self.plural("%d in %#@b@", one: "One in %#@b@"), "b": count], "%#@b@ counts argument 1 in one place and 2 in another"),
            ("%#@a@ and %#@a@", ["a": count], "%#@a@ counts argument 1 in one place and 2 in another"),
            ("%#@a@ %*d", ["a": count], "%*d next to a plural variable is not supported"),
            ("%#@a@ %#@b-c@", ["a": count, "b-c": count], "name is not supported"),
            ("%0$#@a@", ["a": count], "invalid argument position"),
            ("%9223372036854775807$#@a@", ["a": count], "invalid argument position"),
            ("%#@a@", ["a": Self.plural("%d of %0$d")], "invalid argument position"),
            ("%#@a@", ["a": Self.plural("%d of %99999999999999999999$d")], "invalid argument position"),
            ("%#@a@ by %'d", ["a": count], "\"%'d\" reads an argument in a way that is not supported"),
            ("%#@a@ 100% discount %d", ["a": count], "\"% discount %\" reads an argument"),
            ("%#@a@ 5% %d", ["a": count], "\"% %d\" reads an argument"),
            ("%#@a@", ["a": Self.plural("%d files at %arg")], "\"%arg\" reads an argument"),
            ("Found %#@a@", ["a": Self.plural("%0$'d files")], "reads an argument"),
            ("%d", [:], "has no %#@variable@"),
        ]
        for (format, variables, message) in refused {
            #expect("\(format) should be refused: \(message)") {
                _ = try Self.node(format, variables)
            } throws: { "\($0)".contains(message) }
        }
    }

    @Test func refusedRulesKeepTheLegacyFile() throws {
        let root = try TestSupport.makeProject([:])
        let legacy = root.appendingPathComponent("App/en.lproj/Localizable.stringsdict")
        try write(["k": ["NSStringLocalizedFormatKey": "%#@a@", "a": Self.plural("%d in %#@b@")]], to: legacy)
        let result = try MigrateCommand.run(project: try Project.discover(root: root), apply: true, removeLegacy: true)
        #expect(result.failed["App/en.lproj/Localizable.stringsdict"]?.contains("defines no b rule") == true)
        #expect(result.removed.isEmpty && FileManager.default.fileExists(atPath: legacy.path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("App/Localizable.xcstrings").path))
    }

    @Test func languagesOfOneKeyUseOneShape() throws {
        let format = "NSStringLocalizedFormatKey"
        let root = try TestSupport.makeProject([:])
        let numbered = Self.plural("%d files", one: "One file")
        try write(["mixed": [format: "%#@a@", "a": numbered], "same": [format: "%#@a@", "a": numbered]], to: root.appendingPathComponent("App/en.lproj/Localizable.stringsdict"))
        try write(
            ["mixed": [format: "%#@a@", "a": Self.plural("Viele Dateien", one: "Eine Datei")], "same": [format: "%#@a@", "a": Self.plural("%d Dateien", one: "Eine Datei")]],
            to: root.appendingPathComponent("App/de.lproj/Localizable.stringsdict"))
        let result = try MigrateCommand.run(project: try Project.discover(root: root), apply: true)
        #expect(result.failed.isEmpty)
        let catalog = try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings"))
        for locale in ["en", "de"] {
            #expect(catalog.entry("mixed")?.localization(locale)?.stringUnit?.value == "%#@a@")
            #expect(catalog.entry("same")?.localization(locale)?.substitutions.isEmpty == true)
        }
        // The shapes agree; what is left is true of the legacy text: its "other" form omits the number.
        let diagnostics = try Linter(project: try Project.discover(root: root)).run(LintOptions(rules: ["L10N101", "L10N104"])).diagnostics
        #expect(diagnostics.count == 1 && diagnostics.first?.message.contains("missing %arg") == true)
    }

    @Test func sharedShapesUseTheSourceVariableAndIgnoreBaseDuplicates() throws {
        let format = "NSStringLocalizedFormatKey"
        let root = try TestSupport.makeProject([:])
        let english = Self.plural("%d files", one: "One file")
        try write(
            ["k": [format: "%#@files@", "files": english], "base": [format: "%#@n@", "n": english]], to: root.appendingPathComponent("App/en.lproj/Localizable.stringsdict"))
        try write(
            ["k": [format: "%#@dateien@", "dateien": Self.plural("% d Dateien", one: "Eine Datei")]], to: root.appendingPathComponent("App/de.lproj/Localizable.stringsdict"))
        try write(["base": [format: "%#@n@", "n": Self.plural("Many", one: "One")]], to: root.appendingPathComponent("App/Base.lproj/Localizable.stringsdict"))
        let result = try MigrateCommand.run(project: try Project.discover(root: root), apply: true)
        #expect(result.failed.isEmpty)
        let catalog = try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings"))
        for locale in ["en", "de"] {
            let node = try #require(catalog.entry("k")?.localization(locale))
            #expect(node.stringUnit?.value == "%#@files@" && node.substitutions["files"]?.argNum == 1 && node.substitutions.count == 1)
        }
        #expect(catalog.entry("base")?.localization("en")?.substitutions.isEmpty == true)
    }

    @Test func aRuleThatCannotTakeTheSharedShapeFailsOnlyItsTable() throws {
        let format = "NSStringLocalizedFormatKey"
        let root = try TestSupport.makeProject(["App/en.lproj/Other.strings": "\"a.title\" = \"A\";\n"])
        let legacy = root.appendingPathComponent("App/en.lproj/Localizable.stringsdict")
        try write(["k": [format: "%#@a@", "a": Self.plural("%d %*c")]], to: legacy)
        try write(["k": [format: "%#@a@", "a": Self.plural("Viele")]], to: root.appendingPathComponent("App/de.lproj/Localizable.stringsdict"))
        let result = try MigrateCommand.run(project: try Project.discover(root: root), apply: true, removeLegacy: true)
        #expect(result.failed["App/en.lproj/Localizable.stringsdict"]?.contains("%*c next to a plural variable") == true)
        #expect(result.tables.map(\.catalog) == ["App/Other.xcstrings"])
        #expect(FileManager.default.fileExists(atPath: legacy.path))
    }

    /// Formats the legacy file and the compiled catalog with the same arguments.
    @Test(.enabled(if: TestSupport.hasXcstringstool, "needs xcstringstool"))
    func migratedRulesFormatLikeTheLegacyFile() throws {
        let b = Self.plural("%d folders", one: "%d folder")
        let rules: [String: [String: Any]] = [
            "whole": ["format": "%#@a@", "a": Self.plural("%d files", one: "One file")],
            "whole.second": ["format": "%2$#@a@", "a": Self.plural("%d files", one: "One file")],
            "whole.two": ["format": "%#@a@", "a": Self.plural("%d of %d")],
            "whole.second.two": ["format": "%2$#@a@", "a": Self.plural("%1$d of %2$d", one: "%1$d of one")],
            "words": ["format": "%#@a@", "a": Self.plural("Many", one: "Just one")],
            "conversions": ["format": "%#@a@", "a": Self.plural("%ld files", one: "%d file")],
            "flag": ["format": "%#@a@", "a": Self.plural("% d files", one: "% d file")],
            "padded": ["format": "%#@a@", "a": Self.plural("%05d files", one: "%05d file")],
            "grouped": ["format": "%#@a@", "a": Self.plural("%'d files", one: "%'d file")],
            "quotes": ["format": "%d%% 'off' for %#@a@ (5% ) 5%!", "a": Self.plural("%d%%'d files")],
            "declared.type": ["format": "%#@a@", "a": Self.plural("%d files", one: "One file", type: "lld")],
            "long": ["format": "%#@a@", "a": Self.plural("%ld files", one: "One file", type: "li")],
            "width": ["format": "%#@a@ %3$*2$d %d", "a": Self.plural("%d files")],
            "before": ["format": "%d has %#@a@", "a": Self.plural("%d files", one: "%d file")],
            "after": ["format": "%#@a@ by %d", "a": Self.plural("%d files", one: "%d file")],
            "around": ["format": "%d: %#@a@ by %d, 5%%", "a": Self.plural("%d files", one: "%d file")],
            "inside": ["format": "Read %#@a@", "a": Self.plural("%d of %d", one: "%d (%2$d)")],
            "repeated": ["format": "%1$#@a@, %1$#@a@", "a": Self.plural("%d files")],
            "nested": ["format": "%#@a@", "a": Self.plural("%d files in %#@b@", one: "%d file in %#@b@"), "b": b],
            "nested.text": ["format": "Found %#@a@.", "a": Self.plural("%d files in %#@b@"), "b": b],
            "nested.first": ["format": "%#@a@", "a": Self.plural("%#@b@ with %d files"), "b": b],
            "nested.swapped": ["format": "%2$#@a@", "a": Self.plural("%2$d files in %1$#@b@"), "b": Self.plural("%1$d folders")],
            "nested.same": ["format": "%1$#@a@", "a": Self.plural("%1$d files, %1$#@b@"), "b": Self.plural("%1$d folders")],
            "nested.deep": ["format": "%#@a@ %d", "a": Self.plural("%d files in %#@b@"), "b": Self.plural("%d folders on %#@c@"), "c": Self.plural("%d disks", one: "%d disk")],
        ]
        let root = try TestSupport.makeProject([:])
        let plist = rules.mapValues { rule in
            Dictionary(uniqueKeysWithValues: rule.map { ($0.key == "format" ? "NSStringLocalizedFormatKey" : $0.key, $0.value) })
        }
        try write(plist, to: root.appendingPathComponent("App/en.lproj/Localizable.stringsdict"))
        try write(plist, to: root.appendingPathComponent("Old.bundle/en.lproj/Localizable.stringsdict"))
        let result = try MigrateCommand.run(project: try Project.discover(root: root), apply: true)
        #expect(result.failed.isEmpty && result.tables.first?.keys == rules.count)
        #expect(try Linter(project: try Project.discover(root: root)).run(LintOptions(rules: ["L10N100", "L10N101", "L10N104"])).diagnostics.isEmpty)

        let compiled = root.appendingPathComponent("New.bundle")
        try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)
        let (status, output) = TestSupport.shell([
            "xcrun", "xcstringstool", "compile", root.appendingPathComponent("App/Localizable.xcstrings").path, "--output-directory", compiled.path,
        ])
        #expect(status == 0, "\(output)")
        let old = try #require(Bundle(url: root.appendingPathComponent("Old.bundle")))
        let new = try #require(Bundle(url: compiled))
        for key in rules.keys.sorted() {
            for arguments in [[1, 1, 7], [1, 3, 1], [5, 1, 7], [5, 3, 1], [4_294_967_297, 4_294_967_297, 1]] {
                let formatted = [old, new].map {
                    String(format: $0.localizedString(forKey: key, value: nil, table: nil), locale: Locale(identifier: "en"), arguments: arguments)
                }
                #expect(formatted[0] == formatted[1], "\(key) with \(arguments)")
                #expect(formatted[0] != key)
            }
        }
    }

    private func write(_ plist: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url)
    }
}
