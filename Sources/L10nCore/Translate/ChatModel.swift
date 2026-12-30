import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The translator rejected the request content, not the transport or configuration:
/// a refusal, an exceeded context window, or HTTP 400/413/422. The engine isolates the
/// batch into single-item requests for these and records per-item failures instead of
/// aborting the run. Transport, authentication and configuration errors stay
/// `L10nError.translator` and stop the run at the first request.
public struct TranslatorContentError: Error, CustomStringConvertible, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String { message }
}

/// A chat-completion backend. Implementations must stay on the local machine unless
/// the user opts into remote endpoints.
public protocol ChatModel: Sendable {
    /// Human-readable model identifier recorded in reports.
    var name: String { get }
    func complete(system: String, user: String) async throws -> String
    /// Why this model cannot translate from `source` into `target` (both locale
    /// identifiers), or nil when it can or cannot tell. Checked once per target locale
    /// before anything is sent; an unsupported locale is reported and nothing is written for it.
    func unsupportedLanguageReason(source: String, target: String) -> String?
}

extension ChatModel {
    public func unsupportedLanguageReason(source: String, target: String) -> String? { nil }
}

/// Test double: answers from a closure.
public struct ScriptedChatModel: ChatModel {
    public let name: String
    private let handler: @Sendable (String, String) async throws -> String

    public init(name: String = "scripted", handler: @escaping @Sendable (_ system: String, _ user: String) async throws -> String) {
        self.name = name
        self.handler = handler
    }

    public func complete(system: String, user: String) async throws -> String {
        try await handler(system, user)
    }
}

public enum HTTP {
    /// HTTP 400 (bad request), 413 (payload too large) and 422 (unprocessable entity) mean
    /// the request content was rejected, not that the server or credentials are broken.
    /// The engine retries those as single-item requests; every other status stays fatal.
    static func httpError(status: Int, text: String, server: String) -> Error {
        let message = "\(server) returned HTTP \(status): \(text.prefix(300))"
        if status == 400 || status == 413 || status == 422 {
            return TranslatorContentError(message)
        }
        return L10nError.translator(message)
    }

    static func postJSON(_ url: URL, body: [String: Any], timeout: TimeInterval) async throws -> (Int, Any?, String) {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if url.path.hasPrefix("/v1/"), let key = ProcessInfo.processInfo.environment["L10N_AGENT_API_KEY"], !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await send(request, timeout: timeout)
        } catch let failure as TransportFailure {
            switch failure {
            case .timedOut(let target, let seconds):
                throw L10nError.translator(
                    "\(target) did not answer within \(seconds) seconds. Raise translator.timeoutSeconds or lower translator.batchSize for a slow model.")
            case .unreachable(let target, let reason):
                throw L10nError.translator("Could not reach \(target): \(reason) Is the translator server running?")
            }
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let text = String(data: data, encoding: .utf8) ?? ""
        return (status, try? JSONSerialization.jsonObject(with: data), text)
    }

    static func getJSON(_ url: URL, timeout: TimeInterval) async throws -> Any? {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        if url.path.hasPrefix("/v1/"), let key = ProcessInfo.processInfo.environment["L10N_AGENT_API_KEY"], !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await send(request, timeout: timeout)
        } catch TransportFailure.timedOut(let target, let seconds) {
            // Model listing uses a short fixed deadline, not translator.timeoutSeconds.
            throw L10nError.translator("\(target) did not list its models within \(seconds) seconds. Is it overloaded or still starting?")
        } catch is TransportFailure {
            // Unreachable servers read as nil so callers report them in their own words.
            return nil
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    /// Whether a server answers at `url` at all: any HTTP response, even an error status,
    /// counts as reachable. Throws a one-line translator error otherwise.
    static func probe(_ url: URL, timeout: TimeInterval, unreachable: String) async throws {
        do {
            // HEAD: the status line is the whole answer, so no body can keep the probe waiting.
            var request = URLRequest(url: url, timeoutInterval: timeout)
            request.httpMethod = "HEAD"
            try await receiveHeaders(request, timeout: timeout)
        } catch TransportFailure.timedOut(let target, let seconds) {
            throw L10nError.translator("\(target) did not answer within \(seconds) seconds. Is it overloaded or still starting?")
        } catch is TransportFailure {
            throw L10nError.translator(unreachable)
        }
    }

    /// Why a request never got an HTTP response. Cancellation stays `CancellationError`.
    enum TransportFailure: Error {
        case timedOut(target: String, seconds: Int)
        case unreachable(target: String, reason: String)
    }

    /// Sends a request, classifying transport failures so callers can report them in one
    /// line instead of a raw `NSError` dump.
    private static func send(_ request: URLRequest, timeout: TimeInterval) async throws -> (Data, URLResponse) {
        let session = session(timeout)
        // A session retains its delegate until invalidated; one session per request.
        defer { session.finishTasksAndInvalidate() }
        return try await classifyingTransportErrors(request, timeout: timeout) { try await session.data(for: request) }
    }

    /// Waits only for the response headers, then cancels the body.
    private static func receiveHeaders(_ request: URLRequest, timeout: TimeInterval) async throws {
        let session = session(timeout)
        defer { session.invalidateAndCancel() }
        _ = try await classifyingTransportErrors(request, timeout: timeout) { try await session.bytes(for: request).1 }
    }

    private static func classifyingTransportErrors<T>(_ request: URLRequest, timeout: TimeInterval, _ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch {
            // URL loading errors may arrive as URLError or as a plain NSError in its domain.
            let nsError = error as NSError
            guard nsError.domain == NSURLErrorDomain else { throw error }
            if nsError.code == NSURLErrorCancelled || Task.isCancelled { throw CancellationError() }
            let target = request.url.map(endpoint) ?? "the translator"
            if nsError.code == NSURLErrorTimedOut { throw TransportFailure.timedOut(target: target, seconds: Int(timeout.rounded(.up))) }
            throw TransportFailure.unreachable(target: target, reason: nsError.localizedDescription)
        }
    }

    /// Redirects are never followed: a 3xx is returned as the response. Following one could
    /// resend a request body (strings to translate) to a host the local-only check never saw.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    /// Scheme, host and port of `url` (no path, query or credentials).
    static func endpoint(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return url.absoluteString }
        components.user = nil
        components.password = nil
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.string ?? url.absoluteString
    }

