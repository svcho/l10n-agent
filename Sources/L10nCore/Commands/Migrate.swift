import Foundation

/// One String Catalog produced (or extended) from legacy `.lproj` tables.
public struct MigratedTable: Codable, Equatable, Sendable {
    /// Catalog path relative to the project root.
    public var catalog: String
    /// The `.strings` / `.stringsdict` files it was built from.
    public var sources: [String]
    public var keys: Int
    public var locales: [String]
    /// `true` when the catalog did not exist before.
    public var created: Bool
    /// Values that already existed in the catalog with different text; the catalog's value is kept.
    public var conflicts: [String]
}

public struct MigrateResult: Codable, Equatable, Sendable {
    public var applied: Bool
    public var tables: [MigratedTable]
    /// File → why it was left alone on purpose (storyboard strings, a Base duplicate).
    public var skipped: [String: String]
    /// File → why its table could not be migrated (a parse error). Nothing of that table is written.
    public var failed: [String: String]
    /// Legacy files deleted with `removeLegacy`. Files with conflicting values are kept.
    public var removed: [String]
    public var notes: [String]
}

/// Converts legacy `<locale>.lproj/<Table>.strings` and `.stringsdict` files into
/// `<Table>.xcstrings` next to the `.lproj` folders, the way Xcode's "Migrate to String
/// Catalog" does, but headless. Every value is kept, existing translations become
/// `translated`, plural `.stringsdict` rules become variations or substitutions, and each
/// file's parse is cross-checked against `PropertyListSerialization`.
public enum MigrateCommand {
    public static func run(project: Project, apply: Bool, removeLegacy: Bool = false) throws -> MigrateResult {
        // Reads, writes and deletes happen under one lock, like every other mutating command.
        guard apply else { return try perform(project: project, apply: false, removeLegacy: false) }
        return try ProjectLock.withLock(root: project.root) {
            try perform(project: project, apply: true, removeLegacy: removeLegacy)
        }
    }

