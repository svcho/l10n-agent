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

    /// A folder a target of a package may have, relative to it.
    struct Folder: Hashable {
        /// `nil` when the manifest computes it.
        var target: String?
        var path: String?

        /// `./Custom/` and `Custom` are the same folder.
        var components: [Substring] { (path ?? "").split(separator: "/").filter { $0 != "." } }
        func contains(_ file: String) -> Bool { file.split(separator: "/").starts(with: components) }
    }

    /// The folders targets may have by their `path:`, or the default ones; one without a path for
    /// a computed path or a manifest that cannot be read. Manifests for one Swift version
    /// (`Package@swift-6.0.swift`) count too, each on its own. One that links out of `root` is not read.
    static func targetFolders(manifest: URL, root: URL) -> [[Folder]] {
        let folder = manifest.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [manifest.lastPathComponent]
        return names.filter { $0 == manifest.lastPathComponent || $0.hasPrefix("Package@swift-") && $0.hasSuffix(".swift") }
            .map { name in
                let path = folder.appendingPathComponent(name).standardizedFileURL.path
                return (try? PathUtil.resolveInside(path, root: root)).map(declaredFolders) ?? [Folder()]
            }
    }

    /// Whether one of `folders` may hold the file at `path`.
    static func contains(_ path: String, in folders: [Folder]) -> Bool {
        folders.contains { $0.path == nil || $0.contains(path) }
    }

    private static func declaredFolders(manifest: URL) -> [Folder] {
        final class Visitor: SyntaxVisitor {
            var folders: [Folder] = []
            override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
                guard let kind = node.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text,
                    ["target", "executableTarget", "testTarget", "macro", "plugin"].contains(kind)
                else { return .visitChildren }
                func text(_ label: String) -> String?? {
                    node.arguments.first { $0.label?.text == label }.map { $0.expression.as(StringLiteralExprSyntax.self)?.representedLiteralValue }
                }
                let name = text("name") ?? nil
                if let path = text("path") {
                    folders.append(Folder(target: name, path: path))
                } else if text("name") != nil, !node.arguments.contains(where: { $0.label?.text == "package" }) {
                    // `.target(name: "Kit")` is also a dependency on that target.
                    folders += name.map { name in ["Sources", "Source", "src", "srcs", "Tests", "Plugins"].map { Folder(target: name, path: "\($0)/\(name)") } } ?? [Folder()]
                }
                return .visitChildren
            }
        }
        guard let source = try? String(contentsOf: manifest, encoding: .utf8) else { return [Folder()] }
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
