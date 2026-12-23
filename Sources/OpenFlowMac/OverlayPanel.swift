import AppKit
import SwiftUI
import OpenFlowCore

enum OverlayState: Equatable {
    /// The shortcut was pressed but the microphone is not delivering sound yet. Do not speak.
    case starting
    case listening
    case locked
    case command
    /// Still recording, but the microphone sends nothing.
    case paused(String)
    case processing(String)
    case success(String)
    case error(String)
}

@MainActor
final class OverlayModel: ObservableObject {
    static let barCount = 28
    @Published var state: OverlayState = .listening
    @Published var levels: [CGFloat] = Array(repeating: 0.04, count: OverlayModel.barCount)
    @Published var hint: String = "Esc to cancel"
    @Published var startedAt = Date()
    /// Set when recording stops, so the clock stops with it.
    @Published var frozenElapsed: TimeInterval?

    func push(_ level: Float) {
        var next = levels
        next.removeFirst()
        // Smooth slightly so the bars feel alive but not jittery.
        let previous = levels.last ?? 0
        next.append(max(0.04, CGFloat(level) * 0.75 + previous * 0.25))
        levels = next
    }

    func resetLevels() { levels = Array(repeating: 0.04, count: Self.barCount) }

    func startClock() {
        startedAt = Date()
        frozenElapsed = nil
    }

    func freezeClock() {
        guard frozenElapsed == nil else { return }
        frozenElapsed = Date().timeIntervalSince(startedAt)
    }
}

struct OverlayView: View {
    @ObservedObject var model: OverlayModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 10) {
            indicator
                .frame(width: 18, height: 18)
            content
            if let trailing { Text(trailing).font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.6)).lineLimit(1) }
        }
        .padding(.horizontal, 14)
        .frame(height: 38)
        .background(Capsule().fill(Color.black.opacity(0.86)))
        .overlay(Capsule().strokeBorder(borderColor.opacity(0.7), lineWidth: 1))
        .fixedSize()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    @ViewBuilder private var indicator: some View {
        switch model.state {
        case .starting:
            if reduceMotion {
                Image(systemName: "mic.slash").foregroundStyle(.white.opacity(0.8))
            } else {
                ProgressView().controlSize(.small).tint(.white)
            }
        case .listening:
            Circle().fill(Color.red).frame(width: 9, height: 9)
        case .locked:
            Image(systemName: "lock.fill").font(.system(size: 11, weight: .bold)).foregroundStyle(.orange)
        case .command:
            Image(systemName: "wand.and.stars").font(.system(size: 12, weight: .bold)).foregroundStyle(.purple)
        case .processing:
            // A spinner is continuous motion; with Reduce Motion on, show a still symbol instead.
            if reduceMotion {
                Image(systemName: "ellipsis").foregroundStyle(.white)
            } else {
                ProgressView().controlSize(.small).tint(.white)
            }
        case .success:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .error, .paused:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
        }
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .starting:
            Text("Getting microphone ready…")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
        case .listening, .locked, .command:
            HStack(spacing: 8) {
                if !reduceMotion {
                    HStack(alignment: .center, spacing: 2.5) {
                        ForEach(Array(model.levels.enumerated()), id: \.offset) { _, level in
                            Capsule()
                                .fill(Color.white.opacity(0.9))
                                .frame(width: 3, height: max(3, level * 22))
                        }
                    }
                    .frame(height: 24)
                    .animation(.linear(duration: 0.06), value: model.levels)
                }
                elapsedClock
            }
        case .processing(let text):
            HStack(spacing: 8) {
                Text(text)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .frame(maxWidth: 360)
                if let frozen = model.frozenElapsed {
                    Text(ElapsedTime.format(frozen)).monospacedDigit()
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.6))
                }
            }
        case .success(let text), .error(let text), .paused(let text):
            Text(text)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .frame(maxWidth: 430)
        }
    }

    /// Elapsed recording time. Ticks once a second while listening; static once recording has stopped.
    @ViewBuilder private var elapsedClock: some View {
        if let frozen = model.frozenElapsed {
            clockText(frozen)
        } else {
            TimelineView(.periodic(from: model.startedAt, by: 1)) { context in
                clockText(context.date.timeIntervalSince(model.startedAt))
            }
        }
    }

    private func clockText(_ seconds: TimeInterval) -> some View {
        Text(ElapsedTime.format(seconds))
            .monospacedDigit()
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
    }

    private var trailing: String? {
        switch model.state {
        case .starting: return "wait, then speak"
        case .listening: return model.hint
        case .locked: return "Hands-free · \(model.hint)"
        case .command: return "Command · \(model.hint)"
        case .processing: return model.hint
        default: return nil
        }
    }

    private var borderColor: Color {
        switch model.state {
        case .starting: .gray
        case .listening: .red
        case .locked: .orange
        case .command: .purple
        case .processing: .blue
        case .success: .green
        case .error, .paused: .yellow
        }
    }

    private var accessibilityText: String {
        switch model.state {
        case .starting: "OpenFlow is getting the microphone ready. Wait before speaking."
        case .listening: "OpenFlow listening"
        case .locked: "OpenFlow listening hands-free"
        case .command: "OpenFlow command mode listening"
        case .processing(let t), .success(let t), .error(let t), .paused(let t): "OpenFlow: \(t)"
        }
    }
}

/// Small non-activating floating pill at the bottom of the screen.
@MainActor
final class OverlayController {
    let model = OverlayModel()
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    /// Builds the window ahead of time (hidden) so the first appearance does not pay for creating it.
    func prewarm() {
        if panel == nil { panel = makePanel() }
    }

    func show(_ state: OverlayState) {
        hideWork?.cancel(); hideWork = nil
        if case .listening = state { model.resetLevels(); model.startClock() }
        model.state = state
        let panel = self.panel ?? makePanel()
        self.panel = panel
        position(panel)
        panel.orderFrontRegardless()
    }

    /// Shows a listening-style state and starts the elapsed clock from zero.
    func beginListening(_ state: OverlayState) {
        model.resetLevels()
        model.startClock()
        show(state)
    }

    /// The microphone is delivering sound: switch from "getting ready" to the listening look and restart the clock,
    /// so the elapsed time counts from the moment the user can really be heard.
    func becomeReady(_ state: OverlayState) {
        model.resetLevels()
        model.startClock()
        update(state)
    }

    func freezeTimer() { model.freezeClock() }

    /// For stages that have no recording clock (retry, paste last).
    func clearClock() { model.frozenElapsed = nil }

    func update(_ state: OverlayState) {
        guard panel != nil else { show(state); return }
        model.state = state
    }

    func push(level: Float) { model.push(level) }

    func hide(after delay: TimeInterval = 0) {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.panel?.orderOut(nil) }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func makePanel() -> NSPanel {
        let size = NSSize(width: 520, height: 56)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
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
