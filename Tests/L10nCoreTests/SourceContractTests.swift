import Foundation
import SwiftParser
import SwiftSyntax
import Testing

@Suite("Source contracts")
struct SourceContractTests {
    @Test(arguments: [
        ("L10nCore", ["Foundation", "FoundationNetworking", "CryptoKit", "FoundationModels", "SwiftSyntax", "SwiftParser", "SwiftOperators", "Yams"]),
        ("L10nMCP", ["Foundation", "L10nCore", "MCP"]),
        ("l10n-agent", ["Foundation", "ArgumentParser", "L10nCore", "L10nMCP"]),
    ])
    func productionSources(target: String, allowedImports: [String]) throws {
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
            func output() { Swift.print("hello") }
            let handle = FileHandle.standardOutput
            try data.write(
                to: url
            )
            try AtomicFile.write(data, to: url)
            try transaction.write(data, to: url)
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
                "Sources/L10nCore/Ü.swift:10: stdout writes belong in the CLI target",
                "Sources/L10nCore/Ü.swift:11: stdout writes belong in the CLI target",
                "Sources/L10nCore/Ü.swift:12: use the atomic writer or FileTransaction for direct file writes",
            ])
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
                clause.poundKeyword.text == "#if"
                    && clause.condition?.tokens(viewMode: .sourceAccurate).map(\.text) == ["canImport", "(", "FoundationModels", ")"]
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
        if !rules.allowsStdout, bareName != nil || owner == "Swift", let name,
            ["print", "debugPrint", "dump", "puts", "putchar"].contains(name), !labels.contains("to")
        {
            report(node, "stdout writes belong in the CLI target")
        }
        // Direct writes are `data.write(to:)`-style: the destination is the first label.
        // The sanctioned writers take the payload first (`AtomicFile.write(data, to: url)`),
        // so only a leading `to:`/`toFile:` label on the first argument is a violation.
        let firstLabel = node.arguments.first?.label?.text
        if rules.path != "Sources/L10nCore/Support/Support.swift",
            (memberName == "write" && firstLabel.map { $0 == "to" || $0 == "toFile" } == true)
                || (memberName == "createFile" && firstLabel == "atPath")
                || ((bareName == "FileHandle" || (owner == "FileHandle" && memberName == "init"))
                    && firstLabel.map({ ["forWritingTo", "forUpdating", "forWritingAtPath", "forUpdatingAtPath"].contains($0) }) == true)
        {
            report(node, "use the atomic writer or FileTransaction for direct file writes")
        }
        return .visitChildren
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        if !rules.allowsStdout, node.declName.baseName.text == "standardOutput",
            node.base?.as(DeclReferenceExprSyntax.self)?.baseName.text == "FileHandle"
        {
            report(node, "stdout writes belong in the CLI target")
        }
        return .visitChildren
    }

    private func report(_ node: some SyntaxProtocol, _ message: String) {
        let line = locations.location(for: node.positionAfterSkippingLeadingTrivia).line
        findings.append("\(rules.path):\(line): \(message)")
    }
}
