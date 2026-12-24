import Foundation

/// Tells whose bundle and catalogs a source file has. Keeps what it reads from package manifests.
final class ModuleResolver {
    private var targetFolders: [URL: [[PackageTarget.Folder]]] = [:]  // manifest → folders of its targets, for each Swift version
    /// Every catalog of the project, those `include` and `exclude` hide too; `nil` when a folder cannot be read.
    private var allCatalogs: [URL]??

    func module(of file: URL, table: String, project: Project) -> SwiftScanner.Module {
        // Every target that compiles the file must read the same catalog, tests too.
        let targets = project.xcode.targets
        let owners = targets.filter { $0.contains(file) }
        if mayReadHiddenCatalog(file, table: table, isOwned: !owners.isEmpty, project: project) { return .unresolved }
        if isUnderPackage(file, project: project) {
            return owners.isEmpty ? packageModule(of: file, table: table, project: project) : .unresolved
        }
        let isAppCode = owners.allSatisfy(\.kind.hasMainBundle)

        /// Whose bundles have the catalog.
        func module(reading catalog: URL) -> SwiftScanner.Module {
            let users = targets.filter { $0.contains(catalog) }
            if owners.isEmpty { return users.isEmpty || users.contains(where: \.kind.hasMainBundle) ? .app : .unresolved }
            // No target has a catalog of the table: the project does not tell.
            if isAppCode, users.isEmpty, !hasOther(of: catalog, in: project, where: { other in owners.contains { $0.contains(other) } }) {
                return .app
            }
            let isMain = owners.allSatisfy { isInMainBundle(catalog, of: $0, project: project) }
            // A widget that compiles `Shared.swift` too may have a `Localizable` of its own, or none
            // and show the key itself.
            return owners.allSatisfy { bundles(catalog, in: $0, project: project) } ? (isMain ? .app : .framework) : (isMain ? .withAppCatalog : .unresolved)
        }
        if let route = project.routedCatalogDirectory(for: file) {
            // Other tables in the folder may belong to other targets, and a widget that compiles
            // the file too reads its own whatever the route says.
            let catalog = route.appendingPathComponent("\(table).xcstrings")
            return isUnderPackage(catalog, project: project) ? .unresolved : module(reading: catalog)
        }
        // The catalog next to a file may be that of another target.
        let catalogs = project.catalogURLs(forTable: table, file: file)
        // One the file does not see (`../Resources` of its project) may be the one its targets bundle.
        if catalogs.isEmpty {
            let readable = owners + owners.filter { !$0.kind.hasMainBundle }.flatMap { project.xcode.hosts(of: $0) ?? [] }
            if hasCatalog(table, in: project, where: { catalog in owners.isEmpty || readable.contains { $0.contains(catalog) } }) { return .unresolved }
        }
        guard !targets.isEmpty else { return .app }
        if catalogs.isEmpty { return isAppCode ? .app : owners.allSatisfy { $0.kind == .framework } ? .framework : .unresolved }
        let modules = Set(catalogs.map(module(reading:)))
        return modules.count == 1 ? modules.first! : .unresolved
    }

    /// Whether `Bundle.main` surely has the catalog in code of a target, or of a package (`nil`):
    /// all apps that may run it bundle the catalog, or no Xcode project tells.
    private func isInMainBundle(_ catalog: URL, of target: XcodeSettings.Target?, project: Project) -> Bool {
        guard let hosts = project.xcode.hosts(of: target) else { return false }
        return hosts.isEmpty ? project.xcode.targets.isEmpty : hosts.allSatisfy { bundles(catalog, in: $0, project: project) }
    }

    /// Whether the catalog is the only one of its table a target bundles. Several, one for each
    /// platform, leave open which one a build reads.
    private func bundles(_ catalog: URL, in target: XcodeSettings.Target, project: Project) -> Bool {
        target.contains(catalog) && !hasOther(of: catalog, in: project) { target.contains($0) }
    }

    /// Whether another catalog of the same table may match.
    private func hasOther(of catalog: URL, in project: Project, where matches: (URL) -> Bool) -> Bool {
        guard let known = everyCatalog(of: project) else { return true }
        return known.contains { $0.lastPathComponent == catalog.lastPathComponent && $0.path != catalog.standardizedFileURL.path && matches($0) }
    }

    /// Whether a catalog of `table` may match, those `include` and `exclude` hide too.
    private func hasCatalog(_ table: String, in project: Project, where matches: (URL) -> Bool) -> Bool {
        guard let known = everyCatalog(of: project) else { return true }
        return known.contains { $0.deletingPathExtension().lastPathComponent == table && matches($0) }
    }

    private func everyCatalog(of project: Project) -> [URL]? {
        let known = allCatalogs ?? project.allFiles(withExtension: "xcstrings")
        allCatalogs = .some(known)
        return known
    }

    /// Whether a file may read a catalog that `include` or `exclude` hides: it sees no other of the
    /// table, or no Xcode target tells and no visible one is as near.
    private func mayReadHiddenCatalog(_ file: URL, table: String, isOwned: Bool, project: Project) -> Bool {
        let visible = project.catalogURLs(forTable: table, file: file)
        let route = project.routedCatalogDirectory(for: file)
        guard visible.isEmpty || route == nil && !isOwned else { return false }
        guard let known = everyCatalog(of: project) else { return true }
        func depth(_ catalog: URL) -> Int? {
            let folder = catalog.deletingLastPathComponent().standardizedFileURL.path + "/"
            return file.standardizedFileURL.path.hasPrefix(folder) ? folder.count : nil
        }
        let nearest = visible.compactMap(depth).max()
        return project.hidden(known.filter { $0.deletingPathExtension().lastPathComponent == table }).contains { catalog in
            if let route { return catalog.deletingLastPathComponent().path == route.path }
            return nearest.map { depth(catalog) ?? 0 > $0 } ?? true
        }
    }

