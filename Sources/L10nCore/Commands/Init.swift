import Foundation

public struct InitResult: Codable, Equatable, Sendable {
    public var configPath: String
    public var createdConfig: Bool
    public var baselined: Int
    public var notes: [String]
}

public enum InitCommand {
    /// Writes `.l10n-agent.yml` with detected settings and records fingerprints for the
    /// translations that have none, so later source edits are detected. Running it again
    /// never approves anything: recorded fingerprints stay, and with them stale findings.
    public static func run(root: URL, model: String? = nil, force: Bool = false, allowRemote: Bool = false) async throws -> InitResult {
        try await run(root: root, model: model, force: force, allowRemote: allowRemote, appleAvailable: { AppleFoundationChatModel.isAvailableOnThisMachine })
    }

    /// `installedModels` and `appleAvailable` are test seams for the model detection.
    static func run(
        root: URL, model: String?, force: Bool, allowRemote: Bool,
        installedModels: (URL) async throws -> [OllamaChatModel.InstalledModel] = { try await OllamaChatModel.installedModels(baseURL: $0) },
        appleAvailable: () -> Bool
    ) async throws -> InitResult {
        let project = try Project.discover(root: root)
        let configURL = project.root.appendingPathComponent(L10nConfig.fileName)
        var notes: [String] = []
        var created = false

        // Detect settings (and probe a local model) before taking the lock.
        let needsConfig = !FileManager.default.fileExists(atPath: configURL.path) || force
        // A malformed catalog stops init before anything is written.
        let catalogs = try project.loadCatalogs()
        let locales = project.targetLocales(catalogs: catalogs)
        var detectedModel = model
        if needsConfig, detectedModel == nil, let baseURL = URL(string: project.config.translator.baseURL), HTTP.isLocal(baseURL),
            let installed = try? await installedModels(baseURL)
        {
            detectedModel = installed.first { !$0.isRemote }?.name
        }

        // Without a local Ollama model, Apple's on-device model needs no setup at all.
        let provider: TranslatorConfig.Provider = needsConfig && detectedModel == nil && appleAvailable() ? .apple : .ollama

        var remoteModel = false
        if needsConfig, let detectedModel {
            remoteModel = await ChatModelFactory.isRemote(project.config.translator, model: detectedModel)
        }
        let keyPolicy = inferKeyPolicy(catalogs)

        // Every write below happens under one project lock, and all of them or none.
        let baselined: Int = try ProjectLock.withLock(root: project.root) {
            // A malformed store stops init before anything is written, too.
            _ = try FingerprintStore.load(root: project.root)
            var transaction = FileTransaction()
            do {
                if needsConfig {
                    let config = configTemplate(
                        sourceLanguage: project.sourceLanguage,
                        locales: locales,
                        catalog: unambiguousCatalog(project).map(project.relativePath),
                        provider: provider,
                        model: detectedModel,
                        allowRemote: allowRemote,
                        keys: keyPolicy
                    )
                    if force {
                        try transaction.write(Data(config.utf8), to: configURL)
                        created = true
                    } else {
                        // The probe takes seconds: a config written meanwhile is not ours to replace.
                        created = try transaction.create(Data(config.utf8), at: configURL)
                    }
                }
                let ignore = project.root.appendingPathComponent(".l10n-agent/.gitignore")
                if !FileManager.default.fileExists(atPath: ignore.path) {
                    try transaction.write(Data("lock\n".utf8), to: ignore)
                }
                // Reads the config written above.
                return try TranslationEngine(project: try Project.discover(root: root)).recordMissingFingerprints(in: &transaction)
            } catch {
                transaction.rollBack()
                throw error
            }
        }
        if created {
            if remoteModel, allowRemote {
                notes.append(
                    "\(detectedModel ?? "The model") runs remotely: strings are sent off this machine. Wrote translator.allowRemote: true; every run also needs `export L10N_AGENT_ALLOW_REMOTE=1`."
                )
            } else if remoteModel {
                notes.append(
                    "\(detectedModel ?? "The model") runs remotely, so translate refuses it. To send strings off this machine, re-run init with --allow-remote (or set translator.allowRemote: true) and export L10N_AGENT_ALLOW_REMOTE=1."
                )
            }
            if keyPolicy != KeyPolicy() {
                notes.append(
                    "Key style inferred from \(catalogs.flatMap(\.entries).filter { $0.entry.isManual }.count) existing manual keys: \(keyPolicy.style.rawValue), \(keyPolicy.minDepth)-\(keyPolicy.maxDepth) segments."
                )
            }
            if locales.isEmpty {
                notes.append("No target locales detected. Add languages in Xcode (Project > Info > Localizations) or list them under `locales:`.")
            }
            if provider == .apple {
                notes.append(
                    "No local Ollama model found; configured Apple's on-device model (translator.provider: apple, batchSize \(TranslatorConfig.defaultBatchSize(for: .apple))). For higher quality, install a larger local model (e.g. `ollama pull qwen3`) and switch to provider: ollama."
                )
            } else if detectedModel == nil {
                notes.append("No local Ollama model found. Install one (e.g. `ollama pull qwen3`) and set translator.model.")
            }
        } else {
            notes.append("\(L10nConfig.fileName) already exists; left unchanged (use --force to overwrite).")
        }
        notes.append("Add a Run Script build phase to see findings in Xcode: l10n-agent lint --format xcode --path \"$SRCROOT\" || true")
        return InitResult(configPath: project.relativePath(configURL), createdConfig: created, baselined: baselined, notes: notes)
    }