    private static func perform(project: Project, apply: Bool, removeLegacy: Bool) throws -> MigrateResult {
        var result = MigrateResult(applied: apply, tables: [], skipped: [:], failed: [:], removed: [], notes: [])
        let source = project.sourceLanguage
        let groups = discoverTables(project: project)
        guard !groups.isEmpty else {
            result.notes.append("No .lproj/*.strings or *.stringsdict files found.")
            return result
        }

        var catalogs: [String: StringCatalog] = [:]
        var fingerprints = try FingerprintStore.load(root: project.root)
        let codeSites = try Linter(project: project).scanSites()
        let titleWords = ["Localizable", ".strings", "copyright", "©", "license", "all rights reserved", LanguageNames.displayName(source)]
        var migratedFiles: [URL] = []
        var conflictingFiles: Set<URL> = []

        for group in groups {
            let catalogURL = group.folder.appendingPathComponent("\(group.table).xcstrings").standardizedFileURL
            let catalogPath = project.relativePath(catalogURL)
            if group.isInterfaceBuilder {
                for file in group.files { result.skipped[project.relativePath(file.url)] = "Interface Builder strings for \(group.table).storyboard/.xib; localize those in Xcode" }
                continue
            }
            let sourceLocale = group.files.contains { $0.locale == source } ? source : (group.files.contains { $0.locale == "Base" } ? "Base" : nil)
            guard let sourceLocale else {
                for file in group.files { result.skipped[project.relativePath(file.url)] = "no \(source).lproj or Base.lproj version of \(group.table) to use as the source" }
                continue
            }

            // Parse every file of the table; a file that does not parse stops only its own table.
            var parsed: [(file: LegacyFile, entries: [LegacyEntry])] = []
            var dictionaries: [(index: Int, locale: String, rules: [StringsDictFile.Rule])] = []
            var failure: String?
            do {
                for file in group.files {
                    failure = project.relativePath(file.url)
                    let data = try Data(contentsOf: file.url)
                    switch file.kind {
                    case .strings:
                        parsed.append((file, try StringsFile.parse(data, titleWords: titleWords + [LanguageNames.displayName(file.locale)])))
                    case .stringsdict:
                        dictionaries.append((parsed.count, file.locale, try StringsDictFile.parse(data)))
                        parsed.append((file, []))
                    }
                }
                // A Base duplicate is skipped below, so it has no say in the shapes.
                dictionaries.removeAll { $0.locale == "Base" && sourceLocale != "Base" }
                let sourceStrings = parsed.first { $0.file.locale == sourceLocale && $0.file.kind == .strings }?.entries ?? []
                let substitutions = StringsDictFile.substitutions(
                    dictionaries.map { ($0.locale, $0.rules) }, sourceLocale: sourceLocale,
                    sourceStrings: Dictionary(uniqueKeysWithValues: sourceStrings.map { (ByteKey($0.key), $0.node.stringUnit?.value ?? "") }))
                for (index, _, rules) in dictionaries {
                    failure = project.relativePath(parsed[index].file.url)
                    parsed[index].entries = try StringsDictFile.entries(rules, substitutions: substitutions)
                }
                failure = nil
            } catch {
                failure = "\(failure ?? group.table): \(error)"
            }
            if let failure {
                for file in group.files { result.failed[project.relativePath(file.url)] = failure }
                continue
            }

            // An existing catalog keeps every value it already has; legacy values only fill gaps.
            let exists = FileManager.default.fileExists(atPath: catalogURL.path)
            let original = try catalogs[catalogPath] ?? (exists ? StringCatalog.load(catalogURL, fallbackSourceLanguage: source) : nil)
            var catalog = original ?? StringCatalog.empty(url: catalogURL, sourceLanguage: source)
            var table = MigratedTable(catalog: catalogPath, sources: [], keys: 0, locales: [], created: !exists, conflicts: [])
            let codeComments = codeCommentsFor(group: group, sites: codeSites, project: project)
            var keys: Set<ByteKey> = []
            // key → locales this migration wrote, and the legacy source each translation was made from.
            var written: [ByteKey: Set<String>] = [:]
            var legacySource: [ByteKey: LocalizationNode] = [:]

            // .strings first, then .stringsdict: a plural rule overrides a plain value, as in Foundation.
            let ordered = parsed.sorted { ($0.file.kind == .strings ? 0 : 1, $0.file.locale) < ($1.file.kind == .strings ? 0 : 1, $1.file.locale) }
            for (file, entries) in ordered {
                if file.locale == "Base", sourceLocale != "Base" {
                    result.skipped[project.relativePath(file.url)] = "Base.lproj duplicates \(source).lproj; \(source) is used"
                    continue
                }
                let locale = file.locale == "Base" ? source : file.locale
                if !table.locales.contains(locale) { table.locales.append(locale) }
                table.sources.append(project.relativePath(file.url))
                for legacy in entries {
                    keys.insert(ByteKey(legacy.key))
                    var entry = catalog.entry(legacy.key) ?? CatalogEntry()
                    if catalog.entry(legacy.key) == nil, KeyPolicy.looksSemantic(legacy.key) {
                        // Semantic keys become manual (Xcode never marks them stale); English-text
                        // keys stay extracted so Xcode keeps managing them from code.
                        entry.extractionState = "manual"
                    }
                    // Comments: the one above the entry, else the code's `comment:`, else the
                    // comment heading its block, else its section.
                    if entry.comment == nil, locale == source,
                        let comment = legacy.comment ?? codeComments[ByteKey(legacy.key)] ?? legacy.blockComment ?? legacy.sectionComment
                    {
                        entry.comment = comment
                    }
                    if locale == source { legacySource[ByteKey(legacy.key)] = legacy.node }
                    if let kept = original?.entry(legacy.key)?.localization(locale) {
                        if kept.raw != legacy.node.raw {
                            table.conflicts.append("\(legacy.key) [\(locale)]")
                            conflictingFiles.insert(file.url)
                        }
                    } else {
                        entry.setLocalization(locale, legacy.node)
                        written[ByteKey(legacy.key), default: []].insert(locale)
                    }
                    catalog.setEntry(legacy.key, entry)
                }
                migratedFiles.append(file.url)
            }
            table.sources.sort()
            for key in keys {
                if var entry = catalog.entry(key.string), entry.comment == nil, let comment = codeComments[key] {
                    entry.comment = comment
                    catalog.setEntry(key.string, entry)
                }
            }
            // Keys that only exist in other locales still need a source value.
            for key in keys {
                guard var entry = catalog.entry(key.string), entry.localization(source) == nil else { continue }
                entry.setLocalization(source, LocalizationNode(unit: StringUnit(state: StringUnit.State.translated, value: key.string)))
                catalog.setEntry(key.string, entry)
                result.notes.append("\(catalogPath): \"\(key.string)\" had no \(source) value; the key is used as source text")
            }
            table.keys = keys.count
            table.locales.sort()

            try verify(parsed: parsed, catalog: catalog, source: source, sourceLocale: sourceLocale, conflicts: Set(table.conflicts))

            // Record what each migrated translation was made from: its legacy source text. When
            // the catalog kept a different source, the translation then shows as stale (L10N103).
            // Translations that were already in the catalog keep their own records.
            for (key, locales) in written {
                guard let entry = catalog.entry(key.string) else { continue }
                let made = legacySource[key] ?? entry.sourceNode(key: key.string, sourceLanguage: source)
                let fingerprint = FingerprintStore.sourceFingerprint(made)
                for locale in locales where locale != source && fingerprints.fingerprint(catalog: catalogPath, key: key.string, locale: locale) == nil {
                    fingerprints.set(catalog: catalogPath, key: key.string, locale: locale, fingerprint: fingerprint)
                }
            }
            catalogs[catalogPath] = catalog
            result.tables.append(table)

            if project.usesSymbols(for: catalogURL) {
                let manual = catalog.entries.filter { $0.entry.isManual }.map(\.key)
                for collision in SymbolNaming.collisions(among: manual) {
                    result.notes.append(
                        "\(catalogPath): keys \(collision.joined(separator: ", ")) generate the same Swift symbol; rename one before building with STRING_CATALOG_GENERATE_SYMBOLS")
                }
            }
        }

        for projectFile in project.xcode.projectFiles {
            guard let text = try? String(contentsOf: projectFile.appendingPathComponent("project.pbxproj"), encoding: .utf8) else { continue }
            for table in Set(result.tables.map { URL(fileURLWithPath: $0.catalog).deletingPathExtension().lastPathComponent }) {
                // A whole file name (after `/`, `"` or a space), so `Plist` does not match `InfoPlist.strings`.
                let mentioned = ["/", "\"", " ", "\t", "="].contains { boundary in
                    text.contains("\(boundary)\(table).strings") || text.contains("\(boundary)\(table).stringsdict")
                }
                if mentioned {
                    result.notes.append(
                        "\(project.relativePath(projectFile)) references \(table).strings: in Xcode, remove that file reference and add \(table).xcstrings to the same targets (synchronized folders pick it up automatically)."
                    )
                }
            }
        }

        guard apply else { return result }
        var transaction = FileTransaction()
        do {
            for (_, catalog) in catalogs.sorted(by: { $0.key < $1.key }) {
                try transaction.write(catalog.serialized(), to: catalog.url)
            }
            try transaction.write(fingerprints.serialized(), to: fingerprints.url)
        } catch {
            transaction.rollBack()
            throw error
        }
        if removeLegacy {
            for url in migratedFiles {
                // Its conflicting values exist nowhere else; keep the file for a manual merge.
                if conflictingFiles.contains(url) {
                    result.notes.append("kept \(project.relativePath(url)): some of its values differ from the existing catalog")
                    continue
                }
                // The catalogs are already written; a failed delete is reported, never fatal.
                do {
                    try FileManager.default.removeItem(at: url)
                } catch {
                    result.notes.append("could not remove \(project.relativePath(url)): \(error.localizedDescription)")
                    continue
                }
                result.removed.append(project.relativePath(url))
                let folder = url.deletingLastPathComponent()
                if (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.filter({ $0 != ".DS_Store" }).isEmpty == true {
                    try? FileManager.default.removeItem(at: folder)
                }
            }
            result.removed.sort()
        }
        return result
    }

    /// `comment:` arguments of the table's localization calls, by key, from the code of the
    /// group's target: files under the folder that holds the `.lproj` folders, else (split
    /// Sources/Resources layouts) every file. Different comments are joined with "; ".
    static func codeCommentsFor(group: TableGroup, sites: [StringSite], project: Project) -> [ByteKey: String] {
        let folder = group.folder.standardizedFileURL.path + "/"
        let relevant = sites.filter { ($0.table ?? "Localizable") == group.table && $0.codeComment != nil && $0.key != nil }
        let hasLocalCode = project.swiftFiles.contains { $0.standardizedFileURL.path.hasPrefix(folder) }
        let used = hasLocalCode ? relevant.filter { project.root.appendingPathComponent($0.file).standardizedFileURL.path.hasPrefix(folder) } : relevant
        var result: [ByteKey: String] = [:]
        for site in used {
            guard let key = site.key, let comment = site.codeComment else { continue }
            if let existing = result[ByteKey(key)] {
                if !existing.components(separatedBy: "; ").contains(comment) { result[ByteKey(key)] = existing + "; " + comment }
            } else {
                result[ByteKey(key)] = comment
            }
        }
        return result
    }

    /// Every parsed value must be in the catalog unchanged, except where an existing
    /// catalog value won a conflict or a plural rule replaced a plain value.
    static func verify(parsed: [(file: LegacyFile, entries: [LegacyEntry])], catalog: StringCatalog, source: String, sourceLocale: String, conflicts: Set<String>) throws {
        let pluralKeys = Set(
            parsed.filter { $0.file.kind == .stringsdict }.flatMap { file in file.entries.map { "\($0.key) [\(file.file.locale == "Base" ? source : file.file.locale)]" } })
        for (file, entries) in parsed {
            if file.locale == "Base", sourceLocale != "Base" { continue }
            let locale = file.locale == "Base" ? source : file.locale
            for legacy in entries {
                let label = "\(legacy.key) [\(locale)]"
                if conflicts.contains(label) || (file.kind == .strings && pluralKeys.contains(label)) { continue }
                guard let node = catalog.entry(legacy.key)?.localization(locale), node.raw == legacy.node.raw else {
                    throw L10nError.config("migration check failed for \(label) from \(file.url.lastPathComponent); nothing was written")
                }
            }
        }
    }

    // MARK: Discovery

    struct LegacyFile {
        enum Kind { case strings, stringsdict }
        var url: URL
        var locale: String
        var kind: Kind
    }

    struct TableGroup {
        var folder: URL
        var table: String
        var files: [LegacyFile]
        var isInterfaceBuilder: Bool
    }

    static func discoverTables(project: Project) -> [TableGroup] {
        let excludes = project.config.exclude.map(Glob.init)
        let resolvedRoot = project.root.resolvingSymlinksInPath().path
        var groups: [String: TableGroup] = [:]
        let enumerator = FileManager.default.enumerator(at: project.root, includingPropertiesForKeys: [.isDirectoryKey], options: [])
        while let url = enumerator?.nextObject() as? URL {
            let name = url.lastPathComponent
            let relative = project.relativePath(url)
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDirectory else { continue }
            if Project.skippedDirectories.contains(name) || name.hasPrefix(".")
                || ["xcodeproj", "xcworkspace", "xcassets", "bundle", "app", "framework"].contains(url.pathExtension)
                || excludes.contains(where: { $0.matches(relative) || $0.matches(relative + "/") })
            {
                enumerator?.skipDescendants()
                continue
            }
            guard url.pathExtension == "lproj" else { continue }
            enumerator?.skipDescendants()
            let locale = url.deletingPathExtension().lastPathComponent
            let folder = url.deletingLastPathComponent().standardizedFileURL
            let contents = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
            for file in contents {
                // Symlinked files must resolve inside the project; nothing outside it is read or deleted.
                guard file.resolvingSymlinksInPath().path.hasPrefix(resolvedRoot + "/") else { continue }
                let kind: LegacyFile.Kind
                switch file.pathExtension {
                case "strings": kind = .strings
                case "stringsdict": kind = .stringsdict
                default: continue
                }
                let table = file.deletingPathExtension().lastPathComponent
                let id = folder.path + "\u{1F}" + table
                var group = groups[id] ?? TableGroup(folder: folder, table: table, files: [], isInterfaceBuilder: false)
                group.files.append(LegacyFile(url: file.standardizedFileURL, locale: locale, kind: kind))
                groups[id] = group
            }
        }
        // `de.lproj/Main.strings` next to `Base.lproj/Main.storyboard` belongs to the storyboard.
        for (id, group) in groups {
            let lprojs = (try? FileManager.default.contentsOfDirectory(at: group.folder, includingPropertiesForKeys: nil))?.filter { $0.pathExtension == "lproj" } ?? []
            let isInterfaceBuilder = lprojs.contains { lproj in
                ["storyboard", "xib"].contains { FileManager.default.fileExists(atPath: lproj.appendingPathComponent("\(group.table).\($0)").path) }
            }
            groups[id]?.isInterfaceBuilder = isInterfaceBuilder
            groups[id]?.files.sort { ($0.locale, $0.url.path) < ($1.locale, $1.url.path) }
        }
        return groups.values.sorted { ($0.folder.path, $0.table) < ($1.folder.path, $1.table) }
    }
}

/// A key with its value as a catalog localization node and the comment written above it.
struct LegacyEntry: Equatable {
    var key: String
    var node: LocalizationNode
    /// The comment directly above the entry.
    var comment: String?
    /// The comment directly above an earlier entry of the same block (no blank line between).
    var blockComment: String?
    /// The section comment (followed by a blank line) the entry is under.
    var sectionComment: String?
}

/// Parser for the old-style property list format of `.strings` files, keeping order and
/// the comment directly above each entry.
enum StringsFile {
    struct ParseError: Error, CustomStringConvertible {
        var description: String
    }

