import Foundation

/// Tells whose bundle and catalogs a source file has. Keeps what it reads from package manifests.
final class ModuleResolver {
    private var targetFolders: [String: [String?]] = [:]  // manifest folder → folders of its targets

    func module(of file: URL, project: Project) -> SwiftScanner.Module {
        let isPackage = isUnderPackage(file, project: project)
        let owners = isPackage ? [] : project.xcode.targets.filter { $0.contains(file) }
        let isFramework = owners.contains(where: \.isFramework)
        if let route = project.routedCatalogDirectory(for: file) {
            guard isPackage || isFramework else { return .app }
            let catalogs = project.catalogURLs.filter { $0.deletingLastPathComponent().standardizedFileURL.path == route.path }
            return catalogs.contains { catalog in
                isUnderPackage(catalog, project: project) || project.xcode.targets.contains { $0.isFramework && $0.contains(catalog) }
            } ? (isPackage ? .package : .framework) : .withAppCatalog
        }
        // A package sees only the catalogs of its target, which a target with a folder of its own choice hides.
        if isPackage { return PackageTarget.directory(for: file, root: project.root) == nil ? .unresolved : .package }
        guard !project.xcode.targets.isEmpty else { return .app }

        // The catalogs next to a file may be those of another target.
        let catalogs = Set(project.catalogURLs.map { $0.deletingPathExtension().lastPathComponent }).flatMap { project.catalogURLs(forTable: $0, file: file) }
        if isFramework {
            return owners.allSatisfy(\.isFramework) && catalogs.allSatisfy { catalog in owners.allSatisfy { $0.contains(catalog) } } ? .framework : .unresolved
        }
        let isForeign = catalogs.contains { catalog in
            let users = project.xcode.targets.filter { $0.contains(catalog) }
            return !users.isEmpty && users.allSatisfy(\.isFramework)
        }
        return isForeign ? .unresolved : .app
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
