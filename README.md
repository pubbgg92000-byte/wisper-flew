# OpenFlow

OpenFlow is a free, local-first macOS dictation app inspired by modern voice-to-text workflows. Trigger a shortcut, speak naturally, and insert cleaned text into the app you are using.

This is an independent implementation. It is not affiliated with or endorsed by Wispr AI, Inc., and does not use proprietary Wispr code, models, branding, private APIs, or outputs as training data.

## macOS application

- macOS menu-bar app
- Global toggle or press-and-hold dictation
- Configurable Control + Option shortcut
- Strictly on-device Apple Speech recognition (unsupported language packs are rejected rather than uploaded)
- Filler cleanup and spoken punctuation
- Automatic paste with clipboard fallback
- Searchable local transcript history with copy/delete/clear
- Dictionary replacements and spoken snippets
- Language selection, Escape-to-cancel, sounds, and retention settings
- Floating listening/processing indicator
- First-run permission dashboard
- Opens when you log in (turn off in Settings)
- Reusable `OpenFlowCore` Swift library

## Build and run

Requires macOS 14+ and Xcode Command Line Tools.

```bash
./scripts/build-app.sh
open dist/OpenFlow.app
```

On first launch, use the Home permission cards to allow Microphone, Speech Recognition, and Accessibility access. Put the cursor in a text field, press `Control + Option + Space`, speak, then press it again. Choose **Push to talk** in Settings if you prefer holding the shortcut while speaking.

OpenFlow refuses cloud recognition. If a selected language is unavailable, install its macOS Dictation language pack or choose another language in OpenFlow Settings.

Install for the current user:

```bash
./scripts/install.sh
```

The app is copied to `~/Applications/OpenFlow.app`.

## Development

```bash
swift test
swift build
```

See [PRD.md](PRD.md) for the full product definition and roadmap.

