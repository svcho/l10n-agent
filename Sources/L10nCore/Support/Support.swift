import CryptoKit
import Foundation

public enum L10nError: Error, CustomStringConvertible, Equatable {
    case catalogParse(path: String, message: String)
    case config(String)
    case notFound(String)
    case translator(String)
    case planConflict(String)
    case invalidArgument(String)
    case lockBusy(String)

    public var description: String {
        switch self {
        case .catalogParse(let path, let message): return "Could not parse \(path): \(message)"
        case .config(let message): return "Configuration error: \(message)"
        case .notFound(let message): return message
        case .translator(let message): return "Translator error: \(message)"
        case .planConflict(let message): return "Plan conflict: \(message)"
        case .invalidArgument(let message): return message
        case .lockBusy(let path): return "Another l10n-agent process is modifying this project (lock: \(path))."
        }
    }
}

/// Groups several atomic file writes so they can be undone together.
public struct FileTransaction {
    private var undo: [(url: URL, original: Data?, written: Data)] = []

    public init() {}

    /// Runs `body` with a new transaction and undoes its writes if `body` throws.
    public static func run<T>(_ body: (inout FileTransaction) throws -> T) rethrows -> T {
        var transaction = FileTransaction()
        do {
            return try body(&transaction)
        } catch {
            transaction.rollBack()
            throw error
        }
    }

    /// Writes `data` unless the file already has exactly this content. Returns whether it wrote.
    @discardableResult
    public mutating func write(_ data: Data, to url: URL) throws -> Bool {
        let original = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
        guard original != data else { return false }
        try AtomicFile.write(data, to: url)
        undo.append((url, original, data))
        return true
    }

    /// Writes `data` only when nothing exists at `url`, however late a file appears there.
    /// Returns whether it wrote.
    public mutating func create(_ data: Data, at url: URL) throws -> Bool {
        guard try AtomicFile.create(data, at: url) else { return false }
        undo.append((url, nil, data))
        return true
    }

    /// Restores every written file to its previous content (or removes files that did not
    /// exist). A file somebody else changed or deleted since then is left to them.
    public mutating func rollBack() {
        for step in undo.reversed() where (try? Data(contentsOf: step.url)) == step.written {
            if let original = step.original {
                try? AtomicFile.write(original, to: step.url)
            } else {
                try? FileManager.default.removeItem(at: step.url)
            }
        }
        undo.removeAll()
    }
}

public enum AtomicFile {
    /// Writes via a temporary file in the same directory and renames it into place. The
    /// temporary file never stays behind, also when that fails (a symlink at `url`, for one).
    public static func write(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
    }

    /// Like `write`, but never replaces a file: the rename fails when one exists.
    static func create(_ data: Data, at url: URL) throws -> Bool {
        guard !FileManager.default.fileExists(atPath: url.path) else { return false }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary)
        // Not `moveItem`: it checks for an existing file first and then renames over a newer one.
        if renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) == 0 { return true }
        let code = errno
        if code == EEXIST { return false }
        guard code == ENOTSUP else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path, NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)])
        }
        // A volume without exclusive renames (exFAT, some network shares).
        guard !FileManager.default.fileExists(atPath: url.path) else { return false }
        try FileManager.default.moveItem(at: temporary, to: url)
        return true
    }

    public static func write(_ string: String, to url: URL) throws {
        try write(Data(string.utf8), to: url)
    }
}

/// Advisory, process-scoped lock using `flock`. The kernel releases it when the
/// process exits, so a crash or Ctrl-C never leaves a stale lock behind.
public final class ProjectLock {
    private let descriptor: Int32
    public let path: String

    private init(descriptor: Int32, path: String) {
        self.descriptor = descriptor
        self.path = path
    }

