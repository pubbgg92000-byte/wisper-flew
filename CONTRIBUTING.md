# Contributing to OpenFlow

Human and AI contributors are welcome. Work from the requirements in `PRD.md` and keep changes small, testable, and independently implemented.

## Ground rules

- Do not inspect, decompile, scrape, or call private APIs of competing products.
- Do not copy proprietary code, prompts, assets, wording, model outputs, or visual design.
- Add tests for cleanup and reusable core behavior.
- Keep cloud providers optional and user-configured; never commit credentials.
- Preserve the local-first, no-account default.
- Document any new permission, retained data, or network request.
- Run `swift test` and `./scripts/build-app.sh` before handing off changes.

## Suggested agent workflow

1. Read `PRD.md`, `README.md`, and the files relevant to the selected milestone.
2. Choose one acceptance criterion or narrowly scoped feature.
3. State assumptions in the pull request or commit message.
4. Implement and test without rewriting unrelated work.
5. Update the PRD only when scope or an architectural decision genuinely changes.

The current next milestone is P1: a fully local Whisper provider, followed by configurable shortcuts, retryable audio, dictionary/snippets, and microphone/language settings.

