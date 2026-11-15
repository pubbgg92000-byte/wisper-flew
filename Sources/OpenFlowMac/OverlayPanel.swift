import AppKit
import SwiftUI

enum OverlayState: Equatable {
    case listening
    case locked
    case command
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

    func push(_ level: Float) {
        var next = levels
        next.removeFirst()
        // Smooth slightly so the bars feel alive but not jittery.
        let previous = levels.last ?? 0
        next.append(max(0.04, CGFloat(level) * 0.75 + previous * 0.25))
        levels = next
    }

    func resetLevels() { levels = Array(repeating: 0.04, count: Self.barCount) }
}

struct OverlayView: View {
    @ObservedObject var model: OverlayModel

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
        case .listening:
            Circle().fill(Color.red).frame(width: 9, height: 9)
        case .locked:
            Image(systemName: "lock.fill").font(.system(size: 11, weight: .bold)).foregroundStyle(.orange)
        case .command:
            Image(systemName: "wand.and.stars").font(.system(size: 12, weight: .bold)).foregroundStyle(.purple)
        case .processing:
            ProgressView().controlSize(.small).tint(.white)
        case .success:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
        }
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .listening, .locked, .command:
            HStack(alignment: .center, spacing: 2.5) {
                ForEach(Array(model.levels.enumerated()), id: \.offset) { _, level in
                    Capsule()
                        .fill(Color.white.opacity(0.9))
                        .frame(width: 3, height: max(3, level * 22))
                }
            }
            .frame(height: 24)
            .animation(.linear(duration: 0.06), value: model.levels)
        case .processing(let text), .success(let text), .error(let text):
            Text(text)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .frame(maxWidth: 360)
        }
    }

    private var trailing: String? {
        switch model.state {
        case .listening: return model.hint
        case .locked: return "Hands-free · press again to finish"
        case .command: return "Command · speak an edit"
        default: return nil
        }
    }

    private var borderColor: Color {
        switch model.state {
        case .listening: .red
        case .locked: .orange
        case .command: .purple
        case .processing: .blue
        case .success: .green
        case .error: .yellow
        }
    }

    private var accessibilityText: String {
        switch model.state {
        case .listening: "OpenFlow listening"
        case .locked: "OpenFlow listening hands-free"
        case .command: "OpenFlow command mode listening"
        case .processing(let t), .success(let t), .error(let t): "OpenFlow: \(t)"
        }
    }
}

/// Small non-activating floating pill at the bottom of the screen.
@MainActor
final class OverlayController {
    let model = OverlayModel()
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    func show(_ state: OverlayState) {
        hideWork?.cancel(); hideWork = nil
        if case .listening = state { model.resetLevels(); model.startedAt = Date() }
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
