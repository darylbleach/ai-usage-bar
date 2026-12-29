# AI Usage Bar

**See how much of your AI subscription limits you've used, right in the macOS menu bar.**

AI Usage Bar is a small native macOS menu bar app that tracks plan usage limits across the AI tools
you pay for: **Claude**, **Codex (ChatGPT)**, **Google Antigravity** and **Grok**. One glance at the
menu bar shows how close you are to each limit; click it for every window, its reset time and your
plan.

<!-- Add a screenshot: save one as docs/screenshot.png and uncomment the next line. -->
<!-- ![AI Usage Bar menu open](docs/screenshot.png) -->

It tracks **subscription plan limits** (the 5-hour and weekly windows on Pro, Max, Team and similar
plans), not pay-as-you-go API spend.

---

## Contents

- [Features](#features)
- [Supported services](#supported-services)
- [Requirements](#requirements)
- [Install](#install)
- [First-run setup](#first-run-setup)
- [Reading the menu bar](#reading-the-menu-bar)
- [The menu panel](#the-menu-panel)
- [Settings](#settings)
- [Custom icons](#custom-icons)
- [Updating](#updating)
- [Stopping repeat permission prompts](#stopping-repeat-permission-prompts)
- [Privacy and security](#privacy-and-security)
- [How each service is read](#how-each-service-is-read)
- [Troubleshooting](#troubleshooting)
- [Project structure](#project-structure)
- [Adding a service](#adding-a-service)
- [Limitations](#limitations)
- [Credits](#credits)
- [License](#license)

---

## Features

- **Native and lightweight.** SwiftUI menu bar app, no Electron, no Dock icon.
- **All your limits in one place.** 5-hour sessions, weekly pools and per-model weekly limits
  (for example Claude's Fable or Antigravity's Argon), each with its reset time.
- **Compact menu bar readout.** One icon and number per service, with markers for weekly limits,
  limits at 90 %+, limits that have reset, and stale readings.
- **Prefers each vendor's own tool.** Where an official command-line tool is installed (Claude Code,
  Codex CLI, Antigravity CLI), the app asks that tool for your limits instead of handling a login
  itself. Those tools run inside a macOS sandbox.
- **Website sign-in where it adds something.** claude.ai and grok.com are read the same way their
  own usage pages are, which gives details the CLIs don't (Claude per-model limits, Grok extra
  usage). Sessions survive restarts and updates.
- **Self-updating from a zip.** Drop a new `AIUsageBar*.zip` into Downloads and click **Install**;
  after you confirm, the app builds the new version, replaces itself and relaunches.
- **Alerts.** A macOS notification when a limit reaches 80 % and again at 90 %, and one when a
  claude.ai or grok.com sign-in expires. Click that one to sign in again.
- **Recovers by itself.** Refreshes when your Mac wakes or gets back online, and retries brief failures
  quietly. A warning appears only once the numbers are over 10 minutes old.
- **Bring your own icons.** Use any icon files you like per service, tinted to match the menu bar.
- **Launch at login**, refresh on demand (⌘R), automatic refresh every 3 minutes.

## Supported services

| Service | What's shown | Source (in order of preference) | Sign-in |
|---|---|---|---|
| **Claude** (Pro, Max, Team) | 5-hour session, weekly limit, per-model weekly limits such as Fable | claude.ai usage data → `claude -p /usage` (Claude Code) | Sign in to claude.ai inside the app, or be signed in to Claude Code |
| **Codex** (ChatGPT plans) | 5-hour and weekly windows, free full resets | Codex session logs → Codex CLI app server | `codex login` |
| **Google Antigravity** | Tracked model families (default: Argon), 5-hour and/or weekly | Antigravity CLI `agy` → the running Antigravity app | Sign in to Antigravity / `agy` |
| **Grok** (SuperGrok, X Premium+) | The single weekly pool shared across Grok apps, plus extra usage this month | grok.com usage data | Sign in to grok.com inside the app |

## Requirements

- macOS 14 (Sonoma) or later, Apple silicon or Intel.
- Xcode 16+ or its Command Line Tools (`xcode-select --install`) to build. Running the tests
  (`swift test`) needs Xcode itself.
- At least one of the services above, and optionally their CLIs:
  [Claude Code](https://docs.anthropic.com/en/docs/claude-code),
  [Codex CLI](https://github.com/openai/codex),
  the [Antigravity](https://antigravity.google) CLI (`agy`).

## Install

```bash
git clone https://github.com/darylbleach/ai-usage-bar.git
cd ai-usage-bar
./bundle.sh
```

This builds a release binary and wraps it in `build/AIUsageBar.app`. Move it to your Applications
folder and open it:

```bash
mv build/AIUsageBar.app /Applications/
open /Applications/AIUsageBar.app
```

Opening it from Applications matters: updates replace the copy that's running, and **Launch at login**
needs a real `.app` bundle.

You can also open `Package.swift` in Xcode to edit and debug, but use `bundle.sh` to produce the app
itself.

## First-run setup

The app works with whatever you have; services you haven't set up simply show what's needed.

### Claude

1. Click **Sign in** on the Claude card (or **Settings → Claude → Sign in to Claude…**).
2. Log in to claude.ai in the window that opens, using the account and organization whose limits you
   want to see. The window closes by itself once usage can be read.

**Easiest way in:** choose **Continue with email**. In the email claude.ai sends, right-click the
sign-in button, copy its link, and click **Paste Email Link** at the bottom of the window. (Clicking the
link opens your browser and signs you in there instead of in the app.)

**Google accounts:** the Google pop-up opens, but Google may refuse to sign in inside an app window. Use
email with the same address. If that isn't possible, copy the `sessionKey` cookie for claude.ai from your
browser (Chrome: ⌥⌘I → Application → Cookies → `https://claude.ai`) and paste it into **Settings → Claude
→ Use a session key instead**. The app checks the key before keeping it. Treat that value like a
password; paste it only into the app.

If you don't sign in to claude.ai, the app falls back to asking Claude Code (`claude -p /usage`), which
works as long as Claude Code is installed and signed in.

### Codex

Nothing to do if you already use the Codex CLI and are signed in. If you aren't, **Sign in** on the Codex
card opens Terminal and runs `codex login` for you; Codex keeps that login and the app never sees it. The app reads the limits
Codex records on every prompt, and asks the Codex CLI directly when those are out of date.

### Antigravity

If the Antigravity CLI (`agy`) is installed and signed in, it's used automatically and works even when
the Antigravity app is closed. Otherwise readings come from the Antigravity app while it's open.

By default only **Argon** is shown. To track other model families, edit `trackedModels` at the top of
`Sources/AIUsageBar/Providers/AntigravityAdapter.swift`.

### Grok

Click **Sign in** on the Grok card and log in to grok.com. The window closes by itself once usage can
be read. If X or Google sign-in is refused inside the window, sign in with email on grok.com instead.

## Reading the menu bar

Each service shows its icon and the percentage used of its **most-used current limit**, the one that
will stop you first.

| You see | Meaning |
|---|---|
| `23` | 23 % used |
| `81ʷ` | that limit is a weekly one |
| `92!` | 90 % or more used |
| `—` | every limit has reset since the last reading |
| dimmed | the reading is more than 45 minutes old |

Services with no data yet don't appear in the menu bar.

## The menu panel

Click the menu bar item to open the panel:

- One card per service with its plan, when it was last updated, and a row per limit: usage bar,
  percentage and reset time. Bars turn orange at 50 % and red at 80 %.
- A limit that has rolled over since the last reading shows **has reset** instead of an old number.
- Notes under a card add context, for example *Weekly pool shared across Grok apps*, *Extra usage this
  month: $0.54*, or *2 free full resets available*.
- Problems appear on the card itself, with a **Sign in** button where that's the fix.
- The footer has **Refresh** (⌘R), **Launch at login**, **Settings** and **Quit** (⌘Q).

## Settings

- **Alerts:** turn the 80 %, 90 % and expired sign-in notifications on or off (on by default). Each limit alerts once per
  threshold until it resets. macOS asks for permission the first time.
- **Icons:** open the custom icons folder and reload icons.
- **Claude:** see whether you're signed in to claude.ai, sign in or out, or paste a session key.
- **Grok:** see whether you're signed in to grok.com, sign in or out, and optionally override the usage endpoint if grok.com moves it
  (leave empty to use the built-in one).

## Custom icons

By default each service uses an SF Symbol. To use your own icons:

1. **Settings → Open icons folder** (`~/Library/Application Support/AIUsageBar/Icons`).
2. Add files named `claude`, `codex`, `antigravity` and `grok`, as `.pdf` or `.png`.
3. Click **Reload icons**.

Monochrome images on a transparent background work best; they're tinted to match the menu bar. PDF
stays sharpest; for PNG, about 64×64 px is plenty. The icons folder lives outside the app, so updates
never touch it.

No company logos are included in this repository. If you use official logos, get them from each
company's brand or press page and follow its usage guidelines.

## Updating

1. Put a new `AIUsageBar.zip` (a zip of this project) in `~/Downloads`.
2. The panel shows **Update downloaded**; click **Install**.
3. Check the file name and the site it was downloaded from, then confirm. **Installing runs the code in
   the zip**, so only continue with a file you put there yourself. The app can't prove who made it.
4. The app builds the new version in the background (about a minute), checks it, replaces itself and
   relaunches. The zip is moved to the Trash.

Settings, sign-ins and icons carry over. If the build or copy fails, the current version keeps running and
the panel says what went wrong; build output is in `~/Library/Logs/AIUsageBar/update.log`. If the new
version can't be opened after the swap, the previous one is put back.

From a git checkout you can also just pull and rebuild:

```bash
git pull && ./bundle.sh && rm -rf /Applications/AIUsageBar.app && mv build/AIUsageBar.app /Applications/
```

## Stopping repeat permission prompts

By default the app is ad-hoc signed, so macOS treats every build as a new app and may ask again for
things like access to your Downloads folder. A stable self-signed certificate fixes that:

1. Open **Keychain Access → Keychain Access menu → Certificate Assistant → Create a Certificate**.
2. Name it `AIUsageBar Signing`, Identity Type **Self Signed Root**, Certificate Type **Code Signing**,
   then **Create**.
3. Rebuild once with `./bundle.sh`. Every later build is signed with it.

To use a different identity, set `CODESIGN_IDENTITY` before running `bundle.sh`.

## Privacy and security

**What the app stores**, all under your user account:

| Location | Contents |
|---|---|
| `~/Library/Application Support/AIUsageBar/claude-session.plist` | claude.ai session cookies (permissions 600) |
| `~/Library/Application Support/AIUsageBar/grok-session.plist` | grok.com session cookies (permissions 600) |
| `~/Library/Application Support/AIUsageBar/Icons/` | your custom icons |
| `~/Library/Logs/AIUsageBar/claude-usage.json` | the last Claude usage response (usage numbers only) |
| `~/Library/Logs/AIUsageBar/antigravity-user-status.json` | the last Antigravity status response |
| `~/Library/Logs/AIUsageBar/update.log` | output of the last update build |
| App preferences (`com.example.AIUsageBar`) | Grok endpoint override, last installed update time, alert setting and which alerts were shown |
| WebKit website data for the app | the live claude.ai / grok.com sessions while running |

**What it never does**

- It never reads Claude Code's, Codex's or Antigravity's login. Those stay inside each vendor's own
  tool, which the app only asks for usage numbers.
- It sends no analytics and talks to no server of its own. Network traffic goes only to claude.ai,
  grok.com, the vendors' own CLIs, and `127.0.0.1` for the Antigravity app's local server.

**How vendor CLIs are run** (code from [LimitBar](https://github.com/dancik/limitbar)):

- **Sandbox.** `codex` and `agy` run under the macOS Seatbelt profile [`Resources/cli.sb`](Resources/cli.sb):
  they can start no program outside their own install folder (so no MCP servers, hooks or plugins you
  configured run) and can read or write nothing in your home folder except their own state folder
  (`~/.codex`, `~/.gemini`). If the sandbox isn't available, the CLI isn't run.
- **Claude Code isolation.** `claude -p /usage` runs with `--restricted --strict-mcp-config
  --no-session-persistence` and hooks disabled. `/usage` makes no model call.
- **Minimal environment.** Each CLI gets only `HOME`, `USER`, `LOGNAME`, `TMPDIR`, `LANG` and a fixed
  `PATH`, with none of your API keys, tokens or SSH agent.
- **Trusted executables only.** A CLI is run only if it, and every folder above it, is owned by you or
  root and not writable by others.
- **Private working folder and hard time limits.** CLIs run in an empty private folder and are killed,
  with their whole process group, if they overrun.
- **Rate-limited.** Codex and `agy` are asked at most every 10 minutes, Claude Code at most every
  20 minutes.

**Sign out** in Settings removes a saved claude.ai or grok.com session.

## How each service is read

### Claude

1. **claude.ai (preferred).** Inside a hidden claude.ai page, the app calls
   `/api/organizations` (choosing your last active organization) and then
   `/api/organizations/{id}/usage`, the same data claude.ai's usage page shows. It reads the `limits`
   list (`session`, `weekly`, and per-model weekly entries such as Fable), falling back to the older
   `five_hour` / `seven_day_*` keys.
2. **Claude Code (fallback).** `claude -p /usage --output-format json`, parsing the *Current session*
   and *Current week* lines, including per-model ones.

### Codex

1. **Session logs (free).** Codex writes `rate_limits` into `~/.codex/sessions/**.jsonl` on every
   response; the newest one is used, along with the plan name when Codex includes it. `CODEX_HOME` is
   respected.
2. **Codex app server (live).** When the logs are over 10 minutes old, the app starts
   `codex app-server` in the sandbox and calls `account/rateLimits/read` over JSON-RPC, which also
   returns free full resets.

### Antigravity

1. **Antigravity CLI (preferred).** `agy -p /quota --output-format json` in the sandbox; each quota
   bucket says whether it's a 5-hour or weekly window.
2. **Running app (fallback).** The app finds Antigravity's local language server process, reads its
   `--csrf_token` argument, finds its port with `lsof`, and calls `GetUserStatus` on `127.0.0.1`.
   A reset more than a day away is treated as weekly.

Variants of the same model (High, Low, Medium) share a quota and are combined into one row.

### Grok

Inside a hidden `grok.com/dashboard` page, the app calls
`/dashboard/api/dashboard/v2/usage-status?scope=user`. The weekly percentage is
`weeklyIncludedUsage.usedCents ÷ budgetCents`; `monthlyUsage.usedCents` above zero is shown as extra
usage this month.

Requests to claude.ai and grok.com run inside a real (hidden) page of each site, so they carry the same
cookies and bot-protection clearance as the website itself.

## Troubleshooting

| Problem | What to do |
|---|---|
| Claude says **Sign in to claude.ai** | Sign in from the card. With a Google account, use email sign-in or paste the session key. |
| Claude says **sign-in has expired** but still shows numbers | They're coming from Claude Code. Sign in again from the card to get every limit back. |
| The sign-in window says usage couldn't be read | You're signed in, but the site returned no limits, for example on a plan without them. |
| Claude shows only some limits, or odd labels | Check `~/Library/Logs/AIUsageBar/claude-usage.json`; the response format may have changed. |
| Codex shows **updated Nd ago** | The Codex CLI isn't installed in a standard place, or isn't signed in. Click **Sign in** on the card if it's there, or point the app at it: `defaults write com.example.AIUsageBar codexPath /full/path/to/codex`. |
| Antigravity says **Open Antigravity to update quota** | Open Antigravity, or install and sign in to the `agy` CLI. |
| Antigravity says **Argon not found** | Argon isn't in your Antigravity quota; adjust `trackedModels`. |
| Grok says **session expired** or an HTTP error | Sign in again from the card. If grok.com moved its endpoint, set the new one in Settings. |
| **Update downloaded** never appears | The zip must be in `~/Downloads`, named `AIUsageBar…`, and newer than the last install. Allow Downloads access if macOS asks. |
| Update fails | Read `~/Library/Logs/AIUsageBar/update.log`. |
| Repeat macOS permission prompts | Set up the signing certificate (see above). |

CLIs are looked for in `~/.local/bin`, `~/.claude/local`, `~/.grok/bin`, `/opt/homebrew/bin`,
`/usr/local/bin`, `~/.npm-global/bin`, `~/.bun/bin` and `~/.volta/bin`. For anything elsewhere, set
`claudePath`, `codexPath` or `agyPath` with `defaults write com.example.AIUsageBar …` and restart the app.

## Project structure

```
Package.swift                 Swift package (macOS 14+)
bundle.sh                     builds build/AIUsageBar.app and signs it
Resources/
  Info.plist                  menu-bar-only app (LSUIElement)
  cli.sb                      sandbox profile for vendor CLIs (from LimitBar)
Sources/AIUsageBar/
  AIUsageBarApp.swift         app entry: menu bar item, panel
  Core/
    Models.swift              providers, usage windows, snapshots, adapter protocol
    UsageStore.swift          polling, merging results, menu bar summary
    WebSession.swift          hidden-page website sessions
    WebLoginWindow.swift      website sign-in windows
    CodexSignIn.swift         runs codex login in Terminal
    CLIRunner.swift           CLI discovery, trust checks, sandbox, JSON-RPC (from LimitBar)
    Updater.swift             installs new versions from ~/Downloads
    UsageAlerts.swift         limit and expired sign-in notifications
    Helpers.swift             JSON, dates, Keychain and HTTP helpers
  Providers/
    ClaudeAdapter.swift       claude.ai, then claude -p /usage
    CodexAdapter.swift        session logs, then codex app-server
    AntigravityAdapter.swift  agy CLI, then the running app
    GrokAdapter.swift         grok.com usage status
  Views/
    MenuContent.swift         panel layout and footer
    ProviderCard.swift        per-service card and usage rows
    ProviderIcon.swift        custom icons and the rendered menu bar label
    SettingsView.swift        what's in Settings
    SettingsWindow.swift      opens the settings window in front
    UpdateBanner.swift        update status banner
Tests/AIUsageBarTests/        parsing, alert and updater tests (swift test)
```

## Adding a service

1. Add a case to `ProviderID` in `Core/Models.swift` (display name, symbol, tag).
2. Write a struct conforming to `UsageAdapter` that returns a `ProviderSnapshot`; throw
   `AdapterError.needsLogin`, `.notConfigured` or `.badResponse` so the card shows the right message.
3. Add it to the adapter list in `UsageStore.init`.

For a website-based service, add a `WebSession` and `WebLoginWindow` the same way as claude.ai and
grok.com. For a CLI-based one, use `CLI.find`, `Sandbox.wrap` and `CLI.run` / `CLI.rpc`, and add its
state folder to `Sandbox.wrap`.

## Limitations

- **Undocumented sources.** The claude.ai, grok.com, Antigravity and Codex endpoints are not public
  APIs. They can change at any time and break a card until the parser is updated. Check each service's
  terms before relying on automated access to your account.
- **Session readings lag.** Codex session-log readings are only as fresh as your last prompt (the
  live CLI reading covers this when the Codex CLI is installed). Antigravity's app fallback only
  updates while the app is open.
- **One Claude account at a time**, the one signed in to claude.ai in the app.
- **Not notarized.** Builds are ad-hoc or self-signed, for use on your own Mac.

## Credits

- **[LimitBar](https://github.com/dancik/limitbar)** by dancik (MIT License): the CLI-first approach
  and its implementation, including process spawning, executable trust checks, JSON-RPC over stdio,
  the Seatbelt sandbox profile, Claude Code isolation flags and `/usage` parsing, the Codex app-server
  and Antigravity CLI readers, and the menu bar reading conventions. Adapted code is marked in the
  source; the full license is in [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).
- Built with Apple's SwiftUI, AppKit, WebKit, ServiceManagement and Security frameworks.
- Developed with help from Claude by Anthropic.

Claude, Codex, ChatGPT, Antigravity, Gemini and Grok are trademarks of their respective owners. This
project is not affiliated with or endorsed by Anthropic, OpenAI, Google or xAI.

## License

No license has been chosen for this project yet. Until one is added, all rights are reserved by the
author. Code adapted from LimitBar remains under its MIT License (see
[`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)).
