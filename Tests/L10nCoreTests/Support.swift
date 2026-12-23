import Foundation

@testable import L10nCore

enum TestSupport {
    static var fixturesURL: URL {
        Bundle.module.resourceURL!.appendingPathComponent("Fixtures")
    }

    /// Copies a fixture project to a fresh temporary directory.
    static func copyFixture(_ name: String) throws -> URL {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("l10n-agent-tests-\(UUID().uuidString)")
            .appendingPathComponent(name)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixturesURL.appendingPathComponent(name), to: destination)
        return destination
    }

    /// Creates a temporary project from file contents.
    static func makeProject(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("l10n-agent-tests-\(UUID().uuidString)")
        for (path, content) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
        return root
    }

    static func catalogJSON(_ strings: [String: Any], sourceLanguage: String = "en", version: String = "1.1") -> String {
        let object: [String: Any] = ["sourceLanguage": sourceLanguage, "version": version, "strings": strings]
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    static func unit(_ value: String, state: String = "translated") -> [String: Any] {
        ["stringUnit": ["state": state, "value": value]]
    }

    static func counted(_ value: String, index: Int = 2, format: String = "lld", forms: [String: String]) -> [String: Any] {
        substitution("COUNT", forms: forms, argument: index, format: format, node: unit(value))
    }

    static func manual(_ value: String, comment: String? = "A comment", translations: [String: [String: Any]] = [:]) -> [String: Any] {
        var localizations: [String: Any] = ["en": unit(value)]
        for (locale, node) in translations { localizations[locale] = node }
        var entry: [String: Any] = ["extractionState": "manual", "localizations": localizations]
        if let comment { entry["comment"] = comment }
        return entry
    }

    static func literalApp(file: String, source: String) throws -> URL {
        try TestSupport.makeProject([
            ".l10n-agent.yml": "codeStyle: literal\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON([:]),
            file: source,
        ])
    }

    static func project(_ entries: [String: Any], locales: String = "de", config: String = "") throws -> Project {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [\(locales)]\n\(config)",
            "L.xcstrings": TestSupport.catalogJSON(entries),
        ])
        return try Project.discover(root: root)
    }

    static func entry(_ localizations: [String: [String: Any]], manual: Bool = true) -> [String: Any] {
        var entry: [String: Any] = ["localizations": localizations]
        if manual {
            entry["extractionState"] = "manual"
            entry["comment"] = "A comment"
        }
        return entry
    }

    static func variation(_ kind: String, _ forms: [String: String], state: String = "translated") -> [String: Any] {
        ["variations": [kind: forms.mapValues { TestSupport.unit($0, state: state) }]]
    }

    static func substitution(_ name: String, forms: [String: String], argument: Int = 1, format: String = "lld", node: [String: Any] = [:]) -> [String: Any] {
        var substitution = variation("plural", forms)
        substitution["argNum"] = argument
        substitution["formatSpecifier"] = format
        var node = node
        node["substitutions"] = [name: substitution]
        return node
    }

    /// Runs a tool and returns (status, stdout+stderr). Inherited GIT_* variables are cleared so
    /// scratch-repo subprocesses (including the hooks they launch) can never resolve the caller's
    /// repository instead of their own.
    @discardableResult
    static func shell(_ arguments: [String], cwd: URL? = nil, environment overrides: [String: String] = [:]) -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("GIT_") { environment.removeValue(forKey: key) }
        for (key, value) in overrides { environment[key] = value }
        process.environment = environment
        if let cwd { process.currentDirectoryURL = cwd }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// Whether the selected Xcode writes catalogs in the key order this tool follows (27.3 and
    /// later). An unknown version counts as current, so the parity test is never skipped silently.
    static let xcodeWritesCurrentKeyOrder: Bool = {
        let developer = shell(["xcode-select", "-p"]).1.trimmingCharacters(in: .whitespacesAndNewlines)
        let plist = URL(fileURLWithPath: developer).deletingLastPathComponent().appendingPathComponent("version.plist")
        guard let version = NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"] as? String else { return true }
        return version.compare("27.3", options: .numeric) != .orderedAscending
    }()

    static var hasXcstringstool: Bool {
        shell(["xcrun", "--find", "xcstringstool"]).0 == 0
    }

    static var hasIOSSimulatorSDK: Bool {
        shell(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"]).0 == 0
    }
}
