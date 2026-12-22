import Foundation
import Testing

@testable import L10nCore

@Suite("JSON and String Catalog round trip")
struct CatalogTests {
    @Test func xcodeFormattedCatalogRoundTripsByteForByte() throws {
        let url = TestSupport.fixturesURL.appendingPathComponent("SampleApp/SampleApp/Localizable.xcstrings")
        let original = try Data(contentsOf: url)
        let catalog = try StringCatalog.load(url)
        #expect(catalog.serialized() == original)
    }

    @Test func preservesUnknownFieldsAndExactKeys() throws {
        let text =
            #"{"sourceLanguage":"en","strings":{"é":{},"é":{"customField":{"nested":[1,2.50,true,null]},"localizations":{"de":{"stringUnit":{"state":"translated","value":"x"},"futureThing":"keep"}}}},"version":"1.0"}"#
        let value = try JSONParser.parse(text)
        let written = XcodeJSONWriter.string(value)
        #expect(written.contains("\"customField\""))
        #expect(written.contains("2.50"))
        #expect(written.contains("\"futureThing\" : \"keep\""))
        let reparsed = try JSONParser.parse(written)
        #expect(XcodeJSONWriter.string(reparsed) == written)
        // Both canonically-equivalent keys survive as separate entries.
        #expect(reparsed["strings"]?.objectValue?.members.count == 2)
    }

    @Test func writerUsesXcodeConventions() {
        let value = JSONValue.object(
            JSONObject([
                "z": .object(JSONObject()),
                "a": .string("tab\t quote\" slash/ ctrl\u{01} ünï 😀"),
                "Z": .bool(false),
            ]))
        let expected = """
            {
              "a" : "tab\\t quote\\" slash/ ctrl\\u0001 ünï 😀",
              "z" : {

              },
              "Z" : false
            }
            """
        #expect(XcodeJSONWriter.string(value) == expected)
    }

    @Test func keyOrderFollowsXcode() {
        let xcode = XcodeJSONWriter.KeyOrder.xcode
        let expected = ["_under", "1.9", "1.10", "2 things", "10 things", "apple", "Banana", "file9", "file10", "zh-Hans", "zh-HK"]
        #expect(xcode.sorted(expected.sorted(), by: \.self) == expected)
        #expect(XcodeJSONWriter.KeyOrder.codePoint.sorted(["a", "é", "Z", "10", "9"], by: \.self) == ["10", "9", "Z", "a", "é"])
        // Keys that Foundation calls equal, or orders both ways, still have one stable order.
        for keys in [["caf\u{e9}", "cafe\u{301}"], ["i\u{2163}", "\u{130}\u{bd}\u{b2}"]] {
            #expect(xcode.sorted(keys, by: \.self).map(ByteKey.init) == xcode.sorted(keys.reversed(), by: \.self).map(ByteKey.init))
        }
    }

