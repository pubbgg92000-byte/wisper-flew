import Foundation

/// Static facts about the OpenAI-compatible providers OpenFlow can talk to.
public enum ProviderCatalog {
    public static func baseURL(for provider: AIProvider) -> URL? {
        switch provider {
        case .groq: URL(string: "https://api.groq.com/openai/v1")
        case .openAI: URL(string: "https://api.openai.com/v1")
        case .appleOnDevice: nil
        }
    }

    public static func displayName(for provider: AIProvider) -> String {
        switch provider {
        case .groq: "Groq"
        case .openAI: "OpenAI"
        case .appleOnDevice: "Apple on-device"
        }
    }

    public static func defaultTranscriptionModel(for provider: AIProvider) -> String {
        switch provider {
        // whisper-large-v3 is the more accurate Whisper model; turbo is faster but misses more on numbers and codes.
        case .groq: "whisper-large-v3"
        case .openAI: "gpt-4o-transcribe"
        case .appleOnDevice: "apple-on-device"
        }
    }

    public static func defaultCleanupModel(for provider: AIProvider) -> String {
        switch provider {
        // llama-3.3-70b-versatile was retired by Groq in Aug 2026; gpt-oss-120b is its recommended successor.
        case .groq: "openai/gpt-oss-120b"
        case .openAI: "gpt-4o-mini"
        case .appleOnDevice: "local-rules"
        }
    }

    public static func suggestedTranscriptionModels(for provider: AIProvider) -> [String] {
        switch provider {
        case .groq: ["whisper-large-v3", "whisper-large-v3-turbo"]
        case .openAI: ["gpt-4o-transcribe", "gpt-4o-mini-transcribe", "whisper-1"]
        case .appleOnDevice: []
        }
    }

    public static func suggestedCleanupModels(for provider: AIProvider) -> [String] {
        switch provider {
        case .groq: ["openai/gpt-oss-120b", "openai/gpt-oss-20b"]
        case .openAI: ["gpt-4o-mini", "gpt-4.1-mini", "gpt-4o"]
        case .appleOnDevice: []
        }
    }

    public static func keyConsoleURL(for provider: AIProvider) -> URL? {
        switch provider {
        case .groq: URL(string: "https://console.groq.com/keys")
        case .openAI: URL(string: "https://platform.openai.com/api-keys")
        case .appleOnDevice: nil
        }
    }

    /// Whisper-style APIs take an ISO-639-1 code ("en"), not a full locale.
    public static func whisperLanguageCode(for localeIdentifier: String) -> String? {
        guard localeIdentifier != AppSettings.autoLanguage, !localeIdentifier.isEmpty else { return nil }
        let normalized = localeIdentifier.replacingOccurrences(of: "_", with: "-")
        let code = normalized.split(separator: "-").first.map(String.init)?.lowercased()
        guard let code, code.count == 2 || code.count == 3 else { return nil }
        return code
    }

    public static func languageName(for localeIdentifier: String) -> String? {
        guard let code = whisperLanguageCode(for: localeIdentifier) else { return nil }
        return Locale(identifier: "en").localizedString(forLanguageCode: code)
    }
}
