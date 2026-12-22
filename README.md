# OpenFlow

OpenFlow is a free, open macOS dictation app in the style of modern voice-to-text tools: hold a key, speak naturally, let go, and polished text appears wherever your cursor is.

This is an independent implementation. It is not affiliated with or endorsed by Wispr AI, Inc., and does not use proprietary Wispr code, models, branding, private APIs, prompts, or outputs as training data.

## Features

- **Hold Fn to talk.** Hold Fn/🌐, speak, and let go. **Double-tap** for hands-free, then press once more to finish. **Esc** cancels. Every shortcut can be recorded in Settings, including Right ⌥, Right ⌘, Left ⌃, ⌃⌥, ⌥ Space and so on.
- **Cloud speech-to-text (bring your own key).** Groq `whisper-large-v3` by default (`whisper-large-v3-turbo` is selectable and used automatically if v3 is rate-limited), or OpenAI `gpt-4o-transcribe` / `whisper-1`. English is sent as the language, together with a vocabulary hint built from your Dictionary, learned words and the app you are in. Quiet recordings are amplified, a little silence is added at both ends, and clips with no speech (or text the model invented for silence, like “Thank you.”) are dropped.
- **AI cleanup.** Removes fillers, fixes grammar and punctuation, keeps only the corrected version when you change your mind ("…Tuesday, no wait, Wednesday"), and turns spoken lists into real lists. It only rewrites what you said and never answers it. There are three levels: None, Light, and Full. If the model errors or takes longer than 12 seconds, OpenFlow falls back to the raw transcript plus local rule-based cleanup.
- **Context awareness.** The tone follows the frontmost app: casual in Slack, Messages, WhatsApp, and Discord; formal in Mail, Outlook, and Gmail/Outlook in a browser; code-friendly in Xcode, VS Code, Cursor, Terminal, Warp, iTerm, and JetBrains IDEs (identifiers, camelCase/snake_case, and no extra prose). Optionally, selected text is sent as context.
- **Command mode.** Select text, hold **Fn + Shift**, and say an instruction ("make this more formal", "translate to Hindi", "turn this into bullets"). The selection is replaced with the result.
- **Learns as you speak.** The **Learned** tab lists words OpenFlow picked up: corrections you made to inserted text (in apps that expose their text to Accessibility; a fix is replaced automatically after you make it once or twice, your choice), and names or technical terms you use often. Approve, remove or add words yourself, or press *Improve with AI* to have your cleanup model suggest vocabulary from recent dictations (user-triggered, suggestions stay unused until approved). Everything is stored locally in `settings.json`.
- **Dictionary and snippets.** Preferred spellings are used by both the speech model and the cleanup model. Snippet trigger phrases expand to your saved text exactly as written.
- **Reliable insertion.** OpenFlow pastes with ⌘V and then **restores your previous clipboard**. Without Accessibility, the text stays on the clipboard and OpenFlow tells you why.
- **Keep microphone ready (on by default, for Bluetooth and iPhone microphones).** A Bluetooth headset needs 1–2 s to bring up its microphone link (SCO/HFP) and delivers only silence until then, so words spoken right after the shortcut would be lost. OpenFlow measures this: a cold headset delivers its first buffer after ~0.2 s but real sound only after ~0.9–2.1 s (longer when Bluetooth keyboards/mice are connected, because macOS renegotiates their sniff timing first). No macOS API can skip that link bring-up, so OpenFlow keeps the headset's microphone open while you use the Mac, remembers the last ~1.5 s, and puts the last 0.7 s in front of each recording, so speech that starts at the key press is complete. It closes when the screen locks or the Mac sleeps and reopens on unlock/wake, reopens after the headset reconnects or the default microphone changes, and a watchdog reopens it within ~5 s if it ever stops delivering audio. If it is not open (right after wake or reconnect) the pill shows *Getting microphone ready…* until real sound arrives. Trade-offs: the macOS orange microphone indicator stays on and the headset plays at call quality while it is open. Nothing is recorded or sent until you dictate. Bluetooth inputs and an iPhone/iPad used as the Mac's microphone (Continuity, over USB or wirelessly, which takes about 0.8–1.8 s to start) are kept open; wired and USB microphones are not. Turn it off or set an idle time in **Settings → Microphone**.
- **Microphone picker.** **Settings → Microphone → Dictate with** chooses the microphone for OpenFlow only (System default otherwise). A wired or USB microphone starts in well under 0.1 s and leaves Bluetooth headphones in high-quality stereo.
- **Floating pill.** A live waveform shows while recording, followed by the processing state. It appears the instant you press the shortcut; the microphone starts in the background, and a slow microphone (typically a Bluetooth headset switching to its mic) shows "Starting microphone…" until it is really recording.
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

## Measuring responsiveness

OpenFlow logs timings (labels and milliseconds only, never audio or text):

```bash
log show --last 5m --style compact --predicate 'subsystem == "dev.openflow.mac" AND category == "latency"'
```

You will see the launch time, how long after the key press the overlay appeared, when the microphone started delivering audio, and a warning-style line showing how long each shortcut press waited for the main thread.
