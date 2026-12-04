# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

OllamaBar is a macOS 14+ menu bar app built with SwiftUI and Xcode. It acts as a transparent streaming HTTP proxy (NWListener on port 11435 → Ollama on port 11434), counts tokens from streaming NDJSON / SSE responses, monitors Ollama's own management endpoints, and surfaces the results in a five-tab menu bar popover (Overview, Agents, Models, Activity, Settings).

## Commands

```bash
# Regenerate Xcode project
xcodegen generate

# Build
xcodebuild -scheme OllamaBar -configuration Debug build

# Run all tests
xcodebuild test -scheme OllamaBar -destination 'platform=macOS,arch=arm64'

# Run a single test class
xcodebuild test -scheme OllamaBar -destination 'platform=macOS,arch=arm64' \
  -only-testing:OllamaBarTests/ClassName

# Run a single test method
xcodebuild test -scheme OllamaBar -destination 'platform=macOS,arch=arm64' \
  -only-testing:OllamaBarTests/ClassName/testMethodName

# Release build
xcodebuild -scheme OllamaBar -configuration Release build
```

## Architecture

Three core layers owned by `AppViewModel` (`@Observable @MainActor`):

**Proxy layer** (`OllamaBar/Proxy/`) — non-isolated (no `@MainActor`):
- `ProxyServer` — `NWListener` on port 11435; creates `ProxyConnection` per request; exposes `onRecord`, `onBlocked`, `onReady`, `onError`
- `ProxyConnection` — accumulates the HTTP request (any method/path), inspects it with `RequestInspector`, applies `BudgetPolicy` and `ContextGuard`, forwards to Ollama through a `URLSession` with itself as `URLSessionDataDelegate`, and relays each received chunk to the client with `Transfer-Encoding: chunked` while feeding it to `NDJSONParser`. Records `durationMs`, and `ttftMs` for streamed requests. Keeps a requested `:cloud` model name when the reply drops the suffix.
- `RequestInspector` — reads agent (`ob-<name>` key or `X-OllamaBar-Agent`; other keys are never stored), model, stream flag, a chars/4 prompt estimate and a SHA-256 body fingerprint
- `ContextGuard` — adds `options.num_ctx` to native `/api/chat` / `/api/generate` POSTs that lack it, never below the loaded window; `KeepWarmPlanner` decides which keep-warm models to reload
- `NDJSONParser` — byte-buffering line parser for every dialect: native `/api/embed` bodies (`embeddings` + `prompt_eval_count`, no `done` flag, zero output), native `done:true` chunks (counts, `prompt_eval_cached_count`, and nanosecond `load_duration` / `prompt_eval_duration` / `eval_duration`), OpenAI `usage` (`prompt_tokens`, `completion_tokens`, `prompt_tokens_details.cached_tokens`), OpenAI Responses `/v1/responses` (`response.completed` → `response.usage.input_tokens` / `output_tokens`), and Anthropic `/v1/messages` (`usage.input_tokens` / `output_tokens`, streamed across `message_start` and `message_delta`). All fields decode leniently so one odd field never drops a chunk's counts. `ClientAppParser` maps User-Agent strings to app names.

**Store layer** (`OllamaBar/Store/`) — `@MainActor`:
- `UsageDatabase` — append-only SQLite (`usage.sqlite`, system `libsqlite3`, WAL) on a serial queue; `rollups()` groups by local day × model × app × agent
- `UsageStore` — keeps in memory only the last 7 days of raw records (min 200), 92 days of `UsageRollup`s and an all-time rollup, rebuilt at launch from the database; imports legacy `usage.json` once. Computes all aggregates (totals, ranged breakdowns via `UsageRange`, by model/app/source, heatmap, streak, burn rate, truncations, per-model performance, month-to-date)
- `SettingsStore` — `Settings` codable; auto-persists on `didSet`. `Settings.init(from:)` is tolerant so new keys default when loading older files.
- `PersistenceManager` — paths under `applicationSupportDirectory/OllamaBar/` and settings JSON writes
- `OllamaMonitor` — polls `/api/version`, `/api/ps` (incl. `context_length`), `/api/tags` every 20 s; can unload a model with `keep_alive: 0` and keeps chosen models warm
- `UpdateChecker` — once a day reads GitHub's latest release (stable, newer only); only in a real `.app`
- `UsageExporter` — CSV/JSON export; `BudgetNotifier` — 80%/100% notifications via `UserNotifications`

