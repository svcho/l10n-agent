import Foundation

public enum OutputFormat: String, CaseIterable, Sendable {
    case text
    /// `path:line:column: warning: message [L10N001]`, shown inline by Xcode build phases.
    case xcode
    case json
    case sarif
}

public enum Reporter {
    public static func render(_ report: LintReport, format: OutputFormat, root: URL) -> String {
        switch format {
        case .text: return text(report)
        case .xcode: return xcode(report, root: root)
        case .json: return JSONOutput.encode(report)
        case .sarif: return sarif(report)
        }
    }

    static func text(_ report: LintReport) -> String {
        var lines: [String] = []
        var currentFile: String?
        for diagnostic in report.diagnostics {
            if diagnostic.file != currentFile {
                if currentFile != nil { lines.append("") }
                lines.append(diagnostic.file)
                currentFile = diagnostic.file
            }
            let location = diagnostic.line.map { "\($0)" + (diagnostic.column.map { ":\($0)" } ?? "") } ?? "-"
            let fix = diagnostic.fixable ? " (fixable)" : ""
            lines.append(
                "  \(location.padding(toLength: 8, withPad: " ", startingAt: 0)) \(diagnostic.severity.rawValue.padding(toLength: 7, withPad: " ", startingAt: 0)) \(diagnostic.rule) \(diagnostic.message)\(fix)"
            )
        }
        let summary = report.summary
        if !lines.isEmpty { lines.append("") }
        lines.append(
            "\(summary.errors) error\(summary.errors == 1 ? "" : "s"), \(summary.warnings) warning\(summary.warnings == 1 ? "" : "s"), \(summary.infos) info in \(summary.swiftFiles) Swift file\(summary.swiftFiles == 1 ? "" : "s") and \(summary.catalogs) catalog\(summary.catalogs == 1 ? "" : "s")"
                + (summary.baselined.map { " (\($0) known finding\($0 == 1 ? "" : "s") in the baseline not shown)" } ?? "")
        )
        if let outdated = summary.outdatedBaseline, outdated > 0 {
            lines.append("\(outdated) baseline entr\(outdated == 1 ? "y is" : "ies are") outdated (findings fixed since); once lint passes, write the baseline again to drop them")
        }
        return lines.joined(separator: "\n")
    }

    private static func level(_ severity: Severity) -> String {
        switch severity {
        case .warning, .error: severity.rawValue
        case .info, .off: "note"
        }
    }

    static func xcode(_ report: LintReport, root: URL) -> String {
        report.diagnostics.map { diagnostic in
            let path = root.appendingPathComponent(diagnostic.file).path
            return "\(path):\(diagnostic.line ?? 1):\(diagnostic.column ?? 1): \(level(diagnostic.severity)): \(diagnostic.message) [\(diagnostic.rule)]"
        }.joined(separator: "\n")
    }

    static func sarif(_ report: LintReport) -> String {
        func object(_ fields: KeyValuePairs<String, JSONValue>) -> JSONValue { .object(JSONObject(fields)) }
        let rules = Rules.all.map { rule in
            object(["id": .string(rule.id), "name": .string(rule.name), "shortDescription": object(["text": .string(rule.summary)])])
        }
        let driver = object([
            "name": .string("l10n-agent"),
            "informationUri": .string("https://github.com/svcho/l10n-agent"),
            "rules": .array(rules),
        ])
        let results = report.diagnostics.map { diagnostic in
            var region = JSONObject(["startLine": .number(String(diagnostic.line ?? 1))])
            if let column = diagnostic.column { region["startColumn"] = .number(String(column)) }
            let location = object([
                "artifactLocation": object(["uri": .string(diagnostic.file)]),
                "region": .object(region),
            ])
            return object([
                "ruleId": .string(diagnostic.rule),
                "level": .string(level(diagnostic.severity)),
                "message": object(["text": .string(diagnostic.message)]),
                "locations": .array([object(["physicalLocation": location])]),
            ])
        }
        let run = object(["tool": object(["driver": driver]), "results": .array(results)])
        let document = object([
            "$schema": .string("https://json.schemastore.org/sarif-2.1.0.json"),
            "version": .string("2.1.0"),
            "runs": .array([run]),
        ])
        return XcodeJSONWriter.string(document, keyOrder: .codePoint)
    }
}

public enum JSONOutput {
    public static func encode<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}
