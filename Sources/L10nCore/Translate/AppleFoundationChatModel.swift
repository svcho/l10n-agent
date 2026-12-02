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

    public let name: String
    let temperature: Double
    private let backend: Backend

    /// Checks availability first and throws `L10nError.translator` with the reason when the
    /// model cannot run. `availability` and `backend` are test seams.
    public init(temperature: Double, availability: AppleFoundationAvailability = Self.currentAvailability(), backend: Backend? = nil) throws {
        if let message = availability.unavailableMessage { throw L10nError.translator(message) }
        self.name = Self.modelName
        self.temperature = temperature
        self.backend = backend ?? Self.onDeviceBackend
    }

    public func complete(system: String, user: String) async throws -> String {
        try await backend(system, Self.prompt(system: system, user: user), temperature)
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

    static func respond(system: String, user: String, temperature: Double) async throws -> String {
        // Translation is a content transformation: the permissive guardrails avoid false
        // refusals on ordinary UI strings. Still the same on-device system model.
        let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
        let session = LanguageModelSession(model: model, instructions: system)
        do {
            return try await session.respond(to: user, options: GenerationOptions(temperature: temperature)).content
        } catch let error as LanguageModelSession.GenerationError {
            throw L10nError.translator(message(for: error))
        }
    }

    static func message(for error: LanguageModelSession.GenerationError) -> String {
        switch error {
        case .exceededContextWindowSize:
            return "The on-device Apple model's context window was exceeded. Lower translator.batchSize (or pass --batch-size)."
        case .unsupportedLanguageOrLocale:
            return "The on-device Apple model does not support this language. Translate it with provider ollama or openai, or in Xcode."
        case .guardrailViolation, .refusal:
            return "The on-device Apple model refused this batch (\(error.localizedDescription)). Translate these strings with another provider or in Xcode."
        case .assetsUnavailable:
            return "The on-device Apple model's assets are unavailable; it may still be downloading. Try again later."
        case .rateLimited, .concurrentRequests:
            return "The on-device Apple model is busy (\(error.localizedDescription)). Try again shortly."
        default:
            return "The on-device Apple model failed: \(error.localizedDescription)"
        }
    }
}
#endif
