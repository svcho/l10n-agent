import Foundation
import Testing

@testable import L10nCore

/// Contracts between the code, the docs and the repo tooling (scripts/, .githooks/).
@Suite("Repo contracts")
struct RepoContractTests {
    static let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    @Test func readmeRuleTableMatchesRules() throws {
        let readme = try String(contentsOf: Self.repoRoot.appendingPathComponent("README.md"), encoding: .utf8)
        // Rows look like `| L10N001 | unlocalized-string | warning | … |`.
        let rows = readme.split(separator: "\n").compactMap { line -> String? in
            let cells = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            guard cells.count >= 3, cells[0].range(of: #"^L10N\d{3}$"#, options: .regularExpression) != nil else { return nil }
            return "\(cells[0]) \(cells[1]) \(cells[2])"
        }
        let rules = Rules.all.map { "\($0.id) \($0.name) \($0.defaultSeverity.rawValue)" }
        #expect(rows.sorted() == rules.sorted())
        #expect(Set(Rules.all.map(\.id)).count == Rules.all.count, "rule ids must be unique")
        #expect(Set(Rules.all.map(\.name)).count == Rules.all.count, "rule names must be unique")
    }

    /// Copies a repo script into a scratch git repository with the given files.
    private func scratchRepo(script: String, files: [String: String]) throws -> URL {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("contract-\(UUID().uuidString)")
        let target = repo.appendingPathComponent(script)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Self.repoRoot.appendingPathComponent(script), to: target)
        for (path, content) in files {
            let url = repo.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
        #expect(TestSupport.shell(["git", "init", "-q"], cwd: repo).0 == 0)
        return repo
    }

    @Test func projectRulesPassOnCleanSources() throws {
        let repo = try scratchRepo(
            script: "scripts/lint-rules.sh",
            files: [
                "Sources/L10nCore/A.swift": "import Foundation\n#if canImport(FoundationModels)\n    import FoundationModels\n#endif\nlet x = 1\n",
                "Sources/L10nCore/Support/Support.swift": "import Foundation\nfunc w(_ d: Data, _ u: URL) throws { try d.write(to: u) }\n",
                "Sources/l10n-agent/Main.swift": "import ArgumentParser\nimport L10nCore\nprint(\"hi\")\n",
            ])
        let (status, output) = TestSupport.shell(["bash", "scripts/lint-rules.sh"], cwd: repo)
        #expect(status == 0, "\(output)")
    }

    @Test func projectRulesReportEachViolation() throws {
        let repo = try scratchRepo(
            script: "scripts/lint-rules.sh",
            files: [
                "Sources/L10nCore/Bad.swift":
                    "import Foundation\nimport MCP\nimport FoundationModels\n    print(\"x\")\nfunc w(_ d: Data, _ u: URL) throws { try d.write(to: u) }\n",
                "Sources/L10nMCP/Server.swift": "@preconcurrency import ArgumentParser\nlet h = FileHandle.standardOutput\n",
            ])
        let (status, output) = TestSupport.shell(["bash", "scripts/lint-rules.sh"], cwd: repo)
        #expect(status != 0)
        #expect(output.contains("Sources/L10nCore/Bad.swift: L10nCore must not import MCP"))
        #expect(output.contains("Sources/L10nMCP/Server.swift: L10nMCP must not import ArgumentParser"))
        #expect(output.contains("Sources/L10nCore/Bad.swift:3: import FoundationModels outside #if canImport(FoundationModels)"))
        #expect(output.contains("Sources/L10nCore/Bad.swift:4:"))
        #expect(output.contains("Sources/L10nMCP/Server.swift:2:"))
        #expect(output.contains("Sources/L10nCore/Bad.swift:5:") && output.contains("write files through"))
    }

    @Test func prePushChecksOnlyMainAndReleaseBranches() throws {
        let repo = try scratchRepo(script: ".githooks/pre-push", files: ["scripts/check.sh": "#!/usr/bin/env bash\necho CHECK-RAN\n"])
        _ = TestSupport.shell(["chmod", "+x", "scripts/check.sh", ".githooks/pre-push"], cwd: repo)
        _ = TestSupport.shell(["git", "add", "."], cwd: repo)
        #expect(TestSupport.shell(["git", "-c", "user.name=t", "-c", "user.email=t@e", "commit", "-qm", "init"], cwd: repo).0 == 0)
        let head = TestSupport.shell(["git", "rev-parse", "HEAD"], cwd: repo).1.trimmingCharacters(in: .whitespacesAndNewlines)
        let zero = String(repeating: "0", count: 40)

        func push(_ line: String) -> (Int32, String) {
            TestSupport.shell(["bash", "-c", "printf '%s\\n' \"$1\" | .githooks/pre-push", "hook", line], cwd: repo)
        }
        let feature = push("refs/heads/x \(head) refs/heads/feature/x \(zero)")
        #expect(feature.0 == 0 && !feature.1.contains("CHECK-RAN"))
        let main = push("refs/heads/x \(head) refs/heads/main \(zero)")
        #expect(main.0 == 0 && main.1.contains("CHECK-RAN"))
        let release = push("refs/heads/x \(head) refs/heads/release/1.0 \(zero)")
        #expect(release.0 == 0 && release.1.contains("CHECK-RAN"))
        let deletion = push("(delete) \(zero) refs/heads/main \(head)")
        #expect(deletion.0 == 0 && !deletion.1.contains("CHECK-RAN"))
        let otherCommit = push("refs/heads/x \(String(repeating: "1", count: 40)) refs/heads/main \(zero)")
        #expect(otherCommit.0 != 0 && !otherCommit.1.contains("CHECK-RAN"))
        try "changed\n".write(to: repo.appendingPathComponent("scripts/check.sh"), atomically: true, encoding: .utf8)
        let dirty = push("refs/heads/x \(head) refs/heads/main \(zero)")
        #expect(dirty.0 != 0 && dirty.1.contains("uncommitted"))
    }
}