    /// Only pin `catalog:` when the project has a single candidate; otherwise per-file
    /// target resolution must stay active.
    static func unambiguousCatalog(_ project: Project) -> URL? {
        let localizable = project.catalogURLs.filter { $0.lastPathComponent == "Localizable.xcstrings" }
        if localizable.count == 1 { return localizable[0] }
        if localizable.isEmpty, project.catalogURLs.count == 1 { return project.catalogURLs[0] }
        return nil
    }

    /// The key style and depth that fit most existing manual keys, so a project with an
    /// established scheme does not start with hundreds of key-style warnings.
    static func inferKeyPolicy(_ catalogs: [StringCatalog]) -> KeyPolicy {
        var policy = KeyPolicy()
        let keys = catalogs.flatMap(\.entries).filter { $0.entry.isManual }.map(\.key)
        guard keys.count >= 5 else { return policy }
        let fitting = KeyStyle.allCases.map { style in (style, keys.filter(style.matches).count) }
        // Prefer the default style unless another one fits clearly more keys.
        let camel = fitting.first { $0.0 == .dottedCamel }!.1
        if let best = fitting.max(by: { $0.1 < $1.1 }), best.1 > camel { policy.style = best.0 }
        let depths = keys.map { $0.split(separator: ".", omittingEmptySubsequences: false).count }.sorted()
        // Existing keys are approved: cover all of them, never below the defaults.
        policy.maxDepth = max(policy.maxDepth, min(depths.last ?? policy.maxDepth, 10))
        policy.minDepth = min(policy.minDepth, max(1, depths.first ?? policy.minDepth))
        return policy
    }

    static func configTemplate(
        sourceLanguage: String, locales: [String], catalog: String?, provider: TranslatorConfig.Provider = .ollama, model: String?, allowRemote: Bool = false,
        keys: KeyPolicy = KeyPolicy()
    ) -> String {
        func yamlList(_ values: [String]) -> String {
            values.isEmpty ? "[]" : "[" + values.map { "\"\($0)\"" }.joined(separator: ", ") + "]"
        }
        let translator: String
        if provider == .apple {
            translator = """
                  provider: apple            # ollama | openai (LM Studio, llama.cpp, vLLM) | apple (on-device, macOS 26+)
                  # baseURL, model and timeoutSeconds are not used by apple
                  batchSize: \(TranslatorConfig.defaultBatchSize(for: .apple))               # small context window on the on-device model
                """
        } else {
            translator = """
                  provider: ollama           # ollama | openai (LM Studio, llama.cpp, vLLM) | apple (on-device, macOS 26+)
                  baseURL: http://localhost:11434
                  \(model.map { "model: \"\($0)\"" } ?? "# model: qwen3")
                  batchSize: \(TranslatorConfig.defaultBatchSize(for: .ollama))
                """
        }
        return """
            # l10n-agent configuration. All keys are optional.
            sourceLanguage: \(sourceLanguage)
            # Languages to translate into. Defaults to the Xcode project's knownRegions.
            \(locales.isEmpty ? "# locales: [de, ja]" : "locales: \(yamlList(locales))")
            \(catalog.map { "# Catalog that receives new keys from `fix`.\ncatalog: \"\($0)\"" } ?? "# catalog: App/Localizable.xcstrings")
            # auto: generated symbols when STRING_CATALOG_GENERATE_SYMBOLS = YES, else String(localized:) literals.
            codeStyle: auto
            # Report English-text keys such as Text("Welcome") and propose semantic keys.
            semanticKeys: true
            keys:
              style: \(keys.style.rawValue)        # dotted.camel | dotted.lower | dotted.snake
              minDepth: \(keys.minDepth)
              maxDepth: \(keys.maxDepth)
              scopes: []                 # allowed first segments, e.g. [onboarding, settings, common]
              forbiddenPrefixes: ["tmp.", "debug.", "test."]
              dynamicPrefixes: []        # keys built at runtime, e.g. ["onboarding.step"]; never reported unused
            exclude: ["**/Tests/**", "**/Preview Content/**"]
            rules: {}                    # e.g. { L10N105: off, L10N101: error }
            glossary: {}                 # e.g. { "Acme Cloud": { de: "Acme Cloud" }, account: { de: [Konto, Konten] } }
            translator:
            \(translator)
              allowRemote: \(allowRemote)          # remote endpoints and :cloud models also need L10N_AGENT_ALLOW_REMOTE=1
              instructions: {}           # style guide for the model, e.g. { de: "Use informal du." }

            """
    }
}
