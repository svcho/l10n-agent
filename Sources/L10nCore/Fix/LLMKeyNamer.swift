import Foundation

/// Asks the local model for better semantic keys and translator comments for a fix plan.
/// Every suggestion is validated (key style, uniqueness, symbol collisions); invalid
/// suggestions keep the deterministic key.
public struct LLMKeyNamer {
    public let project: Project
    public let model: ChatModel

    public init(project: Project, model: ChatModel) {
        self.project = project
        self.model = model
    }

    private struct OriginalGroup: Hashable {
        let catalog: String
        let key: ByteKey
        let sourceValue: ByteKey
    }

    public func improve(_ plan: FixPlan, batchSize: Int = 25) async throws -> FixPlan {
        var plan = plan
        let candidates = plan.items.indices.filter {
            plan.items[$0].status != .skipped
                && !plan.items[$0].reusesExistingKey
                && plan.items[$0].doNotTranslate != true
        }
        guard !candidates.isEmpty else { return plan }

        var catalogs: [String: StringCatalog] = [:]
        for url in project.catalogURLs {
            if let catalog = try? StringCatalog.load(url) {
                catalogs[project.relativePath(url)] = catalog
            }
        }

        // Preserve the grouping Fixer.plan already chose (same catalog, initial key, and source text).
        var itemGroup: [Int: OriginalGroup] = [:]
        var groupMembers: [OriginalGroup: [Int]] = [:]
        for index in candidates {
            let item = plan.items[index]
            let group = OriginalGroup(
                catalog: item.catalog,
                key: ByteKey(item.key),
                sourceValue: ByteKey(item.sourceValue)
            )
            itemGroup[index] = group
            groupMembers[group, default: []].append(index)
        }

        var fileUsesSymbolsCache: [String: Bool] = [:]
        func fileUsesSymbols(_ relativeFile: String) -> Bool {
            if let cached = fileUsesSymbolsCache[relativeFile] { return cached }
            let uses = project.usesSymbols(for: project.root.appendingPathComponent(relativeFile))
            fileUsesSymbolsCache[relativeFile] = uses
            return uses
        }

        var acceptedGroups: Set<OriginalGroup> = []

        for start in stride(from: 0, to: candidates.count, by: batchSize) {
            let indices = Array(candidates[start..<min(start + batchSize, candidates.count)])
            let response = try await model.complete(system: systemPrompt(), user: userPrompt(indices.map { plan.items[$0] }))
            let suggestions = Self.parse(response)

            for index in indices {
                let item = plan.items[index]
                guard let suggestion = suggestions[item.id] else { continue }
                if let comment = suggestion.comment?.trimmingCharacters(in: .whitespacesAndNewlines), !comment.isEmpty, comment.count <= 300 {
                    plan.items[index].comment = comment
                }
                guard let group = itemGroup[index], !acceptedGroups.contains(group) else { continue }
                guard let key = suggestion.key?.trimmingCharacters(in: .whitespacesAndNewlines),
                      ByteKey(key) != ByteKey(item.key),
                      project.config.keys.violations(for: key).isEmpty
                else { continue }

                let members = Set(groupMembers[group] ?? [index])
                let candidateKey = ByteKey(key)
                let candidateSource = ByteKey(item.sourceValue)
                let targetCatalog = catalogs[item.catalog]

                if targetCatalog?.contains(key) == true { continue }

                let usedByOthers = plan.items.enumerated().contains { other in
                    !members.contains(other.offset)
                        && other.element.status != .skipped
                        && other.element.catalog == item.catalog
                        && ByteKey(other.element.key) == candidateKey
                        && (other.element.doNotTranslate == true || ByteKey(other.element.sourceValue) != candidateSource)
                }
                if usedByOthers { continue }

                let groupNeedsSymbols = members.contains { fileUsesSymbols(plan.items[$0].file) }
                let otherPlannedManualKeys = plan.items.enumerated().compactMap { other -> ByteKey? in
                    guard !members.contains(other.offset),
                          other.element.status != .skipped,
                          other.element.doNotTranslate != true,
                          other.element.catalog == item.catalog
                    else { return nil }
                    return ByteKey(other.element.key)
                }

                if groupNeedsSymbols {
                    if SymbolNaming.manualKeySymbolIssue(for: key, in: targetCatalog, additionalKeys: otherPlannedManualKeys) != nil {
                        continue
                    }
                } else if let bare = SymbolNaming.bareName(for: key) {
                    let clashesWithSymbolConsumer = plan.items.enumerated().contains { other in
                        !members.contains(other.offset)
                            && other.element.status != .skipped
                            && other.element.doNotTranslate != true
                            && other.element.catalog == item.catalog
                            && ByteKey(other.element.key) != candidateKey
                            && fileUsesSymbols(other.element.file)
                            && SymbolNaming.bareName(for: other.element.key) == bare
                    }
                    if clashesWithSymbolConsumer { continue }
                }

                for memberIndex in members {
                    plan.items[memberIndex].key = key
                }
                acceptedGroups.insert(group)
            }
        }

        let fixer = Fixer(project: project)
        for index in candidates {
            let table = URL(fileURLWithPath: plan.items[index].catalog).deletingPathExtension().lastPathComponent
            let file = project.root.appendingPathComponent(plan.items[index].file)
            plan.items[index].replacement = Fixer.replacement(
                for: plan.items[index],
                usesSymbols: fileUsesSymbols(plan.items[index].file),
                table: table,
                moduleBundle: fixer.isInSwiftPackage(file)
            )
        }
        return plan
    }

