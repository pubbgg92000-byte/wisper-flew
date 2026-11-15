# Repository instructions for coding agents

- Read `PRD.md` before planning product changes.
- Follow the clean-room constraints in `PRD.md` and `CONTRIBUTING.md`.
- Use `OpenFlowCore` for provider-neutral logic and `OpenFlowMac` for macOS integration.
- Keep the default experience local-first, account-free, and free of telemetry.
- Do not add a required paid API or hard-coded secret.
- Add or update tests for behavior changes.
- Validate with `swift test` and `./scripts/build-app.sh`.
- Do not modify unrelated user work or commit unless explicitly asked.

