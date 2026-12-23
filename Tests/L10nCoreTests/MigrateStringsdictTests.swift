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
        let rule = try StringsDictFile.parse(format: format, rule: variables, key: "k")
        let substitutions = StringsDictFile.substitutions([(locale: "en", rules: [rule])], sourceLocale: "en")
        return try #require(StringsDictFile.entries([rule], substitutions: substitutions).first?.node)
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
        // Xcode overlooks `% d`, but the other form names the number.
        let flagged = try Self.node("%#@n@", ["n": Self.plural("%d files", one: "% d file")])
        #expect(flagged.substitutions.isEmpty && flagged.variations["plural"]?["one"]?.stringUnit?.value == "% d file")
        for texts in [Self.plural("%.f minutes", one: "A minute", type: "f"), Self.plural("Many files", one: "One file"), Self.plural("%ld files", one: "%d file")] {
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
            ("%#@a@ for %3$*d", ["a": count], "%3$*d next to a plural variable is not supported"),
            ("%#@a@ for %3$.*d", ["a": count], "%3$.*d next to a plural variable is not supported"),
            ("%#@a@ %#@b-c@", ["a": count, "b-c": count], "name is not supported"),
            ("%0$#@a@", ["a": count], "invalid argument position"),
            ("%99$#@a@", ["a": Self.plural("%d of %#@b@"), "b": count], "invalid argument position"),
            ("%9223372036854775807$#@a@", ["a": count], "invalid argument position"),
            ("%#@a@", ["a": Self.plural("%d of %0$d")], "invalid argument position"),
            ("%#@a@", ["a": Self.plural("%d of %99999999999999999999$d")], "invalid argument position"),
            ("%#@a@ by %'d", ["a": count], "\"%'d\" reads an argument in a way that is not supported"),
            ("%#@a@ 100% discount %d", ["a": count], "\"% discount %\" reads an argument"),
            ("%#@a@ 5% %d", ["a": count], "\"% %d\" reads an argument"),
            ("%#@a@", ["a": Self.plural("%d files at %arg")], "\"%arg\" reads an argument"),
            ("Found %#@a@", ["a": Self.plural("%0$'d files")], "reads an argument"),
            // Foundation reads the specifier before a joiner (Persian) or accent, Xcode does not.
            ("%#@a@", ["a": Self.plural("%d\u{200C}امین از %#@b@"), "b": count], "reads an argument"),
            ("%d\u{200C}امین: %#@a@ by %@", ["a": count], "reads an argument"),
            ("%#@a@", ["a": Self.plural("%d\u{200C}امین از %d")], "reads an argument"),
            ("%#@a@\u{200C}ها", ["a": count], "name is not supported"),
            ("%#@a@", ["a": Self.plural("Many", type: "1$d")], "must not name a position"),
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

    @Test func aBaseDuplicateHasNoSayInTheShape() throws {
        let format = "NSStringLocalizedFormatKey"
        let root = try TestSupport.makeProject([:])
        try write(["k": [format: "%#@n@", "n": Self.plural("%d files", one: "One file")]], to: root.appendingPathComponent("App/en.lproj/Localizable.stringsdict"))
        try write(["k": [format: "%#@n@", "n": Self.plural("%d of %d", type: "lld")]], to: root.appendingPathComponent("App/Base.lproj/Localizable.stringsdict"))
        let result = try MigrateCommand.run(project: try Project.discover(root: root), apply: true)
        #expect(result.failed.isEmpty)
        let catalog = try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings"))
        #expect(catalog.entry("k")?.localization("en")?.variations["plural"]?["other"]?.stringUnit?.value == "%d files")
    }

    @Test func aRuleThatCannotTakeTheSharedShapeFailsOnlyItsTable() throws {
        let format = "NSStringLocalizedFormatKey"
        let root = try TestSupport.makeProject(["App/en.lproj/Other.strings": "\"a.title\" = \"A\";\n"])
        let legacy = root.appendingPathComponent("App/de.lproj/Localizable.stringsdict")
        try write(["k": [format: "%#@a@", "a": Self.plural("Many")]], to: root.appendingPathComponent("App/en.lproj/Localizable.stringsdict"))
        try write(["k": [format: "%#@a@", "a": Self.plural("%d %*c")]], to: legacy)
        let result = try MigrateCommand.run(project: try Project.discover(root: root), apply: true, removeLegacy: true)
        #expect(result.failed["App/de.lproj/Localizable.stringsdict"]?.contains("%*c next to a plural variable") == true)
        #expect(result.tables.map(\.catalog) == ["App/Other.xcstrings"])
        #expect(FileManager.default.fileExists(atPath: legacy.path))
    }

    /// Xcode takes the counted number from the source language when a translation does not settle it.
    @Test(.enabled(if: TestSupport.hasXcstringstool, "needs xcstringstool"))
    func languagesOfOneKeyUseOneShape() throws {
        func rule(_ rule: [String: Any], _ name: String = "a", format: String = "%#@a@") -> [String: Any] { ["format": format, name: rule] }
        let numbered = Self.plural("%d files", one: "%d file")
        let plain: [String: (en: [String: Any], de: [String: Any])] = [
            "same": (rule(numbered), rule(Self.plural("%d Dateien", one: "Eine Datei"))),
            "words": (rule(numbered), rule(Self.plural("Viele Dateien", one: "Eine Datei"))),
            "flag": (rule(numbered), rule(Self.plural("%d Dateien", one: "% d Datei"))),
            "flags": (rule(numbered), rule(Self.plural("% d Dateien", one: "% d Datei"))),
            "second.of.two": (rule(numbered, format: "%2$#@a@"), rule(Self.plural("%1$d Dateien, %2$d"), format: "%2$#@a@")),
            "padded": (rule(numbered), rule(Self.plural("%05d Dateien", one: "%d Datei"))),
        ]
        let substituted: [String: (en: [String: Any], de: [String: Any])] = [
            "source.words": (rule(Self.plural("Many files", one: "One file")), rule(Self.plural("Viele Dateien", one: "Eine Datei"), "dateien", format: "%#@dateien@")),
            "declared": (rule(numbered), rule(Self.plural("%d Dateien", one: "Eine Datei", type: "lld"))),
            "declared.words": (rule(numbered), rule(Self.plural("Viele Dateien", one: "Eine Datei", type: "lld"))),
            "position": (rule(Self.plural("%d of %d")), rule(Self.plural("%2$d Dateien", one: "%2$d Datei"))),
            "spelling": (rule(Self.plural("%1$d of %2$d")), rule(Self.plural("%1$.d von %2$d", one: "Eins von %2$d"))),
            "flags.two": (rule(Self.plural("%1$d of %2$d")), rule(Self.plural("%1$-+5d von %2$d", one: "Eins von %2$d"))),
            "source.position": (rule(numbered, format: "%2$#@a@"), rule(Self.plural("%d Dateien, %d"))),
            "text": (rule(numbered, format: "Found %#@a@"), rule(Self.plural("%d Dateien gefunden"))),
        ]
        let all = plain.merging(substituted) { first, _ in first }
        let root = try expectSameFormatting(["en": all.mapValues(\.en), "de": all.mapValues(\.de)])
        let catalog = try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings"))
        for key in all.keys {
            for locale in ["en", "de"] {
                let node = try #require(catalog.entry(key)?.localization(locale))
                #expect(node.substitutions.keys.map { $0 } == (plain[key] == nil ? ["a"] : []), "\(key) [\(locale)]")
            }
        }
        // Flags and names that differ between the languages are not format mismatches.
        let flagged = Set(try Linter(project: try Project.discover(root: root)).run(LintOptions(rules: ["L10N104"])).diagnostics.compactMap(\.key))
        #expect(flagged.isDisjoint(with: ["same", "flag", "flags", "padded", "source.words"]))
    }

    /// The source language may have only a plain string.
    @Test(.enabled(if: TestSupport.hasXcstringstool, "needs xcstringstool"))
    func plainSourceStringsSettleTheCountedArgument() throws {
        let two = Self.plural("%1$d von %2$d", one: "Eins, %2$d")
        let root = try expectSameFormatting(
            [
                "de": [
                    "second": ["format": "%#@a@", "a": two], "both": ["format": "%#@a@", "a": two], "words": ["format": "%#@a@", "a": Self.plural("Viele", one: "Eine")],
                    // Xcode overlooks the source's `% d` and takes `%d` for argument 1.
                    "overlooked": ["format": "%2$#@a@", "a": Self.plural("%d von %d", one: "Eins")],
                ]
            ],
            strings: ["second": "%2$d items", "both": "%d of %d", "words": "%d items", "overlooked": "% d. %d"])
        let catalog = try StringCatalog.load(root.appendingPathComponent("App/Localizable.xcstrings"))
        #expect(catalog.entry("second")?.localization("de")?.substitutions["a"]?.argNum == 1)
        #expect(catalog.entry("overlooked")?.localization("de")?.substitutions["a"]?.argNum == 2)
        #expect(catalog.entry("both")?.localization("de")?.substitutions.isEmpty == true)
        #expect(catalog.entry("words")?.localization("de")?.substitutions.isEmpty == true)
    }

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
            "flag.once": ["format": "%#@a@", "a": Self.plural("%d files", one: "% d file")],
            "bare.precision": ["format": "%#@a@", "a": Self.plural("%.d files", one: "One file")],
            "flags.two": ["format": "%#@a@", "a": Self.plural("%0+5d files", one: "One file")],
            "padded": ["format": "%#@a@", "a": Self.plural("%05d files", one: "%05d file")],
            "grouped": ["format": "%#@a@", "a": Self.plural("%'d files", one: "%'d file")],
            "joiner": ["format": "%#@a@", "a": Self.plural("%d\u{200C}امین", one: "%d")],
            "joiner.only": ["format": "%2$#@a@ 5%%\u{200C}", "a": Self.plural("%d\u{200C}امین", one: "%ld\u{0301}")],
            "quotes": ["format": "%d%% 'off' for %#@a@ (5% ) 5%!", "a": Self.plural("%d%%'d files")],
            "declared.type": ["format": "%#@a@", "a": Self.plural("%d files", one: "One file", type: "lld")],
            "long": ["format": "%#@a@", "a": Self.plural("%ld files", one: "One file", type: "li")],
            "width": ["format": "%#@a@ %3$*2$d %d", "a": Self.plural("%d files")],
            "width.mixed": ["format": "%3$*d %#@a@", "a": Self.plural("%d files")],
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
        let root = try expectSameFormatting(["en": rules])
        #expect(try Linter(project: try Project.discover(root: root)).run(LintOptions(rules: ["L10N100", "L10N101", "L10N104"])).diagnostics.isEmpty)
    }

    /// Migrates locale → key → rule, compiles the catalog with Xcode and formats it and the
    /// legacy files with the same arguments. `strings` are plain English values. Returns the project.
    private func expectSameFormatting(_ languages: [String: [String: [String: Any]]], strings: [String: String] = [:]) throws -> URL {
        let english = strings.map { "\"\($0.key)\" = \"\($0.value)\";\n" }.sorted().joined()
        let root = try TestSupport.makeProject(strings.isEmpty ? [:] : ["App/en.lproj/Localizable.strings": english])
        for (locale, rules) in languages {
            let plist = rules.mapValues { rule in
                Dictionary(uniqueKeysWithValues: rule.map { ($0.key == "format" ? "NSStringLocalizedFormatKey" : $0.key, $0.value) })
            }
            try write(plist, to: root.appendingPathComponent("App/\(locale).lproj/Localizable.stringsdict"))
            try write(plist, to: root.appendingPathComponent("Old.bundle/\(locale).lproj/Localizable.stringsdict"))
        }
        let result = try MigrateCommand.run(project: try Project.discover(root: root), apply: true)
        #expect(result.failed.isEmpty && result.tables.first?.keys == languages.values.map(\.count).max())

        let compiled = root.appendingPathComponent("New.bundle")
        try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)
        let (status, output) = TestSupport.shell([
            "xcrun", "xcstringstool", "compile", root.appendingPathComponent("App/Localizable.xcstrings").path, "--output-directory", compiled.path,
        ])
        #expect(status == 0, "\(output)")
        for (locale, rules) in languages {
            let bundles = try ["Old.bundle", "New.bundle"].map { try #require(Bundle(url: root.appendingPathComponent("\($0)/\(locale).lproj"))) }
            for key in rules.keys.sorted() {
                for arguments in [[1, 1, 7], [1, 3, 1], [5, 1, 7], [5, 3, 1], [4_294_967_297, 4_294_967_297, 1]] {
                    let formatted = bundles.map {
                        String(format: $0.localizedString(forKey: key, value: nil, table: nil), locale: Locale(identifier: locale), arguments: arguments)
                    }
                    #expect(formatted[0] == formatted[1], "\(key) [\(locale)] with \(arguments)")
                    #expect(formatted[0] != key)
                }
            }
        }
        return root
    }

    private func write(_ plist: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url)
    }
}
