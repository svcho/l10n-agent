import Foundation

/// Tells whose bundle and catalogs a source file has. Keeps what it reads from package manifests.
final class ModuleResolver {
    private var targetFolders: [URL: [PackageTarget.Folder]] = [:]  // manifest → folders of its targets

    func module(of file: URL, table: String, project: Project) -> SwiftScanner.Module {
        if isUnderPackage(file, project: project) { return packageModule(of: file, table: table, project: project) }
        let targets = project.xcode.targets
        let compiling = targets.filter { $0.contains(file) }
        // A file of the app that tests compile too is code of the app.
        let owners = compiling.contains { $0.kind != .test } ? compiling.filter { $0.kind != .test } : compiling
        let isAppCode = owners.allSatisfy { $0.kind == .app }

        /// Whose bundles have the catalog. `Bundle.main` is the app's in framework and test code.
        func module(reading catalog: URL) -> SwiftScanner.Module {
            let users = targets.filter { $0.contains(catalog) }
            let isOwn = owners.allSatisfy { $0.contains(catalog) }
            let isApps = users.isEmpty || users.contains { $0.kind == .app }
            return isOwn ? (isApps ? .app : .framework) : (isApps ? .withAppCatalog : .unresolved)
        }
        if let route = project.routedCatalogDirectory(for: file) {
            // Other tables in the folder may belong to other targets.
            let catalog = route.appendingPathComponent("\(table).xcstrings")
            if isAppCode { return .app }
            return isUnderPackage(catalog, project: project) ? .unresolved : module(reading: catalog)
        }
        guard !targets.isEmpty else { return .app }

        // The catalog next to a file may be that of another target.
        let catalogs = project.catalogURLs(forTable: table, file: file)
        if owners.contains(where: { $0.kind == .framework }) {
            return owners.allSatisfy { $0.kind == .framework } && catalogs.allSatisfy { catalog in owners.allSatisfy { $0.contains(catalog) } } ? .framework : .unresolved
        }
        if !isAppCode {
            let modules = Set(catalogs.map(module(reading:)))
            return modules.count == 1 ? modules.first! : .unresolved
        }
        let isForeign = catalogs.contains { catalog in
            let users = targets.filter { $0.contains(catalog) }
            guard !users.isEmpty else { return false }
            if owners.isEmpty { return users.allSatisfy { $0.kind != .app } }
            // A widget that compiles `Shared.swift` too may have a `Localizable` of its own, or none
            // and show the key itself.
            return !owners.allSatisfy { $0.contains(catalog) }
        }
        return isForeign ? .unresolved : .app
    }

    /// A package reads only the catalogs of its target, or the app's by a route.
    private func packageModule(of file: URL, table: String, project: Project) -> SwiftScanner.Module {
        let owner = packageOwner(of: file, project: project)
        if let route = project.routedCatalogDirectory(for: file) {
            let catalog = route.appendingPathComponent("\(table).xcstrings")
            guard isUnderPackage(catalog, project: project) else {
                let users = project.xcode.targets.filter { $0.contains(catalog) }
                return users.isEmpty || users.contains { $0.kind == .app } ? .withAppCatalog : .unresolved
            }
            return owner?.targets.count == 1 && owner == packageOwner(of: catalog, project: project) ? .package : .unresolved
        }
        // Without a route the catalogs are those below `Sources/<Target>`, also when the manifest names
        // no target there. Targets with a folder of their own choice may share it (`path: "Sources/Group/Kit"`).
        guard PackageTarget.directory(for: file, root: project.root) != nil, let owner, owner.targets.count <= 1 else { return .unresolved }
        return project.catalogURLs(forTable: table, file: file).allSatisfy { packageOwner(of: $0, project: project) == owner } ? .package : .unresolved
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
        var folder: [Substring] = []
        /// Several when they share the folder and split it by `sources:`; none when the manifest names none.
        var targets: Set<String?> = []
    }

    /// The targets whose folder in the manifest holds `file`, the deepest one; `nil` when the
    /// manifest computes a folder, which may be this one.
    private func packageOwner(of file: URL, project: Project) -> PackageOwner? {
        guard let manifest = PackageTarget.manifest(containing: file, root: project.root) else { return nil }
        let folders = folders(manifest: manifest)
        guard folders.allSatisfy({ $0.path != nil }) else { return nil }
        let path = String(file.standardizedFileURL.path.dropFirst(manifest.deletingLastPathComponent().path.count + 1))
        let holding = folders.filter { $0.contains(path) }
        guard let deepest = holding.map(\.components).max(by: { $0.count < $1.count }) else { return PackageOwner(manifest: manifest) }
        return PackageOwner(manifest: manifest, folder: deepest, targets: Set(holding.filter { $0.components == deepest }.map(\.target)))
    }

    private func folders(manifest: URL) -> [PackageTarget.Folder] {
        if let known = targetFolders[manifest] { return known }
        let folders = PackageTarget.targetFolders(manifest: manifest)
        targetFolders[manifest] = folders
        return folders
    }
}
