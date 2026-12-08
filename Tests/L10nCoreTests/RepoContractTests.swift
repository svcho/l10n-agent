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

    @Test func preCommitLintsTheStagedSwiftBlob() throws {
        let config = try String(contentsOf: Self.repoRoot.appendingPathComponent(".swift-format"), encoding: .utf8)
        let repo = try scratchRepo(
            script: ".githooks/pre-commit",
            files: [
                ".swift-format": config,
                "scripts/secret-scan.sh": "#!/usr/bin/env bash\nexit 0\n",
            ])
        defer { try? FileManager.default.removeItem(at: repo) }
        #expect(TestSupport.shell(["chmod", "+x", "scripts/secret-scan.sh"], cwd: repo).0 == 0)
        let name = "Ü space.swift"
        let swift = repo.appendingPathComponent(name)
        let good = "let example = 1\n"
        let bad = "let example=1;\n"
        func check(staged: String, worktree: String) throws -> (Int32, String) {
            try staged.write(to: swift, atomically: true, encoding: .utf8)
            #expect(TestSupport.shell(["git", "add", ".swift-format", name], cwd: repo).0 == 0)
            try worktree.write(to: swift, atomically: true, encoding: .utf8)
            return TestSupport.shell(["bash", ".githooks/pre-commit"], cwd: repo)
        }
        let rejected = try check(staged: bad, worktree: good)
        #expect(rejected.0 != 0 && rejected.1.contains(name), "\(rejected.1)")
        let accepted = try check(staged: good, worktree: bad)
        #expect(accepted.0 == 0, "\(accepted.1)")
    }

    @Test func prePushChecksOnlyMainAndReleaseBranches() throws {
        let checkScript = "#!/usr/bin/env bash\necho CHECK-RAN\n"
        let repo = try scratchRepo(script: ".githooks/pre-push", files: ["scripts/check.sh": checkScript])
        defer { try? FileManager.default.removeItem(at: repo) }
        _ = TestSupport.shell(["chmod", "+x", "scripts/check.sh", ".githooks/pre-push"], cwd: repo)
        _ = TestSupport.shell(["git", "add", "."], cwd: repo)
        #expect(
            TestSupport.shell(
                ["git", "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false", "-c", "user.name=t", "-c", "user.email=t@e", "commit", "-qm", "init"], cwd: repo
            ).0 == 0)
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
        #expect(TestSupport.shell(["git", "add", "scripts/check.sh"], cwd: repo).0 == 0)
        try checkScript.write(to: repo.appendingPathComponent("scripts/check.sh"), atomically: false, encoding: .utf8)
        let staged = push("refs/heads/x \(head) refs/heads/main \(zero)")
        #expect(staged.0 != 0 && staged.1.contains("uncommitted"))
        #expect(TestSupport.shell(["git", "add", "scripts/check.sh"], cwd: repo).0 == 0)

        let sources = repo.appendingPathComponent("Sources")
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        try "let extra = true\n".write(to: sources.appendingPathComponent("Extra.swift"), atomically: true, encoding: .utf8)
        let extra = push("refs/heads/x \(head) refs/heads/main \(zero)")
        #expect(extra.0 != 0 && extra.1.contains("untracked files"))
        try FileManager.default.removeItem(at: sources.appendingPathComponent("Extra.swift"))

        // A versioned SwiftPM manifest at the root is an untracked build input too.
        try "// swift-tools-version:6.0\n".write(to: repo.appendingPathComponent("Package@swift-6.0.swift"), atomically: true, encoding: .utf8)
        let manifest = push("refs/heads/x \(head) refs/heads/main \(zero)")
        #expect(manifest.0 != 0 && manifest.1.contains("untracked files"), "\(manifest.1)")
        try FileManager.default.removeItem(at: repo.appendingPathComponent("Package@swift-6.0.swift"))

        // skip-worktree/assume-unchanged hide local changes from git diff; the hook must refuse.
        #expect(TestSupport.shell(["git", "update-index", "--skip-worktree", "scripts/check.sh"], cwd: repo).0 == 0)
        let skipped = push("refs/heads/x \(head) refs/heads/main \(zero)")
        #expect(skipped.0 != 0 && skipped.1.contains("skip-worktree"), "\(skipped.1)")
        #expect(TestSupport.shell(["git", "update-index", "--no-skip-worktree", "scripts/check.sh"], cwd: repo).0 == 0)
        #expect(TestSupport.shell(["git", "update-index", "--assume-unchanged", "scripts/check.sh"], cwd: repo).0 == 0)
        let assumed = push("refs/heads/x \(head) refs/heads/main \(zero)")
        #expect(assumed.0 != 0 && assumed.1.contains("assume-unchanged"), "\(assumed.1)")
        #expect(TestSupport.shell(["git", "update-index", "--no-assume-unchanged", "scripts/check.sh"], cwd: repo).0 == 0)
    }
}
