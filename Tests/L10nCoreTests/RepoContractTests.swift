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
        let repo = try TestSupport.makeProject(files)
        let target = repo.appendingPathComponent(script)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Self.repoRoot.appendingPathComponent(script), to: target)
        #expect(TestSupport.shell(["git", "init", "-q"], cwd: repo).0 == 0)
        return repo
    }

    private func commitAll(_ repo: URL) -> String {
        #expect(TestSupport.shell(["git", "add", "."], cwd: repo).0 == 0)
        #expect(
            TestSupport.shell(
                ["git", "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false", "-c", "user.name=t", "-c", "user.email=t@e", "commit", "-qm", "init"], cwd: repo
            ).0 == 0)
        return TestSupport.shell(["git", "rev-parse", "HEAD"], cwd: repo).1.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The installed hook lives outside the worktree and fails closed when a sparse checkout
    /// excludes .githooks/, so git can never silently skip the gates.
    @Test func installedHooksFailClosedWhenTheVersionedHooksAreMissing() throws {
        let hook = try String(contentsOf: Self.repoRoot.appendingPathComponent(".githooks/pre-push"), encoding: .utf8)
        let repo = try scratchRepo(script: "scripts/install-hooks.sh", files: ["scripts/check.sh": "#!/usr/bin/env bash\n", ".githooks/pre-push": hook])
        defer { try? FileManager.default.removeItem(at: repo) }
        _ = commitAll(repo)
        func install(at path: String) -> (Int32, String) {
            TestSupport.shell(["bash", "scripts/install-hooks.sh"], cwd: repo, environment: ["L10N_AGENT_HOOKS_DIR": path])
        }
        let inside = install(at: repo.appendingPathComponent("hooks").path)
        #expect(inside.0 != 0 && inside.1.contains("outside the worktree"), "\(inside.1)")

        let hooks = FileManager.default.temporaryDirectory.appendingPathComponent("l10n-hooks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: hooks) }
        #expect(install(at: hooks.path).0 == 0)
        #expect(TestSupport.shell(["git", "hook", "run", "pre-push"], cwd: repo).0 == 0)
        #expect(TestSupport.shell(["git", "sparse-checkout", "set", "--cone", "scripts"], cwd: repo).0 == 0)
        let missing = TestSupport.shell(["git", "hook", "run", "pre-push"], cwd: repo)
        #expect(missing.0 != 0 && missing.1.contains("missing"), "\(missing.1)")
    }

    @Test func prePushChecksCleanPushesToMainAndReleaseBranches() throws {
        let check = "#!/usr/bin/env bash\necho CHECK-RAN\n"
        let repo = try scratchRepo(script: ".githooks/pre-push", files: ["scripts/check.sh": check, "Tests/A/t.swift": "let a = 1\n", "docs/Note.md": "note\n"])
        defer { try? FileManager.default.removeItem(at: repo) }
        #expect(TestSupport.shell(["chmod", "+x", "scripts/check.sh", ".githooks/pre-push"], cwd: repo).0 == 0)
        let head = commitAll(repo)
        let zero = String(repeating: "0", count: 40)
        func push(_ branch: String, commit: String? = nil) -> (Int32, String) {
            let line = "refs/heads/x \(commit ?? head) refs/heads/\(branch) \(zero)"
            return TestSupport.shell(["bash", "-c", "printf '%s\\n' \"$1\" | .githooks/pre-push", "hook", line], cwd: repo)
        }
        for (branch, isChecked) in [("feature/x", false), ("main", true), ("release/1.0", true)] {
            let result = push(branch)
            #expect(result.0 == 0 && result.1.contains("CHECK-RAN") == isChecked, "\(branch): \(result.1)")
        }
        // The check runs on the worktree, so it must be exactly the pushed commit.
        #expect(push("main", commit: String(repeating: "1", count: 40)).0 != 0)
        for (flag, tag) in [("assume-unchanged", "h"), ("skip-worktree", "S")] {
            #expect(TestSupport.shell(["git", "update-index", "--\(flag)", "scripts/check.sh"], cwd: repo).0 == 0)
            let hidden = push("main")
            #expect(hidden.0 != 0 && hidden.1.contains("\(tag) scripts/check.sh"), "\(hidden.1)")
            #expect(TestSupport.shell(["git", "update-index", "--no-\(flag)", "scripts/check.sh"], cwd: repo).0 == 0)
        }
        // A sparse checkout may leave out documentation, but no build input.
        for (folders, isChecked) in [(["scripts", ".githooks", "Tests"], true), (["scripts", ".githooks"], false)] {
            #expect(TestSupport.shell(["git", "sparse-checkout", "set", "--cone"] + folders, cwd: repo).0 == 0)
            let sparse = push("main")
            #expect((sparse.0 == 0) == isChecked && sparse.1.contains(isChecked ? "CHECK-RAN" : "S Tests/A/t.swift"), "\(sparse.1)")
        }
        #expect(TestSupport.shell(["git", "sparse-checkout", "disable"], cwd: repo).0 == 0)
        let extra = repo.appendingPathComponent("Package@swift-6.0.swift")
        try "// swift-tools-version:6.0\n".write(to: extra, atomically: true, encoding: .utf8)
        #expect(push("main").1.contains("untracked files"))
        try FileManager.default.removeItem(at: extra)
        try "changed\n".write(to: repo.appendingPathComponent("scripts/check.sh"), atomically: true, encoding: .utf8)
        let dirty = push("main")
        #expect(dirty.0 != 0 && dirty.1.contains("uncommitted"), "\(dirty.1)")
        // Staged only: the file on disk matches the index.
        #expect(TestSupport.shell(["git", "add", "scripts/check.sh"], cwd: repo).0 == 0)
        let staged = push("main")
        #expect(staged.0 != 0 && staged.1.contains("uncommitted"), "\(staged.1)")
    }

    /// SwiftPM puts the CLI beside the test bundle in the products directory.
    private static let cli: String = {
        final class BundleFinder {}
        let bundle = Bundle(for: BundleFinder.self).bundleURL
        let products = bundle.pathExtension == "xctest" ? bundle.deletingLastPathComponent() : bundle
        return products.appendingPathComponent("l10n-agent").path
    }()

    @Test func cliFormatsAreLimitedToTheCommandsThatRenderThem() {
        // A missing root stops even doctor and translate before they can contact a model.
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let commands = [
            ["fix"], ["translate"], ["set-translation"], ["status"], ["doctor"], ["migrate"],
            ["keys", "remove", "some.key"], ["keys", "rename", "old.key", "new.key"],
        ]
        for format in ["xcode", "sarif"] {
            for command in commands {
                let args = command + ["--format", format, "--path", missing]
                let (code, message) = TestSupport.shell([Self.cli] + args)
                #expect(code == 64 && message.contains("--format"), "\(args) \(message)")
            }
        }
        let sample = TestSupport.fixturesURL.appendingPathComponent("SampleApp")
        for format in ["text", "json", "xcode", "sarif"] {
            let (code, message) = TestSupport.shell([Self.cli, "lint", "--format", format, "--fail-on", "off"], cwd: sample)
            #expect(code == 0, "\(format) \(message)")
        }
    }

    @Test func cliFormatIsCheckedBeforeWritingTranslations() throws {
        let root = try TestSupport.project(["home.title": TestSupport.manual("Hello")]).root
        defer { try? FileManager.default.removeItem(at: root) }
        let catalog = root.appendingPathComponent("L.xcstrings")
        let before = try Data(contentsOf: catalog)
        let args = [Self.cli, "set-translation", "--key", "home.title", "--locale", "de", "--value", "Hallo", "--format"]
        #expect(TestSupport.shell(args + ["sarif"], cwd: root).0 == 64)
        #expect(try Data(contentsOf: catalog) == before)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".l10n-agent").path))
        #expect(TestSupport.shell(args + ["json"], cwd: root).0 == 0)
        #expect(try String(contentsOf: catalog, encoding: .utf8).contains("Hallo"))
    }
}
