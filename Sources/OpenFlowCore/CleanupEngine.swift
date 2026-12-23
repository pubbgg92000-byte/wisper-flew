import Foundation

public struct CleanupOutcome: Sendable, Equatable {
    public var text: String
    public var usedAI: Bool
    /// Why the AI rewrite was skipped, if it was.
    public var fallbackReason: String?

    public init(text: String, usedAI: Bool, fallbackReason: String? = nil) {
        self.text = text
        self.usedAI = usedAI
        self.fallbackReason = fallbackReason
    }
}

public struct TimeoutError: LocalizedError, Sendable {
    public let seconds: TimeInterval
    public var errorDescription: String? { "Timed out after \(Int(seconds)) s." }
}

/// Runs `operation`, throwing `TimeoutError` if it does not finish in time.
public func withTimeout<T: Sendable>(_ seconds: TimeInterval, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw TimeoutError(seconds: seconds)
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else { throw TimeoutError(seconds: seconds) }
        return result
    }
}

/// Provider-neutral cleanup orchestration: AI rewrite with a strict prompt, local rules as fallback.
public enum CleanupEngine {
    public typealias Chat = @Sendable ([ChatMessage]) async throws -> String

    /// Rule-based cleanup used when no model is available or the model fails.
    public static func localCleanup(_ raw: String, settings: AppSettings) -> String {
        let cleaner = TextCleaner()
        switch settings.cleanupLevel {
        case .none:
            return cleaner.applyReplacements(raw.trimmingCharacters(in: .whitespacesAndNewlines), dictionary: settings.dictionary, snippets: settings.snippets)
        case .light:
            return cleaner.applyReplacements(cleaner.clean(raw), dictionary: settings.dictionary, snippets: settings.snippets)
        case .full:
            return cleaner.clean(raw, dictionary: settings.dictionary, snippets: settings.snippets)
        }
    }

    public static func cleanupMessages(raw: String, settings: AppSettings, context: AppContext?, protector: inout SnippetProtector) -> [ChatMessage] {
        let protected = protector.protect(raw)
        let style = settings.contextAwareness ? (context?.style ?? .neutral) : .neutral
        let system = PromptBuilder.cleanupSystemPrompt(
            level: settings.cleanupLevel,
            style: style,
            dictionaryTerms: settings.spellingTerms,
            languageName: ProviderCatalog.languageName(for: settings.localeIdentifier),
            hasSnippetTokens: !protector.tokens.isEmpty,
            profile: settings.profile,
            hasSurroundingText: settings.contextAwareness && context?.surrounding?.isEmpty == false
        )
        let user = PromptBuilder.cleanupUserMessage(
            transcript: protected,
            context: settings.contextAwareness ? context : nil,
            includeSelectedText: settings.useSelectedTextAsContext
        )
        return [ChatMessage(role: "system", content: system), ChatMessage(role: "user", content: user)]
    }

    public static func cleanup(
        raw: String, settings: AppSettings, context: AppContext?, chat: Chat?, timeout: TimeInterval = 12
    ) async -> CleanupOutcome {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return CleanupOutcome(text: "", usedAI: false) }
        guard settings.cleanupLevel != .none else {
            return CleanupOutcome(text: localCleanup(trimmed, settings: settings), usedAI: false)
        }
        guard let chat else {
            return CleanupOutcome(text: localCleanup(trimmed, settings: settings), usedAI: false, fallbackReason: "No AI provider configured")
        }
        var protector = SnippetProtector(snippets: settings.snippets)
        let messages = cleanupMessages(raw: trimmed, settings: settings, context: context, protector: &protector)
        do {
            let output = try await withTimeout(timeout) { try await chat(messages) }
            var text = OutputSanitizer.sanitize(output, original: trimmed)
            if settings.contextAwareness, let near = context?.surrounding {
                text = CursorJoin.removingEcho(text, raw: trimmed, surrounding: near)
            }
            guard !text.isEmpty else {
                return CleanupOutcome(text: localCleanup(trimmed, settings: settings), usedAI: false, fallbackReason: "Model returned empty text")
            }
            if OutputSanitizer.looksLikeAnAnswer(raw: trimmed, output: text) {
                return CleanupOutcome(text: localCleanup(trimmed, settings: settings), usedAI: false, fallbackReason: "Model output looked like an answer, not a rewrite")
            }
            if let reason = CleanupChangeGuard.unsupportedChange(raw: trimmed, output: text, dictionary: settings.dictionary) {
                return CleanupOutcome(text: localCleanup(trimmed, settings: settings), usedAI: false, fallbackReason: reason)
            }
            if settings.contextAwareness, let near = context?.surrounding, CleanupChangeGuard.repeatsSurroundingText(raw: trimmed, output: text, surrounding: near) {
                return CleanupOutcome(text: localCleanup(trimmed, settings: settings), usedAI: false, fallbackReason: "Model repeated text that was already in the field")
            }
            // Dictionary first, then snippets: an expansion the user wrote is inserted exactly as written.
            text = TextCleaner().applyDictionary(text, dictionary: settings.dictionary)
            text = protector.restore(text)
            return CleanupOutcome(text: text, usedAI: true)
        } catch {
            return CleanupOutcome(text: localCleanup(trimmed, settings: settings), usedAI: false, fallbackReason: error.localizedDescription)
        }
    }

    public static func commandMessages(instruction: String, selection: String, settings: AppSettings, context: AppContext?) -> [ChatMessage] {
        let style = settings.contextAwareness ? (context?.style ?? .neutral) : .neutral
        return [
            ChatMessage(role: "system", content: PromptBuilder.commandSystemPrompt(style: style, dictionaryTerms: settings.spellingTerms)),
            ChatMessage(role: "user", content: PromptBuilder.commandUserMessage(instruction: instruction, selectedText: selection))
        ]
    }

    /// Applies a spoken instruction to selected text. Throws if the model fails (the selection is then left untouched).
    public static func command(
        instruction: String, selection: String, settings: AppSettings, context: AppContext?, chat: @escaping Chat, timeout: TimeInterval = 20
    ) async throws -> String {
        let messages = commandMessages(instruction: instruction, selection: selection, settings: settings, context: context)
        let output = try await withTimeout(timeout) { try await chat(messages) }
        let text = OutputSanitizer.sanitize(output, original: selection)
        guard !text.isEmpty else { throw ProviderError.emptyResult }
        return text
    }
}
