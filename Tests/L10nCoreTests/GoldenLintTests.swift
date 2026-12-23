import Foundation
import Testing

@testable import L10nCore

@Suite("Lint output")
struct GoldenLintTests {
    @Test func sampleAppReports() throws {
        let root = try TestSupport.copyFixture("SampleApp")
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try Project.discover(root: root)
        let report = try Linter(project: project).run()
        func render(_ format: OutputFormat) -> String { Reporter.render(report, format: format, root: root) }

        for format in [OutputFormat.text, .xcode] {
            let rendered = render(format).replacingOccurrences(of: root.path, with: "<root>")
            let golden = TestSupport.fixturesURL.appendingPathComponent("Golden/lint.\(format.rawValue).golden")
            #expect(try Data(rendered.utf8) == Data(contentsOf: golden))
        }

        let json = Data(render(.json).utf8)
        #expect(try JSONDecoder().decode(LintReport.self, from: json) == report)
        let object = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        let diagnostics = try #require(object["diagnostics"] as? [[String: Any]])
        #expect(diagnostics.first?["id"] as? String == "L10N002-30158baf")
        #expect(Set(diagnostics.flatMap(\.keys)) == ["id", "rule", "name", "severity", "message", "file", "line", "column", "key", "locales", "fixable"])

        let sarif = try JSONParser.parse(render(.sarif))
        #expect(sarif["version"] == .string("2.1.0"))
        #expect(sarif["$schema"] == .string("https://json.schemastore.org/sarif-2.1.0.json"))
        guard case .array(let runs) = sarif["runs"], runs.count == 1,
            case .array(let rules) = runs[0]["tool"]?["driver"]?["rules"],
            case .array(let results) = runs[0]["results"]
        else {
            Issue.record("Invalid SARIF run")
            return
        }
        #expect(runs[0]["tool"]?["driver"]?["name"] == .string("l10n-agent"))
        #expect(rules.count == Rules.all.count)
        for (rule, expected) in zip(rules, Rules.all) {
            #expect(rule["id"] == .string(expected.id))
            #expect(rule["name"] == .string(expected.name))
            #expect(rule["shortDescription"]?["text"] == .string(expected.summary))
        }
        #expect(results.count == report.diagnostics.count)
        for (result, diagnostic) in zip(results, report.diagnostics) {
            #expect(result["ruleId"] == .string(diagnostic.rule))
            #expect(result["message"]?["text"] == .string(diagnostic.message))
            #expect(result["level"] == .string(diagnostic.severity == .info ? "note" : diagnostic.severity.rawValue))
            guard case .array(let locations) = result["locations"], locations.count == 1 else {
                Issue.record("Missing SARIF location for \(diagnostic.id)")
                continue
            }
            let location = locations[0]["physicalLocation"]
            #expect(location?["artifactLocation"]?["uri"] == .string(diagnostic.file))
            #expect(location?["region"]?["startLine"]?.intValue == (diagnostic.line ?? 1))
            #expect(location?["region"]?["startColumn"]?.intValue == diagnostic.column)
        }
    }
}
