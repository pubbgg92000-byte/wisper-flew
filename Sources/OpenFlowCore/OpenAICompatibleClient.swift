import Foundation

public enum ProviderError: LocalizedError, Equatable, Sendable {
    case missingKey(String)
    case http(status: Int, message: String)
    case invalidResponse
    case emptyResult
    /// The model stopped because it ran out of output tokens, so its text is cut off and must not be used.
    case truncated

    public var errorDescription: String? {
        switch self {
        case .missingKey(let provider): "Add your \(provider) API key in OpenFlow → AI."
        case .http(let status, let message):
            status == 401 ? "The API key was rejected (401). Check it in OpenFlow → AI." : "Provider error \(status): \(message)"
        case .invalidResponse: "The provider returned an unexpected response."
        case .emptyResult: "The provider returned no text."
        case .truncated: "The model ran out of output tokens, so its reply was cut off."
        }
    }
}

public struct ChatMessage: Codable, Sendable, Equatable {
    public var role: String
    public var content: String
    public init(role: String, content: String) { self.role = role; self.content = content }
}

/// Minimal client for OpenAI-compatible `/audio/transcriptions`, `/chat/completions` and `/models`.
/// The API key only ever lives in the Authorization header of outgoing requests.
public struct OpenAICompatibleClient: Sendable {
    public let baseURL: URL
    private let apiKey: String
    private let session: URLSession

    public init(baseURL: URL, apiKey: String, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.session = session
    }

    // MARK: Request builders (pure, unit-tested)

