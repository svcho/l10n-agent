import Foundation
import SwiftParser
import SwiftSyntax
import Testing

@testable import L10nCore

@Suite("Source contracts")
struct SourceContractTests {
    @Test(arguments: [
        ("L10nCore", ["Foundation", "FoundationNetworking", "CryptoKit", "FoundationModels", "SwiftSyntax", "SwiftParser", "SwiftOperators", "Yams"]),
        ("L10nMCP", ["Foundation", "L10nCore", "MCP"]),
        ("l10n-agent", ["Foundation", "ArgumentParser", "L10nCore", "L10nMCP"]),
    ])
    func productionSources(target: String, allowedImports: [String]) throws {
        Self.expectEverySourceTargetIsCovered()
        let sources = RepoContractTests.repoRoot.appendingPathComponent("Sources/\(target)")
        var enumerationError: Error?
        let files = try #require(
            FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil) { _, error in
                enumerationError = error
                return false
            })
        let swiftFiles = files.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }.sorted { $0.path < $1.path }
        if let enumerationError { throw enumerationError }
        try #require(!swiftFiles.isEmpty)
        for file in swiftFiles {
            let path = "Sources/\(target)/" + file.path.dropFirst(sources.path.count + 1)
            let rule = SourceRules(path: path, allowedImports: Set(allowedImports), allowsStdout: target == "l10n-agent")
            let findings = rule.check(try String(contentsOf: file, encoding: .utf8))
            #expect(findings.isEmpty, "\(findings.joined(separator: "\n"))")
        }
    }

    @Test func matchesSwiftSyntaxAndIgnoresText() {
        let rule = SourceRules(path: "Sources/L10nCore/Ü.swift", allowedImports: ["FoundationModels"], allowsStdout: false)
        let findings = rule.check(
            #"""
            @preconcurrency import MCP
            #if canImport(FoundationModels)
            import FoundationModels
            #else
            @preconcurrency import FoundationModels
            #endif
            #if canImport(FoundationModels) || DEBUG
            import FoundationModels
            #endif
            #if canImport(FoundationModels) && os(macOS)
            import FoundationModels
            #endif
            #if DEBUG
            #elseif canImport(FoundationModels)
            import FoundationModels
            #endif
            #if canImport(FoundationModels) && os(macOS) || DEBUG
            import FoundationModels
            #endif
            func output() { Swift.print("hello") }
            let handle = FileHandle.standardOutput
            let qualified = Foundation.FileHandle.standardOutput
            Foundation.puts("hello")
            try data.write(
                to: url
            )
            try AtomicFile.write(data, to: url)
            try transaction.write(data, to: url)
            try Foundation.FileHandle(forWritingAtPath: path).write(data)
            enum AtomicFile {
                static func save(_ d: Data, _ u: URL) throws { try d.write(to: u) }
                struct Other {
                    func save(_ d: Data, _ u: URL) throws { try d.write(to: u) }
                }
            }
            struct Other {
                func save(_ d: Data, _ u: URL) throws { try d.write(to: u) }
            }
            let example = """
            print("this is fixture text")
            try data.write(to: url)
            """
            """#)
        #expect(
            findings == [
                "Sources/L10nCore/Ü.swift:1: disallowed import MCP",
                "Sources/L10nCore/Ü.swift:5: import FoundationModels under #if canImport(FoundationModels)",
                "Sources/L10nCore/Ü.swift:8: import FoundationModels under #if canImport(FoundationModels)",
                "Sources/L10nCore/Ü.swift:18: import FoundationModels under #if canImport(FoundationModels)",
                "Sources/L10nCore/Ü.swift:20: stdout writes belong in the CLI target",
                "Sources/L10nCore/Ü.swift:21: stdout writes belong in the CLI target",
                "Sources/L10nCore/Ü.swift:22: stdout writes belong in the CLI target",
                "Sources/L10nCore/Ü.swift:23: stdout writes belong in the CLI target",
                "Sources/L10nCore/Ü.swift:24: use the atomic writer or FileTransaction for direct file writes",
                "Sources/L10nCore/Ü.swift:29: use the atomic writer or FileTransaction for direct file writes",
                "Sources/L10nCore/Ü.swift:31: use the atomic writer or FileTransaction for direct file writes",
                "Sources/L10nCore/Ü.swift:33: use the atomic writer or FileTransaction for direct file writes",
                "Sources/L10nCore/Ü.swift:37: use the atomic writer or FileTransaction for direct file writes",
            ])
    }

    @Test func onlySupportSwiftMayContainTheRawWriters() {
        let rule = SourceRules(path: "Sources/L10nCore/Support/Support.swift", allowedImports: ["Foundation"], allowsStdout: false)
        let findings = rule.check(
            #"""
            enum AtomicFile {
                static func write(_ d: Data, to u: URL) throws { try d.write(to: u) }
            }
            struct FileTransaction {
                mutating func write(_ d: Data, to u: URL) throws { try d.write(to: u) }
            }
            struct Other {
                func save(_ d: Data, _ u: URL) throws { try d.write(to: u) }
            }
            """#)
        #expect(
            findings == [
                "Sources/L10nCore/Support/Support.swift:8: use the atomic writer or FileTransaction for direct file writes"
            ])
    }
}

extension SourceContractTests {
    /// The hardcoded target list above must cover every directory under Sources/, so a new
    /// target cannot silently get zero contract coverage.
    static func expectEverySourceTargetIsCovered() {
        let known = ["L10nCore", "L10nMCP", "l10n-agent"]
        let sources = RepoContractTests.repoRoot.appendingPathComponent("Sources")
        let directories = (try? FileManager.default.contentsOfDirectory(atPath: sources.path)) ?? []
        let targets = directories.filter {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: sources.appendingPathComponent($0).path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        #expect(Set(targets) == Set(known), "Sources/ targets \(targets.sorted()) != contract targets \(known.sorted()): update the productionSources arguments")
    }
}

private struct SourceRules {
    let path: String
    let allowedImports: Set<String>
    let allowsStdout: Bool

    func check(_ source: String) -> [String] {
        let tree = Parser.parse(source: source)
        let visitor = SourceRuleVisitor(rules: self, locations: SourceLocationConverter(fileName: path, tree: tree))
        visitor.walk(tree)
        return visitor.findings
    }
}

private final class SourceRuleVisitor: SyntaxVisitor {
    let rules: SourceRules
    let locations: SourceLocationConverter
    var findings: [String] = []

    init(rules: SourceRules, locations: SourceLocationConverter) {
        self.rules = rules
        self.locations = locations
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: ImportDeclSyntax) -> SyntaxVisitorContinueKind {
        guard let module = node.path.first?.name.text else { return .skipChildren }
        if !rules.allowedImports.contains(module) {
            report(node, "disallowed import \(module)")
        }
        if module == "FoundationModels" {
            let clauses = sequence(first: Syntax(node), next: { $0.parent }).compactMap { $0.as(IfConfigClauseSyntax.self) }
            let guarded = clauses.contains { clause in
                guard clause.poundKeyword.text == "#if" || clause.poundKeyword.text == "#elseif",
                    let condition = clause.condition
                else { return false }
                // The clause guards the import only if its condition implies canImport(FoundationModels):
                // `a && b` implies it when either operand does; `a || b` only when both do.
                var parser = ConditionParser(tokens: condition.tokens(viewMode: .sourceAccurate).map(\.text))
                return parser.parseOr()
            }
            if !guarded {
                report(node, "import FoundationModels under #if canImport(FoundationModels)")
            }
        }
        return .skipChildren
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        let member = node.calledExpression.as(MemberAccessExprSyntax.self)
        let bareName = node.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text
        let memberName = member?.declName.baseName.text
        let owner = member?.base?.as(DeclReferenceExprSyntax.self)?.baseName.text
        let name = bareName ?? memberName
        let labels = node.arguments.compactMap { $0.label?.text }
        // Any receiver qualifier counts: Foundation.puts writes to stdout just like Swift.print.
        if !rules.allowsStdout, let name,
            ["print", "debugPrint", "dump", "puts", "putchar"].contains(name), !labels.contains("to")
        {
            report(node, "stdout writes belong in the CLI target")
        }
        // Direct writes are `data.write(to:)`-style: the destination is the first label. The
        // sanctioned writers take the payload first (`AtomicFile.write(data, to: url)`), and the
        // only legal raw writes live inside the AtomicFile/FileTransaction types declared in
        // Support.swift itself; a same-named type anywhere else is not exempt.
        let firstLabel = node.arguments.first?.label?.text
        let nearestType = sequence(first: Syntax(node), next: { $0.parent })
            .compactMap { typeDeclName($0) }
            .first
        let insideAtomicWriter =
            rules.path == "Sources/L10nCore/Support/Support.swift"
            && nearestType.map { ["AtomicFile", "FileTransaction"].contains($0) } == true
        if !insideAtomicWriter,
            (memberName == "write" && firstLabel.map { $0 == "to" || $0 == "toFile" } == true)
                || (memberName == "createFile" && firstLabel == "atPath")
                || ((bareName == "FileHandle" || memberName == "FileHandle" || (owner == "FileHandle" && memberName == "init")
                    || isFileHandle(member?.base))
                    && firstLabel.map({ ["forWritingTo", "forUpdating", "forWritingAtPath", "forUpdatingAtPath"].contains($0) }) == true)
        {
            report(node, "use the atomic writer or FileTransaction for direct file writes")
        }
        return .visitChildren
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        if !rules.allowsStdout, node.declName.baseName.text == "standardOutput",
            isFileHandle(node.base)
        {
            report(node, "stdout writes belong in the CLI target")
        }
        return .visitChildren
    }

    /// `FileHandle` or module-qualified `Foundation.FileHandle`.
    private func isFileHandle(_ base: ExprSyntax?) -> Bool {
        if base?.as(DeclReferenceExprSyntax.self)?.baseName.text == "FileHandle" { return true }
        return base?.as(MemberAccessExprSyntax.self)?.declName.baseName.text == "FileHandle"
    }

    private func typeDeclName(_ node: Syntax) -> String? {
        node.as(StructDeclSyntax.self)?.name.text
            ?? node.as(EnumDeclSyntax.self)?.name.text
            ?? node.as(ClassDeclSyntax.self)?.name.text
            ?? node.as(ActorDeclSyntax.self)?.name.text
    }

    private func report(_ node: some SyntaxProtocol, _ message: String) {
        let line = locations.location(for: node.positionAfterSkippingLeadingTrivia).line
        findings.append("\(rules.path):\(line): \(message)")
    }
}

/// Evaluates whether a #if condition token stream implies `canImport(FoundationModels)`.
/// Leaf: the exact token sequence canImport ( FoundationModels ). `&&` distributes as OR of
/// implications, `||` as AND, `!` and unknown leaves are not implications.
private struct ConditionParser {
    let tokens: [String]
    var index = 0

    mutating func parseOr() -> Bool {
        var result = parseAnd()
        while peek() == "||" {
            index += 1
            let rhs = parseAnd()
            result = result && rhs
        }
        return result
    }

    mutating func parseAnd() -> Bool {
        var result = parseUnary()
        while peek() == "&&" {
            index += 1
            let rhs = parseUnary()
            result = result || rhs
        }
        return result
    }

    mutating func parseUnary() -> Bool {
        if peek() == "!" {
            index += 1
            _ = parseUnary()
            return false
        }
        if peek() == "(" {
            index += 1
            let inner = parseOr()
            if peek() == ")" { index += 1 }
            return inner
        }
        return parseLeaf()
    }

    mutating func parseLeaf() -> Bool {
        let start = index
        var depth = 0
        while index < tokens.count {
            let token = tokens[index]
            if token == "(" {
                depth += 1
            } else if token == ")" {
                if depth == 0 { break }  // closes an enclosing group
                depth -= 1
            } else if depth == 0, token == "&&" || token == "||" {
                break
            }
            index += 1
        }
        return Array(tokens[start..<index]) == ["canImport", "(", "FoundationModels", ")"]
    }

    func peek() -> String? { index < tokens.count ? tokens[index] : nil }
}
