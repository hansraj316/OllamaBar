# OllamaBar

> A native Swift menu bar app for macOS that watches your local Ollama: live token counts per agent, budgets and rate limits, context-window alarms, local vs cloud spend, and model performance. It sits between your tools and Ollama as a transparent streaming proxy, built into the app. No Python, no runtime, nothing else to install.

[![Swift](https://github.com/hansraj316/OllamaBar/actions/workflows/swift.yml/badge.svg)](https://github.com/hansraj316/OllamaBar/actions/workflows/swift.yml)
[![Release](https://img.shields.io/github/v/release/hansraj316/OllamaBar?style=flat-square)](https://github.com/hansraj316/OllamaBar/releases/latest)
[![Indian Avengers](https://img.shields.io/badge/Managed%20By-Indian%20Avengers-orange?style=flat-square&logo=gitbook)](https://github.com/hansraj316/mission-control-openclaw)
[![Status](https://img.shields.io/badge/Status-Sentinel%20Audited-green?style=flat-square)](https://github.com/hansraj316/OllamaBar)

<p align="center">
  <img src="docs/screenshots/overview.png" alt="OllamaBar Overview tab" width="380">
</p>

## How it works

Point any Ollama client at `http://127.0.0.1:11435` instead of `11434`. OllamaBar forwards each request to Ollama unchanged, streams the answer back as it is generated, and reads the token counts off the final chunk. Nothing leaves your machine.

The proxy is written in Swift on Apple's Network.framework (`NWListener`) and runs inside the app process. It starts when the app launches and stops when you quit.

```
Cursor / Open WebUI / curl ──▶ OllamaBar :11435 ──▶ Ollama :11434
                                  │
                                  └─ counts tokens, latency, budget
```

## What's new in 4.0

- **Agents.** Give each agent a name with an `ob-` API key and see, limit, pause or rate-limit it on its own. A new Agents tab shows today's tokens and last-minute rate per agent. *Example:* `OPENAI_API_KEY=ob-aditya` makes Aditya's requests show up as `aditya`, and a 200K/day limit stops it there with a `429` while everything else keeps working.
- **Runaway detection.** The same request 5 times in 2 minutes from one agent raises an alert, or pauses it automatically.
- **Truncation alarm.** Ollama silently cuts prompts that don't fit the context window. OllamaBar spots it (*"cline → qwen3-coder: 14 of 40 requests hit the 4K context limit"*) and can raise the window for you.
- **Performance on this Mac.** Time to first token, prompt speed, generation speed and cold loads per model, requests in flight, and **keep warm** so your main model never cold-starts.
- **Local vs cloud.** Ollama Cloud models are split from local ones with real dollars, plus an optional daily cloud budget. See what running locally saved you.
- **Built to last.** History moved to SQLite, so a year of requests stays fast. The OpenAI Responses API (Codex) is counted.
- **Easier to install and keep current.** Homebrew cask, and a daily update check in the footer.

Upgrading from 3.x keeps your history: it is imported into the new database on first launch. Full history in [CHANGELOG.md](CHANGELOG.md).

<details>
<summary>Earlier releases</summary>

**3.1** counted Claude Code (`/v1/messages`) and embeddings, switched tok/s to Ollama's own timer, and added cold-load and cache-hit tracking.

**3.0** made the proxy stream, added the Overview / Models / Activity / Settings tabs, the edge gauges strip and the ink look. **3.0.1** fixed packaging.

**Coming from 1.x?** The Python proxy is gone. Everything, proxy included, is native Swift, and usage is stored in `~/Library/Application Support/OllamaBar/`. History from the 1.x file at `~/.ollama/ollamabar_usage.json` is not imported.

</details>

## Screens

| Models | Activity | Settings |
|---|---|---|
| <img src="docs/screenshots/models.png" alt="Models tab" width="250"> | <img src="docs/screenshots/activity.png" alt="Activity tab" width="250"> | <img src="docs/screenshots/settings.png" alt="Settings tab" width="250"> |

**Edge gauges** — an optional floating strip on the screen edge, showing the daily budget and each app's share of today's tokens.

<img src="docs/screenshots/edge-gauges.png" alt="Edge gauges floating strip" width="700">

**Menu bar** — the glyph and colour change with proxy and budget state.

<img src="docs/screenshots/menu-bar.png" alt="Menu bar states" width="620">

<sub>Rendered from the interface design before 4.0; the Agents tab and the local vs cloud card are not pictured yet. The numbers shown are sample data.</sub>

## Features

**Proxy**
- Transparent streaming proxy, any method and path, upstream status codes preserved.
- Token counting across every API Ollama speaks: native `/api/generate`, `/api/chat` and `/api/embed`, OpenAI-compatible `/v1/chat/completions`, `/v1/responses` and `/v1/embeddings`, and Anthropic-compatible `/v1/messages`, so Claude Code and Codex pointed at Ollama are counted too.
- True generation speed from Ollama's own timer, so model loading doesn't drag tok/s down, plus per-request latency.
- Cold-load detection: see which requests waited for a model to load from disk, and how long.
- Prompt cache hit rate: how much of your prompt Ollama served from cache instead of re-processing.
- Daily token budget. *Warn* changes the menu bar colour. *Block* answers generation requests with HTTP 429 while model listing and pulling keep working.
- Context guard: sets `num_ctx` on native requests that don't, so long prompts aren't silently cut.
- Time to first token, prefill speed, and requests in flight.

**Agents**
- Per-agent (or per-app) tokens today, last-minute rate, and refused requests.
- Daily token limit, tokens-per-minute limit and pause per agent, enforced with HTTP 429 and `Retry-After`.
- Runaway alerts when an agent repeats the same request in a loop, with optional auto-pause.

**Overview**
- Today's total with input/output split, change vs yesterday, requests, and optional cost estimate.
- Daily budget bar with reset time, rolling last-hour bar, burn rate, projected end-of-day total, efficiency score, generation speed, cache hit rate, and cold loads.
- 14-day stacked trend chart.
- Breakdown by model, client app or agent for Today, 7 days, 30 days, or all time.
- Truncation alarm naming the source and model whose prompts overflow the context window.
- Local vs Ollama Cloud split with cloud dollars, a daily cloud budget, and what local saved.
- 91-day heatmap with active days, streak, and peak day.

**Models**
- Ollama online/offline and version, refreshed every 20 seconds.
- Loaded models with GPU share, size, and unload countdown, plus **Unload**.
- Installed models with size, parameters, quantisation, and all-time tokens.
- Context window per loaded model, **Keep warm**, and a 7-day performance table per model.

**Activity**
- The last 60 requests with model, app, endpoint, tokens, duration, tok/s, cache hit rate, and a flag on cold loads.
- Labels each request with the app that sent it: Cursor, Claude Code, Open WebUI, Cline, Continue, Zed, Aider, Raycast, the Ollama CLI, OpenAI and Anthropic SDKs, curl, and scripts in Python, Node, or Go.

**App**
- Edge gauges strip, launch at login, budget and runaway notifications, CSV/JSON export, daily update check, settings that apply without relaunching.

## Installation

**Homebrew**

```bash
brew tap hansraj316/ollamabar https://github.com/hansraj316/OllamaBar
brew install --cask ollamabar
```

Update later with `brew upgrade --cask ollamabar`.

**Download**

Grab `OllamaBar.zip` from the [latest release](https://github.com/hansraj316/OllamaBar/releases/latest).

```bash
unzip ~/Downloads/OllamaBar.zip -d /Applications
open /Applications/OllamaBar.app
```

If macOS says the app "cannot be verified", that build is not notarised: open System Settings → Privacy & Security and click **Open Anyway**, or run `xattr -cr /Applications/OllamaBar.app`.

A waveform icon appears in the menu bar. Requires macOS 14 or later and a running Ollama (`ollama serve`).

Prefer to build it yourself? See [Development](#development) — it is one `xcodegen generate` and one `xcodebuild` away.

## Usage

Change your client's Ollama URL from `http://127.0.0.1:11434` to `http://127.0.0.1:11435`. For OpenAI-compatible clients, use `http://127.0.0.1:11435/v1`.

```bash
# Native API
curl http://127.0.0.1:11435/api/chat \
  -d '{"model":"llama3.2","messages":[{"role":"user","content":"hi"}]}'

# Anthropic-compatible API, as used by Claude Code (counted too)
curl http://127.0.0.1:11435/v1/messages \
  -d '{"model":"llama3.2","max_tokens":256,"messages":[{"role":"user","content":"hi"}]}'

# OpenAI-compatible API (counted too)
curl http://127.0.0.1:11435/v1/chat/completions \
  -d '{"model":"llama3.2","messages":[{"role":"user","content":"hi"}],"stream":true,"stream_options":{"include_usage":true}}'

# Management endpoints pass straight through
curl http://127.0.0.1:11435/api/tags
```

**Name your agents.** Ollama ignores API keys, so OllamaBar uses them as names. Any key starting with `ob-` names the agent; any other key is ignored and never stored.

```bash
# OpenAI-compatible tools (Codex, Aider, LangChain, ...)
export OPENAI_BASE_URL=http://127.0.0.1:11435/v1
export OPENAI_API_KEY=ob-aditya

# Claude Code against Ollama
export ANTHROPIC_BASE_URL=http://127.0.0.1:11435
export ANTHROPIC_API_KEY=ob-dhruva

# Or any client that can set a header
curl http://127.0.0.1:11435/api/chat -H 'X-OllamaBar-Agent: nightly-evals' \
  -d '{"model":"llama3.2","messages":[{"role":"user","content":"hi"}]}'
```

The Agents tab then shows `aditya`, `dhruva` and `nightly-evals` separately, each with its own limits and pause button. A limited or paused agent gets `429 Too Many Requests` with a JSON reason and `Retry-After`.

**Context window.** Settings → Context window. If the Overview says prompts are being cut off, raise the window there or with the card's button. It applies to the native API; for OpenAI- and Anthropic-compatible clients, start Ollama with `OLLAMA_CONTEXT_LENGTH=32768`.

**Ollama Cloud.** Settings → Ollama Cloud. Enter the per-1M-token prices from your plan and, optionally, a daily dollar budget. Cloud requests are refused once it is spent; local models keep working.

**Budget.** Settings → Budget. Set a daily cap in tokens and choose *Warn* or *Block*. Turn on notifications to get a system alert at 80% and 100%.

**Edge gauges.** Settings → General → Edge gauges. A black strip appears on the right edge of the screen. The top ring is today's budget; the rings below are each app's share of today's tokens. Drag it anywhere.

**Export.** Settings → Data → Export CSV or JSON. Usage lives in `~/Library/Application Support/OllamaBar/`.

## Development

Built with Swift 5.9, SwiftUI, Swift Charts, Network.framework and the Observation framework. No third-party dependencies.

Requirements: Xcode 16+, macOS 14+, [xcodegen](https://github.com/yonaskolb/XcodeGen).

```bash
# Generate the Xcode project
xcodegen generate

# Build
xcodebuild -scheme OllamaBar -configuration Debug build

# Run tests
xcodebuild test -scheme OllamaBar -destination 'platform=macOS,arch=arm64'

# Run a single test class
xcodebuild test -scheme OllamaBar -destination 'platform=macOS,arch=arm64' \
  -only-testing:OllamaBarTests/UsageStoreTests
```

Architecture notes live in [CLAUDE.md](CLAUDE.md).

### Releasing

Push a version tag and the [Release workflow](.github/workflows/release.yml) builds the app on a macOS runner, signs it, zips it, publishes a GitHub Release with the matching `CHANGELOG.md` section as notes, and bumps the Homebrew cask in [`Casks/ollamabar.rb`](Casks/ollamabar.rb).

```bash
git tag v4.0.0
git push origin v4.0.0
```

Or run the **Release** workflow from the Actions tab with the tag name as input; it creates the tag on the commit it runs from.

**Notarised builds.** Add these repository secrets and releases are signed with your Developer ID, notarised and stapled, so they open without a Gatekeeper warning. Without them, builds are ad-hoc signed.

| Secret | What it is |
|---|---|
| `MACOS_CERTIFICATE_P12` | `base64 -i DeveloperID.p12` of your *Developer ID Application* certificate |
| `MACOS_CERTIFICATE_PASSWORD` | the .p12 export password |
| `APPLE_ID` | the Apple ID used for notarisation |
| `APPLE_TEAM_ID` | your 10-character team ID |
| `APPLE_APP_PASSWORD` | an app-specific password from account.apple.com |

## The Mission

OllamaBar is an observability pillar of the **Indian Avengers** organisation. It provides the **Token Efficiency & Budget Enforcement** required to scale a multi-agent "GitHub Factory" toward the **$1,000,000 revenue goal**. Every agent, from **Anusandhan (The Sentinel)** to **Parmanu (Engineering Commander)**, uses OllamaBar to keep token usage optimised and operational costs locked.

## Claude Code / OpenClaw Integration

OllamaBar pairs with the [Mission Control dashboard](https://github.com/hansraj316/mission-control-openclaw) for full-stack observability across the Indian Avengers org:

- **OllamaBar** monitors local Ollama LLM usage (token budget, per-model breakdown, model residency).
- **Mission Control** monitors the 25-agent org (cron jobs, agent activity, security telemetry).

Agents running via OpenClaw that use local models (Aditya, Dhruva) route through `http://127.0.0.1:11435` for token tracking.

## License

MIT
