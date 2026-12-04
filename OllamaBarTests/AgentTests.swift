import XCTest
@testable import OllamaBar

final class RequestInspectorTests: XCTestCase {

    private func headers(_ pairs: [(String, String)]) -> [(name: String, value: String)] {
        pairs.map { (name: $0.0, value: $0.1) }
    }

    func test_agent_fromOllamaBarHeader() {
        XCTAssertEqual(RequestInspector.agent(from: headers([("X-OllamaBar-Agent", "aditya")])), "aditya")
    }

    func test_agent_fromPrefixedBearerKey() {
        XCTAssertEqual(RequestInspector.agent(from: headers([("Authorization", "Bearer ob-dhruva")])), "dhruva")
    }

    func test_agent_fromPrefixedAnthropicKey() {
        XCTAssertEqual(RequestInspector.agent(from: headers([("x-api-key", "ob-claude-reviewer")])), "claude-reviewer")
    }

    func test_agent_headerWinsOverKey() {
        let h = headers([("Authorization", "Bearer ob-from-key"), ("X-OllamaBar-Agent", "from-header")])
        XCTAssertEqual(RequestInspector.agent(from: h), "from-header")
    }

    func test_agent_ignoresKeysWithoutThePrefix() {
        // Real secrets sent by mistake must never become an agent name, and so never get stored.
        XCTAssertNil(RequestInspector.agent(from: headers([("Authorization", "Bearer ollama")])))
        XCTAssertNil(RequestInspector.agent(from: headers([("Authorization", "Bearer sk-proj-abc123")])))
        XCTAssertNil(RequestInspector.agent(from: headers([("x-api-key", "sk-ant-api03-xyz")])))
    }

    func test_agent_isSanitizedAndCapped() {
        XCTAssertEqual(RequestInspector.sanitize("  bad name/<script>  "), "badnamescript")
        XCTAssertEqual(RequestInspector.sanitize(String(repeating: "a", count: 99))?.count, 40)
        XCTAssertNil(RequestInspector.sanitize("💥"))
        XCTAssertNil(RequestInspector.agent(from: headers([("Authorization", "Bearer ob-")])))
    }