**View layer** (`OllamaBar/Views/`) — all views receive `AppViewModel` via `.environment`
- `MenuBarPopover` — header, tab bar (label shown only on the selected tab), footer (update, in-flight, blocked); hosts `OverviewTab`, `AgentsTab`, `ModelsTab`, `ActivityTab`, `SettingsView`
- `Theme` — colour tokens (`input` indigo, `output` teal, status hues), `.card()` modifier, `SectionLabel`, `StatusPill`, `Chip`, `StatTile`, `Format` helpers
- `TrendChartView` uses Swift Charts; `HeatmapView` uses `Canvas`
- `GaugeStripView` / `GaugeStripController` — optional floating `NSPanel` (borderless, non-activating, `.floating` level) pinned to the right screen edge showing `AppViewModel.edgeGauges` rings; toggled by `Settings.showEdgeGauges`
- The popover is always dark (`Theme.ink` + `.preferredColorScheme(.dark)`); usage bars and rings move mint → lime → hot via `Theme.usageColor`

## Key Design Decisions

- `ProxyServer` and `ProxyConnection` are **non-isolated** — `NWListener`/`NWConnection` callbacks fire on internal queues; `@MainActor` would cause Swift 6 strict-concurrency errors
- `BudgetSnapshot` is a **value type** shared between `ProxyServer` (non-isolated) and `AppViewModel` (`@MainActor`) without actor hops — safe because it's a `struct` copy
- `BudgetPolicy` only blocks **POST to generation endpoints** (`/api/generate`, `/api/chat`, `/api/embed*`, `/v1/*completions`, `/v1/embeddings`, `/v1/messages`, `/v1/responses`); `/api/tags`, `/api/ps`, pulls etc. always pass so clients keep working when a hard cap is hit. Order: paused source → global hard budget → per-source daily / per-minute rules → daily cloud budget (cloud models only). Refusals are 429 with `Retry-After`
- A request's **source** is its agent if named, else its client app. Limits, pause and runaway detection (`RunawayMonitor`: same fingerprint 5× in 120 s) are per source
- `BudgetSnapshot` is guarded by a lock in `ProxyServer` and refreshed every 5 s so per-minute windows age without traffic
- Cloud models are names ending `:cloud` / `-cloud` (`CloudModels.isCloud`). Prices are user-entered per 1M tokens (`CloudPricing`); an unpriced cloud model is reported, never priced at $0
- A record is **likely truncated** when its prompt filled ≥ 95% of `contextLength` or the estimate exceeds 1.25× it
- Token field names: `prompt_eval_count` and `eval_count` — same in both `/api/generate` and `/api/chat` `done:true` terminal chunks; OpenAI-compatible responses use `usage.prompt_tokens` / `usage.completion_tokens`; Anthropic-compatible use `usage.input_tokens` / `usage.output_tokens`
- `UsageRecord.promptTokens` always means **total input**, cached included. Anthropic reports cache reads/writes outside `input_tokens`, so the parser folds them back in; `cachedPromptTokens` is a subset in every dialect
- A `usage` object only produces a record if it carries recognised fields; an empty or foreign one must never lock in a zero-token record
- `tokensPerSecond` prefers Ollama's `eval_duration` over wall-clock; `isColdLoad` means `load_duration` ≥ 0.5 s (`UsageRecord.coldLoadThresholdNs`)
- `OllamaMonitor.unload` and health polling talk to Ollama **directly**, never through the proxy, so they are never counted as usage
- `UNUserNotificationCenter` and `SMAppService` are only touched when `Bundle.main` is a real `.app` (guards keep unit tests and previews from crashing)
- Heatmap uses **equal-range** color levels: `maxTokens/4` intervals, evaluated highest-to-lowest
