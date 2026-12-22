import Foundation

/// Serializes JSON exactly the way Xcode (and `xcstringstool`) writes String Catalogs:
/// two-space indentation, `" : "` separators, object keys in Xcode's order (`KeyOrder.xcode`),
/// empty containers written as `{\n\n<indent>}`, no trailing newline.
public enum XcodeJSONWriter {
    public enum KeyOrder: Sendable {
        /// Xcode 27.3 and later: numbers by value, case-insensitive first, independent of the
        /// user's locale (what Foundation's `JSONSerialization` does for `.sortedKeys`).
        case xcode
        /// Raw Unicode code points, for files that are not String Catalogs.
        case codePoint

        public func sorted<Element>(_ elements: [Element], by key: (Element) -> String) -> [Element] {
            // Sorting by code point first makes the result depend only on the keys: Foundation
            // contradicts itself for a few exotic ones.
            let byCodePoint = elements.map { (key: key($0), element: $0) }.sorted { codePointLess($0.key, $1.key) }
            guard self == .xcode else { return byCodePoint.map(\.element) }
            var sorted = byCodePoint.map { (key: $0.key as NSString, element: $0) }
                .sorted {
                    $0.key.compare(
                        $1.key as String, options: [.numeric, .caseInsensitive, .forcedOrdering],
                        range: NSRange(location: 0, length: $0.key.length), locale: Self.rootLocale) == .orderedAscending
                }
                .map(\.element)
            // Keys that differ only in Unicode composition stay in code-point order among
            // themselves. Xcode never writes such keys, and for nested ones readers that use
            // Swift dictionaries take the last, so it must stay the same one.
            if Set(byCodePoint.map(\.key)).count < byCodePoint.count {
                let groups = Dictionary(grouping: byCodePoint, by: \.key).filter { $0.value.count > 1 }
                var next: [String: Int] = [:]
                for index in sorted.indices {
                    let key = sorted[index].key
                    guard let group = groups[key] else { continue }
                    sorted[index] = group[next[key, default: 0]]
                    next[key, default: 0] += 1
                }
            }
            return sorted.map(\.element)
        }

        private static let rootLocale = Locale(identifier: "")
    }

    public static func string(_ value: JSONValue) -> String {
        string(value, keyOrder: .xcode)
    }

    public static func string(_ value: JSONValue, keyOrder: KeyOrder) -> String {
        var output = ""
        write(value, indent: 0, keyOrder: keyOrder, into: &output)
        return output
    }

    public static func data(_ value: JSONValue) -> Data {
        Data(string(value).utf8)
    }

    /// Code-point ordering. Equivalent to lexicographic UTF-8 byte ordering.
    public static func codePointLess(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }

    private static func write(_ value: JSONValue, indent: Int, keyOrder: KeyOrder, into output: inout String) {
        switch value {
        case .object(let object):
            let pad = String(repeating: " ", count: indent)
            if object.isEmpty {
                output += "{\n\n\(pad)}"
                return
            }
            let inner = String(repeating: " ", count: indent + 2)
            output += "{\n"
            let sorted = keyOrder.sorted(object.members, by: \.key)
            for (offset, member) in sorted.enumerated() {
                output += inner
                writeString(member.key, into: &output)
                output += " : "
                write(member.value, indent: indent + 2, keyOrder: keyOrder, into: &output)
                output += offset == sorted.count - 1 ? "\n" : ",\n"
            }
            output += "\(pad)}"
        case .array(let array):
            let pad = String(repeating: " ", count: indent)
            if array.isEmpty {
                output += "[\n\n\(pad)]"
                return
            }
            let inner = String(repeating: " ", count: indent + 2)
            output += "[\n"
            for (offset, element) in array.enumerated() {
                output += inner
                write(element, indent: indent + 2, keyOrder: keyOrder, into: &output)
                output += offset == array.count - 1 ? "\n" : ",\n"
            }
            output += "\(pad)]"
        case .string(let string):
            writeString(string, into: &output)
        case .number(let literal):
            output += literal
        case .bool(let bool):
            output += bool ? "true" : "false"
        case .null:
            output += "null"
        }
    }

    private static func writeString(_ string: String, into output: inout String) {
        output += "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": output += "\\\""
            case "\\": output += "\\\\"
            case "\n": output += "\\n"
            case "\r": output += "\\r"
            case "\t": output += "\\t"
            case "\u{08}": output += "\\b"
            case "\u{0C}": output += "\\f"
            default:
                if scalar.value < 0x20 {
                    output += String(format: "\\u%04x", scalar.value)
                } else {
                    output.unicodeScalars.append(scalar)
                }
            }
        }
        output += "\""
    }
}