    public static func makeTranscriptionRequest(
        baseURL: URL, apiKey: String, audio: Data, filename: String = "audio.wav", mimeType: String = "audio/wav",
        model: String, language: String?, prompt: String?, timeout: TimeInterval, boundary: String = "OpenFlow-\(UUID().uuidString)"
    ) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent("audio/transcriptions"), timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        // verbose_json adds per-segment confidence (no_speech_prob), which is used to drop invented text on silence.
        // Only the Whisper models support it; OpenAI's gpt-4o-transcribe models accept plain json only.
        let format = supportsVerboseJSON(model: model) ? "verbose_json" : "json"
        var fields: [(String, String)] = [("model", model), ("response_format", format), ("temperature", "0")]
        if let language { fields.append(("language", language)) }
        if let prompt, !prompt.isEmpty { fields.append(("prompt", prompt)) }
        request.httpBody = MultipartFormData.build(boundary: boundary, fields: fields, file: (name: "file", filename: filename, mimeType: mimeType, data: audio))
        return request
    }

    public static func supportsVerboseJSON(model: String) -> Bool { model.lowercased().hasPrefix("whisper") }

    public static func makeChatRequest(
        baseURL: URL, apiKey: String, model: String, messages: [ChatMessage], timeout: TimeInterval
    ) throws -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent("chat/completions"), timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "model": model,
            "messages": messages.map { ["role": $0.role, "content": $0.content] },
            "stream": false
        ]
        let lower = model.lowercased()
        let isReasoningFamily = lower.hasPrefix("gpt-5") || lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.hasPrefix("o4")
        if !isReasoningFamily { body["temperature"] = 0.1 }
        if lower.contains("gpt-oss") {
            // Keep hidden reasoning short so cleanup stays fast.
            body["reasoning_effort"] = "low"
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    // MARK: Network calls

    /// Opens the encrypted connection ahead of time, while the user is still speaking, so the upload does not wait for
    /// it. Sends no key and no content; the answer is ignored.
    public static func preconnect(baseURL: URL, session: URLSession = .shared) {
        var request = URLRequest(url: baseURL.appendingPathComponent("models"), timeoutInterval: 5)
        request.httpMethod = "HEAD"
        session.dataTask(with: request).resume()
    }

    public func transcribe(wav: Data, model: String, language: String?, prompt: String?, timeout: TimeInterval = 30) async throws -> String {
        try await transcribeDetailed(wav: wav, model: model, language: language, prompt: prompt, timeout: timeout).text
    }

    /// Transcribes with one automatic retry for a transient network failure (timeout, dropped connection, 429/5xx).
    public func transcribeDetailed(wav: Data, model: String, language: String?, prompt: String?, timeout: TimeInterval = 30) async throws -> TranscriptionResult {
        let request = Self.makeTranscriptionRequest(baseURL: baseURL, apiKey: apiKey, audio: wav, model: model, language: language, prompt: prompt, timeout: timeout)
        let data: Data
        do {
            data = try await perform(request)
        } catch where Self.isTransient(error) {
            try await Task.sleep(nanoseconds: 700_000_000)
            data = try await perform(request)
        }
        return try Self.parseTranscription(data)
    }

    public static func isTransient(_ error: Error) -> Bool {
        if let provider = error as? ProviderError, case .http(let status, _) = provider {
            return status == 429 || (500..<600).contains(status)
        }
        guard let url = error as? URLError else { return false }
        return [.timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet, .cannotFindHost].contains(url.code)
    }

    public static func parseTranscription(_ data: Data) throws -> TranscriptionResult {
        struct Response: Decodable {
            struct Segment: Decodable {
                let text: String?
                let no_speech_prob: Double?
                let avg_logprob: Double?
                let compression_ratio: Double?
            }
            let text: String
            let segments: [Segment]?
        }
        guard let decoded = try? JSONDecoder().decode(Response.self, from: data) else { throw ProviderError.invalidResponse }
        let segments = (decoded.segments ?? []).map {
            TranscriptionSegment(text: $0.text ?? "", noSpeechProb: $0.no_speech_prob, avgLogprob: $0.avg_logprob, compressionRatio: $0.compression_ratio)
        }
        return TranscriptionResult(text: decoded.text.trimmingCharacters(in: .whitespacesAndNewlines), segments: segments)
    }

    public func chat(model: String, messages: [ChatMessage], timeout: TimeInterval = 10) async throws -> String {
        let request = try Self.makeChatRequest(baseURL: baseURL, apiKey: apiKey, model: model, messages: messages, timeout: timeout)
        let data = try await perform(request)
        return try Self.parseChatContent(data)
    }

    public func listModels(timeout: TimeInterval = 10) async throws -> [String] {
        var request = URLRequest(url: baseURL.appendingPathComponent("models"), timeoutInterval: timeout)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let data = try await perform(request)
        struct Response: Decodable { struct Model: Decodable { let id: String }; let data: [Model] }
        guard let decoded = try? JSONDecoder().decode(Response.self, from: data) else { throw ProviderError.invalidResponse }
        return decoded.data.map(\.id).sorted()
    }

    public static func parseChatContent(_ data: Data) throws -> String {
        struct Response: Decodable {
            struct Choice: Decodable { struct Message: Decodable { let content: String? }; let message: Message; let finish_reason: String? }
            let choices: [Choice]
        }
        guard let decoded = try? JSONDecoder().decode(Response.self, from: data) else { throw ProviderError.invalidResponse }
        // "length" means the model hit its token limit mid-answer. Reasoning models can spend the whole budget thinking.
        if decoded.choices.first?.finish_reason == "length" { throw ProviderError.truncated }
        guard let content = decoded.choices.first?.message.content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProviderError.emptyResult
        }
        return content
    }

    public static func parseErrorMessage(_ data: Data) -> String {
        struct Envelope: Decodable { struct Inner: Decodable { let message: String? }; let error: Inner? }
        if let envelope = try? JSONDecoder().decode(Envelope.self, from: data), let message = envelope.error?.message {
            return String(message.prefix(300))
        }
        return String(String(decoding: data.prefix(300), as: UTF8.self))
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ProviderError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw ProviderError.http(status: http.statusCode, message: Self.parseErrorMessage(data))
        }
        return data
    }
}

public enum MultipartFormData {
    public static func build(
        boundary: String, fields: [(String, String)], file: (name: String, filename: String, mimeType: String, data: Data)
    ) -> Data {
        var body = Data()
        func append(_ string: String) { body.append(Data(string.utf8)) }
        for (name, value) in fields {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            append("\(value)\r\n")
        }
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"\(file.name)\"; filename=\"\(file.filename)\"\r\n")
        append("Content-Type: \(file.mimeType)\r\n\r\n")
        body.append(file.data)
        append("\r\n--\(boundary)--\r\n")
        return body
    }
}
