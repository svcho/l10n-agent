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

    @Test func doctorProbesAnOpenAIServerWithAnExplicitModel() async throws {
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [de]\ntranslator:\n  provider: openai\n  baseURL: http://127.0.0.1:1\n  model: m\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON(["home.title": TestSupport.manual("Home")]),
        ])
        let report = await DoctorCommand.run(project: try Project.discover(root: root))
        let translator = try #require(report.checks.first { $0.name == "translator" })
        #expect(translator.status == .warning)
        #expect(translator.detail.contains("No OpenAI-compatible server is reachable at http://127.0.0.1:1."))
    }

    @Test func redirectsAreNeverFollowed() async throws {
        // The redirect target never answers; following it would time out instead.
        let silent = try SilentServer()
        let server = try OneShotServer(
            reply: "HTTP/1.1 307 Temporary Redirect\r\nLocation: \(silent.url.absoluteString)/v1/chat/completions\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        let model = OpenAICompatibleChatModel(baseURL: server.url, model: "m", temperature: 0, timeout: 2)
        let message = await translatorMessage { _ = try await model.complete(system: "s", user: "u") }
        #expect(message?.hasPrefix("Server returned HTTP 307") == true, "\(message ?? "no error")")
    }

    @Test func probeNeedsOnlyTheResponseHeaders() async throws {
        // Headers promise a body that never comes; waiting for it would time out. Without a
        // Content-Type, CFNetwork sniffs the body before delivering the response.
        let server = try OneShotServer(reply: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 1000\r\n\r\n{", holdSeconds: 4)
        try await HTTP.probe(server.url.appendingPathComponent("v1/models"), timeout: 2, unreachable: "unreachable")
    }

    @Test func doctorAcceptsAServerWithoutAModelList() async throws {
        let server = try OneShotServer()
        let root = try TestSupport.makeProject([
            ".l10n-agent.yml": "locales: [de]\ntranslator:\n  provider: openai\n  baseURL: \(server.url.absoluteString)\n  model: m\n",
            "App/Localizable.xcstrings": TestSupport.catalogJSON(["home.title": TestSupport.manual("Home")]),
        ])
        let report = await DoctorCommand.run(project: try Project.discover(root: root))
        let translator = try #require(report.checks.first { $0.name == "translator" })
        #expect(translator.status == .ok, "\(translator.detail)")
    }
}

/// A loopback listener that never accepts: connections complete in the kernel backlog
/// and requests hang until they time out. Stays offline.
final class SilentServer {
    let fd: Int32
    let port: UInt16

    init() throws {
        (fd, port) = try Self.open()
    }

    /// A listening loopback socket on an ephemeral port.
    static func open() throws -> (fd: Int32, port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) == 0 && listen(fd, 8) == 0 && getsockname(fd, $0, &length) == 0 }
        }
        guard fd >= 0, bound else {
            if fd >= 0 { close(fd) }
            throw POSIXError(.EADDRNOTAVAIL)
        }
        return (fd, UInt16(bigEndian: address.sin_port))
    }

    var url: URL { URL(string: "http://127.0.0.1:\(port)")! }

    deinit { close(fd) }
}

/// A loopback server that answers one request with a fixed reply and then closes. The
/// serving thread owns the listening socket, so its descriptor is never closed while
/// `accept` still waits on it (a reused descriptor could steal another test's connection).
struct OneShotServer {
    let url: URL

    /// `holdSeconds` keeps the connection open after the reply (a body that never arrives).
    init(reply text: String = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", holdSeconds: UInt32 = 0) throws {
        let listener = try SilentServer.open()
        url = URL(string: "http://127.0.0.1:\(listener.port)")!
        Thread.detachNewThread {
            let client = accept(listener.fd, nil, nil)
            if client >= 0 {
                var buffer = [UInt8](repeating: 0, count: 4096)
                _ = read(client, &buffer, buffer.count)
                let reply = Array(text.utf8)
                _ = reply.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
                if holdSeconds > 0 { sleep(holdSeconds) }
                close(client)
            }
            close(listener.fd)
        }
    }
}

@Suite("Translator timeouts")
struct TranslatorTimeoutTests {
    @Test func chatTimeoutNamesTheConfigKnobs() async throws {
        let server = try SilentServer()
        let model = OpenAICompatibleChatModel(baseURL: server.url, model: "m", temperature: 0, timeout: 1)
        do {
            _ = try await model.complete(system: "s", user: "u")
            Issue.record("expected a timeout")
        } catch let L10nError.translator(message) {
            #expect(message == "\(server.url.absoluteString) did not answer within 1 seconds. Raise translator.timeoutSeconds or lower translator.batchSize for a slow model.")
        }
    }

    @Test func listingTimeoutIsNotReportedAsUnreachable() async throws {
        let server = try SilentServer()
        do {
            _ = try await OllamaChatModel.installedModels(baseURL: server.url, timeout: 1)
            Issue.record("expected a timeout")
        } catch let L10nError.translator(message) {
            #expect(message == "\(server.url.absoluteString) did not list its models within 1 seconds. Is it overloaded or still starting?")
        }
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
