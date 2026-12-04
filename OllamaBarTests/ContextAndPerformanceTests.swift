import XCTest
@testable import OllamaBar

final class ContextGuardTests: XCTestCase {
    private func apply(_ body: String, path: String = "/api/chat", method: String = "POST",
                       guardTokens: Int = 16_384, loaded: Int? = 4096) -> [String: Any]? {
        guard let data = ContextGuard.apply(to: Data(body.utf8), method: method, path: path,
                                            guardTokens: guardTokens, loadedContext: loaded) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    func test_addsNumCtxToNativeRequests() {
        let json = apply(#"{"model":"m","messages":[]}"#)
        XCTAssertEqual((json?["options"] as? [String: Any])?["num_ctx"] as? Int, 16_384)
        XCTAssertNotNil(apply(#"{"model":"m","prompt":"x"}"#, path: "/api/generate?x=1"))
    }

    func test_neverShrinksAModelLoadedWithALargerWindow() {
        let json = apply(#"{"model":"m"}"#, loaded: 65_536)
        XCTAssertEqual((json?["options"] as? [String: Any])?["num_ctx"] as? Int, 65_536,
                       "asking for less than the loaded window would force a reload to a smaller one")
    }

    func test_leavesRequestsAloneWhenItShould() {
        XCTAssertNil(apply(#"{"model":"m"}"#, guardTokens: 0), "guard off")
        XCTAssertNil(apply(#"{"model":"m","options":{"num_ctx":2048}}"#), "client chose its own size")
        XCTAssertNil(apply(#"{"model":"m"}"#, path: "/v1/chat/completions"), "compatible APIs have no num_ctx")
        XCTAssertNil(apply(#"{"model":"m"}"#, method: "GET"))
        XCTAssertNil(apply("not json"))
        XCTAssertNil(apply("[1,2,3]"), "only JSON objects")
    }

    func test_keepsOtherOptions() {
        let json = apply(#"{"model":"m","options":{"temperature":0.5,"seed":7}}"#)
        let options = json?["options"] as? [String: Any]
        XCTAssertEqual(options?["seed"] as? Int, 7)
        XCTAssertEqual(options?["temperature"] as? Double, 0.5)
    }

    @MainActor
    func test_suggestedContextIsAtLeastDoubleTheCurrentWindow() {
        XCTAssertEqual(AppViewModel.suggestedContext(above: 4096), 8192)
        XCTAssertEqual(AppViewModel.suggestedContext(above: 8192), 16_384)
        XCTAssertEqual(AppViewModel.suggestedContext(above: 100_000), 131_072, "capped at the largest offered size")
    }

    func test_contextFormat() {
        XCTAssertEqual(Format.context(16_384), "16K")
        XCTAssertEqual(Format.context(4096), "4K")
    }
}

final class KeepWarmPlannerTests: XCTestCase {
    private func loaded(_ name: String, expiresIn: TimeInterval?, now: Date) -> LoadedModel {
        LoadedModel(name: name, size: 1, sizeVRAM: 1, expiresAt: expiresIn.map { now.addingTimeInterval($0) }, details: nil)
    }

    func test_warmsUnloadedModelsAndOnesAboutToUnload() {
        let now = Date()
        let due = KeepWarmPlanner.modelsToWarm(
            keepWarm: ["cold", "expiring", "fresh", "forever"],
            loaded: [loaded("expiring:latest", expiresIn: 60, now: now),
                     loaded("fresh", expiresIn: 1800, now: now),
                     loaded("forever", expiresIn: nil, now: now)],
            lastAttempt: [:], now: now)
        XCTAssertEqual(due, ["cold", "expiring"])
    }

    func test_doesNotRetryTooSoon() {
        let now = Date()
        let due = KeepWarmPlanner.modelsToWarm(keepWarm: ["m"], loaded: [],
                                               lastAttempt: ["m": now.addingTimeInterval(-30)], now: now)
        XCTAssertTrue(due.isEmpty)
    }
}

final class ContextRecordTests: XCTestCase {
    private func record(prompt: Int, context: Int?, estimate: Int? = nil, cached: Int? = nil,
                        promptEvalNs: Int? = nil) -> UsageRecord {
        UsageRecord(model: "m", clientApp: "a", endpoint: "/api/chat", promptTokens: prompt, evalTokens: 1,
                    cachedPromptTokens: cached, promptEvalDurationNs: promptEvalNs,
                    contextLength: context, estimatedPromptTokens: estimate)
    }

    func test_truncationWhenThePromptFillsTheWindow() {
        XCTAssertTrue(record(prompt: 4096, context: 4096).isLikelyTruncated)
        XCTAssertTrue(record(prompt: 3900, context: 4096).isLikelyTruncated, "within 5% of the window")
        XCTAssertFalse(record(prompt: 3000, context: 4096).isLikelyTruncated)
    }

    func test_truncationWhenTheClientSentFarMoreThanFits() {
        // Ollama drops whole old messages, so the evaluated count can sit well under the window.
        XCTAssertTrue(record(prompt: 2500, context: 4096, estimate: 9000).isLikelyTruncated)
        XCTAssertFalse(record(prompt: 2500, context: 4096, estimate: 4500).isLikelyTruncated,
                       "the estimate is rough, so a small overshoot doesn't count")
    }

    func test_noVerdictWithoutAContextWindow() {
        XCTAssertFalse(record(prompt: 999_999, context: nil).isLikelyTruncated)
    }

    func test_prefillSpeedCountsOnlyUncachedTokens() {
        let r = record(prompt: 1000, context: nil, cached: 600, promptEvalNs: 200_000_000)
        XCTAssertEqual(r.prefillTokensPerSecond!, 2000, accuracy: 0.001)
        XCTAssertNil(record(prompt: 100, context: nil, cached: 100, promptEvalNs: 1).prefillTokensPerSecond)
    }

    func test_withContextLengthKeepsEverythingElse() {
        let original = UsageRecord(model: "m", clientApp: "a", endpoint: "/e", promptTokens: 5, evalTokens: 6,
                                   durationMs: 7, agent: "x", ttftMs: 9, fingerprint: "f")
        let updated = original.withContextLength(8192)
        XCTAssertEqual(updated.contextLength, 8192)
        XCTAssertEqual(updated.withContextLength(nil), original)
    }

    func test_loadedModelDecodesContextLength() throws {
        let json = #"{"models":[{"name":"gemma4","size":6591830464,"size_vram":5333539264,"context_length":4096}]}"#
        let list = try JSONDecoder().decode(OllamaModelList<LoadedModel>.self, from: Data(json.utf8))
        XCTAssertEqual(list.models.first?.contextLength, 4096)
        let old = try JSONDecoder().decode(OllamaModelList<LoadedModel>.self, from: Data(#"{"models":[{"name":"m"}]}"#.utf8))
        XCTAssertNil(old.models.first?.contextLength)
    }
}

@MainActor
final class PerformanceStoreTests: XCTestCase {
    private func record(model: String = "m", source: String? = "aditya", prompt: Int = 10, context: Int? = nil,
                        evalNs: Int? = nil, ttft: Int? = nil, loadNs: Int? = nil) -> UsageRecord {
        UsageRecord(model: model, clientApp: "curl", endpoint: "/api/chat", promptTokens: prompt, evalTokens: 100,
                    durationMs: 10_000, loadDurationNs: loadNs, evalDurationNs: evalNs,
                    agent: source, ttftMs: ttft, contextLength: context)
    }

    func test_todayTruncationsGroupBySourceAndModel() {
        let store = UsageStore(records: [
            record(model: "qwen3", source: "cline", prompt: 4096, context: 4096),
            record(model: "qwen3", source: "cline", prompt: 4000, context: 4096),
            record(model: "qwen3", source: "cline", prompt: 100, context: 4096),
            record(model: "llama", source: "aditya", prompt: 8192, context: 8192),
            record(model: "llama", source: "aditya", prompt: 10, context: nil)
        ])
        let rows = store.todayTruncations
        XCTAssertEqual(rows.map(\.source), ["cline", "aditya"])
        XCTAssertEqual(rows.first?.truncated, 2)
        XCTAssertEqual(rows.first?.requests, 3)
        XCTAssertEqual(rows.first?.contextLength, 4096)
        XCTAssertEqual(rows.last?.requests, 1, "requests without a known window don't count")
        XCTAssertEqual(store.todayTruncatedCount, 3)
    }

    func test_modelPerformanceCoversOnlyTheLastSevenDays() {
        // `recent` keeps at least 200 requests whatever their age, so old ones can be in it.
        let old = UsageRecord(timestamp: Date().addingTimeInterval(-30 * 86_400), model: "old", clientApp: "curl",
                              endpoint: "/api/chat", promptTokens: 10, evalTokens: 10, durationMs: 1000)
        let store = UsageStore(records: [old, record(model: "new")])
        XCTAssertEqual(store.recent.count, 2)
        XCTAssertEqual(store.modelPerformance.map(\.model), ["new"])
    }

    func test_modelPerformanceUsesMediansAndPrefersMeasuredSpeed() {
        let store = UsageStore(records: [
            record(model: "fast", evalNs: 1_000_000_000, ttft: 100),   // 100 tok/s
            record(model: "fast", evalNs: 2_000_000_000, ttft: 300),   // 50 tok/s
            record(model: "fast", evalNs: 500_000_000, ttft: 200, loadNs: 2_000_000_000),   // 200 tok/s, cold
            record(model: "fast"),                                      // wall-clock only: ignored when measured exist
            record(model: "slow")
        ])
        let fast = store.modelPerformance.first { $0.model == "fast" }
        XCTAssertEqual(fast?.requests, 4)
        XCTAssertEqual(fast?.generationSpeed ?? 0, 100, accuracy: 0.001)
        XCTAssertEqual(fast?.measuredSpeed, true)
        XCTAssertEqual(fast?.medianTTFTMs, 200)
        XCTAssertEqual(fast?.coldLoads, 1)
        XCTAssertEqual(store.modelPerformance.first?.model, "fast", "busiest first")

        let slow = store.modelPerformance.first { $0.model == "slow" }
        XCTAssertEqual(slow?.generationSpeed ?? 0, 10, accuracy: 0.001, "falls back to wall-clock")
        XCTAssertEqual(slow?.measuredSpeed, false)
    }

    func test_median() {
        XCTAssertNil(UsageStore.median([]))
        XCTAssertEqual(UsageStore.median([3, 1, 2]), 2)
        XCTAssertEqual(UsageStore.median([4, 1, 3, 2]), 2.5)
    }

    func test_settingsDecodeContextAndKeepWarmDefaults() throws {
        let settings = try JSONDecoder().decode(Settings.self, from: Data(#"{"proxyPort":11435}"#.utf8))
        XCTAssertEqual(settings.contextGuardTokens, 0)
        XCTAssertEqual(settings.keepWarmModels, [])
    }
}