    func systemPrompt() -> String {
        let policy = project.config.keys
        let example: String
        switch policy.style {
        case .dottedCamel: example = "settings.darkMode.toggle"
        case .dottedLower: example = "settings.darkmode.toggle"
        case .dottedSnake: example = "settings.dark_mode.toggle"
        }
        var lines = [
            "You name localization keys for an Apple platform app and write comments for translators.",
            "For each item return a semantic key and a comment.",
            "Key rules: \(policy.minDepth) to \(policy.maxDepth) dot-separated segments, style \(policy.style.rawValue) (example: \(example)). Start with the screen or feature, then what the text is, then its UI role. Do not copy whole sentences into the key.",
            "Comment rules: one or two short sentences saying where the text appears and what it does, plus what each placeholder (%@, %lld, …) stands for. Do not repeat the text itself.",
        ]
        if !policy.scopes.isEmpty {
            lines.append("The first segment must be one of: \(policy.scopes.joined(separator: ", ")).")
        }
        if !policy.forbiddenPrefixes.isEmpty {
            lines.append("Never start a key with: \(policy.forbiddenPrefixes.joined(separator: ", ")).")
        }
        lines.append(#"Reply with only a JSON object: {"keys":[{"id":"…","key":"…","comment":"…"}]}. No markdown."#)
        return lines.joined(separator: "\n")
    }

    func userPrompt(_ items: [FixItem]) -> String {
        let payload: [[String: Any]] = items.map { item in
            var object: [String: Any] = [
                "id": item.id,
                "text": item.sourceValue,
                "uiRole": item.role,
                "api": item.api,
                "file": item.file,
                "suggestedKey": item.key,
            ]
            if let type = item.enclosingType { object["type"] = type }
            if !item.placeholders.isEmpty {
                object["placeholders"] = item.placeholders.map { "\($0.specifier) = \($0.expression)" }
            }
            return object
        }
        let data = (try? JSONSerialization.data(withJSONObject: ["items": payload], options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    struct Suggestion: Equatable {
        var key: String?
        var comment: String?
    }

    static func parse(_ response: String) -> [String: Suggestion] {
        var text = response
        while let start = text.range(of: "<think>"), let end = text.range(of: "</think>", range: start.upperBound..<text.endIndex) {
            text.removeSubrange(start.lowerBound..<end.upperBound)
        }
        guard let first = text.firstIndex(of: "{"), let last = text.lastIndex(of: "}"), first < last,
              let value = try? JSONParser.parse(String(text[first...last])),
              case .array(let list)? = value["keys"] ?? value["items"]
        else { return [:] }
        var result: [String: Suggestion] = [:]
        var conflicting: Set<String> = []
        for element in list {
            guard let id = element["id"]?.stringValue else { continue }
            let suggestion = Suggestion(key: element["key"]?.stringValue, comment: element["comment"]?.stringValue)
            // An id answered twice differently is ambiguous: keep the deterministic key.
            if let previous = result[id], previous != suggestion { conflicting.insert(id) }
            result[id] = suggestion
        }
        for id in conflicting { result[id] = nil }
        return result
    }
}