    private static func session(_ timeout: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    public static func isLocal(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]" || host.hasSuffix(".localhost")
    }
}

/// Ollama native API (`/api/chat`). Disables thinking and parses JSON from plain text,
/// because many local models (for example MLX builds) reject structured output.
public struct OllamaChatModel: ChatModel {
    public let name: String
    let baseURL: URL
    let temperature: Double
    let timeout: TimeInterval

    public init(baseURL: URL, model: String, temperature: Double, timeout: TimeInterval) {
        self.baseURL = baseURL
        self.name = model
        self.temperature = temperature
        self.timeout = timeout
    }

    public struct InstalledModel: Sendable, Equatable {
        public var name: String
        public var isRemote: Bool
    }

    public static func installedModels(baseURL: URL, timeout: TimeInterval = 5) async throws -> [InstalledModel] {
        guard let json = try await HTTP.getJSON(baseURL.appendingPathComponent("api/tags"), timeout: timeout) as? [String: Any],
            let models = json["models"] as? [[String: Any]]
        else { throw L10nError.translator("Ollama is not reachable at \(HTTP.endpoint(baseURL)). Start it with `ollama serve`.") }
        return models.compactMap { model in
            guard let name = model["name"] as? String else { return nil }
            let remote = model["remote_host"] != nil || isCloudName(name)
            return InstalledModel(name: name, isRemote: remote)
        }
    }

    /// Ollama names cloud models `name:cloud` or `name-cloud`.
    public static func isCloudName(_ name: String) -> Bool {
        name.hasSuffix(":cloud") || name.hasSuffix("-cloud")
    }

    public func complete(system: String, user: String) async throws -> String {
        var body: [String: Any] = [
            "model": name,
            "stream": false,
            "think": false,
            "options": ["temperature": temperature],
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
        ]
        var (status, json, text) = try await HTTP.postJSON(baseURL.appendingPathComponent("api/chat"), body: body, timeout: timeout)
        if status == 400, text.lowercased().contains("think") {
            body["think"] = nil
            (status, json, text) = try await HTTP.postJSON(baseURL.appendingPathComponent("api/chat"), body: body, timeout: timeout)
        }
        guard (200..<300).contains(status) else {
            throw HTTP.httpError(status: status, text: text, server: "Ollama")
        }
        guard let object = json as? [String: Any], let message = object["message"] as? [String: Any],
            let content = message["content"] as? String
        else { throw L10nError.translator("Ollama returned an unexpected response") }
        return content
    }
}

/// Any OpenAI-compatible server (LM Studio, llama.cpp server, vLLM): `/v1/chat/completions`.
public struct OpenAICompatibleChatModel: ChatModel {
    public let name: String
    let baseURL: URL
    let temperature: Double
    let timeout: TimeInterval

    public init(baseURL: URL, model: String, temperature: Double, timeout: TimeInterval) {
        self.baseURL = baseURL
        self.name = model
        self.temperature = temperature
        self.timeout = timeout
    }

    public static func availableModels(baseURL: URL, timeout: TimeInterval = 5) async throws -> [String] {
        guard let json = try await HTTP.getJSON(baseURL.appendingPathComponent("v1/models"), timeout: timeout) as? [String: Any],
            let models = json["data"] as? [[String: Any]]
        else { throw L10nError.translator("No OpenAI-compatible server is reachable at \(HTTP.endpoint(baseURL)).") }
        return models.compactMap { $0["id"] as? String }
    }

