import MCP

/// Checks tool arguments against the `inputSchema` the tool publishes. The SDK does not, and
/// `Decodable` reads `null` as omission and drops undeclared fields, so a misspelled field or a
/// `null` selector would silently change what a tool writes.
///
/// Only the keywords the tools use are supported: `type`, `enum`, `required`, `properties`,
/// `additionalProperties` and `items`. A schema without `properties` (a fix plan) takes any fields.
enum ArgumentSchema {
    /// The first problem of a call's arguments, or `nil` when they match the schema.
    static func problem(tool: String, arguments: [String: Value], schema: Value) -> String? {
        problem(.object(arguments), schema: schema, path: "", tool: tool)
    }

    private static func problem(_ value: Value, schema: Value, path: String, tool: String) -> String? {
        guard let schema = schema.objectValue else { return nil }
        if let type = schema["type"]?.stringValue, kind(of: value) != type {
            let hint = value.isNull ? "; omit it if it is optional" : ""
            return "\(path) must be \(article(type)), not \(describe(value))\(hint)"
        }
        if let allowed = schema["enum"]?.arrayValue, !allowed.contains(value) {
            return "\(path) must be one of \(allowed.map(\.description).joined(separator: ", ")), not \(value.description)"
        }
        switch value {
        case .object(let fields):
            func paths(_ names: [String]) -> String { names.sorted().map { join(path, $0) }.joined(separator: ", ") }
            let properties = schema["properties"]?.objectValue ?? [:]
            let undeclared = fields.keys.filter { properties[$0] == nil }
            if !undeclared.isEmpty, schema["additionalProperties"] == false {
                return "Unknown argument(s) for \(tool): \(paths(undeclared))"
            }
            let missing = (schema["required"]?.arrayValue ?? []).compactMap(\.stringValue).filter { fields[$0] == nil }
            if !missing.isEmpty { return "Missing argument(s) for \(tool): \(paths(missing))" }
            for (name, field) in fields.sorted(by: { $0.key < $1.key }) {
                guard let declared = properties[name] ?? schema["additionalProperties"] else { continue }
                if let problem = problem(field, schema: declared, path: join(path, name), tool: tool) { return problem }
            }
        case .array(let items):
            guard let declared = schema["items"] else { return nil }
            for (index, item) in items.enumerated() {
                if let problem = problem(item, schema: declared, path: "\(path)[\(index)]", tool: tool) { return problem }
            }
        default:
            break
        }
        return nil
    }

    private static func join(_ path: String, _ name: String) -> String { path.isEmpty ? name : "\(path).\(name)" }

    private static func article(_ type: String) -> String { ["array", "object"].contains(type) ? "an \(type)" : "a \(type)" }

    private static func describe(_ value: Value) -> String { value.isNull ? "null" : article(kind(of: value)) }

    private static func kind(of value: Value) -> String {
        switch value {
        case .null: return "null"
        case .bool: return "boolean"
        case .int, .double: return "number"
        // The SDK decodes `data:` URLs to their own case.
        case .string, .data: return "string"
        case .array: return "array"
        case .object: return "object"
        }
    }
}

/// `tools/call` decoded by the SDK's `CallTool`, which reads `"arguments": null` as omission;
/// this one also tells the two apart.
enum ToolCall: Method {
    static let name = CallTool.name
    typealias Result = CallTool.Result

    struct Parameters: Codable, Hashable, Sendable {
        let call: CallTool.Parameters
        let hasNullArguments: Bool

        enum CodingKeys: CodingKey {
            case arguments
        }

        init(from decoder: Decoder) throws {
            call = try CallTool.Parameters(from: decoder)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            hasNullArguments = container.contains(.arguments) && call.arguments == nil
        }

        func encode(to encoder: Encoder) throws {
            try call.encode(to: encoder)
            var container = encoder.container(keyedBy: CodingKeys.self)
            if hasNullArguments { try container.encodeNil(forKey: .arguments) }
        }
    }
}
