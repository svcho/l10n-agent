import Foundation

/// Settings read from `project.pbxproj` files.
public struct XcodeSettings: Equatable, Sendable {
    public var projectFiles: [URL] = []
    public var knownRegions: [String] = []
    public var developmentRegion: String?
    /// `true` when any project generates String Catalog symbols.
    public var generatesSymbols: Bool { symbolGeneration.values.contains(.enabled) }
    /// Per `.xcodeproj` (keyed by its path): whether symbol generation is on for every
    /// build configuration that sets it. Mixed projects count as disabled for rewrites.
    public var symbolGeneration: [String: SymbolGeneration] = [:]
    /// Per `.xcodeproj`: the build configurations (`Target/Debug`) that set
    /// `STRING_CATALOG_GENERATE_SYMBOLS = NO`. Unit and UI test bundles are ignored.
    public var symbolsDisabledIn: [String: [String]] = [:]
    /// Folders that only unit or UI test targets compile (synchronized folders in the pbxproj).
    /// Their files are skipped like test files, even without `import XCTest`.
    public var testFolders: [URL] = []
    /// What the app, extension and framework targets compile or copy.
    var targets: [Target] = []

    struct Target: Equatable, Sendable {
        enum Kind: Sendable {
            case app
            case appExtension
            /// A framework, library or resource bundle: `Bundle.main` is that of whatever loads it.
            case framework
            case unitTest
            case uiTest

            var hasMainBundle: Bool { self == .app || self == .appExtension }

            init(productType: String) {
                self =
                    productType.contains("unit-test")
                    ? .unitTest
                    : productType.contains("ui-testing")
                        ? .uiTest
                        : productType.contains(".framework") || productType.contains(".library") || productType.hasSuffix(".bundle")
                            ? .framework
                            : productType.contains(".application") ? .app : .appExtension
            }
        }
        var kind: Kind
        /// Files and synchronized folders the target compiles or copies.
        var paths: Set<String>
        /// Files of those folders the target leaves out.
        var excluded: Set<String> = []

        func contains(_ file: URL) -> Bool {
            var url = file.standardizedFileURL
            while url.path.count > 1 {
                if excluded.contains(url.path) { return false }
                if paths.contains(url.path) { return true }
                url.deleteLastPathComponent()
            }
            return false
        }

        /// Adds a file or folder whatever the exceptions of a synchronized folder say.
        mutating func add(_ path: String) {
            paths.insert(path)
            excluded = excluded.filter { $0 != path && !$0.hasPrefix(path + "/") }
        }
    }

    /// The targets whose bundle may be `Bundle.main` in code of `target`; `nil` when it is none of
    /// them (UI tests run in an app of their own). Which app loads a framework or hosts a test is
    /// not read. Without a target: code of a package.
    func hosts(of target: Target?) -> [Target]? {
        switch target?.kind {
        case .app, .appExtension: return target.map { [$0] }
        case .uiTest: return nil
        case .unitTest: return targets.filter { $0.kind == .app }
        case .framework, nil: return targets.filter(\.kind.hasMainBundle)
        }
    }

    /// Lets the targets that compile files through a symlink own the files it leads to, also through
    /// further links. What a target leaves out of a linked folder still counts as its own.
    mutating func follow(symlinks: [(link: String, destination: String)]) {
        for index in targets.indices {
            var known = -1
            while known != targets[index].paths.count {
                known = targets[index].paths.count
                for (link, destination) in symlinks {
                    if targets[index].contains(URL(fileURLWithPath: link)) { targets[index].add(destination) }
                    for path in targets[index].paths where path.hasPrefix(link + "/") { targets[index].add(destination + path.dropFirst(link.count)) }
                }
            }
        }
    }

    public enum SymbolGeneration: String, Equatable, Sendable {
        case enabled
        case disabled
        case mixed
    }

    /// The setting of the project that owns `file`: the `.xcodeproj` whose folder is the
    /// nearest ancestor of the file, or the only project.
    public func symbolGeneration(for file: URL) -> SymbolGeneration {
        owningProject(for: file).flatMap { symbolGeneration[$0.path] } ?? .disabled
    }

