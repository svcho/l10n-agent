import Foundation
import Testing

@testable import L10nCore

/// Round-trip and differential properties for the string-catalog parser/serializer, checked over
/// generated catalogs (deterministic: seeded SplitMix64, so failures reproduce exactly):
///   1. parse(serialize(x)) == x for canonically ordered objects,
///   2. serialize is idempotent: serialize(parse(serialize(x))) == serialize(x), byte for byte,
///   3. a catalog written to disk and reloaded serializes byte-identically,
///   4. Foundation's JSONSerialization parses our output to the same value tree as our parser.
@Suite("Catalog round-trip properties")
struct CatalogRoundTripTests {
    @Test func wideObjectMaintainsExactKeyPositions() throws {
        var object = JSONObject()
        for i in 0..<64 { object["key\(i)"] = .number(String(i)) }
        object["é"] = .bool(true)
        object["e\u{301}"] = .bool(false)
        let original = object
        let serialized = XcodeJSONWriter.string(.object(object))
        let parsed = try JSONParser.parse(serialized)
        #expect(parsed["é"] == .bool(true))
        #expect(parsed["e\u{301}"] == .bool(false))
        #expect(XcodeJSONWriter.string(parsed) == serialized)
        #expect(throws: JSONParseError.self) {
            try JSONParser.parse(String(serialized.dropLast()) + #", "key0": null}"#)
        }

        object["key0"] = nil
        object["key1"] = .null
        object.members.reverse()
        object.members[0].key = "renamed"
        #expect(object["renamed"] == .bool(false))
        #expect(object["e\u{301}"] == nil)
        #expect(object["é"] == .bool(true))
        #expect(object["key1"] == .null)
        #expect(original["key0"] == .number("0"))
        #expect(original["key1"] == .number("1"))

        object.members.insert(.init(key: "key2", value: .null), at: 0)
        #expect(object["key2"] == .null)
        object["key2"] = nil
        #expect(object["key2"] == .number("2"))
        for i in 2..<64 { object["key\(i)"] = nil }
        #expect(object["key1"] == .null)
        #expect(object["key2"] == nil)
    }

    @Test func editingWideCatalogPreservesCopiesAndRootOrder() {
        var catalog = StringCatalog.empty(url: URL(fileURLWithPath: "Localizable.xcstrings"), sourceLanguage: "en")
        let order = catalog.root.keys
        for i in 0..<64 { catalog.setEntry("key\(i)", CatalogEntry()) }
        let snapshot = catalog
        catalog.setEntry("key0", nil)
        catalog.setEntry("key63", CatalogEntry(raw: JSONObject(["comment": .string("Updated")])))
        catalog.setEntry("key64", CatalogEntry())
        #expect(catalog.root.keys == order)
        #expect(catalog.entry("key0") == nil)
        #expect(catalog.entry("key63")?.raw["comment"] == .string("Updated"))
        #expect(catalog.contains("key64"))
        #expect(snapshot.contains("key0"))
        #expect(snapshot.entry("key63")?.raw["comment"] == nil)
        #expect(!snapshot.contains("key64"))
    }