    public static func acquire(root: URL) throws -> ProjectLock {
        let directory = root.appendingPathComponent(".l10n-agent", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("lock").path
        let descriptor = open(path, O_CREAT | O_RDWR, 0o644)
        guard descriptor >= 0 else { throw L10nError.lockBusy(path) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw L10nError.lockBusy(path)
        }
        return ProjectLock(descriptor: descriptor, path: path)
    }

    public static func withLock<T>(root: URL, _ body: () throws -> T) throws -> T {
        let lock = try acquire(root: root)
        defer { lock.release() }
        return try body()
    }

    public static func withLock<T>(root: URL, _ body: () async throws -> T) async throws -> T {
        let lock = try acquire(root: root)
        defer { lock.release() }
        return try await body()
    }

    public func release() {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

public enum Hashing {
    public static func sha256(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func shortHash(_ string: String) -> String {
        String(sha256(string).prefix(12))
    }
}

public enum PathUtil {
    public static func relative(_ url: URL, to root: URL) -> String {
        let path = url.standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        if path == rootPath { return "." }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    /// Resolves `path` against `root` and rejects anything that escapes it.
    public static func resolveInside(_ path: String, root: URL) throws -> URL {
        let candidate = (path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path))
            .standardizedFileURL
        let rootPath = root.standardizedFileURL.path
        guard isInside(candidate.path, rootPath) else {
            throw L10nError.invalidArgument("Path \(path) is outside the project root \(rootPath)")
        }
        // Symlinks can point outside the root: resolve the deepest existing ancestor.
        var existing = candidate
        var remainder: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            remainder.insert(existing.lastPathComponent, at: 0)
            existing = existing.deletingLastPathComponent()
        }
        var resolved = existing.resolvingSymlinksInPath()
        for component in remainder { resolved.appendPathComponent(component) }
        guard isInside(resolved.path, root.resolvingSymlinksInPath().path) else {
            throw L10nError.invalidArgument("Path \(path) resolves outside the project root \(rootPath)")
        }
        return candidate
    }

    private static func isInside(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }
}

/// A Swift source file's text, keeping track of a UTF-8 byte order mark so rewrites
/// preserve it.
public struct SourceText: Equatable, Sendable {
    public var text: String
    public var hasBOM: Bool

    public init(text: String, hasBOM: Bool) {
        self.text = text
        self.hasBOM = hasBOM
    }

    public static func read(_ url: URL) throws -> SourceText {
        let data = try Data(contentsOf: url)
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        let hasBOM = data.starts(with: bom)
        let body = hasBOM ? data.dropFirst(3) : data[...]
        guard let text = UTF8Text.decode(Array(body)) else {
            throw L10nError.invalidArgument("\(url.path) is not valid UTF-8")
        }
        return SourceText(text: text, hasBOM: hasBOM)
    }

    public var data: Data {
        var data = hasBOM ? Data([0xEF, 0xBB, 0xBF]) : Data()
        data.append(Data(text.utf8))
        return data
    }

    public func write(to url: URL) throws {
        try AtomicFile.write(data, to: url)
    }
}

enum UTF8Text {
    /// Strict UTF-8 decoding that keeps every scalar (unlike `String(bytes:encoding:)`,
    /// which drops a leading U+FEFF).
    static func decode(_ bytes: [UInt8]) -> String? {
        let text = String(decoding: bytes, as: UTF8.self)
        return text.utf8.elementsEqual(bytes) ? text : nil
    }
}

extension String {
    /// `hasPrefix` by exact bytes: a combining mark after `prefix` does not hide it.
    func hasBytePrefix(_ prefix: String) -> Bool { utf8.starts(with: prefix.utf8) }
}

/// A string compared and hashed by its exact UTF-8 bytes. Swift's `String` treats
/// canonically equivalent spellings (`é` vs `e\u{301}`) as equal; Xcode does not, so
/// catalog key sets and maps use this wrapper.
public struct ByteKey: Hashable, Comparable, Sendable {
    public let string: String
    private let bytes: [UInt8]

    public init(_ string: String) {
        self.string = string
        self.bytes = Array(string.utf8)
    }

    public static func == (lhs: ByteKey, rhs: ByteKey) -> Bool { lhs.bytes == rhs.bytes }
    public func hash(into hasher: inout Hasher) { hasher.combine(bytes) }
    public static func < (lhs: ByteKey, rhs: ByteKey) -> Bool { lhs.bytes.lexicographicallyPrecedes(rhs.bytes) }
}
