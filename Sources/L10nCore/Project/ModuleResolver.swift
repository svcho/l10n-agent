import Foundation

/// Tells whose bundle and catalogs a source file has. Keeps what it reads from package manifests.
final class ModuleResolver {
    private var targetFolders: [String: [String?]] = [:]  // manifest folder → folders of its targets

    func module(of file: URL, project: Project) -> SwiftScanner.Module {
        guard hasOwnBundle(file, project: project) else { return .app }
        if let route = project.routedCatalogDirectory(for: file) {
            let catalogs = project.catalogURLs.filter { $0.deletingLastPathComponent().standardizedFileURL.path == route.path }
            return catalogs.contains { hasOwnBundle($0, project: project) } ? .package : .packageWithAppCatalog
        }
        // A package sees only the catalogs of its target, which a target with a folder of its own choice hides.
        return isUnderPackage(file, project: project) && PackageTarget.directory(for: file, root: project.root) == nil ? .unresolvedPackage : .package
    }

    private func hasOwnBundle(_ file: URL, project: Project) -> Bool {
        isUnderPackage(file, project: project) || isInFramework(file, project: project)
    }

    private func isInFramework(_ file: URL, project: Project) -> Bool {
        guard !project.xcode.frameworkPaths.isEmpty else { return false }
        var path = file.standardizedFileURL
        while path.path.count > 1 {
            if project.xcode.frameworkPaths.contains(path.path) { return true }
            path.deleteLastPathComponent()
        }
        return false
    }

    /// Whether `file` may be code of a Swift package, wherever the manifest puts its targets
    /// (`path: "Kit"`): it is below a `Package.swift`. When an Xcode project may own it too, only
    /// the folders of the manifest's targets count.
    private func isUnderPackage(_ file: URL, project: Project) -> Bool {
        guard let manifest = PackageTarget.manifest(containing: file, root: project.root) else { return false }
        let package = manifest.deletingLastPathComponent().path + "/"
        let path = file.standardizedFileURL.path
        let isInXcodeFolder = project.xcode.projectFiles.contains {
            let folder = $0.deletingLastPathComponent().standardizedFileURL.path + "/"
            return folder.hasPrefix(package) && path.hasPrefix(folder)
        }
        guard isInXcodeFolder else { return true }
        let folders = targetFolders[package] ?? PackageTarget.targetFolders(manifest: manifest)
        targetFolders[package] = folders
        return PackageTarget.contains(String(path.dropFirst(package.count)), in: folders)
    }
}
