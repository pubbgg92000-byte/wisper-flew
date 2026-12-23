import Foundation
import OpenFlowCore

/// `open -n ~/Applications/OpenFlow.app --args --mic-check /tmp/result.txt`
/// Runs the real recorder through warm-up, dictation, release, quick restarts and a one-minute idle timeout, and writes
/// what happened. Audio is measured (peak, seconds) and thrown away. Takes about two and a half minutes.
@MainActor
enum MicrophoneCheck {
    static func run(resultPath: String) -> Never {
        let recorder = AudioRecorder()
        var lines: [String] = []
        let started = Date()
        func log(_ text: String) {
            lines.append(String(format: "%6.1f s  ", Date().timeIntervalSince(started)) + text)
            try? lines.joined(separator: "\n").write(toFile: resultPath, atomically: true, encoding: .utf8)
        }
        let time: (Date) -> String = { $0.formatted(date: .omitted, time: .standard) }
        recorder.onStatusChanged = { log($0.title(time: time)) }
        recorder.onPhonePaused = { log("iPhone microphone paused") }

        func wait(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
        func dictate(_ seconds: Double) async {
            let pressed = Date()
            var ready: Double?
            recorder.onFirstAudio = { _ in if ready == nil { ready = Date().timeIntervalSince(pressed) * 1000 } }
            let result = await withCheckedContinuation { c in recorder.start { c.resume(returning: $0) } }
            if case .failure(let error) = result { log("start failed: \(error.localizedDescription)"); return }
            await wait(seconds)
            let stopping = Date()
            let audio = await withCheckedContinuation { c in recorder.stop { c.resume(returning: $0) } }
            log(String(format: "dictation: %@ start, ready after %.0f ms, finalize %.0f ms, %.2f s, peak %.5f, rms %.5f", audio.startedWarm ? "warm" : "cold",
                       ready ?? -1, Date().timeIntervalSince(stopping) * 1000, audio.duration, audio.peak, audio.rms))
        }

        Task { @MainActor in
            log("input: \(AudioInputInfo.selected(uid: nil)?.name ?? "none")")
            recorder.configure(keepReady: true, idleMinutes: 1, inputUID: nil)
            await wait(6)
            log("after launch: open=\(recorder.isRunning) (expected false)")
            await dictate(4)
            await wait(2)
            log("after dictation: open=\(recorder.isRunning)")
            await dictate(1.5)
            recorder.releaseNow()
            await wait(12)
            log("12 s after release: open=\(recorder.isRunning) (expected false)")
            for _ in 0..<4 {
                recorder.warmUp(); await wait(0.6)
                recorder.releaseNow(); await wait(0.4)
            }
            log("four quick restarts done")
            await wait(8)
            await dictate(1)
            await wait(62)
            log("62 s idle: open=\(recorder.isRunning) (expected false)")
            await wait(20)
            log("82 s idle: open=\(recorder.isRunning) (expected false)")
            log("finished")
            exit(0)
        }
        RunLoop.main.run()
        exit(0)
    }
}
