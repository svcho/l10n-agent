import Foundation

/// Tells whose bundle and catalogs a source file has. Keeps what it reads from package manifests.
final class ModuleResolver {
    private var targetFolders: [URL: [String?]] = [:]  // manifest → folders of its targets

    func module(of file: URL, table: String, project: Project) -> SwiftScanner.Module {
        let isPackage = isUnderPackage(file, project: project)
        let owners = isPackage ? [] : project.xcode.targets.filter { $0.contains(file) }
        let isFramework = owners.contains(where: \.isFramework)
        if let route = project.routedCatalogDirectory(for: file) {
            guard isPackage || isFramework else { return .app }
            // Other tables in the folder may belong to other targets.
            let catalog = route.appendingPathComponent("\(table).xcstrings")
            if isUnderPackage(catalog, project: project) {
                guard isPackage, let owner = packageTarget(of: file, project: project), !owner.hasComputedFolders else { return .unresolved }
                return packageTarget(of: catalog, project: project) == owner ? .package : .unresolved
            }
            let users = project.xcode.targets.filter { $0.contains(catalog) }
            if !users.contains(where: \.isFramework) { return .withAppCatalog }
            return isFramework && owners.allSatisfy { $0.contains(catalog) } ? .framework : .unresolved
        }
        // A package sees only the catalogs of its target, which a target with a folder of its own choice hides.
        if isPackage {
            guard PackageTarget.directory(for: file, root: project.root) != nil else { return .unresolved }
            // `path: "Sources/Group/Kit"`: several targets may share the folder below `Sources`.
            let owner = packageTarget(of: file, project: project)
            return project.catalogURLs(forTable: table, file: file).allSatisfy { packageTarget(of: $0, project: project) == owner } ? .package : .unresolved
        }
        guard !project.xcode.targets.isEmpty else { return .app }

        // The catalog next to a file may be that of another target.
        let catalogs = project.catalogURLs(forTable: table, file: file)
        if isFramework {
            return owners.allSatisfy(\.isFramework) && catalogs.allSatisfy { catalog in owners.allSatisfy { $0.contains(catalog) } } ? .framework : .unresolved
        }
        let isForeign = catalogs.contains { catalog in
            let users = project.xcode.targets.filter { $0.contains(catalog) }
            guard !users.isEmpty else { return false }
            if owners.isEmpty { return users.allSatisfy(\.isFramework) }
            // A widget that compiles `Shared.swift` too may have a `Localizable` of its own, or none
            // and show the key itself.
            return !owners.allSatisfy { $0.contains(catalog) }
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
        return PackageTarget.contains(String(path.dropFirst(package.count)), in: folders(manifest: manifest))
    }

    private struct PackageOwner: Equatable {
        var manifest: URL
        var folder: [Substring]
        /// Whether the manifest computes the folder of some target, which may be this one.
        var hasComputedFolders: Bool
    }

    /// The target of a Swift package whose folder in the manifest holds `file`.
    private func packageTarget(of file: URL, project: Project) -> PackageOwner? {
        guard let manifest = PackageTarget.manifest(containing: file, root: project.root) else { return nil }
        let path = String(file.standardizedFileURL.path.dropFirst(manifest.deletingLastPathComponent().path.count + 1))
        let folders = folders(manifest: manifest)
        let known = folders.compactMap { $0 }.filter { PackageTarget.contains(path, in: [$0]) }.map(PackageTarget.components)
        return known.max { $0.count < $1.count }.map { PackageOwner(manifest: manifest, folder: $0, hasComputedFolders: folders.contains(nil)) }
    }

    private func folders(manifest: URL) -> [String?] {
        if let known = targetFolders[manifest] { return known }
        let folders = PackageTarget.targetFolders(manifest: manifest)
        targetFolders[manifest] = folders
        return folders
    }
}
