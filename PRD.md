# OpenFlow Product Requirements Document

**Status:** macOS beta with optional cloud (BYO key) speech + AI cleanup implemented; app-compatibility validation pending  
**Version:** 0.10  
**Date:** 15 November 2026

## 1. Product summary

OpenFlow is a free, open, local-first voice dictation tool that works in any macOS text field and exposes a reusable transcription/cleanup library for other applications. Focus a text field, trigger dictation, speak naturally, stop, and receive clean text at the cursor.

This is a clean-room implementation of publicly observable dictation workflows. It must not copy proprietary code, private APIs, prompts, model weights, visual assets, trademarks, or non-public details from Wispr Flow or any other product. Public product research informs requirements only. OpenFlow will use distinct branding, UI, architecture, copy, and tests.

## 2. Problem

Built-in dictation often preserves filler words, handles corrections poorly, and lacks domain vocabulary. Commercial tools improve the experience but may impose subscriptions, accounts, limits, and cloud processing. Users need a zero-subscription option that works across apps, creates readable text, can run locally, explains its data handling, and can be embedded in another project.

## 3. Goals

- Reliable macOS-first system-wide dictation.
- Free default path with no account.
- Local audio/transcript handling by default.
- Replaceable speech engines: optional user-supplied cloud providers (Groq, OpenAI; implemented in 0.10), Apple on-device Speech as the no-key default and fallback, fully local Whisper next.
- Reusable Swift library and stable provider interface.
- Clear installation, permissions, recovery, and failure states.
- Phased parity with high-value modern dictation workflows.

## 4. Non-goals for v1

- Pixel-for-pixel cloning or use of another product's name, assets, private APIs, network endpoints, or binaries.
- Meeting bots, calendar integrations, or organization administration.
- Mobile and Windows in the first release.
- Guaranteed insertion into secure/password fields.
- Training a proprietary speech model.

## 5. Target users

- Writers and knowledge workers drafting messages, documents, and notes.
- Developers dictating prompts and prose with technical vocabulary.
- Accessibility users reducing keyboard use.
- Privacy-conscious users requiring local processing.
- App developers embedding transcription and cleanup through `OpenFlowCore`.

## 6. Principles

- **Local first:** no account, analytics, or upload by default.
- **Never lose words:** preserve recoverable audio on failure and provide clipboard fallback.
- **Conservative cleanup:** improve readability without changing meaning; raw text remains available.
- **Immediate feedback:** show listening, processing, success, and failure clearly.
- **Accessible:** keyboard operation, VoiceOver labels, and non-colour status cues.
- **Provider-neutral:** recognition and optional rewriting are interfaces, not vendor dependencies.

## 7. Feature priorities

### P0 — usable MVP

| Capability | Requirement | Acceptance criterion |
|---|---|---|
| Global trigger | Toggle dictation from any app | Works while OpenFlow is in the background |
| State feedback | Menu-bar state and sound | Listening and processing are unambiguous |
| Speech-to-text | Apple Speech provider and current locale | A normal 5–30 second recording yields text |
| Cleanup | Fillers, whitespace, casing, spoken punctuation | Can be disabled; meaning remains intact |
| Insertion | Paste at cursor through clipboard | Editable fields receive text; otherwise clipboard retains it |
| Permissions | Microphone, speech, Accessibility | Denial gives recovery guidance without a crash |
| History | Recent successful transcripts stored locally | Entries are capped and history can be cleared |
| Privacy | No account, telemetry, or OpenFlow server | No app-controlled upload occurs |
| Packaging | Build `.app` and install per user | Fresh clone builds with documented commands |

### P1 — dependable free alternative

- Fully local `whisper.cpp` provider and checksum-verified model manager.
- Push-to-talk and toggle modes; configurable shortcut; Escape-to-cancel.
- Floating status pill with duration and input level.
- Failed-audio retry queue; never silently discard non-empty audio.
- Searchable history and retention controls.
- Custom dictionary, replacements, prioritised terms, and snippets.
- Multiple languages, auto-detection, and regional spelling.
- Microphone picker, ranking, and hot-plug recovery.
- Self-correction handling such as “Tuesday—sorry—Wednesday”.
- Launch at login and a guided permission/setup checklist.

### 0.10 — Wispr-style workflow (implemented, 15 Nov 2026)

