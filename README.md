# OpenFlow

OpenFlow is a free, open macOS dictation app in the style of modern voice-to-text tools: hold a key, speak naturally, let go, and polished text appears wherever your cursor is.

This is an independent implementation. It is not affiliated with or endorsed by Wispr AI, Inc., and does not use proprietary Wispr code, models, branding, private APIs, prompts, or outputs as training data.

## Features

- **Hold Fn to talk.** Hold Fn/🌐, speak, and let go. **Double-tap** for hands-free, then press once more to finish. **Esc** cancels. Every shortcut can be recorded in Settings, including Right ⌥, Right ⌘, Left ⌃, ⌃⌥, ⌥ Space and so on.
- **Cloud speech-to-text (bring your own key).** Groq `whisper-large-v3-turbo` by default, or OpenAI `gpt-4o-transcribe` / `whisper-1`. Your dictionary is sent as a vocabulary hint.
- **AI cleanup.** Removes fillers, fixes grammar and punctuation, keeps only the corrected version when you change your mind ("…Tuesday, no wait, Wednesday"), and turns spoken lists into real lists. It only rewrites what you said and never answers it. There are three levels: None, Light, and Full. If the model errors, takes longer than 8 seconds, or returns a number, weekday or dictionary term that the transcript does not support, OpenFlow falls back to the raw transcript plus local rule-based cleanup. The local rules only fix a spoken correction when a day, month or number is replaced by another one ("Tuesday sorry Wednesday"); the rest of the sentence is kept.
- **Context awareness.** The tone follows the frontmost app: casual in Slack, Messages, WhatsApp, and Discord; formal in Mail, Outlook, and Gmail/Outlook in a browser; code-friendly in Xcode, VS Code, Cursor, Terminal, Warp, iTerm, and JetBrains IDEs (identifiers, camelCase/snake_case, and no extra prose). Optionally, selected text is sent as context.
- **Command mode.** Select text, hold **Fn + Shift**, and say an instruction ("make this more formal", "translate to Hindi", "turn this into bullets"). The selection is replaced with the result.
- **Dictionary and snippets.** Preferred spellings are used by both the speech model and the cleanup model. Snippet trigger phrases expand to your saved text exactly as written.
- **Honest insertion.** OpenFlow first writes into the focused field through Accessibility and checks that the field changed; in that case your clipboard is not touched. Otherwise it pastes with ⌘V and then **restores your previous clipboard** (a copy you make in the meantime is kept). The result is reported only after the attempt. When OpenFlow cannot paste (no Accessibility, a password field, the keystroke could not be sent) the text stays on the clipboard and OpenFlow tells you why. Password fields (detected through Accessibility) are not read, copied from, or typed into.
- **Floating pill.** While recording it shows a live waveform, the elapsed time and your cancel shortcut. After that it shows the real stage (transcribing, refining, inserting) with the length of the recording. It never takes clicks and it follows Reduce Motion.
- **No silent audio loss.** A recording stops at 20 minutes and what was recorded is transcribed, with a note that the limit was reached. If transcription fails, that one recording is kept so you can **Retry** from Home or the menu bar.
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

## Shortcuts

All shortcuts live under **Settings → Shortcuts**. Click a field, then press the key or combination you want; it shows up as key caps. Press **Esc** to stop recording without changing anything, and use ↺ to reset a field (or **Reset all**).

| Action | Default | Notes |
|---|---|---|
| Push to talk (hold) | `fn 🌐` | Hold while speaking, release to insert. |
| Hands-free (toggle) | double-tap push-to-talk | You can also record a dedicated key. Press it once to start and again to insert. |
| Command mode (hold) | `fn 🌐` + `⇧` | Select text, hold the shortcut, and say an edit. If you start with push-to-talk and then add ⇧, it switches to command mode. |
| Cancel | `Esc` | Works even while you're holding fn. |

You can record:

- fn/Globe on its own
- a single modifier, which matches only that side (Right ⌥, Right ⌘, Left ⌃…)
- a modifier combo, which matches either side (⌃ ⌥)
- modifiers plus a key (⌥ Space, ⌃⌥ D, F13…)

The Settings screen warns you when two actions share keys, when a combo is a macOS shortcut (⌘Space for Spotlight, ⌃Space for input sources, ⌘⇧4 for screenshots…), or when a key is likely to fire by accident (a letter with no modifier, or Left ⌘ alone).

The push-to-talk behaviour picker offers:

- **Hold to talk · double-tap for hands-free** (the default; a single quick tap is ignored)
- **Press to start · press again to stop**
- **Hold to talk only**

Pressing any other key while you hold a shortcut cancels it, so shortcuts like fn+arrow keep working.

## Privacy

- There's no OpenFlow account, server, or analytics.
- **With a Groq or OpenAI key,** each recording (16 kHz mono WAV, held in memory) and its transcript are sent to that provider under your account. The frontmost app name and window title go along for style. Selected text is sent only if you turn that on, or when you use command mode.
- **Without a key,** recognition runs on your Mac with Apple Speech (on-device only) and cleanup is rule-based. Nothing is uploaded.
- History and settings live in `~/Library/Application Support/OpenFlow`. API keys live in your login Keychain under the service `dev.openflow.mac.api-keys`.
- The history file holds no more entries than the "Keep N transcripts" setting. Clearing history also forgets the last transcript used by *Paste Last Transcript*.
- **Audio is not saved after a successful dictation.** When a transcription fails, or OpenFlow quits before it finishes, that one recording is written to `~/Library/Application Support/OpenFlow/FailedAudio/` so you can retry. It is deleted when a retry delivers the text, when you discard it or cancel the retry, when you dictate again, and by *Reset All OpenFlow Data*. There is never more than one.
- Dictionary rows are learned only when you save a correction in History, and only for words that were in the raw transcript.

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

- `Sources/OpenFlowCore`: provider-neutral logic, all unit-tested. This includes settings, `OpenAICompatibleClient`, `PromptBuilder`, `CleanupEngine`, `MeaningGuard`, `ContextStyleResolver`, `HotkeyStateMachine`, `ClipboardTransaction`, `InsertionFlow`, `TextCleaner` (with `PhraseReplacer` and `SelfCorrection`), `CorrectionLearner`, `DictationPhase`, `FailedAudioStore`, and `WAVEncoder`.
- `Sources/OpenFlowMac`: the macOS integration. `AppDelegate` and `DictationController` orchestrate; `HotkeyMonitor` is the CGEventTap; then `AudioRecorder`, `AppleSpeechTranscriber`, `TextInserter`, `FrontmostContext`, `KeychainStore`, `OverlayPanel`, and the SwiftUI dashboard (`HomeView`, `AISettingsView`, `DashboardView`).

See [PRD.md](PRD.md) for the product definition and roadmap.
