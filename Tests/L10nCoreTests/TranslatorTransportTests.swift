import Foundation
import Testing

@testable import L10nCore

/// A translator server that is not running must read as a short `L10nError.translator`,
/// never as a raw `NSError` dump. Port 1 on the loopback interface refuses connections,
/// so these tests stay offline.
@Suite("Translator transport errors")
struct TranslatorTransportTests {
    let closed = URL(string: "http://127.0.0.1:1")!

    func translatorMessage(_ body: () async throws -> Void) async -> String? {
        do {
            try await body()
            return nil
        } catch let L10nError.translator(message) {
            return message
        } catch {
            Issue.record("expected L10nError.translator, got \(error)")
            return nil
        }
    }

    @Test func unreachableOllamaListingUsesTheFriendlyMessage() async {
        let message = await translatorMessage { _ = try await OllamaChatModel.installedModels(baseURL: closed, timeout: 2) }
        #expect(message == "Ollama is not reachable at http://127.0.0.1:1. Start it with `ollama serve`.")
    }

    @Test func unreachableOpenAIListingUsesTheFriendlyMessage() async {
        let message = await translatorMessage { _ = try await OpenAICompatibleChatModel.availableModels(baseURL: closed, timeout: 2) }
        #expect(message == "No OpenAI-compatible server is reachable at http://127.0.0.1:1.")
    }

    @Test func unreachableChatRequestIsATranslatorError() async {
        let model = OpenAICompatibleChatModel(baseURL: closed, model: "m", temperature: 0, timeout: 2)
        let message = await translatorMessage { _ = try await model.complete(system: "s", user: "u") }
        #expect(message?.hasPrefix("Could not reach http://127.0.0.1:1: ") == true)
        #expect(message?.contains("NSURLErrorDomain") == false)
    }
}

@Suite("Translator endpoint text")
struct TranslatorEndpointTests {
    @Test func endpointDropsPathAndKeepsIPv6Brackets() {
        #expect(HTTP.endpoint(URL(string: "http://localhost:11434/api/tags")!) == "http://localhost:11434")
        #expect(HTTP.endpoint(URL(string: "http://[::1]:1234/v1/models?x=1")!) == "http://[::1]:1234")
        #expect(HTTP.endpoint(URL(string: "https://user:pw@example.com/v1")!) == "https://example.com")
    }
}