    static func decode(_ data: Data) throws -> String {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            guard let text = String(data: data, encoding: .utf16) else { throw ParseError(description: "invalid UTF-16") }
            return text
        }
        // UTF-16 without a byte order mark (old genstrings output): ASCII text then has a NUL
        // in every other byte, which UTF-8 text never does.
        let bytes = [UInt8](data)
        if bytes.count >= 2, bytes.contains(0) {
            let oddZeros = stride(from: 1, to: bytes.count, by: 2).filter { bytes[$0] == 0 }.count
            let evenZeros = stride(from: 0, to: bytes.count, by: 2).filter { bytes[$0] == 0 }.count
            let encoding: String.Encoding = oddZeros >= evenZeros ? .utf16LittleEndian : .utf16BigEndian
            guard let text = String(data: data, encoding: encoding) else { throw ParseError(description: "invalid UTF-16") }
            return text
        }
        let body = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data[...]
        if let text = String(data: Data(body), encoding: .utf8) { return text }
        throw ParseError(description: "the file is neither UTF-8 nor UTF-16")
    }

    /// `titleWords` mark a leading file-title comment ("pangiMac — English") that is not a section.
    static func parse(_ data: Data, titleWords: [String] = []) throws -> [LegacyEntry] {
        let text = try decode(data)
        let scalars = Array(text.unicodeScalars)
        var index = 0
        var entries: [LegacyEntry] = []
        var pendingComment: String?
        var newlinesSinceComment = 0
        // Comments since the previous entry, each with whether a blank line followed it.
        var comments: [(text: String, blankAfter: Bool)] = []
        var sectionComment: String?
        // A comment directly above an entry also heads the entries that follow it without a
        // blank line (`// Custom icon picker` above a group of keys).
        var blockComment: String?
        var newlinesSinceEntry = 0
        func closeComment() {
            if let pending = pendingComment { comments.append((pending, newlinesSinceComment > 1)) }
            pendingComment = nil
        }

        func fail(_ message: String) -> ParseError {
            let line = scalars[0..<min(index, scalars.count)].filter { $0 == "\n" }.count + 1
            return ParseError(description: "\(message) at line \(line)")
        }
        func skipTrivia() throws {
            while index < scalars.count {
                let scalar = scalars[index]
                if scalar == "\n" {
                    newlinesSinceComment += 1
                    newlinesSinceEntry += 1
                    index += 1
                } else if scalar.properties.isWhitespace {
                    index += 1
                } else if scalar == "/", index + 1 < scalars.count, scalars[index + 1] == "*" {
                    if pendingComment != nil { closeComment() }
                    let start = index + 2
                    index = start
                    while index + 1 < scalars.count, !(scalars[index] == "*" && scalars[index + 1] == "/") { index += 1 }
                    guard index + 1 < scalars.count else { throw fail("unterminated comment") }
                    pendingComment = String(String.UnicodeScalarView(scalars[start..<index]))
                    newlinesSinceComment = 0
                    index += 2
                } else if scalar == "/", index + 1 < scalars.count, scalars[index + 1] == "/" {
                    if pendingComment != nil { closeComment() }
                    let start = index + 2
                    index = start
                    while index < scalars.count, scalars[index] != "\n" { index += 1 }
                    pendingComment = String(String.UnicodeScalarView(scalars[start..<index]))
                    newlinesSinceComment = 0
                } else {
                    return
                }
            }
        }
        func isUnquoted(_ scalar: Unicode.Scalar) -> Bool {
            CharacterSet.alphanumerics.contains(scalar) || "_$+/:.-".unicodeScalars.contains(scalar)
        }
        func readString() throws -> String {
            guard index < scalars.count else { throw fail("expected a string") }
            if scalars[index] != "\"" {
                let start = index
                while index < scalars.count, isUnquoted(scalars[index]) { index += 1 }
                guard index > start else { throw fail("unexpected character \"\(scalars[index])\"") }
                return String(String.UnicodeScalarView(scalars[start..<index]))
            }
            index += 1
            var result = String.UnicodeScalarView()
            while index < scalars.count {
                let scalar = scalars[index]
                if scalar == "\"" {
                    index += 1
                    return String(result)
                }
                if scalar == "\\" {
                    index += 1
                    guard index < scalars.count else { throw fail("unterminated escape") }
                    let escape = scalars[index]
                    index += 1
                    switch escape {
                    case "n": result.append("\n")
                    case "t": result.append("\t")
                    case "r": result.append("\r")
                    case "a": result.append("\u{07}")
                    case "b": result.append("\u{08}")
                    case "f": result.append("\u{0C}")
                    case "v": result.append("\u{0B}")
                    case "U", "u":
                        var hex = ""
                        while hex.count < 4, index < scalars.count, scalars[index].properties.isASCIIHexDigit {
                            hex.unicodeScalars.append(scalars[index])
                            index += 1
                        }
                        guard var value = UInt32(hex, radix: 16) else { throw fail("invalid \\U escape") }
                        // A UTF-16 surrogate pair written as two escapes.
                        if (0xD800...0xDBFF).contains(value), index + 5 < scalars.count, scalars[index] == "\\",
                            scalars[index + 1] == "U" || scalars[index + 1] == "u",
                            let low = UInt32(String(String.UnicodeScalarView(scalars[(index + 2)..<(index + 6)])), radix: 16), (0xDC00...0xDFFF).contains(low)
                        {
                            value = 0x10000 + ((value - 0xD800) << 10) + (low - 0xDC00)
                            index += 6
                        }
                        guard let decoded = Unicode.Scalar(value) else { throw fail("invalid \\U escape") }
                        result.append(decoded)
                    case "0"..."7":
                        var octal = String(escape)
                        while octal.count < 3, index < scalars.count, ("0"..."7").contains(scalars[index]) {
                            octal.unicodeScalars.append(scalars[index])
                            index += 1
                        }
                        guard let value = UInt32(octal, radix: 8), let decoded = Unicode.Scalar(value) else { throw fail("invalid octal escape") }
                        result.append(decoded)
                    default:
                        result.append(escape)
                    }
                    continue
                }
                result.append(scalar)
                index += 1
            }
            throw fail("unterminated string")
        }

        var values: [String: String] = [:]
        while true {
            try skipTrivia()
            guard index < scalars.count else { break }
            // The comment belongs to this entry only when no blank line separates them; a
            // comment followed by a blank line heads a section of entries.
            if pendingComment != nil { closeComment() }
            let direct = comments.last.flatMap { $0.blankAfter ? nil : cleanComment($0.text) }
            if !comments.isEmpty || newlinesSinceEntry > 1 { blockComment = nil }
            let inheritedBlock = blockComment
            if let direct { blockComment = direct }
            var sections = comments.filter(\.blankAfter).map(\.text)
            if entries.isEmpty, let first = sections.first {
                // A file's leading comment is a title or header, not a section, when it names
                // the file or language or is a copyright/license notice.
                let lower = first.lowercased()
                if titleWords.contains(where: { lower.contains($0.lowercased()) }) { sections.removeFirst() }
            }
            if let section = sections.last.flatMap(cleanComment) { sectionComment = section }
            pendingComment = nil
            comments = []
            newlinesSinceEntry = 0
            let key = try readString()
            try skipTrivia()
            var value = key
            if index < scalars.count, scalars[index] == "=" {
                index += 1
                try skipTrivia()
                value = try readString()
                try skipTrivia()
            }
            guard index < scalars.count, scalars[index] == ";" else { throw fail("expected \";\" after \"\(key)\"") }
            index += 1
            values[key] = value
            let entry = LegacyEntry(
                key: key, node: LocalizationNode(unit: StringUnit(state: StringUnit.State.translated, value: value)), comment: direct, blockComment: inheritedBlock,
                sectionComment: sectionComment)
            // A repeated key: the last value wins, as in Foundation.
            if let existing = entries.firstIndex(where: { $0.key.utf8.elementsEqual(key.utf8) }) {
                entries[existing] = LegacyEntry(
                    key: key, node: entry.node, comment: entry.comment ?? entries[existing].comment, blockComment: entry.blockComment, sectionComment: entry.sectionComment)
            } else {
                entries.append(entry)
            }
        }

        // Cross-check with Foundation's own parser (on the decoded text, so encodings Foundation
        // does not detect itself, such as UTF-16 without a byte order mark, are compared too).
        if !entries.isEmpty {
            guard let reference = try? PropertyListSerialization.propertyList(from: Data(text.utf8), format: nil) as? [String: String] else {
                throw ParseError(description: "Foundation cannot read this file as a strings table")
            }
            guard reference == values else {
                let differing = Set(reference.keys).symmetricDifference(values.keys).sorted().prefix(3)
                throw ParseError(description: "parsed values differ from Foundation's reading\(differing.isEmpty ? "" : " (\(differing.joined(separator: ", ")))")")
            }
        }
        return entries
    }

