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
  User-Agent: claude-cli/<version> (external, cli)
```

> **Rate limiting (important):** this endpoint is rate-limited by a sliding window
> over recent requests, and a **custom `User-Agent` lands in a much stricter bucket
> that 429s almost immediately**. We therefore identify as a Claude Code client
> (`claude-cli/… (external, cli)`) — legitimate here since we reuse the CLI's own
> token for the same user's data on the same endpoint. Don't change it back to a
> custom UA. Also: poll gently (5-min timer, 60s burst throttle, exponential backoff
> on 429) and **cache the last-good percentages** so a 429 keeps the old numbers
> visible (like the CLI) instead of blanking — see `UsageMonitor.refresh`.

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

> History: an earlier version computed the **percentages** by summing tokens from
> local `~/.claude/projects/**/*.jsonl` against a *guessed budget*. That never
> matched the real `/usage` percentages and was replaced by this endpoint. Don't
> go back to estimating **percentages** from local tokens.
>
> Note: we *do* read the same local logs for the **raw token breakdown** (see
> below) — that's exact logged data, not a budget guess, so it doesn't conflict
> with the rule above. The endpoint returns no token counts at all.

## Token breakdown (local logs)

The endpoint gives only percentages, so the dropdown's **token** section comes from
the local logs instead. `UsageSource.localTokens(sessionStart:todayStart:)` walks
`~/.claude/projects/**/*.jsonl`, reads each line's top-level `timestamp`, its
`message.model`, and `message.usage`, and sums `input_tokens` / `output_tokens` /
`cache_creation_input_tokens` / `cache_read_input_tokens` into a `UsageBreakdown`.

- **Three windows, one pass**: 5-hour session (`five_hour.resets_at − 5h`, matches
  the session %), today (local midnight), and all-time. All-time needs every file,
  so we can't skip by mtime — we read all logs each refresh.
- **Per-model**: also grouped by `message.model` (shortened via `shortModel`, e.g.
  `claude-opus-4-8-…` → `opus-4-8`), sorted by all-time total, zero-token models
  dropped. This is the key signal for optimizing cost (Opus ≫ Haiku per token).
- **Dedupe**: retries/streaming write duplicate lines per `requestId` (~half of all
  lines), so we dedupe on `requestId` (fallback `uuid`) or cache tokens nearly double.
- Cache-read normally dwarfs the rest — that's the context re-read each turn.

## UI / scope

Minimal: percentages in the menu bar; a token breakdown in the dropdown.
- Menu bar: ring (Core-Graphics `NSImage`) filled to the **session** % + the number.
- Dropdown (`.menuBarExtraStyle(.window)`): three labeled progress bars (session,
  week all, week Sonnet) each with % and a small "resets …" line; then a **Tokens**
  grid (input / output / cache write / cache read + total) with columns 5h / Today /
  All, and a **By model** grid (total tokens per model × the same windows); plus
  Refresh/Quit.
- Ring/bar color: green <50, yellow <70, orange <90, red ≥90.

## Architecture (all in `Sources/main.swift`)

- `Limit` / `TokenTotals` / `ModelUsage` / `UsageBreakdown` / `Usage` — value models.
- `UsageSource` — keychain token read, endpoint fetch, JSON + date parsing, and
  `localTokens(sessionStart:todayStart:)` for the local-log token breakdown.
- `UsageMonitor` — `ObservableObject`; 5-minute `Timer`, async fetch, published state.
- `makeRingImage` — menu-bar ring. `PercentRow` / `TokenGrid` / `PopoverView` — dropdown.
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
