import XCTest
@testable import OpenFlowCore

/// Serves canned provider responses so the transcription path can be tested without a network or API key.
final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest, Data) -> (Int, Data))?
    nonisolated(unsafe) static var lastBody = Data()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                body.append(buffer, count: n)
            }
            stream.close()
        }
        Self.lastBody = body
        let (status, data) = Self.handler?(request, body) ?? (500, Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class TranscriptionPipelineTests: XCTestCase {
    private func makeClient() -> OpenAICompatibleClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return OpenAICompatibleClient(baseURL: URL(string: "https://stub.invalid/openai/v1")!, apiKey: "test-key", session: URLSession(configuration: config))
    }

    /// One second of a 440 Hz tone at 16 kHz, encoded exactly like a recording.
    private func toneWAV() -> Data {
        let samples = (0..<16_000).map { Int16(sin(Double($0) * 2 * .pi * 440 / 16_000) * 8_000) }
        return WAVEncoder.encode(samples: samples, sampleRate: 16_000)
    }

    override func tearDown() { StubProtocol.handler = nil }

    func testRecordingIsUploadedAsMultipartWAVAndTextIsTrimmed() async throws {
        StubProtocol.handler = { request, _ in
            XCTAssertEqual(request.url?.path, "/openai/v1/audio/transcriptions")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
            return (200, Data(#"{"text":"  hello from openflow \n"}"#.utf8))
        }
        let wav = toneWAV()
        XCTAssertEqual(wav.count, 44 + 32_000)
        let text = try await makeClient().transcribe(wav: wav, model: "whisper-large-v3-turbo", language: "en", prompt: "OpenFlow, Groq")
        XCTAssertEqual(text, "hello from openflow")
        let body = StubProtocol.lastBody
        XCTAssertNotNil(body.range(of: Data("RIFF".utf8)), "WAV bytes must be in the upload")
        XCTAssertNotNil(body.range(of: Data("WAVE".utf8)))
        let textBody = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(textBody.contains("name=\"model\"\r\n\r\nwhisper-large-v3-turbo"))
        XCTAssertTrue(textBody.contains("name=\"language\"\r\n\r\nen"))
        XCTAssertTrue(textBody.contains("name=\"prompt\"\r\n\r\nOpenFlow, Groq"))
        XCTAssertTrue(textBody.contains("filename=\"audio.wav\""))
    }

    func testRejectedKeyAndRateLimitSurfaceReadableErrors() async {
        StubProtocol.handler = { _, _ in (401, Data(#"{"error":{"message":"Invalid API Key"}}"#.utf8)) }
        do { _ = try await makeClient().transcribe(wav: toneWAV(), model: "m", language: nil, prompt: nil); XCTFail("expected error") }
        catch { XCTAssertEqual(error as? ProviderError, .http(status: 401, message: "Invalid API Key")); XCTAssertTrue(error.localizedDescription.contains("rejected")) }

        StubProtocol.handler = { _, _ in (429, Data(#"{"error":{"message":"Rate limit reached"}}"#.utf8)) }
        do { _ = try await makeClient().transcribe(wav: toneWAV(), model: "m", language: nil, prompt: nil); XCTFail("expected error") }
        catch { XCTAssertEqual(error.localizedDescription, "Provider error 429: Rate limit reached") }
    }

    func testGarbageResponseIsInvalidNotEmptyText() async {
        StubProtocol.handler = { _, _ in (200, Data("<html>gateway</html>".utf8)) }
        do { _ = try await makeClient().transcribe(wav: toneWAV(), model: "m", language: nil, prompt: nil); XCTFail("expected error") }
        catch { XCTAssertEqual(error as? ProviderError, .invalidResponse) }
    }

    func testCleanupChatRoundTripThroughStub() async throws {
        StubProtocol.handler = { request, _ in
            XCTAssertEqual(request.url?.path, "/openai/v1/chat/completions")
            return (200, Data(#"{"choices":[{"message":{"content":"Hello, world."}}]}"#.utf8))
        }
        let reply = try await makeClient().chat(model: "llama-3.3-70b-versatile", messages: [ChatMessage(role: "user", content: "hello world")])
        XCTAssertEqual(reply, "Hello, world.")
    }
}
