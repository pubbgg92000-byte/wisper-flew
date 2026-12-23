import AppKit

// Developer check: times speech recognition and cleanup for a sound file with the saved settings and key, then exits.
if let index = CommandLine.arguments.firstIndex(of: "--latency-check") {
    LatencyCheck.run(arguments: Array(CommandLine.arguments[(index + 1)...]))
}

// Developer check: runs the real recorder through its open/release cycle, then exits.
if let index = CommandLine.arguments.firstIndex(of: "--mic-check"), CommandLine.arguments.count > index + 1 {
    MainActor.assumeIsolated { MicrophoneCheck.run(resultPath: CommandLine.arguments[index + 1]) }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