    public func complete(system: String, user: String) async throws -> String {
        let body: [String: Any] = [
            "model": name,
            "temperature": temperature,
            "stream": false,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
        ]
        let (status, json, text) = try await HTTP.postJSON(baseURL.appendingPathComponent("v1/chat/completions"), body: body, timeout: timeout)
        guard (200..<300).contains(status) else {
            throw HTTP.httpError(status: status, text: text, server: "Server")
        }
        guard let object = json as? [String: Any], let choices = object["choices"] as? [[String: Any]],
            let message = choices.first?["message"] as? [String: Any], let content = message["content"] as? String
        else { throw L10nError.translator("Server returned an unexpected response") }
        return content
    }
}

public enum ChatModelFactory {
    /// Whether strings sent to this translator leave the machine: a non-localhost endpoint
    /// or an Ollama cloud model. The Apple provider runs on-device and never is.
    public static func isRemote(_ config: TranslatorConfig, model: String) async -> Bool {
        if config.provider == .apple { return false }
        guard let baseURL = URL(string: config.baseURL), HTTP.isLocal(baseURL) else { return true }
        if OllamaChatModel.isCloudName(model) { return true }
        guard config.provider == .ollama, let installed = try? await OllamaChatModel.installedModels(baseURL: baseURL) else { return false }
        return installed.first { $0.name == model }?.isRemote ?? false
    }

    /// Builds the configured backend, refusing remote endpoints and cloud models unless allowed.
    public static func make(_ config: TranslatorConfig, modelOverride: String? = nil) async throws -> ChatModel {
        // In-process model: baseURL and allowRemote do not apply.
        if config.provider == .apple { return try makeApple(config, modelOverride: modelOverride) }
        guard let baseURL = URL(string: config.baseURL), baseURL.scheme != nil else {
            throw L10nError.config("translator.baseURL is not a valid URL: \(config.baseURL)")
        }
        // A cloned repository's config alone must not be able to send strings (or the
        // user's API key) off the machine: remote use also needs a user-level opt-in.
        let remoteAllowed = config.allowRemote && ProcessInfo.processInfo.environment["L10N_AGENT_ALLOW_REMOTE"] == "1"
        if !remoteAllowed, !HTTP.isLocal(baseURL) {
            throw L10nError.config(
                "translator.baseURL \(config.baseURL) is not on this machine. To send strings to it, set translator.allowRemote: true and export L10N_AGENT_ALLOW_REMOTE=1.")
        }
        let requested = modelOverride ?? config.model
        switch config.provider {
        case .ollama:
            let installed = try await OllamaChatModel.installedModels(baseURL: baseURL)
            let model: String
            if let requested {
                if let match = installed.first(where: { $0.name == requested || $0.name == requested + ":latest" }) {
                    if match.isRemote, !remoteAllowed {
                        throw L10nError.config(
                            "Ollama model \(match.name) runs in the cloud. Choose a local model, or set translator.allowRemote: true and export L10N_AGENT_ALLOW_REMOTE=1.")
                    }
                    model = match.name
                } else {
                    throw L10nError.config("Ollama model \(requested) is not installed. Run `ollama pull \(requested)`.")
                }
            } else {
                guard let local = installed.first(where: { !$0.isRemote }) else {
                    throw L10nError.config("No local Ollama model is installed. Run `ollama pull <model>` and set translator.model.")
                }
                model = local.name
            }
            return OllamaChatModel(baseURL: baseURL, model: model, temperature: config.temperature, timeout: config.timeoutSeconds)
        case .openai:
            let model: String
            if let requested {
                model = requested
            } else {
                guard let first = try await OpenAICompatibleChatModel.availableModels(baseURL: baseURL).first else {
                    throw L10nError.config("The server at \(config.baseURL) lists no models; set translator.model.")
                }
                model = first
            }
            return OpenAICompatibleChatModel(baseURL: baseURL, model: model, temperature: config.temperature, timeout: config.timeoutSeconds)
        case .apple:
            return try makeApple(config, modelOverride: modelOverride)
        }
    }

    static func makeApple(_ config: TranslatorConfig, modelOverride: String?, availability: AppleFoundationAvailability = AppleFoundationChatModel.currentAvailability()) throws
        -> ChatModel
    {
        if let requested = modelOverride ?? config.model, requested != AppleFoundationChatModel.modelName {
            throw L10nError.config(
                "provider apple has a single on-device model (\(AppleFoundationChatModel.modelName)); remove translator.model / --model \(requested), or choose provider ollama or openai."
            )
        }
        return try AppleFoundationChatModel(temperature: config.temperature, availability: availability)
    }
}