    /// The `.xcodeproj` whose folder is the nearest ancestor of `file`, or the only project.
    /// `nil` when several projects sit in the same nearest folder and ownership cannot be told.
    public func owningProject(for file: URL) -> URL? {
        let filePath = file.standardizedFileURL.path
        let owners = projectFiles.filter { filePath.hasPrefix($0.deletingLastPathComponent().path + "/") }
        guard let deepest = owners.map({ $0.deletingLastPathComponent().path.count }).max() else {
            return projectFiles.count == 1 ? projectFiles[0] : nil
        }
        let nearest = owners.filter { $0.deletingLastPathComponent().path.count == deepest }
        return nearest.count == 1 ? nearest[0] : nil
    }

    public static func read(projects: [URL]) -> XcodeSettings { read(projects: projects, root: nil) }

    /// A `project.pbxproj` that links out of `root` is not read.
    static func read(projects: [URL], root: URL?) -> XcodeSettings {
        var settings = XcodeSettings()
        settings.projectFiles = projects
        var regions: [String] = []
        for project in projects {
            guard let text = text(of: project, root: root) else { continue }
            if let match = text.firstMatch(of: /knownRegions\s*=\s*\(([^)]*)\)/) {
                for region in match.1.split(separator: ",") {
                    let cleaned = region.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"")))
                    if !cleaned.isEmpty, !regions.contains(cleaned) { regions.append(cleaned) }
                }
            }
            if settings.developmentRegion == nil, let match = text.firstMatch(of: /developmentRegion\s*=\s*"?([A-Za-z0-9_-]+)"?\s*;/) {
                settings.developmentRegion = String(match.1)
            }
            settings.testFolders += testFolders(pbxproj: text, projectDirectory: project.deletingLastPathComponent())
            settings.targets += targets(pbxproj: text, projectDirectory: project.deletingLastPathComponent())
            let (enabled, disabled) = symbolSettings(pbxproj: text)
            settings.symbolGeneration[project.path] = !enabled.isEmpty ? (!disabled.isEmpty ? .mixed : .enabled) : .disabled
            if !disabled.isEmpty { settings.symbolsDisabledIn[project.path] = disabled }
        }
        settings.knownRegions = regions
        return settings
    }

    static func text(of project: URL, root: URL?) -> String? {
        let file = project.appendingPathComponent("project.pbxproj")
        if let root, (try? PathUtil.resolveInside(file.standardizedFileURL.path, root: root)) == nil { return nil }
        return try? String(contentsOf: file, encoding: .utf8)
    }

    private static func objects(pbxproj text: String) -> [String: [String: Any]]? {
        let plist = try? PropertyListSerialization.propertyList(from: Data(text.utf8), format: nil) as? [String: Any]
        return plist?["objects"] as? [String: [String: Any]]
    }

    /// Resolves file references and groups through parent groups and `sourceTree`.
    private static func pathResolver(_ objects: [String: [String: Any]], projectDirectory: URL) -> (String) -> URL? {
        var parent: [String: String] = [:]
        for (id, object) in objects {
            for child in object["children"] as? [String] ?? [] { parent[child] = id }
        }
        var resolving: Set<String> = []
        func resolve(_ id: String) -> URL? {
            guard let object = objects[id], resolving.insert(id).inserted else { return nil }
            defer { resolving.remove(id) }
            let path = object["path"] as? String
            switch object["sourceTree"] as? String ?? "<group>" {
            case "<absolute>":
                return path.map { URL(fileURLWithPath: $0).standardizedFileURL }
            case "SOURCE_ROOT":
                return (path.map { projectDirectory.appendingPathComponent($0) } ?? projectDirectory).standardizedFileURL
            case "<group>":
                let base = parent[id].flatMap(resolve) ?? projectDirectory
                return (path.map { base.appendingPathComponent($0) } ?? base).standardizedFileURL
            default:
                return nil
            }
        }
        return resolve
    }

    /// The targets of a project. Each has a bundle of its own, but `Bundle.main` is the app's in
    /// framework and test code.
    static func targets(pbxproj text: String, projectDirectory: URL) -> [Target] {
        guard let objects = objects(pbxproj: text) else { return [] }
        let resolve = pathResolver(objects, projectDirectory: projectDirectory)
        let groups = objects.filter { $0.value["isa"] as? String == "PBXFileSystemSynchronizedRootGroup" }
        return objects.compactMap { id, object -> Target? in
            guard object["isa"] as? String == "PBXNativeTarget", let product = object["productType"] as? String else { return nil }
            let phases = (object["buildPhases"] as? [String] ?? []).compactMap { objects[$0] }
            let files = phases.flatMap { $0["files"] as? [String] ?? [] }.compactMap { objects[$0]?["fileRef"] as? String }
                // A variant group (`Localizable.strings`) has files, but no path.
                .flatMap { objects[$0]?["children"] as? [String] ?? [$0] }
            let folders = object["fileSystemSynchronizedGroups"] as? [String] ?? []
            var target = Target(kind: Target.Kind(productType: product), paths: Set(folders.compactMap { resolve($0)?.path }))
            var added = files.compactMap { resolve($0)?.path }
            // Exceptions take files of a folder out of its targets, and add them to any other.
            for (group, value) in groups {
                guard let folder = resolve(group) else { continue }
                for set in (value["exceptions"] as? [String] ?? []).compactMap({ objects[$0] }) where set["target"] as? String == id {
                    let exceptions = (set["membershipExceptions"] as? [String] ?? []).map { folder.appendingPathComponent($0).standardizedFileURL.path }
                    if folders.contains(group) { target.excluded.formUnion(exceptions) } else { added += exceptions }
                }
            }
            for path in added { target.add(path) }
            return target
        }
    }

    /// Synchronized folders (`PBXFileSystemSynchronizedRootGroup`) that belong only to unit
    /// or UI test targets. Paths are resolved through parent groups and `sourceTree`. A folder
    /// is left out when an app target also compiles it, overlaps it, or claims some of its
    /// files through a build-file exception set.
    static func testFolders(pbxproj text: String, projectDirectory: URL) -> [URL] {
        guard let objects = objects(pbxproj: text) else { return [] }
        let resolve = pathResolver(objects, projectDirectory: projectDirectory)
        var testTargets: Set<String> = []
        var testGroups: Set<String> = []
        var appGroups: Set<String> = []
        for (id, object) in objects where object["isa"] as? String == "PBXNativeTarget" {
            let productType = object["productType"] as? String ?? ""
            let isTest = productType.contains("unit-test") || productType.contains("ui-testing")
            if isTest { testTargets.insert(id) }
            for group in object["fileSystemSynchronizedGroups"] as? [String] ?? [] {
                if isTest { testGroups.insert(group) } else { appGroups.insert(group) }
            }
        }
        // Exception sets of a test folder that add files to an app target.
        func sharedWithApp(_ group: String) -> Bool {
            (objects[group]?["exceptions"] as? [String] ?? []).contains { exception in
                guard let target = objects[exception]?["target"] as? String else { return false }
                return !testTargets.contains(target)
            }
        }
        let appFolders = appGroups.compactMap(resolve).map(\.path)
        return testGroups.subtracting(appGroups).sorted().compactMap { id -> URL? in
            guard !sharedWithApp(id), let folder = resolve(id) else { return nil }
            let path = folder.path
            let overlaps = appFolders.contains { app in app == path || app.hasPrefix(path + "/") || path.hasPrefix(app + "/") }
            return overlaps ? nil : folder
        }
    }

    /// Build configurations that set `STRING_CATALOG_GENERATE_SYMBOLS` to YES and to NO,
    /// named `Target/Configuration` (`Project/Configuration` for project-level settings).
    /// Unit and UI test bundles never contain app strings, so their settings are ignored.
    static func symbolSettings(pbxproj text: String) -> (enabled: [String], disabled: [String]) {
        guard let plist = try? PropertyListSerialization.propertyList(from: Data(text.utf8), format: nil) as? [String: Any],
            let objects = plist["objects"] as? [String: [String: Any]]
        else {
            // Not a property list (or a stub): count the settings textually.
            let enabled = text.matches(of: /STRING_CATALOG_GENERATE_SYMBOLS\s*=\s*"?YES"?/).map { _ in "?" }
            let disabled = text.matches(of: /STRING_CATALOG_GENERATE_SYMBOLS\s*=\s*"?NO"?/).map { _ in "?" }
            return (enabled, disabled)
        }
        var owners: [String: (name: String, isTest: Bool)] = [:]  // configuration id → owner
        for object in objects.values {
            guard let isa = object["isa"] as? String, let listID = object["buildConfigurationList"] as? String,
                let list = objects[listID], let configurations = list["buildConfigurations"] as? [String]
            else { continue }
            let owner: (String, Bool)
            switch isa {
            case "PBXNativeTarget", "PBXAggregateTarget", "PBXLegacyTarget":
                let productType = object["productType"] as? String ?? ""
                owner = (object["name"] as? String ?? "target", productType.contains("unit-test") || productType.contains("ui-testing"))
            case "PBXProject":
                owner = ("Project", false)
            default:
                continue
            }
            for configuration in configurations { owners[configuration] = owner }
        }
        var enabled: [String] = []
        var disabled: [String] = []
        for (id, object) in objects where object["isa"] as? String == "XCBuildConfiguration" {
            guard let settings = object["buildSettings"] as? [String: Any],
                let value = settings["STRING_CATALOG_GENERATE_SYMBOLS"] as? String
            else { continue }
            let owner = owners[id] ?? ("?", false)
            if owner.isTest { continue }
            let name = "\(owner.name)/\(object["name"] as? String ?? "?")"
            if value == "YES" { enabled.append(name) } else if value == "NO" { disabled.append(name) }
        }
        return (enabled.sorted(), disabled.sorted())
    }
}

