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
        // A leading-hyphen filename must not be parsed as a swift-format option.
        let hyphen = "-name.swift"
        try good.write(to: repo.appendingPathComponent(hyphen), atomically: true, encoding: .utf8)
        #expect(TestSupport.shell(["git", "add", "--", hyphen], cwd: repo).0 == 0)
        let hyphenResult = TestSupport.shell(["bash", ".githooks/pre-commit"], cwd: repo)
        #expect(hyphenResult.0 == 0, "\(hyphenResult.1)")
    }

    /// The installed hook entry points live outside the worktree and fail closed when a sparse
    /// checkout excludes .githooks/, so git can never silently skip the gates.
    @Test func installedHooksWrapVersionedHooksAndFailClosedWhenMissing() throws {
        let checkScript = "#!/usr/bin/env bash\necho CHECK-RAN\n"
        let hookSource = try String(contentsOf: Self.repoRoot.appendingPathComponent(".githooks/pre-push"), encoding: .utf8)
        let repo = try scratchRepo(
            script: "scripts/install-hooks.sh",
            files: [
                "scripts/check.sh": checkScript,
                ".githooks/pre-push": hookSource,
            ])
        defer { try? FileManager.default.removeItem(at: repo) }
        #expect(TestSupport.shell(["chmod", "+x", "scripts/check.sh"], cwd: repo).0 == 0)
        #expect(TestSupport.shell(["git", "add", "."], cwd: repo).0 == 0)
        #expect(TestSupport.shell(["git", "-c", "user.name=t", "-c", "user.email=t@e", "commit", "-qm", "init"], cwd: repo).0 == 0)
        let head = TestSupport.shell(["git", "rev-parse", "HEAD"], cwd: repo).1.trimmingCharacters(in: .whitespacesAndNewlines)
        let zero = String(repeating: "0", count: 40)

        let hooksDir = FileManager.default.temporaryDirectory.appendingPathComponent("l10n-hooks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: hooksDir) }
        #expect(
            TestSupport.shell(["bash", "scripts/install-hooks.sh"], cwd: repo, environment: ["L10N_AGENT_HOOKS_DIR": hooksDir.path]).0 == 0)
        let hooksPath = TestSupport.shell(["git", "config", "core.hooksPath"], cwd: repo).1.trimmingCharacters(in: .whitespacesAndNewlines)
        // install-hooks.sh normalizes to a physical path (pwd -P); resolve both sides.
        let resolved = URL(fileURLWithPath: hooksPath).resolvingSymlinksInPath().path
        #expect(resolved == hooksDir.resolvingSymlinksInPath().path, "core.hooksPath=\(hooksPath)")
        #expect(FileManager.default.fileExists(atPath: hooksDir.appendingPathComponent("pre-push").path))

        // git hook discovery finds the installed wrapper (git hook run does not forward stdin,
        // so run the wrapper directly for the end-to-end push input).
        #expect(TestSupport.shell(["git", "hook", "run", "pre-push"], cwd: repo).0 == 0)
        let pushLine = "refs/heads/x \(head) refs/heads/main \(zero)"
        let ran = TestSupport.shell(
            ["bash", "-c", "printf '%s\\n' \"$1\" | bash \"$2\"", "sh", pushLine, hooksDir.appendingPathComponent("pre-push").path],
            cwd: repo)
        #expect(ran.0 == 0 && ran.1.contains("CHECK-RAN"), "\(ran.1)")

        #expect(TestSupport.shell(["git", "sparse-checkout", "init", "--cone"], cwd: repo).0 == 0)
        #expect(TestSupport.shell(["git", "sparse-checkout", "set", "scripts"], cwd: repo).0 == 0)
        let failClosed = TestSupport.shell(["git", "hook", "run", "pre-push"], cwd: repo)
        #expect(failClosed.0 != 0 && failClosed.1.contains("missing"), "\(failClosed.1)")
        #expect(TestSupport.shell(["git", "sparse-checkout", "disable"], cwd: repo).0 == 0)

        // A hooks dir inside the worktree would be sparse-excludable; the installer refuses it.
        let inside = TestSupport.shell(
            ["bash", "scripts/install-hooks.sh"],
            cwd: repo,
            environment: ["L10N_AGENT_HOOKS_DIR": repo.appendingPathComponent("rel-hooks").path])
        #expect(inside.0 != 0 && inside.1.contains("outside the worktree"), "\(inside.1)")
        // The refusal happens before git config, so the installed path is unchanged.
        let after = TestSupport.shell(["git", "config", "core.hooksPath"], cwd: repo).1.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(after == hooksPath, "core.hooksPath changed on refusal: \(after)")
        #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent("rel-hooks").path))

        // A nested path that does not exist yet, and a symlink pointing into the worktree, are refused too.
        let nested = TestSupport.shell(
            ["bash", "scripts/install-hooks.sh"], cwd: repo,
            environment: ["L10N_AGENT_HOOKS_DIR": repo.appendingPathComponent("a/b/hooks").path])
        #expect(nested.0 != 0 && nested.1.contains("outside the worktree"), "\(nested.1)")
        #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent("a").path))
        let link = FileManager.default.temporaryDirectory.appendingPathComponent("l10n-link-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: link) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: repo)
        let viaLink = TestSupport.shell(
            ["bash", "scripts/install-hooks.sh"], cwd: repo,
            environment: ["L10N_AGENT_HOOKS_DIR": link.appendingPathComponent("new/hooks").path])
        #expect(viaLink.0 != 0 && viaLink.1.contains("outside the worktree"), "\(viaLink.1)")
        #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent("new").path))
        // `..` through a missing directory, and a case-different spelling of the worktree, are refused.
        let parent = repo.deletingLastPathComponent().path
        let dotdot = TestSupport.shell(
            ["bash", "scripts/install-hooks.sh"], cwd: repo,
            environment: ["L10N_AGENT_HOOKS_DIR": "\(parent)/l10n-missing-\(UUID().uuidString)/../\(repo.lastPathComponent)/new/hooks"])
        #expect(dotdot.0 != 0 && dotdot.1.contains(".."), "\(dotdot.1)")
        #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent("new").path))
        let upperPath = "\(parent)/\(repo.lastPathComponent.uppercased())"
        // Only meaningful on a case-insensitive volume, where the uppercase spelling is the worktree itself.
        if FileManager.default.fileExists(atPath: upperPath) {
            let upper = TestSupport.shell(
                ["bash", "scripts/install-hooks.sh"], cwd: repo,
                environment: ["L10N_AGENT_HOOKS_DIR": "\(upperPath)/alt/hooks"])
            #expect(upper.0 != 0 && upper.1.contains("outside the worktree"), "\(upper.1)")
        }
        #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent("alt").path))
        // cd -P: a symlink inside the worktree pointing outside is resolved before `..`.
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("l10n-out-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("child"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: repo.appendingPathComponent("escape"), withDestinationURL: outside.appendingPathComponent("child"))
        let escaped = TestSupport.shell(
            ["bash", "scripts/install-hooks.sh"], cwd: repo,
            environment: ["L10N_AGENT_HOOKS_DIR": repo.path + "/escape/hooks"])
        #expect(escaped.0 == 0, "a symlink leaving the worktree is a legitimate outside dir: \(escaped.1)")
        #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("child/hooks/pre-push").path))
        // `..` in the part that exists is legitimate: a sibling of the worktree is outside it.
        let sibling = repo.deletingLastPathComponent().appendingPathComponent("l10n-sib-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sibling) }
        let dotdotOK = TestSupport.shell(
            ["bash", "scripts/install-hooks.sh"], cwd: repo,
            environment: ["L10N_AGENT_HOOKS_DIR": "../\(sibling.lastPathComponent)/hooks"])
        #expect(dotdotOK.0 == 0, "\(dotdotOK.1)")
        #expect(FileManager.default.fileExists(atPath: sibling.appendingPathComponent("hooks/pre-push").path))
        // A symlink whose physical target name ends in a newline must not be silently truncated into the worktree.
        let sneaky = repo.appendingPathComponent("sub\n")
        try FileManager.default.createDirectory(at: sneaky, withIntermediateDirectories: true)
        let sneakyLink = FileManager.default.temporaryDirectory.appendingPathComponent("l10n-nl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sneakyLink) }
        try FileManager.default.createSymbolicLink(at: sneakyLink, withDestinationURL: sneaky)
        let newline = TestSupport.shell(
            ["bash", "scripts/install-hooks.sh"], cwd: repo,
            environment: ["L10N_AGENT_HOOKS_DIR": sneakyLink.path + "/hooks"])
        #expect(newline.0 != 0 && newline.1.contains("newline"), "\(newline.1)")
        #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent("sub/hooks").path))
    }

    @Test func scratchGitSubprocessesIgnoreInheritedGitEnvironment() throws {
        let outer = try scratchRepo(script: ".githooks/pre-push", files: ["scripts/check.sh": "#!/usr/bin/env bash\n"])
        defer { try? FileManager.default.removeItem(at: outer) }
        #expect(TestSupport.shell(["git", "add", "."], cwd: outer).0 == 0)
        #expect(TestSupport.shell(["git", "-c", "user.name=t", "-c", "user.email=t@e", "commit", "-qm", "outer"], cwd: outer).0 == 0)
        let outerHead = TestSupport.shell(["git", "rev-parse", "HEAD"], cwd: outer).1.trimmingCharacters(in: .whitespacesAndNewlines)
        let outerTree = TestSupport.shell(["git", "write-tree"], cwd: outer).1.trimmingCharacters(in: .whitespacesAndNewlines)
        setenv("GIT_DIR", outer.appendingPathComponent(".git").path, 1)
        setenv("GIT_WORK_TREE", outer.path, 1)
        setenv("GIT_INDEX_FILE", outer.appendingPathComponent(".git/index").path, 1)
        defer {
            unsetenv("GIT_DIR")
            unsetenv("GIT_WORK_TREE")
            unsetenv("GIT_INDEX_FILE")
        }
        let inner = try scratchRepo(script: ".githooks/pre-push", files: ["scripts/check.sh": "#!/usr/bin/env bash\necho INNER\n"])
        defer { try? FileManager.default.removeItem(at: inner) }
        #expect(TestSupport.shell(["git", "add", "."], cwd: inner).0 == 0)
        #expect(TestSupport.shell(["git", "-c", "user.name=t", "-c", "user.email=t@e", "commit", "-qm", "inner"], cwd: inner).0 == 0)
        #expect(TestSupport.shell(["git", "rev-parse", "HEAD"], cwd: outer).1.trimmingCharacters(in: .whitespacesAndNewlines) == outerHead)
        #expect(TestSupport.shell(["git", "write-tree"], cwd: outer).1.trimmingCharacters(in: .whitespacesAndNewlines) == outerTree)
    }

    @Test func prePushChecksOnlyMainAndReleaseBranches() throws {
        let checkScript = "#!/usr/bin/env bash\necho CHECK-RAN\n"
        let repo = try scratchRepo(
            script: ".githooks/pre-push",
            files: [
                "scripts/check.sh": checkScript, "docs/Note.md": "note\n", "skills/X.md": "x\n", "Übung.md": "u\n", "Tests/A/t.swift": "let a = 1\n",
                "Tests/B/t.swift": "let b = 1\n",
            ])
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
        // The refusal is path-independent: any flagged file still on disk is tampering.
        #expect(TestSupport.shell(["git", "update-index", "--skip-worktree", "scripts/check.sh"], cwd: repo).0 == 0)
        let skipped = push("refs/heads/x \(head) refs/heads/main \(zero)")
        #expect(skipped.0 != 0 && skipped.1.contains("S scripts/check.sh"), "\(skipped.1)")
        #expect(TestSupport.shell(["git", "update-index", "--no-skip-worktree", "scripts/check.sh"], cwd: repo).0 == 0)
        #expect(TestSupport.shell(["git", "update-index", "--assume-unchanged", "scripts/check.sh"], cwd: repo).0 == 0)
        let assumed = push("refs/heads/x \(head) refs/heads/main \(zero)")
        #expect(assumed.0 != 0 && assumed.1.contains("h scripts/check.sh"), "\(assumed.1)")
        #expect(TestSupport.shell(["git", "update-index", "--no-assume-unchanged", "scripts/check.sh"], cwd: repo).0 == 0)
        // Non-gate paths and non-ASCII names are refused too when the file exists on disk.
        #expect(TestSupport.shell(["git", "update-index", "--skip-worktree", "docs/Note.md"], cwd: repo).0 == 0)
        let skippedDocs = push("refs/heads/x \(head) refs/heads/main \(zero)")
        #expect(skippedDocs.0 != 0 && skippedDocs.1.contains("S docs/Note.md"), "\(skippedDocs.1)")
        #expect(TestSupport.shell(["git", "update-index", "--no-skip-worktree", "docs/Note.md"], cwd: repo).0 == 0)
        #expect(TestSupport.shell(["git", "update-index", "--skip-worktree", "Übung.md"], cwd: repo).0 == 0)
        let skippedUnicode = push("refs/heads/x \(head) refs/heads/main \(zero)")
        #expect(skippedUnicode.0 != 0 && skippedUnicode.1.contains("S Übung.md"), "\(skippedUnicode.1)")
        #expect(TestSupport.shell(["git", "update-index", "--no-skip-worktree", "Übung.md"], cwd: repo).0 == 0)
        // Without sparse checkout an S file deleted from disk is refused too.
        #expect(TestSupport.shell(["git", "update-index", "--skip-worktree", "docs/Note.md"], cwd: repo).0 == 0)
        try FileManager.default.removeItem(at: repo.appendingPathComponent("docs/Note.md"))
        let skippedDeleted = push("refs/heads/x \(head) refs/heads/main \(zero)")
        #expect(skippedDeleted.0 != 0 && skippedDeleted.1.contains("S docs/Note.md"), "\(skippedDeleted.1)")
        #expect(TestSupport.shell(["git", "update-index", "--no-skip-worktree", "docs/Note.md"], cwd: repo).0 == 0)
        #expect(TestSupport.shell(["git", "checkout", "--", "docs/Note.md"], cwd: repo).0 == 0)

        // assume-unchanged is refused even with sparse checkout enabled.
        #expect(TestSupport.shell(["git", "config", "core.sparseCheckout", "true"], cwd: repo).0 == 0)
        #expect(TestSupport.shell(["git", "update-index", "--assume-unchanged", "scripts/check.sh"], cwd: repo).0 == 0)
        let sparseAssumed = push("refs/heads/x \(head) refs/heads/main \(zero)")
        #expect(sparseAssumed.0 != 0 && sparseAssumed.1.contains("h scripts/check.sh"), "\(sparseAssumed.1)")
        #expect(TestSupport.shell(["git", "update-index", "--no-assume-unchanged", "scripts/check.sh"], cwd: repo).0 == 0)
        #expect(TestSupport.shell(["git", "config", "--unset", "core.sparseCheckout"], cwd: repo).0 == 0)

        // Real cone sparse checkout: out-of-cone non-input files carry S but are deleted from
        // disk, which is legitimate; with the build inputs in cone the push runs the check.
        #expect(TestSupport.shell(["git", "sparse-checkout", "init", "--cone"], cwd: repo).0 == 0)
        #expect(TestSupport.shell(["git", "sparse-checkout", "set", "scripts", ".githooks", "Tests"], cwd: repo).0 == 0)
        let sparseListing = TestSupport.shell(["git", "ls-files", "-v"], cwd: repo).1
        #expect(sparseListing.contains("S docs/Note.md") && sparseListing.contains("S skills/X.md"), "\(sparseListing)")
        let sparseOk = push("refs/heads/x \(head) refs/heads/main \(zero)")
        #expect(sparseOk.0 == 0 && sparseOk.1.contains("CHECK-RAN"), "\(sparseOk.1)")
        // An out-of-cone build input (Tests/B) is refused even though it is absent from disk.
        #expect(TestSupport.shell(["git", "sparse-checkout", "set", "scripts", ".githooks", "Tests/A"], cwd: repo).0 == 0)
        let sparseBuildInput = push("refs/heads/x \(head) refs/heads/main \(zero)")
        #expect(sparseBuildInput.0 != 0 && sparseBuildInput.1.contains("S Tests/B/t.swift"), "\(sparseBuildInput.1)")
        // With a gate script out of cone the push fails closed (the check script is absent).
        #expect(TestSupport.shell(["git", "sparse-checkout", "set", "docs", "skills"], cwd: repo).0 == 0)
        let hookBlob = repo.appendingPathComponent("hook-from-index")
        #expect(TestSupport.shell(["bash", "-c", "git show HEAD:.githooks/pre-push > \"$1\"", "sh", hookBlob.path], cwd: repo).0 == 0)
        let sparseGate = TestSupport.shell(
            ["bash", "-c", "printf '%s\\n' \"$1\" | bash \"$2\"", "hook", "refs/heads/x \(head) refs/heads/main \(zero)", hookBlob.path],
            cwd: repo)
        #expect(sparseGate.0 != 0, "\(sparseGate.1)")
        #expect(TestSupport.shell(["git", "sparse-checkout", "disable"], cwd: repo).0 == 0)
        try? FileManager.default.removeItem(at: hookBlob)
    }
}
