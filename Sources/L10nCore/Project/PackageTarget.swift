import Foundation
import SwiftParser
import SwiftSyntax

/// Locates the Swift package target a source file belongs to.
///
/// A file counts as package code only when it lives under `Sources/<Target>/` of a
/// directory with a `Package.swift`, and that directory is not also an Xcode project
/// folder. A root `Package.swift` kept for tooling therefore does not turn app files
/// into package files.
public enum PackageTarget {
    /// The target directory (`…/Sources/<Target>`) containing `file`, if any.
    public static func directory(for file: URL, root: URL) -> URL? {
        guard let manifest = manifest(containing: file, root: root) else { return nil }
        let package = manifest.deletingLastPathComponent()
        let isXcodeFolder = ((try? FileManager.default.contentsOfDirectory(atPath: package.path)) ?? [])
            .contains { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }
        if isXcodeFolder { return nil }
        let components = file.standardizedFileURL.pathComponents
        let packageComponents = package.standardizedFileURL.pathComponents
        guard components.count > packageComponents.count + 2,
            Array(components.prefix(packageComponents.count)) == packageComponents,
            components[packageComponents.count] == "Sources"
        else { return nil }
        return package.appendingPathComponent("Sources").appendingPathComponent(components[packageComponents.count + 1]).standardizedFileURL
    }

    /// The folders targets of a package may have, relative to it, by their `path:` or the default
    /// ones; `nil` for a computed path or a manifest that cannot be read. Manifests for one Swift
    /// version (`Package@swift-6.0.swift`) count too.
    static func targetFolders(manifest: URL) -> [String?] {
        let folder = manifest.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [manifest.lastPathComponent]
        return names.filter { $0 == manifest.lastPathComponent || $0.hasPrefix("Package@swift-") && $0.hasSuffix(".swift") }
            .flatMap { declaredFolders(manifest: folder.appendingPathComponent($0)) }
    }

    /// Whether one of `folders` may hold the file at `path`.
    static func contains(_ path: String, in folders: [String?]) -> Bool {
        folders.contains { folder in
            guard let folder else { return true }
            return path.split(separator: "/").starts(with: components(folder))
        }
    }

    /// `./Custom/` and `Custom` are the same folder.
    static func components(_ folder: String) -> [Substring] {
        folder.split(separator: "/").filter { $0 != "." }
    }

    private static func declaredFolders(manifest: URL) -> [String?] {
        final class Visitor: SyntaxVisitor {
            /// Folders of targets, `nil` for one that is computed.
            var folders: [String?] = []
            override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
                guard let name = node.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text,
                    ["target", "executableTarget", "testTarget", "macro", "plugin"].contains(name)
                else { return .visitChildren }
                func text(_ label: String) -> String?? {
                    node.arguments.first { $0.label?.text == label }.map { $0.expression.as(StringLiteralExprSyntax.self)?.representedLiteralValue }
                }
                if let path = text("path") {
                    folders.append(path)
                } else if let target = text("name"), !node.arguments.contains(where: { $0.label?.text == "package" }) {
                    // `.target(name: "Kit")` is also a dependency on that target.
                    folders += target.map { name in ["Sources", "Source", "src", "srcs", "Tests", "Plugins"].map { "\($0)/\(name)" } } ?? [nil]
                }
                return .visitChildren
            }
        }
        guard let source = try? String(contentsOf: manifest, encoding: .utf8) else { return [nil] }
        let visitor = Visitor(viewMode: .sourceAccurate)
        visitor.walk(Parser.parse(source: source))
        return visitor.folders
    }

    /// The nearest `Package.swift` in an ancestor directory of `url`, within `root`.
    public static func manifest(containing url: URL, root: URL) -> URL? {
        let rootPath = root.standardizedFileURL.path
        var directory = url.deletingLastPathComponent().standardizedFileURL
        while directory.path == rootPath || directory.path.hasPrefix(rootPath + "/") {
            let candidate = directory.appendingPathComponent("Package.swift")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            if directory.path == rootPath { break }
            directory = directory.deletingLastPathComponent()
        }
        return nil
    }
}
