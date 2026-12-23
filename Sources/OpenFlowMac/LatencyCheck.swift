import Foundation
import OpenFlowCore

/// `OpenFlow --latency-check file.wav [text before the cursor] [text after it]`
/// Uses the real client, prompts and settings without recording or inserting anything. Never prints a key.
enum LatencyCheck {
    static func run(arguments: [String]) -> Never {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await check(arguments)
            done.signal()
        }
        done.wait()
        exit(0)
    }

    private static func check(_ arguments: [String]) async {
        guard let path = arguments.first, let audio = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            print("usage: OpenFlow --latency-check file.wav [before] [after]")
            return
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OpenFlow/settings.json")
        let settings = ((try? Data(contentsOf: support)).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) } ?? AppSettings()).withLearnedVocabulary()
        let provider = settings.provider
        guard let key = KeychainStore.apiKey(for: provider), let base = ProviderCatalog.baseURL(for: provider) else {
            print("no cloud provider key is stored")
            return
        }
        let client = OpenAICompatibleClient(baseURL: base, apiKey: key)
        var context = AppContext(bundleID: "com.apple.TextEdit", appName: "TextEdit")
        if arguments.count > 1 { context.surrounding = SurroundingText(before: arguments[1], after: arguments.count > 2 ? arguments[2] : "") }
        OpenAICompatibleClient.preconnect(baseURL: base)
        try? await Task.sleep(nanoseconds: 600_000_000)
        do {
            let clock = ContinuousClock()
            let prompt = WhisperPromptBuilder.build(style: context.style, terms: settings.hintTerms, profile: settings.profile)
            var raw = "", outcome = CleanupOutcome(text: "", usedAI: false)
            let asr = try await clock.measure {
                raw = try await client.transcribe(wav: audio, model: settings.transcriptionModel(for: provider),
                                                  language: ProviderCatalog.whisperLanguageCode(for: settings.localeIdentifier), prompt: prompt)
            }
            let heard = raw
            let cleanup = await clock.measure {
                outcome = await CleanupEngine.cleanup(raw: heard, settings: settings, context: context, chat: { messages in
                    try await client.chat(model: settings.cleanupModel(for: provider), messages: messages, timeout: 20)
                })
            }
            print("bytes=\(audio.count) asrMs=\(asr / .milliseconds(1)) cleanupMs=\(cleanup / .milliseconds(1)) usedAI=\(outcome.usedAI) \(outcome.fallbackReason ?? "")")
            print("heard: \(raw)")
            print("typed: [\(CursorJoin.join(outcome.text, surrounding: context.surrounding, style: context.style))]")
        } catch {
            print("failed: \(error.localizedDescription)")
        }
    }
}