    func test_inspect_readsModelAndStreamDefaultsPerAPI() {
        let chat = RequestInspector.inspect(headers: [], body: Data(#"{"model":"llama3.2","messages":[]}"#.utf8), path: "/api/chat")
        XCTAssertEqual(chat.model, "llama3.2")
        XCTAssertTrue(chat.stream, "native endpoints stream by default")

        let openAI = RequestInspector.inspect(headers: [], body: Data(#"{"model":"m","messages":[]}"#.utf8), path: "/v1/chat/completions")
        XCTAssertFalse(openAI.stream, "OpenAI-compatible endpoints stream only when asked")

        let off = RequestInspector.inspect(headers: [], body: Data(#"{"model":"m","stream":false}"#.utf8), path: "/api/generate")
        XCTAssertFalse(off.stream)
    }

    func test_inspect_notesAnExplicitContextLength() {
        let info = RequestInspector.inspect(headers: [], body: Data(#"{"model":"m","options":{"num_ctx":8192}}"#.utf8), path: "/api/chat")
        XCTAssertTrue(info.setsContextLength)
        XCTAssertEqual(info.contextLength, 8192)
        let none = RequestInspector.inspect(headers: [], body: Data(#"{"model":"m"}"#.utf8), path: "/api/chat")
        XCTAssertNil(none.contextLength)
    }

    func test_estimate_countsMessageTextAndToolsButNotImages() {
        let body = """
        {"model":"m","system":"abcd","messages":[
          {"role":"user","content":"12345678","images":["\(String(repeating: "A", count: 4000))"]},
          {"role":"assistant","content":[{"type":"text","text":"abcd"}]}
        ],"tools":[{"type":"function"}]}
        """
        let info = RequestInspector.inspect(headers: [], body: Data(body.utf8), path: "/api/chat")
        // System and message text (4 + 8 + 4 characters) plus the tool definitions' JSON, / 4.
        // The 4,000-character image is not text and must not count.
        let toolChars = (try! JSONSerialization.data(withJSONObject: [["type": "function"]])).count
        XCTAssertEqual(info.estimatedPromptTokens, (4 + 8 + 4 + toolChars + 3) / 4)
    }

    func test_estimate_readsResponsesInput() {
        let info = RequestInspector.inspect(headers: [], body: Data(#"{"model":"m","instructions":"abcd","input":[{"role":"user","content":[{"type":"input_text","text":"abcdefgh"}]}]}"#.utf8), path: "/v1/responses")
        XCTAssertEqual(info.estimatedPromptTokens, 3)
    }

    func test_fingerprint_isStableAndDistinguishesBodies() {
        let a = RequestInspector.fingerprint(of: Data("same".utf8))
        XCTAssertEqual(a, RequestInspector.fingerprint(of: Data("same".utf8)))
        XCTAssertNotEqual(a, RequestInspector.fingerprint(of: Data("different".utf8)))
        XCTAssertEqual(a.count, 16)
    }

    func test_nonJSONBodyStillInspectsSafely() {
        let info = RequestInspector.inspect(headers: [], body: Data("not json".utf8), path: "/api/chat")
        XCTAssertNil(info.model)
        XCTAssertNil(info.estimatedPromptTokens)
        XCTAssertNotNil(info.fingerprint)
    }
}

final class BudgetDecisionTests: XCTestCase {
    private func snapshot(sourceToday: [String: Int] = [:], lastMinute: [String: Int] = [:],
                          rules: [AgentRule] = [], paused: Set<String> = []) -> BudgetSnapshot {
        BudgetSnapshot(dailyBudgetTokens: 0, todayTotalTokens: 0, budgetMode: .soft,
                       sourceToday: sourceToday, sourceLastMinute: lastMinute,
                       rules: Dictionary(uniqueKeysWithValues: rules.map { ($0.name, $0) }), paused: paused)
    }

    func test_pausedSourceIsRefusedOnGenerationOnly() {
        let s = snapshot(paused: ["aditya"])
        XCTAssertNotEqual(BudgetPolicy.decide(s, method: "POST", path: "/api/chat", source: "aditya"), .allow)
        XCTAssertEqual(BudgetPolicy.decide(s, method: "POST", path: "/api/chat", source: "dhruva"), .allow)
        XCTAssertEqual(BudgetPolicy.decide(s, method: "GET", path: "/api/tags", source: "aditya"), .allow,
                       "a paused agent can still list models")
    }

    func test_dailyLimitRefusesUntilMidnight() {
        let s = snapshot(sourceToday: ["aditya": 1000], rules: [AgentRule(name: "aditya", dailyTokenLimit: 1000)])
        let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        guard case let .block(_, retryAfter) = BudgetPolicy.decide(s, method: "POST", path: "/api/generate",
                                                                   source: "aditya", now: noon) else {
            return XCTFail("expected a block")
        }
        XCTAssertEqual(retryAfter, 12 * 3600)
    }

    func test_perMinuteLimitRefusesWithRetryAfter() {
        let s = snapshot(lastMinute: ["dhruva": 5000], rules: [AgentRule(name: "dhruva", tokensPerMinute: 4000)])
        XCTAssertEqual(BudgetPolicy.decide(s, method: "POST", path: "/v1/messages", source: "dhruva"),
                       .block(reason: "dhruva is over its limit of 4000 tokens per minute", retryAfterSeconds: 60))
    }

    func test_underLimitsIsAllowed() {
        let s = snapshot(sourceToday: ["a": 10], lastMinute: ["a": 10],
                         rules: [AgentRule(name: "a", dailyTokenLimit: 100, tokensPerMinute: 100)])
        XCTAssertEqual(BudgetPolicy.decide(s, method: "POST", path: "/api/chat", source: "a"), .allow)
    }

    func test_globalHardBudgetStillApplies() {
        let s = BudgetSnapshot(dailyBudgetTokens: 10, todayTotalTokens: 10, budgetMode: .hard)
        XCTAssertNotEqual(BudgetPolicy.decide(s, method: "POST", path: "/api/chat", source: "anyone"), .allow)
    }

    func test_secondsUntilMidnight() {
        let elevenPM = Calendar.current.date(bySettingHour: 23, minute: 0, second: 0, of: Date())!
        XCTAssertEqual(BudgetPolicy.secondsUntilMidnight(from: elevenPM), 3600)
    }
}

final class RunawayMonitorTests: XCTestCase {

    func test_flagsTheFifthIdenticalRequestWithinTwoMinutes() {
        let now = Date()
        var monitor = RunawayMonitor()
        let results = (0..<5).map { i in
            monitor.observe(source: "aditya", fingerprint: "f1", at: now.addingTimeInterval(Double(i * 10)))
        }
        XCTAssertEqual(results, [nil, nil, nil, nil, 5])
    }

    func test_ignoresVariedRequestsOtherSourcesAndOldRepeats() {
        let now = Date()
        var monitor = RunawayMonitor()
        _ = monitor.observe(source: "aditya", fingerprint: "f1", at: now.addingTimeInterval(-300))   // too old
        _ = monitor.observe(source: "aditya", fingerprint: "f1", at: now.addingTimeInterval(-290))
        _ = monitor.observe(source: "other", fingerprint: "f1", at: now)                              // other source
        _ = monitor.observe(source: "other", fingerprint: "f1", at: now)
        _ = monitor.observe(source: "aditya", fingerprint: "f2", at: now)                             // different body
        _ = monitor.observe(source: "aditya", fingerprint: "f1", at: now)
        XCTAssertNil(monitor.observe(source: "aditya", fingerprint: "f1", at: now))
    }

    func test_staysQuietDuringCooldown() {
        let now = Date()
        var monitor = RunawayMonitor()
        for i in 0..<4 { _ = monitor.observe(source: "a", fingerprint: "f", at: now.addingTimeInterval(Double(i))) }
        XCTAssertNotNil(monitor.observe(source: "a", fingerprint: "f", at: now.addingTimeInterval(4)))
        XCTAssertNil(monitor.observe(source: "a", fingerprint: "f", at: now.addingTimeInterval(5)),
                     "one alert per cooldown window")
        for i in 606..<610 { _ = monitor.observe(source: "a", fingerprint: "f", at: now.addingTimeInterval(Double(i))) }
        XCTAssertNotNil(monitor.observe(source: "a", fingerprint: "f", at: now.addingTimeInterval(610)),
                        "alerts again once the cooldown is over and the loop continues")
    }

    func test_requestsWithoutFingerprintAreNeverFlagged() {
        var monitor = RunawayMonitor()
        for _ in 0..<10 { XCTAssertNil(monitor.observe(source: "a", fingerprint: nil)) }
    }
}

@MainActor
final class AgentUsageStoreTests: XCTestCase {
    private func record(agent: String?, app: String = "Cursor", prompt: Int, secondsAgo: TimeInterval = 0) -> UsageRecord {
        UsageRecord(timestamp: Date().addingTimeInterval(-secondsAgo), model: "m", clientApp: app,
                    endpoint: "/api/chat", promptTokens: prompt, evalTokens: 0, agent: agent)
    }

    func test_breakdownBySourceUsesAgentThenApp() {
        let store = UsageStore(records: [
            record(agent: "aditya", prompt: 100),
            record(agent: "aditya", prompt: 50),
            record(agent: nil, app: "Cursor", prompt: 30)
        ])
        let rows = store.breakdownBySource(in: .today)
        XCTAssertEqual(rows.map(\.name), ["aditya", "Cursor"])
        XCTAssertEqual(rows.first?.tokens.total, 150)
        XCTAssertEqual(store.namedAgents, ["aditya"])
    }

    func test_tokensBySourceInTheLastMinute() {
        let store = UsageStore(records: [
            record(agent: "a", prompt: 10, secondsAgo: 120),
            record(agent: "a", prompt: 20, secondsAgo: 30),
            record(agent: "b", prompt: 5, secondsAgo: 10)
        ])
        XCTAssertEqual(store.tokensBySource(since: Date().addingTimeInterval(-60)), ["a": 20, "b": 5])
    }

    func test_settingsDecodeOlderFilesWithAgentDefaults() throws {
        let legacy = #"{"proxyPort":11435,"targetURL":"http://localhost:11434","dailyBudgetTokens":0,"budgetMode":"soft","costPer1kInputTokens":0,"costPer1kOutputTokens":0}"#
        let settings = try JSONDecoder().decode(Settings.self, from: Data(legacy.utf8))
        XCTAssertEqual(settings.agentRules, [])
        XCTAssertEqual(settings.pausedSources, [])
        XCTAssertEqual(settings.runawayAction, .notify)
    }

    func test_settingsRoundTripAgentRules() throws {
        var settings = Settings()
        settings.agentRules = [AgentRule(name: "aditya", dailyTokenLimit: 50_000, tokensPerMinute: 4_000)]
        settings.pausedSources = ["dhruva"]
        settings.runawayAction = .pause
        let decoded = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded, settings)
    }
}
