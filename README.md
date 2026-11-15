# OpenFlow

OpenFlow is a free, open macOS dictation app in the style of modern voice-to-text tools: hold a key, speak naturally, let go, and polished text appears wherever your cursor is.

This is an independent implementation. It is not affiliated with or endorsed by Wispr AI, Inc., and does not use proprietary Wispr code, models, branding, private APIs, prompts, or outputs as training data.

## Features

- **Hold Fn to talk.** Hold the Fn/🌐 key (or Right ⌥, Right ⌘, or a custom chord), speak, and let go. **Double-tap** for hands-free, then press once more to finish. **Esc** cancels.
- **Cloud speech-to-text (bring your own key).** Groq `whisper-large-v3-turbo` by default, or OpenAI `gpt-4o-transcribe` / `whisper-1`. Your dictionary is sent as a vocabulary hint.
- **AI cleanup.** Removes fillers, fixes grammar and punctuation, keeps only the corrected version when you change your mind ("…Tuesday, no wait, Wednesday"), and turns spoken lists into real lists. It only rewrites what you said and never answers it. There are three levels: None, Light, and Full. If the model errors or takes longer than 8 seconds, OpenFlow falls back to the raw transcript plus local rule-based cleanup.
- **Context awareness.** The tone follows the frontmost app: casual in Slack, Messages, WhatsApp, and Discord; formal in Mail, Outlook, and Gmail/Outlook in a browser; code-friendly in Xcode, VS Code, Cursor, Terminal, Warp, iTerm, and JetBrains IDEs (identifiers, camelCase/snake_case, and no extra prose). Optionally, selected text is sent as context.
- **Command mode.** Select text, hold **Fn + Shift**, and say an instruction ("make this more formal", "translate to Hindi", "turn this into bullets"). The selection is replaced with the result.
- **Dictionary and snippets.** Preferred spellings are used by both the speech model and the cleanup model. Snippet trigger phrases expand to your saved text exactly as written.
- **Reliable insertion.** OpenFlow pastes with ⌘V and then **restores your previous clipboard**. Without Accessibility, the text stays on the clipboard and OpenFlow tells you why.
- **Floating pill.** A live waveform shows while recording, followed by the processing state.
- **History.** Both the raw and the cleaned text are kept, along with the app and the engine used. History is local, searchable, and can be cleared.
- **Apple on-device fallback.** With no API key, or when the cloud fails, OpenFlow uses strictly on-device Apple Speech.
- **API keys stay in the macOS Keychain.** Keys are never written to settings files, UserDefaults, or logs.
- Launch at login, sounds, language selection (or auto-detect), and a reusable `OpenFlowCore` Swift library.

## Quick start

Requires macOS 14+ and the Xcode Command Line Tools.

```bash
./scripts/install.sh          # builds, signs, copies to ~/Applications/OpenFlow.app
open ~/Applications/OpenFlow.app
```

1. **Add a key.** Open OpenFlow (menu-bar waveform → *Open OpenFlow…*) and go to the **AI** tab. Paste a Groq key (free tier at <https://console.groq.com/keys>) or an OpenAI key, click **Save**, then **Test connection**.
2. **Grant permissions** on the **Home** tab:
   - **Microphone**: to record while you dictate.
   - **Accessibility**: to paste into other apps and read which app you're in.
   - **Input Monitoring**: to hear the shortcut while other apps are focused.
   - **Speech Recognition** (optional): only for the on-device fallback.
   If a switch already looks **on** in System Settings but OpenFlow says it's off, the grant belongs to an older build. Click **Reset stale grants** (or remove OpenFlow with "–" and add it again), turn it back on, then quit and reopen OpenFlow.
3. **Free up the Globe key.** Go to System Settings → Keyboard → "Press 🌐 key to" and choose **Do Nothing**, so Fn doesn't also open emoji or Apple Dictation. You can also choose Right Option as the dictation key in Settings.
4. Click into any text field, **hold Fn**, speak, and let go.

## Shortcut behaviour

| Mode (Settings → Behavior) | What happens |
|---|---|
| Hold to talk · double-tap for hands-free (default) | Hold the key while speaking and release to insert. Double-tap to keep listening, then press again to insert. A single quick tap is ignored. |
| Press to start · press again to stop | Toggle. |
| Hold to talk only | Releasing always inserts. |

Command mode uses the dictation key + Shift. With a custom chord that already includes Shift, it uses the first free modifier, and Settings shows the exact keys. Pressing another key while holding the trigger cancels, so Fn+arrow and similar shortcuts keep working.

## Privacy

- There's no OpenFlow account, server, or analytics.
- **With a Groq or OpenAI key,** each recording (16 kHz mono WAV, held in memory) and its transcript are sent to that provider under your account. The frontmost app name and window title go along for style. Selected text is sent only if you turn that on, or when you use command mode.
- **Without a key,** recognition runs on your Mac with Apple Speech (on-device only) and cleanup is rule-based. Nothing is uploaded.
- History and settings live in `~/Library/Application Support/OpenFlow`. API keys live in your login Keychain under the service `dev.openflow.mac.api-keys`.

## Stable signing (keeps permissions across rebuilds)

macOS ties Accessibility and Input Monitoring grants to an app's code signature. Ad-hoc signatures change on every build, so each rebuild looks like a new app. `scripts/build-app.sh` signs with the first stable identity it finds:

1. `$OPENFLOW_SIGN_IDENTITY` (a name or SHA-1)
2. a self-signed **"OpenFlow Local Code Signing"** identity
3. your **Apple Development** or **Developer ID Application** identity
4. ad-hoc, as a last resort (with a warning)

If `security find-identity -v -p codesigning` lists nothing, create a local identity once:

```bash
./scripts/create-signing-identity.sh
./scripts/install.sh
```

Then re-grant the permissions one last time. The Home tab shows which signature the running build has.

## Development

```bash
swift build
swift test
./scripts/build-app.sh   # dist/OpenFlow.app
```

Layout:

- `Sources/OpenFlowCore`: provider-neutral logic, all unit-tested. This includes settings, `OpenAICompatibleClient`, `PromptBuilder`, `CleanupEngine`, `ContextStyleResolver`, `HotkeyStateMachine`, `ClipboardTransaction`, `TextCleaner`, and `WAVEncoder`.
- `Sources/OpenFlowMac`: the macOS integration. `AppDelegate` and `DictationController` orchestrate; `HotkeyMonitor` is the CGEventTap; then `AudioRecorder`, `AppleSpeechTranscriber`, `TextInserter`, `FrontmostContext`, `KeychainStore`, `OverlayPanel`, and the SwiftUI dashboard (`HomeView`, `AISettingsView`, `DashboardView`).

See [PRD.md](PRD.md) for the product definition and roadmap.
