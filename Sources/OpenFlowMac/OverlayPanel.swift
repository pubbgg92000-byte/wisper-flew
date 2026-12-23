import AppKit
import SwiftUI
import OpenFlowCore

enum OverlayState: Equatable {
    case listening
    case locked
    case command
    /// Recording has stopped. `phase` is the real stage (transcribing, refining or inserting);
    /// `detail` replaces the default wording when there is something more specific to say.
    case working(DictationPhase, detail: String? = nil)
    case success(String)
    case error(String)

    var isListening: Bool {
        switch self {
        case .listening, .locked, .command: true
        default: false
        }
    }
}

@MainActor
final class OverlayModel: ObservableObject {
    static let barCount = 28
    @Published var state: OverlayState = .listening
    @Published var levels: [CGFloat] = Array(repeating: 0.04, count: OverlayModel.barCount)
    /// One slowly updated level, shown instead of the moving bars when Reduce Motion is on.
    @Published var calmLevel: CGFloat = 0
    /// The user's cancel shortcut as shown in Settings, e.g. "Esc".
    @Published var cancelShortcut = "Esc"
    @Published var startedAt = Date()
    /// Length of the recording once it has stopped. While nil, the clock is still running.
    @Published var frozenElapsed: TimeInterval?

    private var lastCalmUpdate = Date.distantPast

    func push(_ level: Float) {
        var next = levels
        next.removeFirst()
        // Smooth slightly so the bars feel alive but not jittery.
        let previous = levels.last ?? 0
        next.append(max(0.04, CGFloat(level) * 0.75 + previous * 0.25))
        levels = next
        let now = Date()
        if now.timeIntervalSince(lastCalmUpdate) >= 0.3 {
            lastCalmUpdate = now
            calmLevel = (CGFloat(level) * 4).rounded() / 4
        }
    }

    func resetLevels() {
        levels = Array(repeating: 0.04, count: Self.barCount)
        calmLevel = 0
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
            clock
            hint
        }
        .padding(.horizontal, 14)
        .frame(height: 38)
        .background(Capsule().fill(Color.black.opacity(0.86)))
        .overlay(Capsule().strokeBorder(borderColor.opacity(0.7), lineWidth: 1))
        .fixedSize()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    @ViewBuilder private var indicator: some View {
        switch model.state {
        case .listening:
            Circle().fill(Color.red).frame(width: 9, height: 9)
        case .locked:
            Image(systemName: "lock.fill").font(.system(size: 11, weight: .bold)).foregroundStyle(.orange)
        case .command:
            Image(systemName: "wand.and.stars").font(.system(size: 12, weight: .bold)).foregroundStyle(.purple)
        case .working:
            // An indeterminate spinner, never a percentage: the remaining time is not known.
            if reduceMotion {
                Image(systemName: "ellipsis").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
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
        case .listening, .locked, .command:
            if reduceMotion {
                calmMeter
            } else {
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
        case .working(let phase, let detail):
            label(detail ?? "\(phase.title)…")
        case .success(let text), .error(let text):
            label(text)
        }
    }

    /// A still input-level meter for Reduce Motion: it steps a few times a second and never animates.
    private var calmMeter: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(Color.white.opacity(0.22)).frame(width: 64, height: 5)
            Capsule().fill(Color.white.opacity(0.9)).frame(width: max(5, 64 * model.calmLevel), height: 5)
        }
        .frame(height: 24)
        .transaction { $0.animation = nil }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .frame(maxWidth: 360)
    }

    /// Elapsed recording time: runs while the microphone is open, then stays at the recorded length.
    @ViewBuilder private var clock: some View {
        switch model.state {
        case .listening, .locked, .command:
            if let frozen = model.frozenElapsed {
                clockText(frozen)
            } else {
                TimelineView(.periodic(from: model.startedAt, by: 0.5)) { timeline in
                    clockText(timeline.date.timeIntervalSince(model.startedAt))
                }
            }
        case .working:
            if let frozen = model.frozenElapsed { clockText(frozen) }
        case .success, .error:
            EmptyView()
        }
    }

    private func clockText(_ seconds: TimeInterval) -> some View {
        Text(ElapsedTime.string(seconds))
            .font(.system(size: 12, weight: .medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.85))
    }

    @ViewBuilder private var hint: some View {
        switch model.state {
        case .listening, .locked, .command:
            if model.frozenElapsed == nil {
                TimelineView(.periodic(from: model.startedAt, by: 1)) { timeline in
                    hintText(listeningHint(elapsed: timeline.date.timeIntervalSince(model.startedAt)))
                }
            } else {
                hintText(listeningHint(elapsed: 0))
            }
        case .working(let phase, _):
            // Once text is being inserted it is too late to cancel, so the shortcut is not offered.
            if phase != .inserting { hintText(cancelHint) }
        case .success, .error:
            EmptyView()
        }
    }

    private func hintText(_ text: String) -> some View {
        Text(text).font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
    }

    private var cancelHint: String { "\(model.cancelShortcut) cancels" }

    private func listeningHint(elapsed: TimeInterval) -> String {
        if RecordingLimit.isNearLimit(elapsed: elapsed) {
            return "Stops at \(ElapsedTime.string(RecordingLimit.maxDuration)) · \(cancelHint)"
        }
        switch model.state {
        case .locked: return "Hands-free · press again to finish · \(cancelHint)"
        case .command: return "Command · speak an edit · \(cancelHint)"
        default: return cancelHint
        }
    }

    private var borderColor: Color {
        switch model.state {
        case .listening: .red
        case .locked: .orange
        case .command: .purple
        case .working: .blue
        case .success: .green
        case .error: .yellow
        }
    }

    private var accessibilityText: String {
        switch model.state {
        case .listening: "OpenFlow listening. \(cancelHint)"
        case .locked: "OpenFlow listening hands-free. \(cancelHint)"
        case .command: "OpenFlow command mode listening. \(cancelHint)"
        case .working(let phase, let detail): "OpenFlow: \(detail ?? phase.title)"
        case .success(let text), .error(let text): "OpenFlow: \(text)"
        }
    }
}

/// Small non-activating floating pill at the bottom of the screen. It never takes clicks or focus.
@MainActor
final class OverlayController {
    let model = OverlayModel()
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    func show(_ state: OverlayState) {
        hideWork?.cancel(); hideWork = nil
        model.state = state
        let panel = self.panel ?? makePanel()
        self.panel = panel
        position(panel)
        panel.orderFrontRegardless()
    }

    func update(_ state: OverlayState) {
        guard panel != nil else { show(state); return }
        model.state = state
    }

    /// Starts the elapsed clock for a new recording.
    func startClock() {
        model.resetLevels()
        model.startedAt = Date()
        model.frozenElapsed = nil
    }

    /// Stops the clock at the length of the recording that was kept.
    func freezeClock(at seconds: TimeInterval) {
        model.frozenElapsed = max(0, seconds)
    }

    func push(level: Float) {
        // Levels that arrive after recording stopped belong to audio that is no longer shown.
        guard model.state.isListening, model.frozenElapsed == nil else { return }
        model.push(level)
    }

    func hide(after delay: TimeInterval = 0) {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.panel?.orderOut(nil) }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func makePanel() -> NSPanel {
        let size = NSSize(width: 680, height: 56)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        // Click-through: the pill is status only and must never swallow a click meant for the app below.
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