    @Test func generatedCatalogsRoundTrip() throws {
        var rng = SplitMix64(seed: 0x5EED_C47A_106)
        for iteration in 0..<300 {
            let root = Self.randomCatalog(&rng)
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("roundtrip-\(UUID().uuidString)")
                .appendingPathComponent("Localizable.xcstrings")
            let catalog = StringCatalog(url: url, root: root)

            let first = catalog.serialized()
            let parsed = try #require(try? JSONParser.parse(first), "iteration \(iteration): our own output must parse")
            #expect(parsed == .object(root), "iteration \(iteration): parse(serialize(x)) != x")

            let second = StringCatalog(url: url, root: parsed.objectValue ?? JSONObject()).serialized()
            #expect(second == first, "iteration \(iteration): serialization is not idempotent")

            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try first.write(to: url)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let reloaded = try StringCatalog.load(url)
            #expect(reloaded.serialized() == first, "iteration \(iteration): disk round trip changed bytes")

            let foundation = try #require(
                try? JSONSerialization.jsonObject(with: first, options: [.fragmentsAllowed]),
                "iteration \(iteration): Foundation must parse our output")
            #expect(XcodeJSONWriter.data(JSONValue(foundation: foundation)) == first, "iteration \(iteration): Foundation disagrees with JSONParser")
        }
    }

    // MARK: - Deterministic generator

    private static let keyAlphabet = Array("abcXYZ_-.09").map(String.init) + ["ü", "é", "ß", "Ω", "漢"]
    private static let valueAlphabet = Array("Hello wörld %@ %lld \\ \" \n\t🚀").map(String.init) + ["%1$@", "%2$lld", "```", "{"]
    private static let locales = ["en", "de", "ja", "pl", "zh-Hans", "pt-BR"]
    private static let states = ["translated", "needs_review", "new"]
    private static let extractionStates = ["manual", "stale", "extracted"]

    /// A random catalog JSON object with members in canonical (Xcode) order, matching what
    /// XcodeJSONWriter emits, so equality after a round trip is byte-level.
    private static func randomCatalog(_ rng: inout SplitMix64) -> JSONObject {
        var strings: [JSONObject.Member] = []
        let keyCount = rng.nextInt(0...8)
        var used = Set<String>()
        for _ in 0..<keyCount {
            let key = Self.randomKey(&rng)
            guard used.insert(key).inserted else { continue }
            strings.append(JSONObject.Member(key: key, value: .object(Self.randomEntry(&rng))))
        }
        let members = [
            JSONObject.Member(key: "sourceLanguage", value: .string(rng.pick(Self.locales) ?? "en")),
            JSONObject.Member(key: "strings", value: .object(JSONObject(XcodeJSONWriter.KeyOrder.xcode.sorted(strings, by: \.key)))),
            JSONObject.Member(key: "version", value: .string(rng.pick(["1.0", "1.1"]) ?? "1.1")),
        ]
        return JSONObject(XcodeJSONWriter.KeyOrder.xcode.sorted(members, by: \.key))
    }

    private static func randomEntry(_ rng: inout SplitMix64) -> JSONObject {
        var members: [JSONObject.Member] = []
        if rng.nextInt(0...3) == 0, let state = rng.pick(Self.extractionStates) { members.append(.init(key: "extractionState", value: .string(state))) }
        if rng.nextInt(0...2) == 0 { members.append(.init(key: "shouldTranslate", value: .bool(rng.nextInt(0...1) == 0))) }
        if rng.nextInt(0...2) == 0 { members.append(.init(key: "comment", value: .string(Self.randomText(&rng)))) }
        // Unknown fields must survive a round trip untouched.
        if rng.nextInt(0...3) == 0 { members.append(.init(key: "futureField", value: .number(String(rng.nextInt(0...1000))))) }
        var localizations: [JSONObject.Member] = []
        for locale in Self.locales where rng.nextInt(0...1) == 0 {
            localizations.append(.init(key: locale, value: .object(Self.randomLocalization(&rng))))
        }
        members.append(.init(key: "localizations", value: .object(JSONObject(XcodeJSONWriter.KeyOrder.xcode.sorted(localizations, by: \.key)))))
        return JSONObject(XcodeJSONWriter.KeyOrder.xcode.sorted(members, by: \.key))
    }

    private static func randomLocalization(_ rng: inout SplitMix64) -> JSONObject {
        if rng.nextInt(0...2) == 0 {
            var variationMembers: [JSONObject.Member] = []
            let kinds = rng.nextInt(0...1) == 0 ? ["plural"] : ["plural", "device"]
            for kind in kinds {
                var cases: [JSONObject.Member] = []
                for name in (kind == "plural" ? ["zero", "one", "two", "few", "many", "other"] : ["iphone", "ipad", "mac", "watch"]) where rng.nextInt(0...1) == 0 {
                    cases.append(.init(key: name, value: .object(Self.randomUnitContainer(&rng))))
                }
                variationMembers.append(.init(key: kind, value: .object(JSONObject(XcodeJSONWriter.KeyOrder.xcode.sorted(cases, by: \.key)))))
            }
            return JSONObject([.init(key: "variations", value: .object(JSONObject(XcodeJSONWriter.KeyOrder.xcode.sorted(variationMembers, by: \.key))))])
        }
        return randomUnitContainer(&rng)
    }

    private static func randomUnitContainer(_ rng: inout SplitMix64) -> JSONObject {
        JSONObject([
            .init(
                key: "stringUnit",
                value: .object(
                    JSONObject(
                        [
                            .init(key: "state", value: .string(rng.pick(Self.states) ?? "translated")),
                            .init(key: "value", value: .string(Self.randomText(&rng))),
                        ])))
        ])
    }

    private static func randomKey(_ rng: inout SplitMix64) -> String {
        let length = rng.nextInt(1...12)
        return (0..<length).map { _ in rng.pick(Self.keyAlphabet) ?? "a" }.joined()
    }

    private static func randomText(_ rng: inout SplitMix64) -> String {
        let length = rng.nextInt(0...24)
        return (0..<length).map { _ in rng.pick(Self.valueAlphabet) ?? "x" }.joined()
    }
}

/// SplitMix64: tiny deterministic PRNG so generated cases reproduce across runs.
private struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(_ range: ClosedRange<Int>) -> Int {
        Int(next() % UInt64(range.upperBound - range.lowerBound + 1)) + range.lowerBound
    }

    mutating func pick<T>(_ choices: [T]) -> T? {
        guard !choices.isEmpty else { return nil }
        return choices[Int(next() % UInt64(choices.count))]
    }
}
