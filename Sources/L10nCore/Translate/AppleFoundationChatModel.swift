import Foundation

#if canImport(FoundationModels)
    import FoundationModels
#endif

/// Whether Apple's on-device model (FoundationModels) can run on this machine.
public enum AppleFoundationAvailability: Equatable, Sendable {
    case available
    /// The Mac does not support Apple Intelligence.
    case deviceNotEligible
    /// Apple Intelligence is turned off in System Settings.
    case appleIntelligenceNotEnabled
    /// The model is still downloading or being set up.
    case modelNotReady
    /// The OS is older than macOS 26.
    case unsupportedOS(String)
    /// This binary was built with an SDK that has no FoundationModels framework.
    case frameworkUnavailable
    /// A reason added by a newer OS that this build does not know.
    case other(String)

    /// Why `provider: apple` cannot run, or nil when it can.
    public var unavailableMessage: String? {
        let alternative = "Use translator.provider: ollama or openai with a local model instead."
        let orAlternative = "or use translator.provider: ollama or openai with a local model."
        switch self {
        case .available:
            return nil
        case .deviceNotEligible:
            return "provider apple: this Mac does not support Apple Intelligence (deviceNotEligible). \(alternative)"
        case .appleIntelligenceNotEnabled:
            return "provider apple: Apple Intelligence is turned off (appleIntelligenceNotEnabled). Turn it on in System Settings > Apple Intelligence & Siri, \(orAlternative)"
        case .modelNotReady:
            return "provider apple: the on-device model is not ready yet (modelNotReady); it may still be downloading. Try again later, \(orAlternative)"
        case .unsupportedOS(let version):
            return "provider apple needs macOS 26 or later with Apple Intelligence; this Mac runs macOS \(version). \(alternative)"
        case .frameworkUnavailable:
            return "provider apple: this l10n-agent build was compiled without the FoundationModels framework (build it with Xcode 26 or later). \(alternative)"
        case .other(let reason):
            return "provider apple: the on-device model is unavailable (\(reason)). \(alternative)"
        }
    }
}

/// Apple's on-device language model through the FoundationModels framework (macOS 26+).
/// Runs in-process: no server, no network. Each request uses a fresh session so the
/// transcript never grows across batches and overflows the small context window.
/// Uses `SystemLanguageModel` only, never Private Cloud Compute.
public struct AppleFoundationChatModel: ChatModel {
    /// The only model this provider offers, recorded in reports.
    public static let modelName = "apple-foundation-model"

    public typealias Backend = @Sendable (_ system: String, _ user: String, _ temperature: Double) async throws -> String
    /// Whether the model supports a locale identifier such as `de` or `pt-BR`.
    public typealias LocaleSupport = @Sendable (_ identifier: String) -> Bool

    public let name: String
    let temperature: Double
    private let backend: Backend
    private let localeSupport: LocaleSupport

    /// Checks availability first and throws `L10nError.translator` with the reason when the
    /// model cannot run. `availability`, `localeSupport` and `backend` are test seams.
    public init(temperature: Double, availability: AppleFoundationAvailability = Self.currentAvailability(), backend: Backend? = nil, localeSupport: LocaleSupport? = nil) throws {
        if let message = availability.unavailableMessage { throw L10nError.translator(message) }
        self.name = Self.modelName
        self.temperature = temperature
        self.backend = backend ?? Self.onDeviceBackend
        self.localeSupport = localeSupport ?? Self.onDeviceLocaleSupport
    }

    public func complete(system: String, user: String) async throws -> String {
        try await backend(system, Self.prompt(system: system, user: user), temperature)
    }

    /// The model does not refuse unsupported languages reliably: asked for Swahili it
    /// answered in English. So locales are checked with `supportsLocale` before any request.
    public func unsupportedLanguageReason(source: String, target: String) -> String? {
        let alternative = "Translate it with provider ollama or openai, or in Xcode."
        if !localeSupport(source) {
            return "Apple's on-device model does not support the source language \(LanguageNames.displayName(source)) (\(source)). \(alternative)"
        }
        if !localeSupport(target) {
            return "Apple's on-device model does not support \(LanguageNames.displayName(target)) (\(target)). \(alternative)"
        }
        return nil
    }