/// A discovered project: config, catalogs, Swift sources and Xcode settings.
public struct Project: Sendable {
    public let root: URL
    public let config: L10nConfig
    public let catalogURLs: [URL]
    public let swiftFiles: [URL]
    public let xcode: XcodeSettings

    static let skippedDirectories: Set<String> = [
        ".git", ".build", ".swiftpm", "DerivedData", "Pods", "Carthage", "node_modules", "build", ".l10n-agent",
    ]

    public static func discover(root: URL) throws -> Project {
        let root = root.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw L10nError.notFound("Project directory not found: \(root.path)")
        }
        let config = try L10nConfig.load(root: root)
        let includeMatchers = config.include.map(Glob.init)
        let resolvedRoot = root.resolvingSymlinksInPath().path
        let excludeMatchers = config.exclude.map(Glob.init)

        var catalogs: [URL] = []
        var swiftFiles: [URL] = []
        var projects: [URL] = []
        var symlinks: [(link: String, destination: String)] = []
        // What the config excludes is not linted, but its targets and links still compile shared files.
        var excludedProjects: [URL] = []
        var excludedFolder: String?

        let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        )
        while let url = enumerator?.nextObject() as? URL {
            let name = url.lastPathComponent
            let relative = PathUtil.relative(url, to: root)
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let isDir = values?.isDirectory ?? false
            if let folder = excludedFolder, !url.path.hasPrefix(folder) { excludedFolder = nil }
            if values?.isSymbolicLink == true {
                let destination = url.resolvingSymlinksInPath().path
                if destination.hasPrefix(resolvedRoot + "/") {
                    symlinks.append((url.standardizedFileURL.path, root.path + destination.dropFirst(resolvedRoot.count)))
                }
            }
            if isDir {
                if url.pathExtension == "xcodeproj" {
                    if excludedFolder == nil { projects.append(url.standardizedFileURL) } else { excludedProjects.append(url.standardizedFileURL) }
                    enumerator?.skipDescendants()
                } else if skippedDirectories.contains(name) || name.hasPrefix(".")
                    || ["xcassets", "xcworkspace", "lproj"].contains(url.pathExtension)
                {
                    enumerator?.skipDescendants()
                } else if excludedFolder == nil, excludeMatchers.contains(where: { $0.matches(relative) || $0.matches(relative + "/") }) {
                    excludedFolder = url.path + "/"
                }
                continue
            }
            if excludedFolder != nil { continue }
            if excludeMatchers.contains(where: { $0.matches(relative) }) { continue }
            if !includeMatchers.isEmpty, !includeMatchers.contains(where: { $0.matches(relative) }) { continue }
            // Symlinked files must resolve inside the project; nothing outside it is read.
            guard ["swift", "xcstrings"].contains(url.pathExtension),
                url.resolvingSymlinksInPath().path.hasPrefix(resolvedRoot + "/")
            else { continue }
            switch url.pathExtension {
            case "xcstrings": catalogs.append(url.standardizedFileURL)
            case "swift":
                // Package manifests are build configuration, not app code.
                if name == "Package.swift" || (name.hasPrefix("Package@swift-") && name.hasSuffix(".swift")) { continue }
                swiftFiles.append(url.standardizedFileURL)
            default: break
            }
        }

        let sortByPath: (URL, URL) -> Bool = { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        var xcode = XcodeSettings.read(projects: projects.sorted(by: sortByPath), root: root)
        xcode.targets += XcodeSettings.read(projects: excludedProjects.sorted(by: sortByPath), root: root).targets
        xcode.follow(symlinks: symlinks)
        return Project(
            root: root,
            config: config,
            catalogURLs: catalogs.sorted(by: sortByPath),
            swiftFiles: swiftFiles.sorted(by: sortByPath),
            xcode: xcode
        )
    }

    /// Every Swift file under the root that may compile into the project: `include`/`exclude`
    /// are ignored and `build` and hidden folders are searched, since code there can use a key
    /// even though it is not linted. Only package-manager and tool folders are left out.
    /// `nil` when a folder cannot be read.
    func allSwiftFiles() -> [URL]? { allFiles(withExtension: "swift") }

    /// All files of a kind, by the same rules: `exclude` keeps a catalog from lint, not from the build.
    func allFiles(withExtension pathExtension: String) -> [URL]? {
        let skipped = Self.skippedDirectories.subtracting(["build"])
        let resolvedRoot = root.resolvingSymlinksInPath().path
        var files: [URL] = []
        var complete = true
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: []) { _, _ in
            complete = false
            return false
        }
        guard let enumerator else { return nil }
        while let url = enumerator.nextObject() as? URL {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                if skipped.contains(url.lastPathComponent) { enumerator.skipDescendants() }
            } else if url.pathExtension == pathExtension, url.resolvingSymlinksInPath().path.hasPrefix(resolvedRoot + "/") {
                files.append(url.standardizedFileURL)
            }
        }
        return complete ? files : nil
    }

    /// Those of `catalogs` that `include` and `exclude` hide.
    func hidden(_ catalogs: [URL]) -> [URL] {
        let visible = Set(catalogURLs.map(\.standardizedFileURL.path))
        return catalogs.filter { !visible.contains($0.standardizedFileURL.path) }
    }

    /// Files of test-only folders from the pbxproj; scanned like test files (never).
    public func isTestSource(_ file: URL) -> Bool {
        let path = file.standardizedFileURL.path
        return xcode.testFolders.contains { path.hasPrefix($0.path + "/") }
    }

    public var sourceLanguage: String {
        if let configured = config.sourceLanguage { return configured }
        if let firstCatalog = catalogURLs.first, let catalog = try? StringCatalog.load(firstCatalog) {
            return catalog.sourceLanguage
        }
        return xcode.developmentRegion ?? "en"
    }

    /// Locales that must be translated: config, then Xcode `knownRegions`, then catalog contents.
    /// A locale the config lists twice counts once (first occurrence keeps its place).
    public func targetLocales(catalogs: [StringCatalog]) -> [String] {
        let source = sourceLanguage
        if let configured = config.locales {
            var seen: Set<String> = []
            return configured.filter { $0 != source && seen.insert($0).inserted }
        }
        let regions = xcode.knownRegions.filter { $0 != "Base" && $0 != source }
        if !regions.isEmpty { return regions }
        var found = Set<String>()
        for catalog in catalogs { found.formUnion(catalog.locales) }
        found.remove(source)
        return found.sorted()
    }

    /// Whether any code in the project may use generated symbols (used for symbol
    /// collision checks and reporting).
    public var usesSymbols: Bool {
        switch config.codeStyle {
        case .symbols: return true
        case .literal: return false
        case .auto: return xcode.generatesSymbols
        }
    }

    /// Whether rewrites in `file` may reference generated symbols. With `codeStyle: auto`
    /// this requires the owning Xcode project to enable symbol generation in every
    /// configuration; Swift package targets use literals.
    public func usesSymbols(for file: URL) -> Bool {
        switch config.codeStyle {
        case .symbols: return true
        case .literal: return false
        case .auto:
            if PackageTarget.directory(for: file, root: root) != nil { return false }
            return xcode.symbolGeneration(for: file) == .enabled
        }
    }

    /// Code style summary for a set of files: `symbols`, `literal` or `mixed`.
    public func codeStyleSummary(files: [URL]) -> String {
        let styles = Set(files.map { usesSymbols(for: $0) })
        if styles.isEmpty { return usesSymbols ? CodeStyle.symbols.rawValue : CodeStyle.literal.rawValue }
        if styles.count > 1 { return "mixed" }
        return styles.first! ? CodeStyle.symbols.rawValue : CodeStyle.literal.rawValue
    }

    public func loadCatalogs() throws -> [StringCatalog] {
        let fallback = config.sourceLanguage ?? xcode.developmentRegion ?? "en"
        return try catalogURLs.map { try StringCatalog.load($0, fallbackSourceLanguage: fallback) }
    }

    /// The catalog new keys for `file` go into: the configured catalog, else the
    /// nearest `Localizable.xcstrings` in an ancestor directory, else the only catalog.
    public func defaultCatalogURL(for file: URL?) -> URL? {
        if let configured = config.catalog {
            return root.appendingPathComponent(configured).standardizedFileURL
        }
        let localizable = catalogURLs.filter { $0.lastPathComponent == "Localizable.xcstrings" }
        if let file {
            let filePath = file.standardizedFileURL.path
            let candidates = localizable.filter { filePath.hasPrefix($0.deletingLastPathComponent().path + "/") }
            if let nearest = candidates.max(by: { $0.path.count < $1.path.count }) { return nearest }
        }
        if localizable.count == 1 { return localizable[0] }
        if catalogURLs.count == 1 { return catalogURLs[0] }
        return localizable.first
    }

    /// Catalogs a source file can see for a table. Package targets only see their own
    /// catalogs; app files see the nearest catalog in an ancestor directory. When that is
    /// ambiguous (several candidates, none an ancestor), all candidates are returned.
    public func catalogURLs(forTable table: String, file: URL) -> [URL] {
        let candidates = catalogURLs.filter { $0.deletingPathExtension().lastPathComponent == table }
        if let routed = routedCatalogDirectory(for: file) {
            return candidates.filter { $0.deletingLastPathComponent().standardizedFileURL.path == routed.path }
        }
        if let target = PackageTarget.directory(for: file, root: root) {
            return candidates.filter { $0.path.hasPrefix(target.path + "/") }
        }
        let appCandidates = candidates.filter { PackageTarget.directory(for: $0, root: root) == nil }
        let filePath = file.standardizedFileURL.path
        if let nearest = appCandidates.filter({ filePath.hasPrefix($0.deletingLastPathComponent().path + "/") })
            .max(by: { $0.path.count < $1.path.count })
        {
            return [nearest]
        }
        // Catalogs in sibling folders (App/Resources next to App/Sources): use the ones of
        // the Xcode project that owns the file before treating the lookup as ambiguous.
        // A file owned by a project only sees that project's catalogs.
        let ownerFolders = xcode.projectFiles.map { $0.deletingLastPathComponent().path + "/" }
        if let owner = ownerFolders.filter({ filePath.hasPrefix($0) }).max(by: { $0.count < $1.count }) {
            // Several targets can share one project folder (FeatureA/Sources + FeatureA/Resources):
            // keep the catalogs whose folder shares the longest path prefix with the file.
            let owned = appCandidates.filter { $0.path.hasPrefix(owner) }
            let fileComponents = file.standardizedFileURL.deletingLastPathComponent().pathComponents
            let fileNames = Set(fileComponents).subtracting(Self.genericFolderNames)
            // Rank by shared path prefix, then by matching folder names
            // (Sources/FeatureA ↔ Resources/FeatureA). Remaining ties stay ambiguous.
            let scored = owned.map { catalog -> (URL, Int, Int) in
                let components = catalog.deletingLastPathComponent().pathComponents
                let prefix = zip(components, fileComponents).prefix { $0 == $1 }.count
                let overlap = Set(components.dropFirst(prefix)).intersection(fileNames).count
                return (catalog, prefix, overlap)
            }
            guard let best = scored.map({ ($0.1, $0.2) }).max(by: { $0 < $1 }) else { return [] }
            return scored.filter { ($0.1, $0.2) == best }.map(\.0)
        }
        return appCandidates
    }

    /// The catalogs a file may read a table from at runtime: also those its other targets bundle,
    /// when an app shares it with a widget, and those of the apps that load a framework or host a
    /// test, whose main bundle such code reads by default. A route adds to these: it tells which
    /// catalog lint and rewrites use, not that the others are unused. `hidden` are catalogs the
    /// config leaves out, which targets bundle all the same.
    func servingCatalogURLs(forTable table: String, file: URL, hidden: [URL] = []) -> [URL] {
        let found = catalogURLs(forTable: table, file: file)
        let others = (catalogURLs + hidden).filter { $0.deletingPathExtension().lastPathComponent == table && !found.contains($0) }
        guard !others.isEmpty else { return found }
        let compiling = xcode.targets.filter { $0.contains(file) }
        let readable = compiling + compiling.filter { !$0.kind.hasMainBundle }.flatMap { xcode.hosts(of: $0) ?? [] }
        return found + others.filter { catalog in readable.contains { $0.contains(catalog) } }
    }

    static let genericFolderNames: Set<String> = [
        "Sources", "Source", "Resources", "Resource", "src", "res", "Shared", "Localization", "Localizations", "Supporting Files",
    ]

    /// The catalog folder an explicit `catalogRoutes` entry assigns to `file`, if any.
    public func routedCatalogDirectory(for file: URL) -> URL? {
        let relative = relativePath(file)
        guard let route = config.catalogRoutes.first(where: { Glob($0.files).matches(relative) }) else { return nil }
        return root.appendingPathComponent(route.catalog).deletingLastPathComponent().standardizedFileURL
    }

    public func relativePath(_ url: URL) -> String {
        PathUtil.relative(url, to: root)
    }
}

/// Minimal glob: `**` matches across directories, `*` within a path component, `?` one character.
public struct Glob: Sendable {
    private let regex: NSRegularExpression

    public init(_ pattern: String) {
        var expression = "^"
        var index = pattern.startIndex
        while index < pattern.endIndex {
            let character = pattern[index]
            if character == "*" {
                let next = pattern.index(after: index)
                if next < pattern.endIndex, pattern[next] == "*" {
                    let afterStars = pattern.index(after: next)
                    if afterStars < pattern.endIndex, pattern[afterStars] == "/" {
                        expression += "(?:.*/)?"
                        index = pattern.index(after: afterStars)
                    } else {
                        expression += ".*"
                        index = afterStars
                    }
                    continue
                }
                expression += "[^/]*"
            } else if character == "?" {
                expression += "[^/]"
            } else {
                expression += NSRegularExpression.escapedPattern(for: String(character))
            }
            index = pattern.index(after: index)
        }
        expression += "$"
        regex = try! NSRegularExpression(pattern: expression)
    }

    public func matches(_ path: String) -> Bool {
        regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
    }
}