    /// Drops the comment markers' padding and genstrings' placeholder comment.
    static func cleanComment(_ raw: String) -> String? {
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces).drop { $0 == "*" }.trimmingCharacters(in: .whitespaces)
        }
        let text = lines.filter { !$0.isEmpty }.joined(separator: " ")
        if text.isEmpty || text == "No comment provided by engineer." { return nil }
        return text
    }
}

/// `.stringsdict` plural rules → catalog plural variations or substitutions.
enum StringsDictFile {
    static let categories = ["zero", "one", "two", "few", "many", "other"]

    /// A key's format with the variables it uses, outermost first.
    struct Rule {
        var key: String
        var format: String
        var variables: [Variable]

        /// The one variable of a rule whose whole string varies (`%#@files@`).
        var whole: Variable? {
            variables.count == 1 && FormatSpecifier.tokens(in: format).first?.text == format ? variables[0] : nil
        }
    }

    /// One `NSStringPluralRuleType` rule and the argument it counts.
    struct Variable {
        var name: String
        var argNum: Int
        var valueType: String
        /// In `categories` order.
        var cases: [(category: String, text: String)]
    }

    static func parse(_ data: Data) throws -> [Rule] {
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw StringsFile.ParseError(description: "not a dictionary")
        }
        return try plist.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }).map { key in
            guard let rule = plist[key] as? [String: Any], let format = rule["NSStringLocalizedFormatKey"] as? String else {
                throw StringsFile.ParseError(description: "\(key) has no NSStringLocalizedFormatKey")
            }
            return try parse(format: format, rule: rule, key: key)
        }
    }

    /// Foundation numbers a variable's text from the argument the variable counts, and what the
    /// text consumes does not move the numbering of the text around it (`%#@photos@ by %@`
    /// reads arguments 1 and 2).
    static func parse(format: String, rule: [String: Any], key: String) throws -> Rule {
        var variables: [Variable] = []
        // A variable may appear only inside another variable's text ("%d files in %#@folders@").
        func collect(_ text: String, from base: Int, path: [String]) throws {
            for (token, index) in try numbered(text, from: base, key: key) {
                guard case .substitution(let name, _) = token.kind else { continue }
                guard !path.contains(name) else { throw StringsFile.ParseError(description: "\(key): %#@\(name)@ refers to itself") }
                if let known = variables.first(where: { $0.name == name })?.argNum {
                    guard known == index else {
                        throw StringsFile.ParseError(
                            description:
                                "\(key): %#@\(name)@ counts argument \(known) in one place and \(index) in another; give it the same explicit position everywhere (%n$#@\(name)@)"
                        )
                    }
                    continue
                }
                let variable = try variable(name, argNum: index, in: rule, key: key)
                variables.append(variable)
                for (_, text) in variable.cases { try collect(text, from: index, path: path + [name]) }
            }
        }
        try collect(format, from: 1, path: [])
        guard !variables.isEmpty else {
            throw StringsFile.ParseError(description: "\(key) has no %#@variable@ in its format")
        }
        return Rule(key: key, format: format, variables: variables)
    }

    /// Keys that need a substitution → the variable name for languages whose whole string
    /// varies. All languages of a key use one shape, so their entries stay comparable.
    ///
    /// Plain plural variations do not name the counted argument: Xcode infers it from the
    /// numbers in a language's texts, or from the source language's (`sourceStrings` when it has
    /// no rule, else the key itself) when those do not settle it.
    static func substitutions(_ files: [(locale: String, rules: [Rule])], sourceLocale: String, sourceStrings: [ByteKey: String] = [:]) -> [ByteKey: String] {
        var languages: [ByteKey: [(isSource: Bool, rule: Rule)]] = [:]
        for (locale, rules) in files.sorted(by: { ($0.locale == sourceLocale ? 0 : 1, $0.locale) < ($1.locale == sourceLocale ? 0 : 1, $1.locale) }) {
            for rule in rules { languages[ByteKey(rule.key), default: []].append((locale == sourceLocale, rule)) }
        }
        return Dictionary(
            uniqueKeysWithValues: languages.compactMap { key, rules -> (ByteKey, String)? in
                let source: Count?
                if let rule = rules.first(where: { $0.isSource })?.rule {
                    source = rule.whole.flatMap { try? inferredCount(plainTexts($0, key: rule.key), source: nil) }
                } else {
                    source = inferredCount([sourceStrings[key] ?? key.string], source: nil)
                }
                let plain = rules.allSatisfy { isSource, rule in
                    guard let variable = rule.whole, let texts = try? plainTexts(variable, key: rule.key) else { return false }
                    let fallback = isSource ? nil : source
                    let inferred = inferredCount(texts, source: fallback) ?? fallback
                    return inferred == Count(argNum: variable.argNum, type: FormatParity.conversion(of: "%" + variable.valueType))
                }
                return plain ? nil : (key, rules[0].rule.variables[0].name)
            })
    }

    /// The argument plural variations count and its normalized conversion.
    private struct Count: Equatable {
        /// `nil` when it is not certain which argument Xcode takes.
        var argNum: Int?
        var type: String
    }

    /// Whether Xcode sees a specifier in a catalog text: at most one flag of `-+0` (not `% d` or
    /// `%#x`), no `*`, no bare `.`, and a length that fits the conversion. Checked against
    /// `xcstringstool` 27.3 for every combination of flags, width, precision and length.
    private static func isRecognizedByXcode(_ specifier: String) -> Bool {
        specifier.wholeMatch(of: /%(?:[0-9]+\$)?[-+0]?[0-9]*(?:\.[0-9]+)?(?:(?:hh|h|ll|l|q|z|t|j)?[diuxXoDUO]|[lL]?[fFeEgGaA]|[cCsSp@])/) != nil
    }

    /// What Xcode infers from the numbers in a language's catalog texts; `nil` when they have
    /// none or mix specifiers. Of several arguments it takes the source language's, else the
    /// first. Tokens it does not recognize are not counted when it numbers the ones after them.
    private static func inferredCount(_ texts: [String], source: Count?) -> Count? {
        var indices: Set<Int> = []
        var specifiers: Set<String> = []
        for text in texts {
            var next = 1
            for token in FormatSpecifier.tokens(in: text) {
                guard case .argument(let position, let type) = token.kind, isRecognizedByXcode(token.text) else { continue }
                let index = token.isPositional ? position : next
                if !token.isPositional { next += 1 }
                guard [.integer, .unsigned, .double].contains(type) else { continue }
                indices.insert(index)
                specifiers.insert(FormatSpecifier.stripPosition(token.text))
            }
        }
        guard specifiers.count == 1, let specifier = specifiers.first else { return nil }
        let several = source.map(\.argNum) ?? 1
        let argNum = indices.count == 1 ? indices.first : several.flatMap { indices.contains($0) ? $0 : nil }
        return Count(argNum: argNum, type: FormatParity.conversion(of: specifier))
    }

    static func entries(_ rules: [Rule], substitutions: [ByteKey: String]) throws -> [LegacyEntry] {
        try rules.map { rule in
            LegacyEntry(key: rule.key, node: try node(rule, substitution: substitutions[ByteKey(rule.key)]), comment: nil, blockComment: nil, sectionComment: nil)
        }
    }

    /// The texts of a variable that varies the whole string, as plain plural variations.
    private static func plainTexts(_ variable: Variable, key: String) throws -> [String] {
        try variable.cases.map { try catalogText($0.text, from: variable.argNum, catalogBase: 1, key: key) }
    }

    /// Writes a rule so that every token keeps reading its argument: as plain plural variations,
    /// or, with a `substitution` name, as a string with substitutions.
    static func node(_ rule: Rule, substitution: String?) throws -> LocalizationNode {
        let translated = StringUnit.State.translated
        var node = LocalizationNode(raw: JSONObject())
        guard let substitution else {
            for (value, (category, _)) in zip(try plainTexts(rule.variables[0], key: rule.key), rule.variables[0].cases) {
                node.setUnit(StringUnit(state: translated, value: value), at: ["variations", "plural", category])
            }
            return node
        }
        var rule = rule
        if rule.whole != nil {
            rule.format = "%#@\(substitution)@"
            rule.variables[0].name = substitution
        }
        node.stringUnit = StringUnit(state: translated, value: try catalogText(rule.format, from: 1, catalogBase: 1, key: rule.key))
        for variable in rule.variables {
            node.setValue(.number(String(variable.argNum)), at: ["substitutions", variable.name, "argNum"])
            node.setValue(.string(variable.valueType), at: ["substitutions", variable.name, "formatSpecifier"])
            for (category, text) in variable.cases {
                let value = try catalogText(text, from: variable.argNum, catalogBase: variable.argNum, counted: "%" + variable.valueType, key: rule.key)
                node.setUnit(StringUnit(state: translated, value: value), at: ["substitutions", variable.name, "variations", "plural", category])
            }
        }
        return node
    }

    private static func variable(_ name: String, argNum: Int, in rule: [String: Any], key: String) throws -> Variable {
        guard let spec = rule[name] as? [String: Any] else {
            throw StringsFile.ParseError(description: "\(key) uses %#@\(name)@ but defines no \(name) rule")
        }
        guard spec["NSStringFormatSpecTypeKey"] as? String == "NSStringPluralRuleType" else {
            throw StringsFile.ParseError(description: "\(key): \(spec["NSStringFormatSpecTypeKey"] ?? "?") rules are not supported; migrate it in Xcode")
        }
        let cases = categories.compactMap { category in (spec[category] as? String).map { (category: category, text: $0) } }
        guard cases.contains(where: { $0.category == "other" }) else {
            throw StringsFile.ParseError(description: "\(key): rule \(name) has no \"other\" case")
        }
        let valueType = spec["NSStringFormatValueTypeKey"] as? String ?? "d"
        // Foundation accepts `1$d`; a catalog compiles it to `$d` and prints "(null)".
        guard !valueType.contains("$") else {
            throw StringsFile.ParseError(description: "\(key): rule \(name) declares the value type \(valueType), which must not name a position")
        }
        return Variable(name: name, argNum: argNum, valueType: valueType, cases: cases)
    }

    /// Argument positions a rule may name; anything else is a mistake in the file.
    private static let positions = 1...99

    /// The variables and arguments of a legacy text with the argument each reads. Tokens
    /// without an explicit position count up from `base`; explicit ones do not move the count.
    private static func numbered(_ text: String, from base: Int, key: String) throws -> [(token: FormatToken, index: Int)] {
        let tokens = FormatSpecifier.tokens(in: text)
        try refuseUnreadArguments(text, tokens: tokens, key: key)
        var next = base
        return try tokens.compactMap { token in
            let explicit: Int?
            switch token.kind {
            case .percentLiteral, .substitutionArgument: return nil  // `%arg` was refused above
            case .substitution(let name, let index):
                guard name.allSatisfy(\.isASCII) else { throw StringsFile.ParseError(description: "\(key): the variable name \(name) is not supported") }
                explicit = index
            case .argument(let index, _):
                // `%#@` that is not a variable reference: a name a catalog cannot hold.
                guard !token.text.hasSuffix("#@") else { throw StringsFile.ParseError(description: "\(key) has a %#@variable@ whose name is not supported") }
                next += sequentialWidths(token)
                explicit = token.isPositional ? index : nil
            }
            guard ([explicit ?? next] + token.widthArguments).allSatisfy(positions.contains), FormatParity.invalidPosition(in: token.text) == nil else {
                throw StringsFile.ParseError(description: "\(key): \(token.text) has an invalid argument position")
            }
            defer { if explicit == nil { next += 1 } }
            return (token, explicit ?? next)
        }
    }

    /// Refuses a `%` that Foundation reads as an argument but `FormatSpecifier` does not ("100%
    /// discount" prints an integer, `%arg` is `%a`): the tokens after it would be numbered
    /// wrongly. So is a specifier before a joiner or accent, which merges with its last letter:
    /// Foundation reads code points, Xcode and `FormatSpecifier` characters. A `%` that starts
    /// no conversion ("100%!") is text, and grouped numbers (`%'d`) or merged ones alone keep
    /// their numbering.
    private static func refuseUnreadArguments(_ text: String, tokens: [FormatToken], key: String) throws {
        func fail(_ found: Substring) -> StringsFile.ParseError {
            StringsFile.ParseError(description: "\(key): \"\(found.prefix(12))\" reads an argument in a way that is not supported; if it is meant as a percent sign, write %%")
        }
        if let token = tokens.first(where: { $0.kind == .substitutionArgument }) { throw fail(text[token.range.lowerBound...]) }
        let isPlain = tokens.allSatisfy { $0.kind == .percentLiteral }
        let conversion = /%(?:[0-9]+\$)?[-+#0 ']*[0-9.*$]*[hlqLjzt]*[a-zA-Z@%]/.matchingSemantics(.unicodeScalar)
        let number = /%'?(?:hh|h|ll|l|q|j|z|t)?[diuf]/.matchingSemantics(.unicodeScalar)
        for index in text.unicodeScalars.indices where text.unicodeScalars[index] == "%" && !tokens.contains(where: { $0.range.contains(index) }) {
            let rest = text[index...]
            if rest.prefixMatch(of: conversion) == nil || rest.unicodeScalars.starts(with: "%%".unicodeScalars) || (isPlain && rest.prefixMatch(of: number) != nil) { continue }
            throw fail(rest)
        }
    }

    /// `*` widths and precisions that take the next argument (`%*d`, not `%1$*2$d`).
    private static func sequentialWidths(_ token: FormatToken) -> Int {
        token.text.matches(of: /\*(?![0-9]+\$)/).count
    }

    /// Writes a legacy text (numbered from `base`) for a catalog, where `%#@name@` does not
    /// consume an argument the following tokens would skip: variables without a position
    /// (their `argNum` holds it), the counted number as `%arg` inside a substitution, and
    /// explicit positions when counting the remaining tokens up from `catalogBase` would read
    /// other arguments.
    private static func catalogText(_ text: String, from base: Int, catalogBase: Int, counted: String? = nil, key: String) throws -> String {
        var replacements: [(range: Range<String.Index>, text: String)] = []
        // `start` is the sequential count before the token, which its `*` widths read from.
        var arguments: [(token: FormatToken, index: Int, start: Int)] = []
        var start = base
        for (token, index) in try numbered(text, from: base, key: key) {
            defer { start += sequentialWidths(token) + (token.isPositional ? 0 : 1) }
            if case .substitution(let name, _) = token.kind {
                replacements.append((token.range, "%#@\(name)@"))
            } else if index == base, let counted, FormatSpecifier.stripPosition(token.text) == counted {
                replacements.append((token.range, "%arg"))
            } else {
                arguments.append((token, index, start))
            }
        }
        var next = catalogBase
        var shifted = false
        for (token, _, start) in arguments {
            let widths = sequentialWidths(token)
            if next != start, !token.isPositional || widths > 0 { shifted = true }
            next += widths + (token.isPositional ? 0 : 1)
        }
        if shifted {
            for (token, index, _) in arguments where !token.isPositional || sequentialWidths(token) > 0 {
                guard token.widthArguments.isEmpty else {
                    throw StringsFile.ParseError(description: "\(key): \(token.text) next to a plural variable is not supported; migrate it in Xcode")
                }
                replacements.append((token.range, FormatSpecifier.withPosition(token.text, index: index)))
            }
        }
        var result = text
        for replacement in replacements.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            result.replaceSubrange(replacement.range, with: replacement.text)
        }
        return result
    }
}
