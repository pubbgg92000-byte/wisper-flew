import Foundation

/// The text right before and after the cursor (or the selection) in the field being dictated into.
public struct SurroundingText: Sendable, Equatable {
    public static let maxBefore = 200
    public static let maxAfter = 100

    public var before: String
    public var after: String

    public init(before: String, after: String) {
        self.before = before
        self.after = after
    }

    public var isEmpty: Bool { before.isEmpty && after.isEmpty }
}

/// The few things needed from a focused text control, so the reading rules can be tested without Accessibility.
public protocol CursorTextSource {
    var isSecure: Bool { get }
    /// Selection in UTF-16 units; a zero length is a plain cursor.
    var selectedRange: NSRange? { get }
    var characterCount: Int? { get }
    var placeholder: String? { get }
    func string(in range: NSRange) -> String?
    /// The whole text. Only used when `string(in:)` is not supported.
    var fullText: String? { get }
}

public enum SurroundingTextReader {
    /// Terminals show command output (which can include secrets), and password managers speak for themselves.
    static let excludedApps: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "dev.warp.Warp", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "io.alacritty", "com.github.wez.wezterm", "co.zeit.hyper",
        "com.apple.keychainaccess", "com.apple.Passwords", "com.1password.1password", "com.agilebits.onepassword7",
        "com.bitwarden.desktop", "com.dashlane.dashlanephonefinal", "com.lastpass.LastPass", "org.keepassxc.keepassxc"
    ]

    public static func isAllowed(bundleID: String?) -> Bool { bundleID.map { !excludedApps.contains($0) } ?? true }

    /// Never reads a password field. Returns nil when there is no cursor, nothing before it, or the text looks like a secret.
    public static func read(_ source: CursorTextSource, maxBefore: Int = SurroundingText.maxBefore, maxAfter: Int = SurroundingText.maxAfter) -> SurroundingText? {
        guard !source.isSecure, let selection = source.selectedRange,
              selection.location != NSNotFound, selection.location > 0, selection.length >= 0 else { return nil }
        let end = selection.location + selection.length
        let beforeRange = NSRange(location: max(0, selection.location - maxBefore), length: min(maxBefore, selection.location))
        let afterLength = source.characterCount.map { max(0, min(maxAfter, $0 - end)) } ?? 0

        var before: String
        var after = ""
        if let text = source.string(in: beforeRange) {
            before = text
            if afterLength > 0 { after = source.string(in: NSRange(location: end, length: afterLength)) ?? "" }
        } else if let full = source.fullText {
            let text = full as NSString
            guard selection.location <= text.length, end <= text.length else { return nil }
            before = text.substring(with: beforeRange)
            after = text.substring(with: NSRange(location: end, length: min(maxAfter, text.length - end)))
        } else {
            return nil
        }
        // A cut can fall in the middle of an emoji; drop the broken half.
        before = String(before.drop { $0 == "\u{FFFD}" })
        while after.last == "\u{FFFD}" { after.removeLast() }
        // Chat boxes report their grey hint text ("Message #general") as if it had been typed.
        if let hint = source.placeholder, !hint.isEmpty, (before + after).hasPrefix(String(hint.prefix(maxAfter))) { return nil }
        guard !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard !looksSensitive(before + after) else { return nil }
        return SurroundingText(before: before, after: after)
    }

    /// API keys, tokens and "password: …" lines must not leave the Mac just because the cursor is next to them.
    public static func looksSensitive(_ text: String) -> Bool {
        let patterns = [
            "(?i)(password|passwd|passphrase|secret|api[_ -]?key|access[_ -]?key|auth[_ -]?token|bearer|private key)\\w*[\"']?\\s*[:=]\\s*\\S",
            "\\b(sk|pk|rk|gsk|ghp|gho|ghs|glpat|xox[abpr]|AKIA|AIza)[-_A-Za-z0-9]{12,}",
            "-----BEGIN",
            "(?<![A-Za-z0-9_-])(?=[A-Za-z0-9_-]*\\d)(?=[A-Za-z0-9_-]*[A-Za-z])[A-Za-z0-9_-]{32,}"
        ]
        return patterns.contains { text.range(of: $0, options: .regularExpression) != nil }
    }
}

