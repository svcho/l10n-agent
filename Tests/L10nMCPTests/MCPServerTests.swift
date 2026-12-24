import Foundation
import L10nCore
import MCP
import Testing

@testable import L10nMCP

@Suite("MCP server")
struct MCPServerTests {
    func makeProject() throws -> URL {
        try makeProject([
            ".l10n-agent.yml": "locales: [de]\ncodeStyle: symbols\n",
            "App/Localizable.xcstrings":
                #"{"sourceLanguage":"en","strings":{"home.title":{"comment":"Title","extractionState":"manual","localizations":{"en":{"stringUnit":{"state":"translated","value":"Home"}}}}},"version":"1.1"}"#,
            "App/SettingsView.swift": "import UIKit\nfunc f() { label.text = \"Notifications\" }\n",
        ])
    }

    func makeProject(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("l10n-mcp-\(UUID().uuidString)")
        for (path, content) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
        return root
    }

    func connect(root: URL) async throws -> Client {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let l10n = L10nMCPServer(root: root, version: "test")
        let server = l10n.makeServer()
        await l10n.register(on: server)
        try await server.start(transport: serverTransport)
        let client = Client(name: "test", version: "1")
        _ = try await client.connect(transport: clientTransport)
        return client
    }

    func text(_ content: [Tool.Content]) -> String {
        content.compactMap { if case .text(let text, _, _) = $0 { return text } else { return nil } }.joined()
    }

