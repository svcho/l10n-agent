import Foundation
import Testing

@testable import L10nCore

/// Golden tests for the lint report in every output format. The SampleApp fixture triggers 13
/// rules (pinned exactly in goldenDiagnosticsCoverEveryRuleFamily below), so the rendered
/// text/xcode/json/sarif output is pinned byte for byte. Regenerate the goldens after
/// an intentional output change with: UPDATE_GOLDEN=1 swift test --filter GoldenLintTests
@Suite("Golden lint output")
struct GoldenLintTests {
    static let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let goldenDirectory = repoRoot.appendingPathComponent("Tests/L10nCoreTests/Fixtures/Golden")

    @Test(arguments: OutputFormat.allCases)
    func sampleAppLintOutputMatchesGolden(format: OutputFormat) throws {
        let root = try TestSupport.copyFixture("SampleApp")
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try Project.discover(root: root)
        let report = try Linter(project: project).run()
        // The xcode format embeds absolute paths; pin them to the project root placeholder.
        let rendered = Reporter.render(report, format: format, root: root)
            .replacingOccurrences(of: root.path, with: "<root>")
        let golden = Self.goldenDirectory.appendingPathComponent("lint.\(format.rawValue).golden")
        if ProcessInfo.processInfo.environment["UPDATE_GOLDEN"] == "1" {
            try FileManager.default.createDirectory(at: Self.goldenDirectory, withIntermediateDirectories: true)
            try rendered.write(to: golden, atomically: true, encoding: .utf8)
        }
        // Compare bytes, not Strings: canonically equivalent Unicode must not compare equal.
        let expected = try Data(contentsOf: golden)
        #expect(
            Data(rendered.utf8) == expected,
            "lint \(format.rawValue) output changed. If intentional, run UPDATE_GOLDEN=1 swift test --filter GoldenLintTests and review the golden diff."
        )
    }

    @Test func goldenDiagnosticsCoverEveryRuleFamily() throws {
        let root = try TestSupport.copyFixture("SampleApp")
        defer { try? FileManager.default.removeItem(at: root) }
        let report = try Linter(project: try Project.discover(root: root)).run()
        let rules = Set(report.diagnostics.map(\.rule))
        // Every rule the SampleApp fixture triggers; the golden files pin their exact output.
        // L10N004 (missing key) stays empty: onboarding.title exists in the catalog.
        let expected: Set<String> = [
            Rules.unlocalized.id, Rules.textAsKey.id, Rules.concatenation.id, Rules.pluralCandidate.id,
            Rules.nonTextLiteral.id, Rules.missingTranslation.id, Rules.needsReview.id, Rules.formatMismatch.id,
            Rules.missingComment.id, Rules.unusedKey.id, Rules.keyStyle.id, Rules.symbolCollision.id,
            Rules.catalogPluralCandidate.id,
        ]
        #expect(rules == expected, "rule coverage changed: missing \(expected.subtracting(rules).sorted()), unexpected \(rules.subtracting(expected).sorted())")
    }
}
