import AppKit
import SwiftUI
import OpenFlowCore

enum OverlayState: Equatable {
    case listening(ListeningMode)
    case transcribing(String? = nil)
    case refining(String? = nil)
    case inserting
    case success(String)
    case error(String)

    var isListening: Bool {
        if case .listening = self { return true }
        return false
    }

    var showsElapsedTime: Bool {
        switch self {
        case .listening, .transcribing, .refining, .inserting: true
        case .success, .error: false
        }
    }

    var showsCancelShortcut: Bool {
        switch self {
        case .listening, .transcribing, .refining, .inserting: true
        case .success, .error: false
        }
    }

    var stageLabel: String {
        switch self {
        case .listening(.hold): "Listening"
        case .listening(.handsFree): "Listening · Hands-free"
        case .listening(.command): "Listening · Command"
        case .transcribing(let detail): detail ?? "Transcribing…"
        case .refining(let detail): detail ?? "Refining…"
        case .inserting: "Inserting…"
        case .success(let text), .error(let text): text
        }
    }
}

@MainActor
final class OverlayModel: ObservableObject {
    static let barCount = 24
    @Published var state: OverlayState = .listening(.hold)
    @Published var levels: [CGFloat] = Array(repeating: 0.04, count: OverlayModel.barCount)
    @Published var cancelShortcut: String = "Esc"
    @Published var startedAt = Date()
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var isTimerFrozen = false

    func beginListening(at date: Date = Date()) {
        resetLevels()
        startedAt = date
        elapsed = 0
        isTimerFrozen = false
    }

    func tick(now: Date = Date()) {
        guard !isTimerFrozen else { return }
        elapsed = max(0, now.timeIntervalSince(startedAt))
    }

    func freezeTimer(at duration: TimeInterval? = nil) {
        if let duration {
            elapsed = max(0, duration)
        } else if !isTimerFrozen {
            elapsed = max(0, Date().timeIntervalSince(startedAt))
        }
        isTimerFrozen = true
    }

    func push(_ level: Float) {
        guard state.isListening, !isTimerFrozen else { return }
        var next = levels
        next.removeFirst()
        let previous = levels.last ?? 0
        next.append(max(0.04, CGFloat(level) * 0.75 + previous * 0.25))
        levels = next
    }

    func resetLevels() { levels = Array(repeating: 0.04, count: Self.barCount) }
}

struct OverlayView: View {
    @ObservedObject var model: OverlayModel
    @Environment(\.accessibilityReduceMotion) private var envReduceMotion

    private var reduceMotion: Bool {
        envReduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    var body: some View {
        HStack(spacing: 10) {
            indicator
                .frame(width: 18, height: 18)
            content
            if model.state.showsElapsedTime {
                Text(ElapsedTimeFormatter.format(model.elapsed))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(model.isTimerFrozen ? 0.65 : 0.9))
            }
            if model.state.showsCancelShortcut {
                Text("\(model.cancelShortcut) to cancel")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 38)
        .background(Capsule().fill(Color.black.opacity(0.86)))
        .overlay(Capsule().strokeBorder(borderColor.opacity(0.7), lineWidth: 1))
        .fixedSize()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    @ViewBuilder private var indicator: some View {
        switch model.state {
        case .listening(.hold):
            Circle().fill(Color.red).frame(width: 9, height: 9)
        case .listening(.handsFree):
            Image(systemName: "lock.fill").font(.system(size: 11, weight: .bold)).foregroundStyle(.orange)
        case .listening(.command):
            Image(systemName: "wand.and.stars").font(.system(size: 12, weight: .bold)).foregroundStyle(.purple)
        case .transcribing, .refining, .inserting:
            if reduceMotion {
                Image(systemName: "ellipsis.circle.fill").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white.opacity(0.85))
            } else {
                ProgressView().controlSize(.small).tint(.white)
            }
        case .success:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
        }
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .listening:
            HStack(spacing: 8) {
                Text(model.state.stageLabel)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if reduceMotion {
                    let currentLevel = model.levels.last ?? 0.04
                    Capsule()
                        .fill(Color.white.opacity(0.3))
                        .frame(width: 48, height: 6)
                        .overlay(alignment: .leading) {
                            Capsule()
                                .fill(Color.white.opacity(0.9))
                                .frame(width: max(6, 48 * currentLevel), height: 6)
                        }
                } else {
                    HStack(alignment: .center, spacing: 2.5) {
                        ForEach(Array(model.levels.enumerated()), id: \.offset) { _, level in
                            Capsule()
                                .fill(Color.white.opacity(0.9))
                                .frame(width: 3, height: max(3, level * 20))
                        }
                    }
                    .frame(height: 22)
                    .animation(.linear(duration: 0.06), value: model.levels)
                }
            }
        case .transcribing, .refining, .inserting, .success, .error:
            Text(model.state.stageLabel)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .frame(maxWidth: 320)
        }
    }

    private var borderColor: Color {
        switch model.state {
        case .listening(.hold): .red
        case .listening(.handsFree): .orange
        case .listening(.command): .purple
        case .transcribing, .refining, .inserting: .blue
        case .success: .green
        case .error: .yellow
        }
    }

    private var accessibilityText: String {
        if model.state.showsElapsedTime {
            return "OpenFlow: \(model.state.stageLabel), \(ElapsedTimeFormatter.format(model.elapsed)), \(model.cancelShortcut) to cancel"
        }
        return "OpenFlow: \(model.state.stageLabel)"
    }
}

/// Small non-activating, click-through floating pill at the bottom of the screen.
@MainActor
final class OverlayController {
    let model = OverlayModel()
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?
    private var elapsedTimer: Timer?

    func showListening(_ mode: ListeningMode, cancelShortcut: String) {
        hideWork?.cancel(); hideWork = nil
        model.cancelShortcut = cancelShortcut
        model.beginListening()
        model.state = .listening(mode)
        startElapsedTimer()
        presentPanel()
    }

    func show(_ state: OverlayState, cancelShortcut: String? = nil) {
        hideWork?.cancel(); hideWork = nil
        if let cancelShortcut { model.cancelShortcut = cancelShortcut }
        if case .listening = state {
            model.beginListening()
            startElapsedTimer()
        } else {
            stopElapsedTimer()
        }
        model.state = state
        presentPanel()
    }

    func update(_ state: OverlayState) {
        guard panel != nil else { show(state); return }
        if !state.isListening {
            stopElapsedTimer()
        }
        model.state = state
    }

    func freezeTimer(at duration: TimeInterval? = nil) {
        stopElapsedTimer()
        model.freezeTimer(at: duration)
    }

    func push(level: Float) { model.push(level) }

    func hide(after delay: TimeInterval = 0) {
        stopElapsedTimer()
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.panel?.orderOut(nil) }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func startElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.tick() }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    private func presentPanel() {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        position(panel)
        panel.orderFrontRegardless()
    }

    private func makePanel() -> NSPanel {
        let size = NSSize(width: 600, height: 56)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = NSHostingView(rootView: OverlayView(model: model))
        host.frame = NSRect(origin: .zero, size: size)
        panel.contentView = host
        return panel
    }

    private func position(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.minY + 18))
    }
}
