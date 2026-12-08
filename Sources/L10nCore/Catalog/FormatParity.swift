import Foundation

/// Compares format specifiers of a translation against its source by argument index
/// and type. Reordering (`%2$@ … %1$@`) is allowed; that is what positional
/// specifiers are for.
public enum FormatParity {
    /// Why a translation looks like a wrapper around the text rather than the text itself:
    /// a JSON object or array (`{"text":"…"}`) or a Markdown code fence, when the source is
    /// neither. Models and scripts produce these; Xcode shows them verbatim.
    public static func wrapperProblem(source: String, target: String) -> String? {
        func isJSONContainer(_ text: String) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let first = trimmed.first, first == "{" || first == "[" else { return false }
            guard let value = try? JSONParser.parse(trimmed) else { return false }
            if case .object = value { return true }
            if case .array = value { return true }
            return false
        }
        if isJSONContainer(target), !isJSONContainer(source) { return "is a JSON value, not the text itself" }
        if target.contains("```"), !source.contains("```") { return "contains a Markdown code fence" }
        return nil
    }

    private static func family(_ type: FormatToken.ArgumentType) -> String {
        switch type {
        case .integer, .unsigned, .character: return "integer"
        default: return type.rawValue
        }
    }

    /// Returns a description of the mismatch, or `nil` when the translation is compatible.
    /// In plural variation cases a translation may omit arguments (for example "one" →
    /// "One file"), but must not add or retype them.
    public static func problem(source: String, target: String, allowsOmission: Bool = false) -> String? {
        let sourceSignature = FormatSpecifier.argumentSignature(of: source)
        let targetSignature = FormatSpecifier.argumentSignature(of: target)

        for (index, type) in targetSignature.sorted(by: { $0.key < $1.key }) {
            guard let sourceType = sourceSignature[index] else {
                return "argument \(index) does not exist in the source"
            }
            if family(sourceType) != family(type) {
                return "argument \(index) is \(type.rawValue) but the source uses \(sourceType.rawValue)"
            }
        }
        if !allowsOmission {
            let missing = sourceSignature.keys.filter { targetSignature[$0] == nil }.sorted()
            if !missing.isEmpty {
                return "missing argument\(missing.count == 1 ? "" : "s") \(missing.map(String.init).joined(separator: ", "))"
            }
        }

        let sourceSubstitutions = FormatSpecifier.substitutionNames(in: source)
        let targetSubstitutions = FormatSpecifier.substitutionNames(in: target)
        if !targetSubstitutions.isSubset(of: sourceSubstitutions) {
            return "unknown substitution \(targetSubstitutions.subtracting(sourceSubstitutions).sorted().joined(separator: ", "))"
        }
        if !allowsOmission, targetSubstitutions != sourceSubstitutions {
            return "missing substitution \(sourceSubstitutions.subtracting(targetSubstitutions).sorted().joined(separator: ", "))"
        }

        // An explicit `n$` index names the argument the substitution counts; a translation
        // may drop it, but not point it at another argument.
        let sourcePositions = FormatSpecifier.substitutionPositions(in: source)
        let targetPositions = FormatSpecifier.substitutionPositions(in: target)
        for (name, targetIndices) in targetPositions.sorted(by: { $0.key < $1.key }) {
            guard let sourceIndices = sourcePositions[name] else {
                return "substitution \(name) uses argument \(targetIndices[0]) but the source has no explicit index"
            }
            if let unexpected = targetIndices.first(where: { !sourceIndices.contains($0) }) {
                let expected = sourceIndices.sorted().map(String.init).joined(separator: ", ")
                return "substitution \(name) uses argument \(unexpected) but the source uses \(expected)"
            }
        }

        let sourceUsesArg = FormatSpecifier.tokens(in: source).contains { $0.kind == .substitutionArgument }
        let targetUsesArg = FormatSpecifier.tokens(in: target).contains { $0.kind == .substitutionArgument }
        if targetUsesArg, !sourceUsesArg { return "uses %arg outside a substitution" }
        if sourceUsesArg, !targetUsesArg, !allowsOmission { return "missing %arg" }

        // Mixing positional and sequential arguments is undefined behavior in printf.
        let tokens = FormatSpecifier.tokens(in: target).filter { if case .argument = $0.kind { return true } else { return false } }
        if tokens.contains(where: \.isPositional), tokens.contains(where: { !$0.isPositional }) {
            return "mixes positional (%1$@) and sequential (%@) specifiers"
        }
        return nil
    }

    /// Stricter checks for values a caller wrote by hand (`set-translation`), run after
    /// `problem(source:target:)`, which compares one type family per index.
    ///
    /// - Every use of an argument (`%1$d … %1$@`) must keep the source's conversion and
    ///   length (`%hhd` or `%d` for `%lld` would truncate); flags, width and precision may
    ///   change, and `l`/`ll`/`q`/`z`/`t`/`j` are the same 64-bit length on Apple platforms.
    /// - Explicit `n$` indices must be valid numbers (an overflowing index is not one).
    /// - Dynamic `*` widths keep the source's order: they may appear only when the source has
    ///   them, and then each specifier must read the same value and `*` arguments as the
    ///   source's specifier at its place (a prefix of the sequence where plural forms may omit
    ///   arguments), all positional or all sequential.
    static func useProblem(source: String, target: String, allowsOmission: Bool = false) -> String? {
        func isArgument(_ token: FormatToken) -> Bool {
            if case .argument = token.kind { return true }
            return false
        }
        let sourceArguments = FormatSpecifier.tokens(in: source).filter(isArgument)
        let targetArguments = FormatSpecifier.tokens(in: target).filter(isArgument)
        var sourceConversions: [Int: [String]] = [:]
        var sourceSpelling: [Int: String] = [:]
        for token in sourceArguments {
            guard case .argument(let index, _) = token.kind else { continue }
            sourceConversions[index, default: []].append(conversion(of: token.text))
            if sourceSpelling[index] == nil { sourceSpelling[index] = FormatSpecifier.stripPosition(token.text) }
        }
        for token in targetArguments {
            if let invalid = invalidPosition(in: token.text) {
                return "\(token.text) has an invalid argument index \(invalid)"
            }
            guard case .argument(let index, _) = token.kind,
                let allowed = sourceConversions[index], let spelling = sourceSpelling[index]
            else { continue }
            if !allowed.contains(conversion(of: token.text)) {
                return "argument \(index) is \(token.text) but the source uses \(spelling)"
            }
        }
        let sourceWidths = sourceArguments.filter { !$0.widthArguments.isEmpty }
        if sourceWidths.isEmpty {
            if let token = targetArguments.first(where: { !$0.widthArguments.isEmpty }) {
                return "\(token.text) uses a dynamic width (*) the source does not have"
            }
            return nil
        }
        // A value and its `*` arguments are all positional or all sequential: `%2$*d` is
        // undefined behavior in printf.
        let elements = targetArguments.reduce(0) { $0 + 1 + $1.widthArguments.count }
        let positional = targetArguments.reduce(0) { $0 + $1.text.filter { $0 == "$" }.count }
        if positional > 0, positional < elements {
            return "mixes positional (%1$*2$d) and sequential (%*d) arguments"
        }
        // Each specifier must read the same value and width/precision arguments as the
        // source's specifier at its place, so a width cannot trade roles with a value.
        let expected = sourceArguments.map(widthRole)
        let actual = targetArguments.map(widthRole)
        let matches = actual == expected || (allowsOmission && actual.count < expected.count && Array(expected.prefix(actual.count)) == actual)
        if !matches {
            let order = sourceArguments.map(\.text).joined(separator: " … ")
            return "keep specifiers with a dynamic width (*) in the source's order with the same arguments (\(order))"
        }
        return nil
    }

    /// Length modifier and conversion of an argument token, normalized for comparison:
    /// `%-5.2ld` → `lld`, `%i` → `d`, `%F` and `%lf` → `f`.
    static func conversion(of text: String) -> String {
        let suffix = String(text.reversed().prefix { $0.isLetter || $0 == "@" }.reversed())
        guard var conversion = suffix.last else { return suffix }
        var length = String(suffix.dropLast())
        if conversion == "i" { conversion = "d" }
        if conversion == "F" { conversion = "f" }
        if "duxXo".contains(conversion), ["l", "ll", "q", "j", "z", "t"].contains(length) { length = "ll" }
        if "feEgGaA".contains(conversion), length == "l" { length = "" }
        return length + String(conversion)
    }

    /// The first `n$` in a token that is not an index from 1 on, e.g. an overflowing one.
    private static func invalidPosition(in text: String) -> String? {
        var digits = ""
        for character in text {
            if character.isASCII, character.isNumber {
                digits.append(character)
                continue
            }
            if character == "$", !digits.isEmpty, (Int(digits) ?? 0) < 1 { return digits }
            digits = ""
        }
        return nil
    }

    /// Value index, `*` argument indices, which of width and precision they set, and the
    /// conversion: `%1$*2$d` → `1 [2] *d`.
    private static func widthRole(_ token: FormatToken) -> String {
        guard case .argument(let index, _) = token.kind else { return token.text }
        let body = FormatSpecifier.stripPosition(token.text)
        let parts = body.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let widthStar = parts.first?.contains("*") == true
        let precisionStar = parts.count > 1 && parts[1].contains("*")
        return "\(index) \(token.widthArguments) \(widthStar ? "*" : "")\(precisionStar ? ".*" : "")\(conversion(of: token.text))"
    }

    /// Finds the source leaf a target leaf should be compared with. Target plural
    /// categories missing from the source (e.g. Polish `few`) map to the source `other`.
    public static func sourceLeaf(for targetPath: [String], in source: LocalizationNode) -> (leaf: NodeLeafMatch, isPluralCase: Bool)? {
        let leaves = source.leaves
        let isPlural = targetPath.count >= 3 && targetPath[targetPath.count - 3] == "variations" && targetPath[targetPath.count - 2] == "plural"
        if let exact = leaves.first(where: { $0.path == targetPath }) {
            return (NodeLeafMatch(path: exact.path, value: exact.unit.value), isPlural)
        }
        if isPlural {
            var otherPath = targetPath
            otherPath[otherPath.count - 1] = "other"
            if let other = leaves.first(where: { $0.path == otherPath }) {
                return (NodeLeafMatch(path: other.path, value: other.unit.value), true)
            }
        }
        if let top = leaves.first(where: { $0.path.isEmpty }) {
            return (NodeLeafMatch(path: [], value: top.unit.value), isPlural)
        }
        if let other = leaves.first(where: { $0.path.last == "other" }) {
            return (NodeLeafMatch(path: other.path, value: other.unit.value), true)
        }
        return nil
    }

    public struct NodeLeafMatch: Equatable, Sendable {
        public var path: [String]
        public var value: String
    }
}