    /// A package reads only the catalogs of its target, or the app's by a route.
    private func packageModule(of file: URL, table: String, project: Project) -> SwiftScanner.Module {
        let owner = packageOwner(of: file, project: project)
        if let route = project.routedCatalogDirectory(for: file) {
            let catalog = route.appendingPathComponent("\(table).xcstrings")
            guard isUnderPackage(catalog, project: project) else {
                return isInMainBundle(catalog, of: nil, project: project) ? .withAppCatalog : .unresolved
            }
            return owner?.targets.count == 1 && isOnlyCatalog(catalog, of: owner, project: project) ? .package : .unresolved
        }
        // Without a route the catalogs are those below `Sources/<Target>`, also when the manifest names
        // no target there. Targets with a folder of their own choice may share it (`path: "Sources/Group/Kit"`).
        guard PackageTarget.directory(for: file, root: project.root) != nil, let owner, owner.targets.count <= 1 else { return .unresolved }
        let catalogs = project.catalogURLs(forTable: table, file: file)
        // `path: "Sources"` holds `Sources/Feature` and `Sources/Resources`.
        if catalogs.isEmpty, hasCatalog(table, in: project, where: { mayOwn($0, owner, project: project) }) { return .unresolved }
        return catalogs.allSatisfy { isOnlyCatalog($0, of: owner, project: project) } ? .package : .unresolved
    }

    /// Whether the catalog is the only one of its table in the folder of a package target. Which of
    /// several the target leaves out by `exclude:` or `resources:` is not read.
    private func isOnlyCatalog(_ catalog: URL, of owner: PackageOwner?, project: Project) -> Bool {
        packageOwner(of: catalog, project: project) == owner
            && !hasOther(of: catalog, in: project) { other in owner.map { mayOwn(other, $0, project: project) } ?? true }
    }

    /// Whether targets of `owner` may bundle a catalog, also one in the folder of a target inside theirs.
    private func mayOwn(_ catalog: URL, _ owner: PackageOwner, project: Project) -> Bool {
        guard PackageTarget.manifest(containing: catalog, root: project.root) == owner.manifest else { return false }
        if owner.targets.isEmpty { return packageOwner(of: catalog, project: project).map { $0 == owner } ?? true }
        let path = String(catalog.standardizedFileURL.path.dropFirst(owner.manifest.deletingLastPathComponent().path.count + 1))
        return folders(manifest: owner.manifest, root: project.root).joined().contains { $0.path == nil || $0.contains(path) && $0.target.map(owner.targets.contains) ?? true }
    }

    /// Whether `file` may be code of a Swift package, wherever the manifest puts its targets
    /// (`path: "Kit"`): it is below a `Package.swift`. When an Xcode project may own it too, only
    /// the folders of the manifest's targets count.
    func isUnderPackage(_ file: URL, project: Project) -> Bool {
        guard let manifest = PackageTarget.manifest(containing: file, root: project.root) else { return false }
        let package = manifest.deletingLastPathComponent().path + "/"
        let path = file.standardizedFileURL.path
        let isInXcodeFolder = project.xcode.projectFiles.contains {
            let folder = $0.deletingLastPathComponent().standardizedFileURL.path + "/"
            return folder.hasPrefix(package) && path.hasPrefix(folder)
        }
        guard isInXcodeFolder else { return true }
        return PackageTarget.contains(String(path.dropFirst(package.count)), in: folders(manifest: manifest, root: project.root).flatMap(\.self))
    }

    private struct PackageOwner: Equatable {
        var manifest: URL
        var folder: [Substring] = []
        /// Several when their folders overlap and they split them by `sources:`, `resources:` or
        /// `exclude:`; none when the manifest names none.
        var targets: Set<String> = []
    }

    /// The targets whose folder in the manifest holds `file`; `nil` when the manifest computes a
    /// name or folder, which may be this one, or those for other Swift versions tell another.
    private func packageOwner(of file: URL, project: Project) -> PackageOwner? {
        guard let manifest = PackageTarget.manifest(containing: file, root: project.root) else { return nil }
        let folders = folders(manifest: manifest, root: project.root)
        guard folders.joined().allSatisfy({ $0.path != nil && $0.target != nil }) else { return nil }
        let path = String(file.standardizedFileURL.path.dropFirst(manifest.deletingLastPathComponent().path.count + 1))
        let owners = folders.map { folders in
            let holding = folders.filter { $0.contains(path) }
            guard let deepest = holding.map(\.components).max(by: { $0.count < $1.count }) else { return PackageOwner(manifest: manifest) }
            return PackageOwner(manifest: manifest, folder: deepest, targets: Set(holding.compactMap(\.target)))
        }
        return owners.allSatisfy { $0 == owners.first } ? owners.first : nil
    }

    private func folders(manifest: URL, root: URL) -> [[PackageTarget.Folder]] {
        if let known = targetFolders[manifest] { return known }
        let folders = PackageTarget.targetFolders(manifest: manifest, root: root)
        targetFolders[manifest] = folders
        return folders
    }
}
