import Foundation

/// Writing style OpenFlow applies based on where the text is going.
public enum ContextStyle: String, Sendable, CaseIterable {
    case casual, formal, code, neutral

    public var displayName: String {
        switch self {
        case .casual: "Casual chat"
        case .formal: "Email / formal"
        case .code: "Code / terminal"
        case .neutral: "Default"
        }
    }
}

/// Snapshot of the destination taken when dictation starts.
public struct AppContext: Sendable, Equatable {
    public var bundleID: String?
    public var appName: String?
    public var windowTitle: String?
    public var selectedText: String?
    /// Text around the cursor. Nil when it is off, unreadable, or not allowed (password fields, terminals).
    public var surrounding: SurroundingText?

    public init(bundleID: String? = nil, appName: String? = nil, windowTitle: String? = nil, selectedText: String? = nil, surrounding: SurroundingText? = nil) {
        self.bundleID = bundleID
        self.appName = appName
        self.windowTitle = windowTitle
        self.selectedText = selectedText
        self.surrounding = surrounding
    }

    public var style: ContextStyle { ContextStyleResolver.style(bundleID: bundleID, windowTitle: windowTitle) }
}

public enum ContextStyleResolver {
    static let casualApps: Set<String> = [
        "com.tinyspeck.slackmacgap", "com.apple.MobileSMS", "net.whatsapp.WhatsApp", "desktop.WhatsApp",
        "com.hnc.Discord", "ru.keepcoder.Telegram", "org.telegram.desktop", "com.facebook.archon",
        "com.microsoft.teams2", "com.microsoft.teams", "org.whispersystems.signal-desktop", "com.apple.iChat"
    ]
    static let formalApps: Set<String> = [
        "com.apple.mail", "com.microsoft.Outlook", "com.readdle.smartemail-Mac", "com.superhuman.electron",
        "com.microsoft.Word", "com.apple.iWork.Pages", "com.google.Chrome.app.Gmail", "it.bloop.airmail2",
        "com.mimestream.Mimestream", "com.freron.MailMate", "com.CanaryMail.mac"
    ]
    static let codeApps: Set<String> = [
        "com.apple.dt.Xcode", "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92",
        "dev.warp.Warp-Stable", "dev.warp.Warp", "com.apple.Terminal", "com.googlecode.iterm2", "dev.zed.Zed",
        "dev.zed.Zed-Preview", "com.sublimetext.4", "com.sublimetext.3", "com.exafunction.windsurf", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "io.alacritty", "com.panic.Nova", "com.vscodium", "com.google.antigravity"
    ]
    static let codeAppPrefixes = ["com.jetbrains.", "com.google.android.studio"]
    static let browsers: Set<String> = [
        "com.apple.Safari", "com.google.Chrome", "com.google.Chrome.canary", "org.mozilla.firefox", "company.thebrowser.Browser",
        "company.thebrowser.dia", "com.brave.Browser", "com.microsoft.edgemac", "com.operasoftware.Opera", "com.vivaldi.Vivaldi",
        "app.zen-browser.zen", "ai.perplexity.comet", "com.openai.atlas"
    ]

    static let formalTitleKeywords = ["gmail", "outlook", "inbox", "compose", "proton mail", "yahoo mail", "fastmail", "google docs", "notion"]
    static let casualTitleKeywords = ["slack", "whatsapp", "discord", "messenger", "telegram", "microsoft teams", "| messaging", "instagram"]
    static let codeTitleKeywords = ["github", "gitlab", "bitbucket", "stack overflow", "replit", "codesandbox", "colab", "jupyter", "vscode.dev", "cursor.com"]

    public static func isBrowser(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return browsers.contains(bundleID)
    }

    public static func style(bundleID: String?, windowTitle: String?) -> ContextStyle {
        if let bundleID {
            if codeApps.contains(bundleID) || codeAppPrefixes.contains(where: { bundleID.hasPrefix($0) }) { return .code }
            if casualApps.contains(bundleID) { return .casual }
            if formalApps.contains(bundleID) { return .formal }
            if !browsers.contains(bundleID) { return .neutral }
        }
        guard let title = windowTitle?.lowercased(), !title.isEmpty else { return .neutral }
        if casualTitleKeywords.contains(where: title.contains) { return .casual }
        if formalTitleKeywords.contains(where: title.contains) { return .formal }
        if codeTitleKeywords.contains(where: title.contains) { return .code }
        return .neutral
    }
}
