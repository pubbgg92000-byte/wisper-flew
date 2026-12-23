import Foundation
import Speech
import OpenFlowCore

/// Strictly on-device Apple Speech transcription of a recorded WAV. Used when no cloud key is set or as a fallback.
enum AppleSpeechTranscriber {
    enum AppleSpeechError: LocalizedError {
        case notAuthorized, unavailable, noOnDeviceModel, noSpeech
        var errorDescription: String? {
            switch self {
            case .notAuthorized: "Allow Speech Recognition for OpenFlow in System Settings → Privacy & Security, or add a Groq/OpenAI key in OpenFlow → AI."
            case .unavailable: "Apple Speech is not available for the selected language."
            case .noOnDeviceModel: "Install the macOS Dictation language pack for this language (OpenFlow never uses Apple's server recognition), or add a Groq/OpenAI key in OpenFlow → AI."
            case .noSpeech: "No speech was recognized."
            }
        }
    }

    private final class TaskBox: @unchecked Sendable {
        var task: SFSpeechRecognitionTask?
        var finished = false
        let lock = NSLock()

        func cancel() {
            lock.lock()
            let current = task
            task = nil
            lock.unlock()
            current?.cancel()
        }
    }

    static var isAuthorized: Bool { SFSpeechRecognizer.authorizationStatus() == .authorized }

    static func transcribe(wav: Data, localeIdentifier: String) async throws -> String {
        guard isAuthorized else { throw AppleSpeechError.notAuthorized }
        let identifier = localeIdentifier == AppSettings.autoLanguage ? Locale.current.identifier : localeIdentifier
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: identifier)), recognizer.isAvailable else {
            throw AppleSpeechError.unavailable
        }
        guard recognizer.supportsOnDeviceRecognition else { throw AppleSpeechError.noOnDeviceModel }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("openflow-\(UUID().uuidString).wav")
        try wav.write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }

        let request = SFSpeechURLRecognitionRequest(url: url)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true

        let box = TaskBox()
        let text: String = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.lock.lock()
                if Task.isCancelled {
                    box.finished = true
                    box.lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                box.task = recognizer.recognitionTask(with: request) { result, error in
                    box.lock.lock()
                    defer { box.lock.unlock() }
                    guard !box.finished else { return }
                    if let result, result.isFinal {
                        box.finished = true
                        box.task = nil
                        continuation.resume(returning: result.bestTranscription.formattedString)
                    } else if let error {
                        box.finished = true
                        box.task = nil
                        continuation.resume(throwing: error)
                    }
                }
                box.lock.unlock()
            }
        } onCancel: {
            box.cancel()
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AppleSpeechError.noSpeech }
        return trimmed
    }
}