    /// Rewriting a catalog that was in code-point order must change neither the source
    /// fingerprints nor which leaves are seen (and so protected as approved), even for names
    /// that Swift dictionaries treat as equal.
    @Test(arguments: [["n10", "n9", "N1"], ["\u{FA6C}", "\u{242EE}"], ["\u{e9}", "e\u{301}"], ["\u{212B}", "\u{c5}", "A\u{30a}", "a", "B"]])
    func reorderingKeepsFingerprintsAndLeaves(_ names: [String]) throws {
        func object(_ key: String, _ value: JSONValue) -> JSONValue { .object(JSONObject([JSONObject.Member(key: key, value: value)])) }
        let members = XcodeJSONWriter.KeyOrder.codePoint.sorted(names, by: \.self).enumerated().map { index, name in
            let state = index == names.count - 1 ? "translated" : "new"
            return JSONObject.Member(key: name, value: object("stringUnit", .object(JSONObject(["state": .string(state), "value": .string("%arg \(index)")]))))
        }
        let cases = JSONValue.object(JSONObject(members))
        let kinds = JSONValue.object(JSONObject(members.map { .init(key: $0.key, value: object("other", $0.value)) }))
        let substitutions = JSONValue.object(JSONObject(members.map { .init(key: $0.key, value: object("variations", object("plural", object("other", $0.value)))) }))
        for node in [object("variations", object("device", cases)), object("variations", kinds), object("substitutions", substitutions)] {
            let before = LocalizationNode(raw: try #require(node.objectValue))
            let after = LocalizationNode(raw: try #require(try JSONParser.parse(XcodeJSONWriter.data(node)).objectValue))
            #expect(FingerprintStore.sourceFingerprint(after) == FingerprintStore.sourceFingerprint(before))
            #expect(after.leaves == before.leaves)
        }
    }

    /// Our own sidecar keeps its order, so existing files do not change.
    @Test func fingerprintFileKeepsCodePointOrder() throws {
        var store = try FingerprintStore.load(root: try TestSupport.makeProject([:]))
        for key in ["b", "A", "a10", "a9"] { store.set(catalog: "L.xcstrings", key: key, locale: "de", fingerprint: "1") }
        let text = String(decoding: store.serialized(), as: UTF8.self)
        let positions = try ["\"A\"", "\"a10\"", "\"a9\"", "\"b\""].map { try #require(text.range(of: $0)).lowerBound }
        #expect(positions == positions.sorted())
    }

    @Test func parserRejectsDuplicateKeysAndAcceptsBOM() throws {
        #expect(throws: JSONParseError.self) { try JSONParser.parse(#"{"a":1,"a":2}"#) }
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data(#"{"a":"b"}"#.utf8))
        #expect(try JSONParser.parse(data)["a"]?.stringValue == "b")
    }

    /// A minified catalog with tricky content.
    private static let messy =
        #"{"version":"1.0","strings":{"zeta":{"shouldTranslate":false,"localizations":{"en":{"stringUnit":{"value":"Zeta \"q\" \\ / \n\r\t\u0001\b\f\u007f  😀","state":"translated"}}}},"Ápple":{},"apple":{},"Banana":{},"_under":{},"10 things":{},"éx":{},"p":{},"ｚ":{},"😀k":{},"items":{"extractionState":"manual","comment":"c","localizations":{"en":{"variations":{"plural":{"other":{"stringUnit":{"state":"translated","value":"%lld items"}},"one":{"stringUnit":{"state":"translated","value":"%lld item"}}}}},"de":{"substitutions":{"n":{"argNum":1,"formatSpecifier":"lld","variations":{"plural":{"one":{"stringUnit":{"state":"new","value":""}}}}}},"stringUnit":{"state":"needs_review","value":"%#@n@"}}}}},"sourceLanguage":"en"}"#

    /// Numbers, case, punctuation, accents and scripts in keys, and nested keys whose order
    /// differs from code points (`zh-Hans`/`zh-HK`, `n9`/`n10`/`N1`).
    private static func tricky() -> String {
        let keys = [
            "file10", "file9", "File9", "file09", "1.10", "1.9", "a b", "a.b", "a_b", "a-b", "aB", "AB", "ab", "Größe", "größe", "Grosse", "Über", "Привет", "日本語", "안녕",
            "%@ of %lld", "%lld", "…", "!",
            "Don't", "Don’t", "",
        ]
        let substitution: (Int) -> [String: Any] = {
            ["argNum": $0, "formatSpecifier": "lld", "variations": ["plural": ["other": TestSupport.unit("%arg"), "one": TestSupport.unit("%arg")]]]
        }
        var strings: [String: Any] = Dictionary(uniqueKeysWithValues: keys.map { ($0, [String: Any]()) })
        var localizations: [String: Any] = Dictionary(
            uniqueKeysWithValues: ["zh-HK", "zh-Hans", "zh-Hant", "en-GB", "en", "es-419", "es-ES", "sr-Latn", "sr"].map { ($0, TestSupport.unit("x")) })
        localizations["de"] = [
            "stringUnit": ["state": "translated", "value": "%#@n10@ %#@n9@ %#@N1@"], "substitutions": ["n10": substitution(1), "n9": substitution(2), "N1": substitution(3)],
        ]
        strings["nested"] = ["extractionState": "manual", "localizations": localizations]
        return TestSupport.catalogJSON(strings)
    }

    private static func sampleApp() throws -> String {
        try String(contentsOf: TestSupport.fixturesURL.appendingPathComponent("SampleApp/SampleApp/Localizable.xcstrings"), encoding: .utf8)
    }

    @Test(
        .enabled(if: TestSupport.hasXcstringstool && TestSupport.xcodeWritesCurrentKeyOrder, "needs xcstringstool from Xcode 27.3 or later"),
        arguments: [messy, tricky(), try! sampleApp()])
    func serializationMatchesXcstringstool(_ content: String) throws {
        // xcstringstool rewrites a catalog in Xcode's canonical format when syncing a new
        // extracted string into it.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xcstrings-parity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let catalogURL = directory.appendingPathComponent("Localizable.xcstrings")
        try content.write(to: catalogURL, atomically: true, encoding: .utf8)

        let swiftURL = directory.appendingPathComponent("Probe.swift")
        try #"import SwiftUI; struct P: View { var body: some View { Text("zz probe") } }"#.write(to: swiftURL, atomically: true, encoding: .utf8)
        let out = directory.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        // Our expectation: same content plus the probe key, in our serialization.
        var catalog = try StringCatalog.load(catalogURL)
        catalog.setEntry("zz probe", CatalogEntry())
        let ours = catalog.serialized()

        #expect(TestSupport.shell(["xcrun", "xcstringstool", "extract", swiftURL.path, "--SwiftUI", "-o", out.path]).0 == 0)
        let stringsdata = try FileManager.default.contentsOfDirectory(atPath: out.path).filter { $0.hasSuffix(".stringsdata") }.map { out.appendingPathComponent($0).path }
        #expect(TestSupport.shell(["xcrun", "xcstringstool", "sync", catalogURL.path, "--skip-marking-strings-stale", "--stringsdata"] + stringsdata).0 == 0)
        // Bytes, not Strings: canonically equivalent Unicode must not compare equal.
        let xcode = try Data(contentsOf: catalogURL)
        #expect(ours == xcode, "\(String(decoding: ours, as: UTF8.self))\n!=\n\(String(decoding: xcode, as: UTF8.self))")
    }

    @Test func entryAccessorsAndLeaves() throws {
        let json = TestSupport.catalogJSON([
            "k": [
                "extractionState": "manual",
                "localizations": [
                    "en": ["variations": ["plural": ["one": TestSupport.unit("%lld file"), "other": TestSupport.unit("%lld files")]]],
                    "de": ["variations": ["device": ["iphone": TestSupport.unit("A"), "mac": TestSupport.unit("B", state: "needs_review")]]],
                ],
            ]
        ])
        let catalog = StringCatalog(url: URL(fileURLWithPath: "/tmp/x.xcstrings"), root: try JSONParser.parse(json).objectValue!)
        let entry = try #require(catalog.entry("k"))
        #expect(entry.isManual)
        #expect(entry.localization("en")?.leaves.map(\.label) == ["plural.one", "plural.other"])
        #expect(entry.localization("de")?.leaves.map(\.unit.state) == ["translated", "needs_review"])
        #expect(catalog.locales == ["en", "de"])
    }

    @Test func setUnitCreatesIntermediateObjectsAndKeepsSiblings() {
        var node = LocalizationNode(raw: JSONObject(["substitutions": .object(JSONObject(["n": .object(JSONObject(["argNum": .number("1")]))]))]))
        node.setUnit(StringUnit(state: "needs_review", value: "x"), at: ["substitutions", "n", "variations", "plural", "few"])
        #expect(node.value(at: ["substitutions", "n", "argNum"]) == .number("1"))
        #expect(node.leaves.first?.unit.value == "x")
    }
}

@Suite("Fingerprints")
struct FingerprintTests {
    @Test func fingerprintIgnoresCommentButTracksValues() {
        let a = LocalizationNode(unit: StringUnit(state: "translated", value: "Hello"))
        let b = LocalizationNode(unit: StringUnit(state: "needs_review", value: "Hello"))
        let c = LocalizationNode(unit: StringUnit(state: "translated", value: "Hello!"))
        #expect(FingerprintStore.sourceFingerprint(a) == FingerprintStore.sourceFingerprint(b))
        #expect(FingerprintStore.sourceFingerprint(a) != FingerprintStore.sourceFingerprint(c))
    }

    @Test func savesAndLoads() throws {
        let root = try TestSupport.makeProject([:])
        var store = try FingerprintStore.load(root: root)
        store.set(catalog: "A/Localizable.xcstrings", key: "a.b", locale: "de", fingerprint: "123")
        try store.save()
        let loaded = try FingerprintStore.load(root: root)
        #expect(loaded.fingerprint(catalog: "A/Localizable.xcstrings", key: "a.b", locale: "de") == "123")
    }
}
