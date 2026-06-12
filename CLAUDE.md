# CLAUDE.md

Guidance for Claude Code when working in this repository.

## What this is

**Claude Usage Bar** — a native macOS menu-bar app (SwiftUI `MenuBarExtra`) that
shows your real Claude usage as a **ring + percentage** in the top panel,
auto-refreshing every 5 minutes. Single-file Swift app built with `swiftc`
(no Xcode project).

## Data source (the important part)

It calls the **same authoritative endpoint as Claude Code's `/usage` command**:

```
GET https://api.anthropic.com/api/oauth/usage
  Authorization: Bearer <oauth access token>
  anthropic-beta: oauth-2025-04-20
```

The OAuth access token is read from the macOS login keychain item
**`Claude Code-credentials`** via the `security` CLI (JSON → `claudeAiOauth.accessToken`).
We do NOT implement OAuth ourselves — we reuse the token Claude Code already
stored. We re-read it on every refresh, so when Claude Code rotates the token we
pick up the fresh one automatically. On HTTP 401 we show "open Claude Code to
refresh login."

### Response shape (utilization is 0–100)

```json
{
  "five_hour":        { "utilization": 23.0, "resets_at": "...Z" },  // Current session
  "seven_day":        { "utilization": 31.0, "resets_at": "...Z" },  // Current week (all models)
  "seven_day_sonnet": { "utilization": 10.0, "resets_at": "...Z" },  // Current week (Sonnet only)
  "seven_day_opus":   null,
  ...
}
```

`resets_at` is ISO8601 with **microseconds** (`.733072+00:00`); `parseDate` trims
fractional seconds to 3 digits before handing to `ISO8601DateFormatter`.

> History: an earlier version computed usage by summing tokens from local
> `~/.claude/projects/**/*.jsonl` against a guessed budget. That never matched
> the real `/usage` percentages and was replaced by this endpoint. Don't go back
> to local-token estimation.

## UI / scope

Minimal by request: **percentages only** — no token counts, no budget field.
- Menu bar: ring (Core-Graphics `NSImage`) filled to the **session** % + the number.
- Dropdown (`.menuBarExtraStyle(.window)`): three labeled progress bars (session,
  week all, week Sonnet) each with % and a small "resets …" line, plus Refresh/Quit.
- Ring/bar color: green <50, yellow <70, orange <90, red ≥90.

## Architecture (all in `Sources/main.swift`)

- `Limit` / `Usage` — value models.
- `UsageSource` — keychain token read, endpoint fetch, JSON + date parsing.
- `UsageMonitor` — `ObservableObject`; 5-minute `Timer`, async fetch, published state.
- `makeRingImage` — menu-bar ring. `PercentRow` / `PopoverView` — dropdown.
- `ClaudeUsageBarApp` — `@main` `MenuBarExtra` scene.

Refreshes on launch, every 5 min, when the dropdown opens, and on the Refresh button.

## Build / run

```bash
./build.sh   # swiftc → ClaudeUsageBar.app (ad-hoc signed)
./run.sh     # build + relaunch
```

Gotchas: `-parse-as-library` is required (file is `main.swift` but uses `@main`);
target `macosx13.0` (MenuBarExtra needs macOS 13+); `LSUIElement` keeps it out of
the Dock. Keep it single-file and dependency-free (`swiftc`-only).