The user chose cloud APIs for speech and cleanup. Everything below is opt-in via the user's own API key; with no key the app keeps the on-device path.

| Capability | Implementation |
|---|---|
| Cloud transcription | 16 kHz mono WAV in memory → OpenAI-compatible `/audio/transcriptions` (Groq `whisper-large-v3-turbo` default; OpenAI `gpt-4o-transcribe`/`whisper-1`). Dictionary + snippet triggers sent as `prompt` vocabulary hint. Apple on-device fallback on error. |
| AI cleanup | `/chat/completions` (Groq `openai/gpt-oss-120b` — Llama 3.3 70B was retired by Groq in Aug 2026; OpenAI `gpt-4o-mini`). Levels none/light/full. Strict original prompt: rewrite only, never answer; self-corrections, lists, punctuation. Output sanitizer + "looks like an answer" guard. 8 s timeout → raw transcript + local `TextCleaner`. |
| Context awareness | Frontmost bundle id (+ window title for browsers) → casual / formal / code / neutral style. Optional selected-text context via Accessibility (off by default). |
| Command mode | Trigger + Shift while text is selected → spoken instruction applied to the selection (AX selected text, ⌘C fallback) and pasted over it. |
| Dictionary & snippets | Used in the transcription hint, as preferred spellings in the cleanup prompt, and applied locally. Snippets are protected with placeholder tokens so the model cannot reword them. |
| Shortcut | CGEventTap (Input Monitoring) with NSEvent fallback. Default: hold Fn/Globe; also Right ⌥, Right ⌘, or a custom chord. Hold-to-talk, double-tap lock, toggle, push-to-talk; Esc cancels; other keys cancel a held trigger. Pure `HotkeyStateMachine` in core. Existing installs migrated once to hold-or-double-tap. |
| Insertion | ⌘V via CGEvent, previous clipboard (all types) restored after 0.8 s unless the user copied something new; transient pasteboard marker; clear message + clipboard fallback without Accessibility. |
| Overlay | Non-activating floating pill with live waveform, hands-free/command/processing/success/error states. |
| Settings | AI tab: provider, Keychain-stored keys, model ids, cleanup level, context toggles, fallback, test connection. History stores raw + cleaned + app + engine. |
| Permissions | Live Accessibility / Input Monitoring / Microphone / Speech cards with Settings deep links, stale-grant reset (`tccutil` for OpenFlow's bundle id only), Globe-key warning, signing status. Build script signs with a stable identity (env, local self-signed, Apple Development / Developer ID) before falling back to ad-hoc. |

0.11 (15 Nov 2026): shortcut recorder in Settings with separate recordable shortcuts for push-to-talk, hands-free (default double-tap), command mode and cancel. It distinguishes left/right modifiers, supports fn and modifier-only combos, detects conflicts and macOS system shortcuts, and migrates the old single-trigger settings. Matching lives in `ShortcutMatcher` in core.

Not yet done: automatic vocabulary learning, streaming/partial transcripts, microphone picker, persisted failed-audio retry, notarised distribution.

### P2 — contextual intelligence

- Read only an explicit, minimal text window around the cursor via Accessibility.
- Destination profiles: email, work chat, personal chat, editor, terminal, other.
- Conservative style formatting per destination.
- Optional local-LLM cleanup and optional bring-your-own-key cloud adapters, with data-boundary warnings.
- Voice commands for newline, paragraph, undo, and send, with confirmation for destructive actions.
- Selected-text transforms using user-authored prompts.
- Inspectable, resettable local vocabulary learning.

### P3 — expansion

- Windows tray application with UI Automation insertion.
- iOS keyboard and Android input/accessibility experience, subject to platform rules.
- Encrypted opt-in settings sync through user-owned storage.

## 8. Core user flows

### First run

1. Explain Microphone, Speech Recognition, and Accessibility permissions.
2. Request each permission only when required and provide recovery links.
3. Run a microphone test and select toggle or push-to-talk.
4. Confirm the shortcut and complete a practice insertion.

### Everyday dictation

1. Focus a text field and invoke the global shortcut.
2. OpenFlow signals listening immediately.
3. Speak naturally, including corrections and punctuation cues.
4. Stop via shortcut/release.
5. OpenFlow transcribes, cleans, and inserts the result.
6. Local history permits copy, retry, or deletion.

### Failure recovery

1. Recognition failure retains recoverable audio locally and offers Retry.
2. Insertion failure keeps the transcript on the clipboard and explains Command-V.
3. Missing permissions link to the correct System Settings pane.
4. Non-empty recordings are never silently discarded.

## 9. Functional requirements

### Audio capture

- Capture from the selected input as mono PCM suitable for the provider.
- Show duration and basic level feedback.
- Handle device changes and interruptions.
- Default maximum session: 20 minutes; warn before the limit.
- Never capture outside an explicit listening state.

### Provider contract

Every provider exposes availability, locales, streaming/one-shot capability, cancellation, and a result containing text plus available confidence, language, and timing. Provider selection must not change capture or insertion layers.

### Cleanup pipeline

Ordered, testable, independently switchable stages:

1. Unicode and whitespace normalization.
2. Spoken punctuation and paragraph cues.
3. Conservative filler removal.
4. Repetition and self-correction handling.
5. Dictionary replacements and casing.
6. Destination formatting.
7. Optional AI rewrite, labelled and disabled by default.

### Text insertion

- Paste into the active editable control using Accessibility/keyboard events.
- Retain text on the clipboard whenever insertion cannot be confirmed.
- Do not read context from password or secure fields.
- Replace selected text only when the user enables it.

### History and storage

- Store settings and metadata in the user's Application Support directory.
- Default to the latest 100 local entries; allow configuration.
- Delete successful audio immediately by default.
- Provide clear-history and clear-all-data controls.
- No telemetry in v1; future diagnostics must be opt-in and content-scrubbed.

## 10. Non-functional requirements

- Listening feedback under 150 ms.
- Target under 2 seconds from stop to insertion for a 15-second local dictation on Apple Silicon after warm-up.
- No loss on paste failure; recover recognizer/network interruptions.
- Hardened runtime for releases, least-privilege entitlements, no embedded secrets.
- Idle CPU near zero; idle memory below 150 MB excluding a local model.
- macOS 14+ and Apple Silicon first; universal binary before stable v1.
- Full keyboard navigation, VoiceOver names, Reduce Motion, and status not conveyed only by colour.
- Deterministic cleanup tests, provider mocks, insertion boundary tests, and manual permission matrix.

## 11. Architecture

```text
Global Shortcut / Menu
          |
   Dictation Coordinator ---- Status UI
          |
      Audio Capture
          |
 TranscriptionProvider  <---- Apple Speech / whisper.cpp / optional BYO cloud
          |
    Cleanup Pipeline ---- Dictionary / Snippets / Style
          |
      Text Inserter ----- Accessibility + clipboard fallback
          |
 Local History Store
```

- `OpenFlowCore`: models, cleanup, settings, history, provider protocol.
- `OpenFlowMac`: lifecycle, shortcut, capture, Apple Speech, insertion, permissions.
- Future `OpenFlowWhisper`: `whisper.cpp` adapter and model manager.
- Future `OpenFlowKit`: stable public facade for embedding in apps.

The macOS-first Swift architecture minimises moving parts for a working native MVP. If Windows becomes a committed target, evaluate moving provider-neutral audio, VAD, and cleanup into Rust while retaining thin native platform adapters.

## 12. Reuse and installation

Swift projects can depend on this repository and import `OpenFlowCore`. The public API follows semantic versioning after v1. The desktop app installs to `~/Applications` or `/Applications`; consumers do not copy source files.

Future non-Swift integration:

- local Unix-domain socket with per-user permissions;
- start, stop, cancel, status, and transcript events;
- C ABI, then Node and Python wrappers;
- explicit caller authorisation.

## 13. Privacy threat model

Sensitive assets: microphone audio, transcript, cursor context, vocabulary, and active app identity. Risks include unintended capture, cloud upload, broad Accessibility reads, history leakage, insecure temporary files, and third-party providers.

Controls: visible listening indicator; explicit trigger; local processing by default; ephemeral context; secure-field exclusion; atomic user-local writes; clear provider data-boundary disclosure; no account/analytics; export/delete controls.

## 14. Success metrics

Computed locally unless explicitly exported:

- successful insertions / completed dictations ≥ 97%;
- correction burden below 5 changed words per 100 dictated words on internal fixtures;
- median end-to-insert latency meets target;
- crash-free sessions ≥ 99.5%;
- practice completed in under 3 minutes;
- zero unrecoverable non-empty recordings in failure tests.

## 15. Test plan

- Unit: cleanup stages, dictionary precedence, settings migration, history cap.
- Contract: common fixtures for every transcription provider.
- Integration: capture-to-result plus clipboard/paste in TextEdit, browsers, chat apps, editors, and Terminal.
- Permissions: grant, denial, revocation, and re-grant.
- Resilience: offline, unavailable recognizer, microphone disconnect, focus change, cancellation, long recording.
- Privacy: network inspection in local mode, secure-field checks, temp deletion, data reset.
- Release: clean install, launch at login, update, uninstall, and universal-binary validation.

## 16. Delivery plan

### Milestone 0 — foundation (complete)

PRD, Swift package, deterministic cleanup tests, menu-bar MVP, toggle shortcut, paste fallback, local history, and build/install scripts.

### Milestone 1 — dependable local beta (partially complete)

Completed: floating status UI, toggle/push-to-talk shortcuts, local history, dictionary/snippets, language selection, cancellation, onboarding, launch at login, build and installer (stable-identity signing since 0.10). Remaining for a public v1: bundled Whisper fallback/model manager, explicit microphone selector, persisted failed-audio retry, Apple Developer signing/notarisation, and a compatibility matrix on real target apps.

### Milestone 2 — smart workflow (largely complete in 0.10 via BYO-key cloud)

Done: destination styles, AI correction/cleanup with local fallback, selected-text transforms (command mode). Remaining: optional local-LLM cleanup, inspectable vocabulary learning, embedding API, and IPC.

### Milestone 3 — cross-platform

Windows implementation followed by separately scoped mobile feasibility work.

## 17. Open decisions

- Default local Whisper model size versus download, latency, memory, and accuracy.
- Clipboard restoration timing (currently 0.8 s) across diverse applications.
- Signing/notarisation ownership and update distribution.
- License choice; Apache-2.0 is recommended for reuse and explicit patent terms.
- Hardware and language quality gates for stable v1.

## 18. Definition of done for v1

A new macOS user can install OpenFlow, complete permissions, dictate into the top ten tested applications, recover every failed insertion, use a fully local speech model without an account/subscription, manage history/dictionary/settings, and embed the versioned core library in another Swift project using documented APIs.

## 19. Public research references

- [Official product overview](https://docs.wisprflow.ai/articles/2772472373-what-is-flow)
- [Official setup and permissions](https://docs.wisprflow.ai/articles/3152211871)
- [Official language behavior](https://docs.wisprflow.ai/articles/3191899797-Use-Flow-with-multiple-languages)
- [Official context-awareness behavior](https://docs.wisprflow.ai/articles/4678293671-feature-context-awareness)
- [Official desktop/mobile navigation](https://docs.wisprflow.ai/articles/5096240724-navigating-the-wispr-flow-app-desktop-ios-and-android)
- [Official pricing](https://docs.wisprflow.ai/articles/9559327591)
- [Official privacy statement](https://wisprflow.ai/privacy)
- [Official terms](https://wisprflow.ai/terms-of-service)



### 0.12 — Accuracy and learning (implemented, 10 Dec 2026)

| Capability | Implementation |
|---|---|
| Accuracy | Groq default `whisper-large-v3` (turbo selectable, automatic fallback on 429); `language=en`; `verbose_json` segments; `WhisperPromptBuilder` (lead sentence + glossary from Dictionary, learned and pending words, code-context terms) kept inside a pessimistic ~190-token budget; one automatic retry on transient network/429/5xx. |
| Audio | `AudioPreparer`: 20 ms-frame voice-activity analysis against the clip's own noise floor, gain for quiet speech (max 6x, no clipping), 0.25 s lead and 0.4 s trail silence. Microphone starts before the Accessibility context read. Recording cap 12 min (WAV < 25 MB upload limit). |
| Silence / hallucinations | Local VAD gate before upload; `HallucinationFilter` drops known phrases ("Thank you.", "Thanks for watching") without speech behind them, `no_speech_prob`/`avg_logprob` evidence, repetition loops and prompt echoes; trims a trailing "Thank you." after real speech. |
| Cleanup | Prompt forbids changing digits, codes and identifiers; code contexts write spoken numbers as digits; replies that stop with `finish_reason=length` are rejected (local cleanup used) instead of inserted truncated; 12 s timeout. |
| Learning | `CorrectionWatcher` watches the focused field for up to 60 s after insertion, `EditDetector` finds what the inserted text became, `CorrectionLearner` diffs it; `LearnedVocabulary` stores corrections (pending until seen 1 or 2 times), frequency terms (`FrequencyLearner`), manual and AI-suggested words in `settings.json`. The Learned tab shows, approves and removes them. |
| Migration | `settingsVersion` 2: existing Groq turbo setting moves to v3 once; vocabulary list seeded once. |


### 0.15 — Personalization & reliable learning (implemented, 22 Dec 2026)

| Capability | Implementation |
|---|---|
| Personal profile | `PersonalProfile` (name, work/domain, accent/English variety, names/projects/product terms, writing style, keep numbers as digits) editable in **Personalize → Profile**; feeds both `WhisperPromptBuilder` (vocabulary + short domain hint) and `PromptBuilder.cleanupSystemPrompt` (speaker profile + preferred spellings). |
| Reliable learning in VS Code / Warp | **Menu Bar → Fix Last Dictation…** (and Home button) jumps straight to **History** with the newest dictation open for **Save & Learn**, recording directly into active learned words. `FrontmostContext` also tries `AXManualAccessibility` and parameterized range reads for Electron/Chromium fields, and filters placeholder text (`kAXPlaceholderValueAttribute`). |
| Safety guards | `EditDetector`, `CorrectionLearner`, and `LearnedVocabulary` reject chat placeholders (e.g. `Queue another message…`), full-field replacements with no shared words, and number-changing rules (`207 → 208`, `S3 → S4`). Migration v4 cleans invalid pending placeholder corrections and seeds the profile once. |
| Optional Voice setup | **Personalize → Voice setup**: 4 editable sentences built from the user's own terms; records via the existing `AudioRecorder`, transcribes raw speech, diffs with `VoiceSetupAnalyzer`, and lets the user approve corrections to save locally. Does not retrain the cloud speech model. |

### 0.16 — Smart microphone, latency and cursor context (implemented, 24 Dec 2026)

| Capability | Implementation |
|---|---|
| Warm window | `MicrophoneKeepReady` (Core, tested) owns every "may the microphone be open" decision. Default 15 minutes after the last dictation; released state blocks watchdog, wake and device changes. Nothing opens at launch. Retry backoff 5/15/30/60 s, also for a device that opens but stays silent. |
| Menu bar | Live `MicrophoneStatus`, **Keep Microphone Ready**, **Release Mic Now** / **Warm Up Mic**. |
| Latency | `StageTimings` line per dictation. Release tail ends at 0.28 s when the voice has stopped (0.45 s at most); no focus wait when the target app is already in front; provider connection opened at key-down; context read during speech and the tail. Upload stays 16 kHz mono 16-bit WAV. |
| Cursor context | `SurroundingTextReader` (200 before / 100 after); given to cleanup as data, with rules in the system prompt; `CursorJoin` adds missing spaces; output that repeats field text is rejected. |
| Clipboard | Transient, auto-generated and concealed markers on paste-only text; restore on by default (1.2 s, skipped when the clipboard changed). |
| Feedback | Cold-start sound at first real audio; peak and RMS logged for every dropped clip; paused iPhone named; no text field → copied with instructions. |
| Migration | `settingsVersion` 5: idle time 0 → 15 with keep-ready on, clipboard restore on. |
| Later | Streaming recognition over WebSocket (OpenAI Realtime, Deepgram) would remove most of `asrMs`; it needs a second provider. |

### 0.16.1 — Prefer the iPhone microphone (24 Dec 2026)

| Capability | Implementation |
|---|---|
| Automatic input | With no chosen microphone, OpenFlow records from a connected iPhone/iPad Continuity mic (transport `ccwd`/`ccwl`, or a name containing iPhone/iPad) instead of following a Bluetooth speakerphone default. A chosen UID still wins. |
| Missing Continuity mic | If an iPhone/iPad is on USB but its microphone is not in CoreAudio, Home explains unlocking the phone and reconnecting Continuity Camera. |
| Call-quality fallback | A Bluetooth input at 8–16 kHz loses to a full-quality mic when no phone mic is present. |
| Bound-device format | After AUHAL is bound to the chosen mic, capture uses that device's hardware format even when the engine output format still shows the system default (8 kHz Bluetooth). |
