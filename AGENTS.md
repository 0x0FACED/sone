# Project instructions

Build a polished, local-first music player with Telegram as its first music source. Linux desktop is the initial target; keep Android, macOS and Windows viable without implementing them prematurely.

## Context
- Read `docs/PRODUCT.md` before changing product behavior.
- Read `docs/ARCHITECTURE.md` before changing dependencies, persistence, Telegram or playback.
- Read `docs/design/DESIGN.md` and inspect relevant files in `docs/design/references/` before UI work.
- Discover relevant skills under `.agents/skills/` (or the agent's configured skill directory). Use only skills relevant to the task. Project requirements take precedence over generic skill advice.

## Engineering rules
- Flutter/Dart; feature-oriented modules with explicit boundaries. Prefer simple composition over speculative abstractions.
- Keep Telegram, persistence, playback and platform integrations outside widgets. UI consumes application state; never call TDLib directly from a widget.
- One authoritative playback state and queue. Handle asynchronous cancellation, stale events, disposal and errors explicitly.
- Never store credentials, phone numbers, session data or API hashes in source control or logs. Treat TDLib session files as secrets. Do not use Bot API as a substitute for user-account history.
- Verify package APIs, platform support and licensing against current upstream docs before adoption. Record architectural decisions and trade-offs; do not silently introduce a backend or new framework.
- Keep dependencies lean. No unnecessary code generation, service locator or generic repository hierarchy.
- Use fake adapters and deterministic fixtures for tests and previews, not fake production integrations.
- Do not claim a feature is working unless verified. Never swallow errors or leave misleading placeholders in production flows.

## UI rules
- Follow DESIGN.md; avoid default Material demo appearance and generic dashboard patterns.
- Maintain keyboard navigation, focus, hover, selection, accessibility and responsive layouts.
- Build reusable components and centralized tokens. Do not duplicate magic colors or spacing.
- For UI changes, run the app and inspect screenshots at the required window sizes when tooling permits. If visual verification is unavailable, state that explicitly.

## Workflow
1. Inspect repository and applicable instructions; identify constraints and existing patterns.
2. For substantial work, propose a small implementation plan and identify assumptions before changing architecture.
3. Implement one coherent vertical slice at a time; do not rewrite unrelated code.
4. Run formatting, static analysis and relevant tests (`dart format`, `flutter analyze`, `flutter test`); run a Linux build for native integration changes when feasible.
5. Report changes, checks actually run, known gaps and remaining decisions. Update relevant docs when contracts or behavior change.

Do not commit, publish, deploy or perform destructive operations unless explicitly requested.