    @Test func listsTools() async throws {
        let client = try await connect(root: try makeProject())
        let (tools, _) = try await client.listTools()
        #expect(
            Set(tools.map(\.name)) == [
                "l10n_lint", "l10n_status", "l10n_plan_fixes", "l10n_apply_fixes", "l10n_translate", "l10n_set_translations", "l10n_add_keys", "l10n_accept",
                "l10n_migrate_strings", "l10n_remove_keys", "l10n_rename_key",
            ])
    }

    @Test func lintPlanApplyAndTranslateLoop() async throws {
        let root = try makeProject()
        let client = try await connect(root: root)

        let (lintContent, lintError) = try await client.callTool(name: "l10n_lint", arguments: ["scope": "code"])
        #expect(lintError == false)
        let report = try JSONDecoder().decode(LintReport.self, from: Data(text(lintContent).utf8))
        #expect(report.diagnostics.map(\.rule) == ["L10N001"])

        let (planContent, _) = try await client.callTool(name: "l10n_plan_fixes", arguments: ["finding_ids": .array([.string(report.diagnostics[0].id)])])
        var plan = try JSONDecoder().decode(FixPlan.self, from: Data(text(planContent).utf8))
        #expect(plan.items.count == 1)
        plan.items[0].key = "settings.notifications.title"
        plan.items[0].comment = "Settings section title"

        let planValue = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(plan))
        let (applyContent, applyError) = try await client.callTool(name: "l10n_apply_fixes", arguments: ["plan": planValue])
        #expect(applyError == false, "\(text(applyContent))")
        let source = try String(contentsOf: root.appendingPathComponent("App/SettingsView.swift"), encoding: .utf8)
        #expect(source.contains("label.text = String(localized: .settingsNotificationsTitle)"))

        let (setContent, _) = try await client.callTool(
            name: "l10n_set_translations",
            arguments: [
                "translations": [["key": "settings.notifications.title", "locale": "de", "value": "Mitteilungen"], ["key": "home.title", "locale": "de", "value": "Start"]]
            ])
        #expect(text(setContent).contains("\"translated\" : 2"))

        let (statusContent, _) = try await client.callTool(name: "l10n_status")
        let status = try JSONDecoder().decode(StatusReport.self, from: Data(text(statusContent).utf8))
        #expect(status.catalogs.first?.locales.first?.needsReview == 2)
    }

    @Test func addKeysReturnsSymbols() async throws {
        let client = try await connect(root: try makeProject())
        let (content, isError) = try await client.callTool(
            name: "l10n_add_keys",
            arguments: [
                "keys": [["key": "profile.greeting", "value": "Hello %@", "comment": "Greeting"], ["key": "Bad Key", "value": "x"]]
            ])
        #expect(isError == false)
        let result = try JSONDecoder().decode(AddKeysResult.self, from: Data(text(content).utf8))
        #expect(result.added == ["profile.greeting"])
        #expect(result.symbols["profile.greeting"] == ".profileGreeting")
        #expect(result.rejected["Bad Key"] != nil)
    }

    @Test func concurrentMutationsAreSerialized() async throws {
        let client = try await connect(root: try makeProject())
        let results = try await withThrowingTaskGroup(of: Bool?.self) { group in
            for index in 0..<4 {
                group.addTask {
                    try await client.callTool(
                        name: "l10n_add_keys",
                        arguments: [
                            "keys": [["key": "profile.item\(index)", "value": "Item \(index)", "comment": "c"]]
                        ]
                    ).isError
                }
            }
            return try await group.reduce(into: [Bool?]()) { $0.append($1) }
        }
        #expect(results.allSatisfy { $0 == false })
        let (statusContent, _) = try await client.callTool(name: "l10n_status")
        #expect(text(statusContent).contains("\"keys\" : 5"))
    }

    @Test func rejectsPathsOutsideTheProject() async throws {
        let client = try await connect(root: try makeProject())
        let (content, isError) = try await client.callTool(name: "l10n_lint", arguments: ["paths": ["../../etc"]])
        #expect(isError == true)
        #expect(text(content).contains("outside the project root"))
    }

    @Test func removeKeysOverMCPCannotForceOrDeleteUsedKeys() async throws {
        let root = try makeProject()
        try "import SwiftUI\nfunc f() -> String { String(localized: \"home.title\") }\n".write(to: root.appendingPathComponent("App/Home.swift"), atomically: true, encoding: .utf8)
        let client = try await connect(root: root)
        let (forced, forcedError) = try await client.callTool(name: "l10n_remove_keys", arguments: ["keys": ["home.title"], "force": true])
        #expect(forcedError == true && text(forced).contains("Unknown argument(s)"))
        let (content, isError) = try await client.callTool(name: "l10n_remove_keys", arguments: ["keys": ["home.title"]])
        #expect(isError == false)
        let result = try JSONDecoder().decode(KeyChangeResult.self, from: Data(text(content).utf8))
        #expect(result.removed.isEmpty && result.rejected["home.title"]?.contains("still referenced") == true)
        let (renamed, _) = try await client.callTool(name: "l10n_rename_key", arguments: ["from": "home.title", "to": "home.gone"])
        #expect(text(renamed).contains("pass --update-code"))
    }

    @Test func setTranslationsOverMCPNeverReplacesApprovedValues() async throws {
        let root = try makeProject()
        let catalog =
            #"{"sourceLanguage":"en","strings":{"home.title":{"comment":"Title","extractionState":"manual","localizations":{"de":{"stringUnit":{"state":"translated","value":"Start"}},"en":{"stringUnit":{"state":"translated","value":"Home"}}}}},"version":"1.1"}"#
        try catalog.write(to: root.appendingPathComponent("App/Localizable.xcstrings"), atomically: true, encoding: .utf8)
        let client = try await connect(root: root)
        let (refused, _) = try await client.callTool(name: "l10n_set_translations", arguments: ["translations": [["key": "home.title", "locale": "de", "value": "Startseite"]]])
        #expect(text(refused).contains("an approved translation exists"))
        let (unknown, isError) = try await client.callTool(
            name: "l10n_set_translations", arguments: ["translations": [["key": "home.title", "locale": "de", "value": "Startseite"]], "replace_approved": true])
        #expect(isError == true && text(unknown).contains("Unknown argument(s)"))
    }

    /// An agent's own specifiers are checked as written: a wrong type is refused with a
    /// specifier-based reason instead of being rebuilt from the source.
    @Test func setTranslationsOverMCPRefusesWrongSpecifierTypes() async throws {
        let root = try makeProject()
        let catalog =
            #"{"sourceLanguage":"en","strings":{"files.shared":{"comment":"Files","extractionState":"manual","localizations":{"en":{"stringUnit":{"state":"translated","value":"%@ shared %lld files"}}}}},"version":"1.1"}"#
        try catalog.write(to: root.appendingPathComponent("App/Localizable.xcstrings"), atomically: true, encoding: .utf8)
        let client = try await connect(root: root)
        let (content, _) = try await client.callTool(
            name: "l10n_set_translations", arguments: ["translations": [["key": "files.shared", "locale": "de", "value": "%@ hat %@ Dateien geteilt"]]])
        let reply = text(content)
        #expect(reply.contains("\"translated\" : 0"))
        #expect(reply.contains("argument 2 is object but the source uses integer"))
        #expect(!reply.contains("⟦"))
        let stored = try String(contentsOf: root.appendingPathComponent("App/Localizable.xcstrings"), encoding: .utf8)
        #expect(!stored.contains("\"de\""))
    }

    // MARK: Catalog scope

    struct AcceptResponse: Decodable { var updated: Int }

    /// Two targets that share `color.name.blue` and its approved German translation.
    func makeTwoCatalogProject() throws -> URL {
        let catalog =
            #"{"sourceLanguage":"en","strings":{"color.name.blue":{"comment":"Color","extractionState":"manual","localizations":{"de":{"stringUnit":{"state":"translated","value":"Blau"}},"en":{"stringUnit":{"state":"translated","value":"Blue"}}}}},"version":"1.1"}"#
        return try makeProject([".l10n-agent.yml": "locales: [de]\n", "iOS/Localizable.xcstrings": catalog, "Mac/Localizable.xcstrings": catalog])
    }

    /// Seeds fingerprints, then changes both English sources so both German translations are stale.
    func makeStaleTwoCatalogProject() async throws -> (URL, Client) {
        let root = try makeTwoCatalogProject()
        let client = try await connect(root: root)
        let (seed, seedError) = try await client.callTool(name: "l10n_accept")
        #expect(seedError == false, "\(text(seed))")
        for target in ["iOS", "Mac"] {
            let url = root.appendingPathComponent("\(target)/Localizable.xcstrings")
            let source = try String(contentsOf: url, encoding: .utf8)
            try source.replacingOccurrences(of: #""value":"Blue""#, with: #""value":"Deep Blue""#).write(to: url, atomically: true, encoding: .utf8)
        }
        return (root, client)
    }

    func bytes(_ root: URL, _ path: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent(path))
    }

    @Test func acceptScopeIsAdvertisedAndLimitsUpdatesToOneCatalog() async throws {
        let (root, client) = try await makeStaleTwoCatalogProject()
        defer { try? FileManager.default.removeItem(at: root) }

        let (tools, _) = try await client.listTools()
        let accept = try #require(tools.first { $0.name == "l10n_accept" })
        guard case .object(let schema) = accept.inputSchema,
            case .object(let properties)? = schema["properties"],
            case .object(let catalog)? = properties["catalog"],
            case .string(let type)? = catalog["type"]
        else {
            Issue.record("l10n_accept does not declare a string catalog property")
            return
        }
        #expect(type == "string")
        if case .array(let required)? = schema["required"] {
            let names = required.compactMap { value -> String? in
                if case .string(let name) = value { return name }
                return nil
            }
            #expect(!names.contains("catalog"), "catalog stays optional")
        }

        let (content, isError) = try await client.callTool(
            name: "l10n_accept",
            arguments: [
                "catalog": "iOS/Localizable.xcstrings", "keys": ["color.name.blue"], "locales": ["de"],
            ])
        #expect(isError == false, "\(text(content))")
        #expect(try JSONDecoder().decode(AcceptResponse.self, from: Data(text(content).utf8)).updated == 1)

        // The Mac target still needs review.
        let (lintContent, _) = try await client.callTool(name: "l10n_lint", arguments: ["scope": "catalogs", "rules": ["L10N103"]])
        let report = try JSONDecoder().decode(LintReport.self, from: Data(text(lintContent).utf8))
        #expect(report.diagnostics.map(\.file) == ["Mac/Localizable.xcstrings"])
        #expect(report.diagnostics.first?.key == "color.name.blue")
        #expect(report.diagnostics.first?.locales == ["de"])

        // Undeclared arguments are still refused.
        let (unknownContent, unknownError) = try await client.callTool(name: "l10n_accept", arguments: ["force": true])
        #expect(unknownError == true)
        #expect(text(unknownContent).contains("Unknown argument(s)"))
    }

    @Test func acceptRefusesAnExplicitNullCatalog() async throws {
        let (root, client) = try await makeStaleTwoCatalogProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let fingerprints = try bytes(root, ".l10n-agent/fingerprints.json")

        // An explicit null is not omission: it must not widen acceptance to every catalog.
        let (content, isError) = try await client.callTool(
            name: "l10n_accept",
            arguments: [
                "catalog": .null, "keys": ["color.name.blue"], "locales": ["de"],
            ])
        #expect(isError == true)
        #expect(text(content).contains("catalog"))
        #expect(text(content).contains("string"))
        #expect(try bytes(root, ".l10n-agent/fingerprints.json") == fingerprints)
    }

    /// A `null` selector is not omission: `keys: null` accepted every key.
    @Test func acceptRefusesNullSelectors() async throws {
        let (root, client) = try await makeStaleTwoCatalogProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let fingerprints = try bytes(root, ".l10n-agent/fingerprints.json")

        for (argument, value) in [("keys", Value.null), ("locales", .null), ("keys", [.null]), ("keys", "color.name.blue")] {
            let (content, isError) = try await client.callTool(name: "l10n_accept", arguments: [argument: value])
            #expect(isError == true, "\(argument): \(value)")
            #expect(text(content).contains("\(argument)") && text(content).contains("must be"), "\(text(content))")
        }
        // The SDK's own `CallTool` reads `"arguments": null` as omission.
        let result = try await client.send(ToolCall.request(params(#"{"name":"l10n_accept","arguments":null}"#))).value
        #expect(result.isError == true && text(result.content).contains("arguments must be an object"), "\(text(result.content))")
        let unknown = try await client.send(ToolCall.request(params(#"{"name":"l10n_nope","arguments":null}"#))).value
        #expect(unknown.isError == true && text(unknown.content).contains("Unknown tool"), "\(text(unknown.content))")
        #expect(try bytes(root, ".l10n-agent/fingerprints.json") == fingerprints)
    }

    /// Everything but `"arguments": null` is decoded as the SDK does.
    @Test func toolCallsKeepTheSDKsChecks() throws {
        for json in [#"{"name":"l10n_accept"}"#, #"{"name":"l10n_accept","arguments":{"keys":["a"]},"_meta":{"progressToken":1}}"#] {
            let decoded = try params(json)
            #expect(try decoded.call == JSONDecoder().decode(CallTool.Parameters.self, from: Data(json.utf8)))
            #expect(!decoded.hasNullArguments)
        }
        for json in [#"{"name":"l10n_accept","_meta":"bad"}"#, #"{"name":"l10n_accept","arguments":[]}"#, #"{"arguments":{}}"#] {
            #expect(throws: DecodingError.self, "\(json)") { try params(json) }
        }
    }

    func params(_ json: String) throws -> ToolCall.Parameters {
        try JSONDecoder().decode(ToolCall.Parameters.self, from: Data(json.utf8))
    }

    /// Misspelled fields of a list item were dropped while the call reported success.
    @Test func undeclaredFieldsOfListItemsAreRefusedBeforeAnythingIsWritten() async throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let client = try await connect(root: root)
        let catalog = try bytes(root, "App/Localizable.xcstrings")

        let (added, addError) = try await client.callTool(
            name: "l10n_add_keys",
            arguments: ["keys": [["key": "profile.name", "value": "Name"], ["key": "list.separator", "value": "•", "should_translate": false]]])
        #expect(addError == true)
        #expect(text(added).contains("Unknown argument(s) for l10n_add_keys: keys[1].should_translate"), "\(text(added))")

        let (set, setError) = try await client.callTool(
            name: "l10n_set_translations",
            arguments: ["translations": [["key": "home.title", "locale": "de", "value": "Start", "catalogue": "App/Localizable.xcstrings"]]])
        #expect(setError == true)
        #expect(text(set).contains("translations[0].catalogue"), "\(text(set))")
        #expect(try bytes(root, "App/Localizable.xcstrings") == catalog)
    }

    @Test func valuesOutsideTheDeclaredSchemaAreRefused() async throws {
        let root = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        // A translator that is refused without a request: the test stays offline even when it fails.
        try "locales: [de]\ntranslator:\n  baseURL: https://translator.invalid\n".write(to: root.appendingPathComponent(".l10n-agent.yml"), atomically: true, encoding: .utf8)
        let client = try await connect(root: root)
        let calls: [(tool: String, arguments: [String: Value], message: String)] = [
            ("l10n_lint", ["scope": "catalog"], "scope must be one of all, code, catalogs"),
            ("l10n_translate", ["dry_run": .null], "dry_run must be a boolean, not null"),
            ("l10n_rename_key", ["from": "home.title"], "Missing argument(s) for l10n_rename_key: to"),
            ("l10n_set_translations", ["translations": [["key": "home.title"]]], "Missing argument(s) for l10n_set_translations: translations[0].locale"),
            (
                "l10n_set_translations", ["translations": [["key": "home.title", "locale": "de", "forms": ["other": 1]]]],
                "translations[0].forms.other must be a string, not a number"
            ),
        ]
        for call in calls {
            let (content, isError) = try await client.callTool(name: call.tool, arguments: call.arguments)
            #expect(isError == true && text(content).contains(call.message), "\(call.tool): \(text(content))")
        }

        // The SDK decodes `data:` URLs to their own case; they are strings all the same.
        let (content, isError) = try await client.callTool(
            name: "l10n_add_keys", arguments: ["keys": [["key": "profile.sample", "value": .data(mimeType: "text/plain", Data("x".utf8))]]])
        #expect(isError == false && text(content).contains("profile.sample"), "\(text(content))")
    }

    /// Every keyword a tool declares must be one the server enforces.
    @Test func declaredSchemasUseOnlyEnforcedKeywords() {
        func check(_ schema: Value, _ path: String) {
            guard case .object(let object) = schema else {
                Issue.record("\(path) is not an object schema")
                return
            }
            let unknown = Set(object.keys).subtracting(["type", "enum", "required", "properties", "additionalProperties", "items", "description"])
            #expect(unknown.isEmpty, "\(path): \(unknown.sorted())")
            let type = object["type"]?.stringValue ?? ""
            #expect(["object", "array", "string", "boolean"].contains(type), "\(path): type \(type)")
            for (name, property) in object["properties"]?.objectValue ?? [:] { check(property, "\(path).\(name)") }
            if let items = object["items"] { check(items, "\(path)[]") }
            if let additional = object["additionalProperties"], additional != false { check(additional, "\(path).*") }
        }
        for tool in L10nMCPServer.tools { check(tool.inputSchema, tool.name) }
    }
}