    /// The small on-device model echoes the input unless the task is restated next to it:
    /// with the rules only in the session instructions it returned English source text as
    /// "translations". The rules stay the session instructions and are repeated here.
    static func prompt(system: String, user: String) -> String {
        "\(system)\n\nInput:\n\(user)"
    }

    public static var isAvailableOnThisMachine: Bool { currentAvailability() == .available }

    public static func currentAvailability() -> AppleFoundationAvailability {
        #if canImport(FoundationModels)
            if #available(macOS 26, *) {
                return AppleFoundationBridge.availability()
            }
            let version = ProcessInfo.processInfo.operatingSystemVersion
            return .unsupportedOS("\(version.majorVersion).\(version.minorVersion)")
        #else
            return .frameworkUnavailable
        #endif
    }

    private static let onDeviceLocaleSupport: LocaleSupport = { identifier in
        #if canImport(FoundationModels)
            if #available(macOS 26, *) {
                return AppleFoundationBridge.supportsLocale(identifier)
            }
        #endif
        return false
    }

    private static let onDeviceBackend: Backend = { system, user, temperature in
        #if canImport(FoundationModels)
            if #available(macOS 26, *) {
                return try await AppleFoundationBridge.respond(system: system, user: user, temperature: temperature)
            }
        #endif
        throw L10nError.translator(currentAvailability().unavailableMessage ?? "provider apple is unavailable")
    }
}

#if canImport(FoundationModels)
    @available(macOS 26, *)
    enum AppleFoundationBridge {
        static func availability() -> AppleFoundationAvailability {
            switch SystemLanguageModel.default.availability {
            case .available:
                return .available
            case .unavailable(let reason):
                switch reason {
                case .deviceNotEligible: return .deviceNotEligible
                case .appleIntelligenceNotEnabled: return .appleIntelligenceNotEnabled
                case .modelNotReady: return .modelNotReady
                @unknown default: return .other(String(describing: reason))
                }
            }
        }

        static func supportsLocale(_ identifier: String) -> Bool {
            SystemLanguageModel.default.supportsLocale(Locale(identifier: identifier))
        }

        static func respond(system: String, user: String, temperature: Double) async throws -> String {
            // Translation is a content transformation: the permissive guardrails avoid false
            // refusals on ordinary UI strings. Still the same on-device system model.
            let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
            let session = LanguageModelSession(model: model, instructions: system)
            do {
                return try await session.respond(to: user, options: GenerationOptions(temperature: temperature)).content
            } catch let generationError as LanguageModelSession.GenerationError {
                throw error(for: generationError)
            }
        }

        /// Refusals and context-window overflow are content errors: the engine isolates the
        /// batch into single-item requests. Everything else (assets unavailable, rate limit,
        /// unknown) is fatal and stops the run.
        static func error(for generationError: LanguageModelSession.GenerationError) -> Error {
            switch generationError {
            case .exceededContextWindowSize:
                return TranslatorContentError(
                    "The on-device Apple model's context window (about 4K tokens, prompt included) was exceeded. Lower translator.batchSize (or pass --batch-size). A single string can also be too long on its own (even with batch size 1): translate that key with provider ollama or openai, or in Xcode."
                )
            case .guardrailViolation, .refusal:
                return TranslatorContentError(
                    "The on-device Apple model refused this request (\(generationError.localizedDescription)). Translate these strings with another provider or in Xcode.")
            case .unsupportedLanguageOrLocale:
                return L10nError.translator("The on-device Apple model does not support this language. Translate it with provider ollama or openai, or in Xcode.")
            case .assetsUnavailable:
                return L10nError.translator("The on-device Apple model's assets are unavailable; it may still be downloading. Try again later.")
            case .rateLimited, .concurrentRequests:
                return L10nError.translator("The on-device Apple model is busy (\(generationError.localizedDescription)). Try again shortly.")
            default:
                return L10nError.translator("The on-device Apple model failed: \(generationError.localizedDescription)")
            }
        }
    }
#endif