/// Fits the dictated text to what is around it: the spaces a person would type, and no period in mid-sentence.
public enum CursorJoin {
    /// Models like to complete the sentence by repeating what is already in the field ("The launch" + "is moved").
    /// Removes such a repeat from the start or end, unless the speaker really said it.
    public static func removingEcho(_ output: String, raw: String, surrounding: SurroundingText) -> String {
        var result = output
        let before = words(surrounding.before), after = words(surrounding.after), said = words(raw)
        func same(_ a: ArraySlice<Substring>, _ b: ArraySlice<Substring>) -> Bool {
            a.elementsEqual(b) { bare($0) == bare($1) }
        }
        var written = words(result)
        for n in stride(from: min(before.count, written.count - 1), through: 2, by: -1)
        where same(before.suffix(n), written.prefix(n)) && !same(before.suffix(n), said.prefix(n)) {
            result = String(result[written[n].startIndex...])
            break
        }
        written = words(result)
        for n in stride(from: min(after.count, written.count - 1), through: 2, by: -1)
        where same(after.prefix(n), written.suffix(n)) && !same(after.prefix(n), said.suffix(n)) {
            result = String(result[..<written[written.count - n - 1].endIndex])
            break
        }
        return result
    }

    private static func words(_ text: String) -> [Substring] { text.split(whereSeparator: \.isWhitespace) }
    private static func bare(_ word: Substring) -> String { word.lowercased().trimmingCharacters(in: .punctuationCharacters) }

    /// The text after the cursor carries on with a lowercase word on the same line, so the sentence is not over.
    private static func isMidSentence(_ after: String) -> Bool {
        after.first { $0 != " " }.map { $0.isLowercase } ?? false
    }

    private static let abbreviations = ["etc.", "e.g.", "i.e.", "vs.", "mr.", "mrs.", "dr.", "no.", "a.m.", "p.m."]

    public static func join(_ text: String, surrounding: SurroundingText?, style: ContextStyle) -> String {
        guard let surrounding else { return text }
        var text = text
        if style != .code, text.hasSuffix("."), !text.hasSuffix(".."), isMidSentence(surrounding.after),
           !abbreviations.contains(words(text).last?.lowercased() ?? "") { text.removeLast() }
        guard let first = text.first, let last = text.last else { return text }
        var result = text
        if let previous = surrounding.before.last, needsSpace(previous, first, style: style) { result = " " + result }
        if let next = surrounding.after.first, isWordStart(next), !last.isWhitespace, !isUnspaced(last), last.isLetter || last.isNumber || ",.;:!?".contains(last) {
            result += " "
        }
        return result
    }

    private static func needsSpace(_ previous: Character, _ first: Character, style: ContextStyle) -> Bool {
        guard isWordStart(first), !isUnspaced(previous) else { return false }
        if previous.isLetter || previous.isNumber || ",;!?)]".contains(previous) || previous == "…" { return true }
        // In code "object." may be waiting for a member name; a capital letter after a period is a new sentence.
        if previous == "." || previous == ":" { return style != .code || first.isUppercase }
        return false
    }

    private static func isWordStart(_ c: Character) -> Bool { (c.isLetter || c.isNumber) && !isUnspaced(c) }

    /// Chinese, Japanese and Thai are written without spaces between words.
    private static func isUnspaced(_ c: Character) -> Bool {
        guard let v = c.unicodeScalars.first?.value else { return false }
        return (0x0E00...0x0E7F).contains(v) || (0x2E80...0x9FFF).contains(v) || (0xF900...0xFAFF).contains(v) || (0xFF00...0xFFEF).contains(v)
    }
}

/// What has keyboard focus, as far as Accessibility can tell.
public enum FocusedTarget: Equatable, Sendable {
    case editable
    /// Certain: a button, a picture, the Finder. ⌘V would go nowhere.
    case notEditable
    /// The app does not say. Many apps (Electron, terminals, web canvases) accept ⌘V anyway, so it is still tried.
    case unknown

    static let editableRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    static let controlRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem", "AXMenuBarItem",
        "AXMenuBar", "AXMenu", "AXImage", "AXSlider", "AXLink", "AXStaticText", "AXDisclosureTriangle", "AXDockItem"
    ]

    public static func classify(bundleID: String?, role: String?, acceptsText: Bool) -> FocusedTarget {
        if acceptsText || role.map(editableRoles.contains) == true { return .editable }
        if bundleID == "com.apple.finder" { return .notEditable }
        if let role, controlRoles.contains(role) { return .notEditable }
        return .unknown
    }
}
