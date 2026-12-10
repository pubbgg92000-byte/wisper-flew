import AppKit
@preconcurrency import ApplicationServices
import OpenFlowCore

/// After text is inserted, watches the focused text field for a short while. If the user edits the inserted words, the
/// edit is turned into corrections to learn from. Text is only compared in memory: nothing is stored or logged except
/// the resulting word pairs.
@MainActor
final class CorrectionWatcher {
    /// Called with whole-word fixes found in the user's edit.
    var onCorrections: (([LearnedCorrection]) -> Void)?

    private struct Session {
        let element: AXUIElement
        let inserted: String
        var baseline: String
        var latest: String
        var lastChange: Date
        let started: Date
    }

    private var session: Session?
    private var pendingBaseline: DispatchWorkItem?
    private var timer: Timer?
    /// Bumped whenever a watch starts, ends or is cancelled, so an Accessibility read that finishes late is ignored.
    private var epoch = 0
    private var reading = false
    /// Reading a text field through Accessibility can take hundreds of milliseconds in large editors, so it runs here
    /// and never on the main thread, where it would delay the overlay and the shortcut.
    private static let readQueue = DispatchQueue(label: "dev.openflow.correction-watcher", qos: .utility)

    /// How long to wait for the paste to land before taking the baseline.
    static let baselineDelay: TimeInterval = 0.9
    /// Edits are finalized once the text has been unchanged this long...
    static let settleTime: TimeInterval = 8
    /// ...or after this long in total.
    static let maxWatch: TimeInterval = 60
    static let pollInterval: TimeInterval = 2

    func watch(inserted: String) {
        finalizeNow()
        epoch += 1
        guard inserted.count >= 3, inserted.count <= 4000 else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.beginSession(inserted: inserted) }
        }
        pendingBaseline = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.baselineDelay, execute: work)
    }

    /// Looks at the field one last time and learns from any edit. Call when the next dictation starts.
    func finalizeNow(readFresh: Bool = true) {
        pendingBaseline?.cancel(); pendingBaseline = nil
        epoch += 1
        guard var current = session else { return }
        stopTimer()
        session = nil
        if readFresh, let text = FrontmostContext.textValue(of: current.element) { current.latest = text }
        report(current)
    }

    func cancel() {
        pendingBaseline?.cancel(); pendingBaseline = nil
        epoch += 1
        stopTimer()
        session = nil
    }

    private func beginSession(inserted: String) {
        pendingBaseline = nil
        let token = epoch
        Self.readQueue.async { [weak self] in
            // Only fields that expose their text and actually contain what we inserted can be watched.
            let snapshot = FrontmostContext.focusedTextSnapshot()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.epoch == token, let snapshot, snapshot.text.contains(inserted) else { return }
                    self.session = Session(
                        element: snapshot.element, inserted: inserted, baseline: snapshot.text, latest: snapshot.text,
                        lastChange: Date(), started: Date()
                    )
                    self.timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
                        MainActor.assumeIsolated { self?.poll() }
                    }
                }
            }
        }
    }

    private func poll() {
        guard let current = session else { stopTimer(); return }
        guard !reading else { return }
        reading = true
        let token = epoch
        let element = current.element
        Self.readQueue.async { [weak self] in
            let text = FrontmostContext.textValue(of: element)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.reading = false
                    guard self.epoch == token else { return }
                    self.apply(polledText: text)
                }
            }
        }
    }

    private func apply(polledText: String?) {
        guard var current = session else { stopTimer(); return }
        guard let text = polledText else {
            // The field went away (window closed, app quit): learn from the last text seen.
            finalizeNow(readFresh: false)
            return
        }
        if text != current.latest {
            current.latest = text
            current.lastChange = Date()
            session = current
        }
        let changed = current.latest != current.baseline
        let settled = Date().timeIntervalSince(current.lastChange) >= Self.settleTime
        let expired = Date().timeIntervalSince(current.started) >= Self.maxWatch
        if (changed && settled) || expired { finalizeNow(readFresh: false) }
    }

    private func report(_ finished: Session) {
        guard finished.latest != finished.baseline,
              let edited = EditDetector.editedText(baseline: finished.baseline, inserted: finished.inserted, current: finished.latest) else { return }
        let corrections = EditDetector.learnableCorrections(inserted: finished.inserted, edited: edited)
        if !corrections.isEmpty { onCorrections?(corrections) }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}
