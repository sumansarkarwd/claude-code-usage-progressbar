# Claude Usage Bar

A tiny native **macOS menu-bar app** that shows your real Claude usage as a
**ring + percentage** in the top panel. Auto-refreshes every 5 minutes.

<p align="center">
  <img src="docs/screenshot.png" alt="Claude Usage Bar showing session, weekly, and Sonnet usage percentages" width="420">
</p>

The ring + percentage live in your menu bar; click it for the same three
percentages Claude Code's `/usage` shows:

- **Current session** (5-hour limit)
- **Current week (all models)**
- **Current week (Sonnet only)**

…each with a bar and when it resets.

Below the percentages, a **token breakdown** read from your local Claude Code
logs (so it needs no extra API calls):

- **Tokens** — input / output / cache write / cache read + total, across three
  windows: **5h** (current session), **Today**, and **All** time.
- **By model** — total tokens per model (e.g. `opus-4-8`, `sonnet-4-6`,
  `haiku-4-5`) for the same windows — handy for spotting where your usage goes
  and routing cheaper work to smaller models.

Nothing to configure.

---

## How it works

It calls the **exact same endpoint as Claude Code's `/usage` command**
(`https://api.anthropic.com/api/oauth/usage`), so the numbers always match what
Claude reports.

It authenticates by reusing the login you already have: it reads your Claude Code
OAuth token from the macOS **keychain** (`Claude Code-credentials`). So:

- **No separate login** — if you're signed in to Claude Code, this just works.
- The token is re-read on every refresh, so it stays current automatically.
- Nothing is sent anywhere except Anthropic's own usage endpoint.

> If the token has expired, open Claude Code once (which refreshes it) and the
> app will pick it up on the next refresh.

---

## Requirements

- macOS 13 (Ventura) or newer
- **Claude Code installed and logged in** (this app reuses its login)
- Swift toolchain (Xcode Command Line Tools) to build:
  ```bash
  xcode-select --install
  ```

---

## Install

### Option A — Download (no build, Apple Silicon)

1. Go to the [**Releases**](https://github.com/sumansarkarwd/claude-code-usage-progressbar/releases/latest) page and download `ClaudeUsageBar.zip`.
2. Unzip it and move `ClaudeUsageBar.app` to **Applications**.
3. Approve the app the first time (see below) — the ring then appears on the
   **right-hand side of your macOS menu bar**.

#### First launch: approving the app

The app is **not signed by an Apple-verified developer** (it's an open-source
hobby app, not notarized through Apple's developer program), so macOS Gatekeeper
blocks it on first launch. You only need to approve it **once**:

1. **Double-click** `ClaudeUsageBar.app` in Applications.
2. macOS shows a warning that the app can't be opened because it's from an
   unidentified developer — click **Done** (or **OK**) to dismiss it.
3. Open **System Settings → Privacy & Security**.
4. Scroll down to the **Security** section — you'll see
   *"ClaudeUsageBar.app was blocked…"* — click **Open Anyway**.
5. In the confirmation popup, click **Open Anyway** again (you may be asked for
   your password or Touch ID).

That's it — the ring shows up in the menu bar, and future launches open normally.

> **Terminal alternative:** instead of the steps above, you can clear the
> quarantine flag in one command and open the app directly:
> ```bash
> xattr -dr com.apple.quarantine /Applications/ClaudeUsageBar.app
> open /Applications/ClaudeUsageBar.app
> ```

> The release binary is built for **Apple Silicon (arm64)**. On Intel Macs, build
> from source (Option B). Building from source also skips the Gatekeeper warning
> entirely, since locally built apps aren't quarantined.

### Option B — Build from source

```bash
git clone https://github.com/sumansarkarwd/claude-code-usage-progressbar.git
cd claude-code-usage-progressbar
./run.sh
```

`run.sh` builds the app and launches it. Look at the **right-hand side of your
macOS menu bar** for the ring and percentage. To install it permanently:

```bash
cp -R ClaudeUsageBar.app /Applications/
```

### Launch at login (optional)

**System Settings → General → Login Items → "+"** → pick `ClaudeUsageBar.app`.

---

## Using it

| Element             | Meaning                                                  |
|---------------------|----------------------------------------------------------|
| **Menu-bar ring**   | Current session usage (5-hour window). Green → red.      |
| **Menu-bar number** | Same value as a percentage.                              |
| **Dropdown**        | All three percentages + reset times, then the token grid.|
| **Tokens grid**     | Input/output/cache tokens for 5h / Today / All.          |
| **By model**        | Total tokens per model for the same windows.             |
| **Refresh**         | Force an immediate update (also auto every 5 min).       |
| **Quit**            | Exit the app.                                            |

Colors: green <50%, yellow <70%, orange <90%, red ≥90%.

Updates happen on launch, **every 5 minutes**, when you open the dropdown, and on
the Refresh button. The percentages come from the `/usage` endpoint; the token
grid is computed locally from `~/.claude/projects/**/*.jsonl`. If the endpoint
rate-limits a refresh, the last-known percentages stay visible and the app backs
off automatically — the token grid keeps working throughout.

---

## Project layout

```
Sources/main.swift   # the entire app
Info.plist           # bundle metadata (LSUIElement = menu-bar only, no Dock icon)
build.sh             # swiftc → ClaudeUsageBar.app
run.sh               # build + (re)launch
CLAUDE.md            # notes for contributors / Claude Code
```

Single file, no dependencies, built straight with `swiftc`.

---

## Troubleshooting

- **"App can't be opened" / unidentified-developer warning** — expected for the
  downloaded release, since it isn't signed by an Apple-verified developer. Follow
  [First launch: approving the app](#first-launch-approving-the-app) (System
  Settings → Privacy & Security → **Open Anyway**). You only need to do it once.
- **"Not logged in" / "Session expired"** — open Claude Code and sign in (or just
  run it once to refresh the token), then hit **Refresh**.
- **A row shows "—"** — Anthropic returned no limit for that category (e.g. you
  haven't used Sonnet this week). That's expected.
- **Don't see it in the menu bar** — the bar may be full; the app has no Dock icon
  by design. Check `ClaudeUsageBar` is running in Activity Monitor.
- **Build fails** — ensure `swiftc --version` works and you're on macOS 13+.
