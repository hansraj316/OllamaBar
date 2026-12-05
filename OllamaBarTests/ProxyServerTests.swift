import XCTest
import Network
@testable import OllamaBar

final class ProxyServerTests: XCTestCase {

    // URLSession with short timeout
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 10
        return URLSession(configuration: config)
    }()

    func test_fullProxyRoundTrip_forwardsResponseAndRecordsTokens() async throws {
        // 1. Start mock Ollama server
        let mockPort: NWEndpoint.Port = 19434
        let mockBody = """
        {"model":"test-model","response":"Hello","done":false}
        {"model":"test-model","response":"","done":true,"prompt_eval_count":15,"eval_count":42}
        """
        let mockServer = MockHTTPServer(port: mockPort, responseBody: mockBody)
        try await mockServer.startAndWaitReady()
        defer { mockServer.stop() }

        // 2. Start proxy pointing at mock
        var receivedRecord: UsageRecord?
        let proxy = ProxyServer(
            port: 19435,
            targetURL: URL(string: "http://127.0.0.1:19434")!
        )
        proxy.onRecord = { record in receivedRecord = record }
        proxy.budgetSnapshot = BudgetSnapshot(dailyBudgetTokens: 0, todayTotalTokens: 0, budgetMode: .soft)
        try await proxy.startAndWaitReady()
        defer { proxy.stop() }

        // 3. Send request through proxy
        let url = URL(string: "http://127.0.0.1:19435/api/generate")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = #"{"model":"test-model","prompt":"hi","stream":true}"#.data(using: .utf8)
        req.setValue("curl/7.88", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, _) = try await session.data(for: req)

        // 4. Assert response bytes match mock output
        let responseStr = String(data: data, encoding: .utf8)!
        XCTAssertTrue(responseStr.contains("Hello"))

        // 5. Assert UsageRecord created
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNotNil(receivedRecord)
        XCTAssertEqual(receivedRecord?.promptTokens, 15)
        XCTAssertEqual(receivedRecord?.evalTokens, 42)
        XCTAssertEqual(receivedRecord?.model, "test-model")
        XCTAssertEqual(receivedRecord?.clientApp, "curl")
    }

    func test_hardBudgetBlock_returns429() async throws {
        let proxy = ProxyServer(
            port: 19436,
            targetURL: URL(string: "http://127.0.0.1:11434")!
        )
        proxy.budgetSnapshot = BudgetSnapshot(
            dailyBudgetTokens: 100,
            todayTotalTokens: 100,  // already at limit
            budgetMode: .hard
        )
        try await proxy.startAndWaitReady()
        defer { proxy.stop() }

        let url = URL(string: "http://127.0.0.1:19436/api/generate")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = "{}".data(using: .utf8)
        let (_, response) = try await session.data(for: req)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 429)
    }
    func test_getRequestsPassThroughWithUpstreamStatus() async throws {
        let mockBody = #"{"models":[{"name":"llama3.2:latest"}]}"#
        let mockServer = MockHTTPServer(port: 19437, responseBody: mockBody)
        try await mockServer.startAndWaitReady()
        defer { mockServer.stop() }

        let proxy = ProxyServer(port: 19438, targetURL: URL(string: "http://127.0.0.1:19437")!)
        // Hard budget already blown: management endpoints must still work.
        proxy.budgetSnapshot = BudgetSnapshot(dailyBudgetTokens: 10, todayTotalTokens: 10, budgetMode: .hard)
        try await proxy.startAndWaitReady()
        defer { proxy.stop() }

        let (data, response) = try await session.data(from: URL(string: "http://127.0.0.1:19438/api/tags")!)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(data: data, encoding: .utf8), mockBody)
    }

    func test_unreachableUpstream_returns502() async throws {
        let proxy = ProxyServer(port: 19439, targetURL: URL(string: "http://127.0.0.1:19440")!)
        try await proxy.startAndWaitReady()
        defer { proxy.stop() }

        var req = URLRequest(url: URL(string: "http://127.0.0.1:19439/api/generate")!)
        req.httpMethod = "POST"
        req.httpBody = "{}".data(using: .utf8)
        let (_, response) = try await session.data(for: req)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 502)
    }

    func test_recordCarriesDuration() async throws {
        let mockBody = #"{"model":"m","done":true,"prompt_eval_count":1,"eval_count":2}"#
        let mockServer = MockHTTPServer(port: 19441, responseBody: mockBody)
        try await mockServer.startAndWaitReady()
        defer { mockServer.stop() }

        let proxy = ProxyServer(port: 19442, targetURL: URL(string: "http://127.0.0.1:19441")!)
        var receivedRecord: UsageRecord?
        proxy.onRecord = { receivedRecord = $0 }
        try await proxy.startAndWaitReady()
        defer { proxy.stop() }

        var req = URLRequest(url: URL(string: "http://127.0.0.1:19442/api/chat")!)
        req.httpMethod = "POST"
        req.httpBody = "{}".data(using: .utf8)
        _ = try await session.data(for: req)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNotNil(receivedRecord?.durationMs)
        XCTAssertEqual(receivedRecord?.endpoint, "/api/chat")
    }

    func test_anthropicMessagesStream_isRecordedWithRealCounts() async throws {
        let mockBody = """
        event: message_start
        data: {"type":"message_start","message":{"model":"qwen3-coder","usage":{"input_tokens":64,"output_tokens":1}}}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":21}}

        event: message_stop
        data: {"type":"message_stop"}
        """
        let mockServer = MockHTTPServer(port: 19443, responseBody: mockBody)
        try await mockServer.startAndWaitReady()
        defer { mockServer.stop() }

        let proxy = ProxyServer(port: 19444, targetURL: URL(string: "http://127.0.0.1:19443")!)
        var receivedRecord: UsageRecord?
        proxy.onRecord = { receivedRecord = $0 }
        try await proxy.startAndWaitReady()
        defer { proxy.stop() }

        var req = URLRequest(url: URL(string: "http://127.0.0.1:19444/v1/messages")!)
        req.httpMethod = "POST"
        req.httpBody = #"{"model":"qwen3-coder","max_tokens":64,"stream":true,"messages":[]}"#.data(using: .utf8)
        req.setValue("claude-cli/2.0.14 (external, cli)", forHTTPHeaderField: "User-Agent")
        _ = try await session.data(for: req)
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(receivedRecord?.model, "qwen3-coder")
        XCTAssertEqual(receivedRecord?.promptTokens, 64)
        XCTAssertEqual(receivedRecord?.evalTokens, 21)
        XCTAssertEqual(receivedRecord?.clientApp, "Claude Code")
        XCTAssertEqual(receivedRecord?.endpoint, "/v1/messages")
    }

    func test_nativeTimingsReachTheRecord() async throws {
        let mockBody = #"{"model":"m","done":true,"prompt_eval_count":8,"prompt_eval_cached_count":6,"eval_count":30,"load_duration":1800000000,"eval_duration":600000000}"#
        let mockServer = MockHTTPServer(port: 19445, responseBody: mockBody)
        try await mockServer.startAndWaitReady()
        defer { mockServer.stop() }

        let proxy = ProxyServer(port: 19446, targetURL: URL(string: "http://127.0.0.1:19445")!)
        var receivedRecord: UsageRecord?
        proxy.onRecord = { receivedRecord = $0 }
        try await proxy.startAndWaitReady()
        defer { proxy.stop() }

        var req = URLRequest(url: URL(string: "http://127.0.0.1:19446/api/generate")!)
        req.httpMethod = "POST"
        req.httpBody = "{}".data(using: .utf8)
        _ = try await session.data(for: req)
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(receivedRecord?.cachedPromptTokens, 6)
        XCTAssertEqual(receivedRecord?.loadDurationNs, 1_800_000_000)
        XCTAssertEqual(receivedRecord?.evalDurationNs, 600_000_000)
        XCTAssertEqual(receivedRecord?.tokensPerSecond ?? 0, 50, accuracy: 0.001)
        XCTAssertEqual(receivedRecord?.isColdLoad, true)
    }

    func test_embedRequest_isRecorded() async throws {
        let mockBody = #"{"model":"embeddinggemma","embeddings":[[0.01,-0.02,0.03]],"total_duration":14143917,"load_duration":1019500,"prompt_eval_count":12}"#
        let mockServer = MockHTTPServer(port: 19447, responseBody: mockBody)
        try await mockServer.startAndWaitReady()
        defer { mockServer.stop() }

        let proxy = ProxyServer(port: 19448, targetURL: URL(string: "http://127.0.0.1:19447")!)
        var receivedRecord: UsageRecord?
        proxy.onRecord = { receivedRecord = $0 }
        try await proxy.startAndWaitReady()
        defer { proxy.stop() }

        var req = URLRequest(url: URL(string: "http://127.0.0.1:19448/api/embed")!)
        req.httpMethod = "POST"
        req.httpBody = #"{"model":"embeddinggemma","input":"why is the sky blue?"}"#.data(using: .utf8)
        let (data, _) = try await session.data(for: req)
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertTrue(String(data: data, encoding: .utf8)?.contains("embeddings") == true,
                      "the vectors still reach the client untouched")
        XCTAssertEqual(receivedRecord?.model, "embeddinggemma")
        XCTAssertEqual(receivedRecord?.promptTokens, 12)
        XCTAssertEqual(receivedRecord?.evalTokens, 0)
        XCTAssertEqual(receivedRecord?.endpoint, "/api/embed")
    }

    func test_responsesStream_isRecorded() async throws {
        let mockBody = """
        event: response.created
        data: {"type":"response.created","response":{"model":"gpt-oss:20b","usage":null}}

        event: response.completed
        data: {"type":"response.completed","response":{"model":"gpt-oss:20b","usage":{"input_tokens":33,"output_tokens":7}}}
        """
        let mockServer = MockHTTPServer(port: 19449, responseBody: mockBody)
        try await mockServer.startAndWaitReady()
        defer { mockServer.stop() }

        let proxy = ProxyServer(port: 19450, targetURL: URL(string: "http://127.0.0.1:19449")!)
        var receivedRecord: UsageRecord?
        proxy.onRecord = { receivedRecord = $0 }
        try await proxy.startAndWaitReady()
        defer { proxy.stop() }

        var req = URLRequest(url: URL(string: "http://127.0.0.1:19450/v1/responses")!)
        req.httpMethod = "POST"
        req.httpBody = #"{"model":"gpt-oss:20b","input":"hi","stream":true}"#.data(using: .utf8)
        req.setValue("codex_cli_rs/0.46.0", forHTTPHeaderField: "User-Agent")
        _ = try await session.data(for: req)
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(receivedRecord?.promptTokens, 33)
        XCTAssertEqual(receivedRecord?.evalTokens, 7)
        XCTAssertEqual(receivedRecord?.clientApp, "Codex")
    }

    func test_namedAgentIsRecordedWithFingerprintAndEstimate() async throws {
        let mockBody = #"{"model":"m","done":true,"prompt_eval_count":12,"eval_count":3}"#
        let mockServer = MockHTTPServer(port: 19451, responseBody: mockBody)
        try await mockServer.startAndWaitReady()
        defer { mockServer.stop() }

        let proxy = ProxyServer(port: 19452, targetURL: URL(string: "http://127.0.0.1:19451")!)
        var receivedRecord: UsageRecord?
        proxy.onRecord = { receivedRecord = $0 }
        try await proxy.startAndWaitReady()
        defer { proxy.stop() }

        var req = URLRequest(url: URL(string: "http://127.0.0.1:19452/api/chat")!)
        req.httpMethod = "POST"
        req.httpBody = #"{"model":"m","messages":[{"role":"user","content":"abcdefgh"}]}"#.data(using: .utf8)
        req.setValue("Bearer ob-aditya", forHTTPHeaderField: "Authorization")
        _ = try await session.data(for: req)
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(receivedRecord?.agent, "aditya")
        XCTAssertEqual(receivedRecord?.source, "aditya")
        XCTAssertEqual(receivedRecord?.estimatedPromptTokens, 2)
        XCTAssertEqual(receivedRecord?.fingerprint?.count, 16)
    }

    func test_pausedAgentIsRefusedButOthersPassThrough() async throws {
        let mockServer = MockHTTPServer(port: 19453, responseBody: #"{"model":"m","done":true,"prompt_eval_count":1,"eval_count":1}"#)
        try await mockServer.startAndWaitReady()
        defer { mockServer.stop() }

        let proxy = ProxyServer(port: 19454, targetURL: URL(string: "http://127.0.0.1:19453")!)
        proxy.budgetSnapshot = BudgetSnapshot(dailyBudgetTokens: 0, todayTotalTokens: 0, budgetMode: .soft,
                                              paused: ["aditya"])
        var blocked: [BlockEvent] = []
        proxy.onBlocked = { blocked.append($0) }
        try await proxy.startAndWaitReady()
        defer { proxy.stop() }

        func send(agent: String) async throws -> Int {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:19454/api/generate")!)
            req.httpMethod = "POST"
            req.httpBody = "{}".data(using: .utf8)
            req.setValue(agent, forHTTPHeaderField: "X-OllamaBar-Agent")
            let (_, response) = try await session.data(for: req)
            return (response as? HTTPURLResponse)?.statusCode ?? 0
        }
        let pausedStatus = try await send(agent: "aditya")
        let otherStatus = try await send(agent: "dhruva")
        XCTAssertEqual(pausedStatus, 429)
        XCTAssertEqual(otherStatus, 200)
        XCTAssertEqual(blocked.first?.source, "aditya")
    }

    func test_rateLimitedAgentGetsRetryAfter() async throws {
        let proxy = ProxyServer(port: 19455, targetURL: URL(string: "http://127.0.0.1:11434")!)
        proxy.budgetSnapshot = BudgetSnapshot(
            dailyBudgetTokens: 0, todayTotalTokens: 0, budgetMode: .soft,
            sourceLastMinute: ["dhruva": 9000],
            rules: ["dhruva": AgentRule(name: "dhruva", tokensPerMinute: 4000)])
        try await proxy.startAndWaitReady()
        defer { proxy.stop() }

        var req = URLRequest(url: URL(string: "http://127.0.0.1:19455/v1/chat/completions")!)
        req.httpMethod = "POST"
        req.httpBody = "{}".data(using: .utf8)
        req.setValue("Bearer ob-dhruva", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: req)
        let http = response as? HTTPURLResponse
        XCTAssertEqual(http?.statusCode, 429)
        XCTAssertEqual(http?.value(forHTTPHeaderField: "Retry-After"), "60")
        XCTAssertTrue(String(data: data, encoding: .utf8)?.contains("tokens per minute") == true)
    }

    func test_contextGuardRaisesNumCtxOnNativeRequests() async throws {
        let mockServer = MockHTTPServer(port: 19457, responseBody: #"{"model":"m","done":true,"prompt_eval_count":1,"eval_count":1}"#)
        try await mockServer.startAndWaitReady()
        defer { mockServer.stop() }

        let proxy = ProxyServer(port: 19458, targetURL: URL(string: "http://127.0.0.1:19457")!)
        proxy.budgetSnapshot = BudgetSnapshot(dailyBudgetTokens: 0, todayTotalTokens: 0, budgetMode: .soft,
                                              contextGuardTokens: 16_384, loadedContext: ["qwen3": 4096])
        var records: [UsageRecord] = []
        proxy.onRecord = { records.append($0) }
        try await proxy.startAndWaitReady()
        defer { proxy.stop() }

        func post(_ body: String) async throws {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:19458/api/chat")!)
            req.httpMethod = "POST"
            req.httpBody = Data(body.utf8)
            _ = try await session.data(for: req)
        }

        try await post(#"{"model":"qwen3","messages":[{"role":"user","content":"hi"}],"options":{"temperature":0.2}}"#)
        let forwarded = mockServer.lastRequestJSON
        let options = forwarded?["options"] as? [String: Any]
        XCTAssertEqual(options?["num_ctx"] as? Int, 16_384)
        XCTAssertEqual(options?["temperature"] as? Double, 0.2, "other options survive")
        XCTAssertEqual(forwarded?["model"] as? String, "qwen3")

        try await post(#"{"model":"qwen3","messages":[],"options":{"num_ctx":2048}}"#)
        XCTAssertEqual((mockServer.lastRequestJSON?["options"] as? [String: Any])?["num_ctx"] as? Int, 2048,
                       "a client that chose its own context size is left alone")

        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(records.map(\.contextLength), [16_384, 2048],
                       "each record carries the window the request ran with, not the last poll's 4096")
    }

    func test_failedRetriesStillCountAsAttempts() async throws {
        let mockServer = MockHTTPServer(port: 19464, responseBody: #"{"error":"model 'qwen9' not found"}"#)
        try await mockServer.startAndWaitReady()
        defer { mockServer.stop() }

        let proxy = ProxyServer(port: 19465, targetURL: URL(string: "http://127.0.0.1:19464")!)
        let lock = NSLock()
        var attempts: [RequestAttempt] = []
        var records: [UsageRecord] = []
        proxy.onAttempt = { attempt in lock.withLock { attempts.append(attempt) } }
        proxy.onRecord = { records.append($0) }
        try await proxy.startAndWaitReady()
        defer { proxy.stop() }

        for _ in 0..<5 {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:19465/api/chat")!)
            req.httpMethod = "POST"
            req.setValue("ob-looper", forHTTPHeaderField: "x-api-key")
            req.httpBody = Data(#"{"model":"qwen9","messages":[{"role":"user","content":"retry"}]}"#.utf8)
            _ = try await session.data(for: req)
        }
        _ = try await session.data(from: URL(string: "http://127.0.0.1:19465/api/tags")!)
        try await Task.sleep(nanoseconds: 200_000_000)

        let seen = lock.withLock { attempts }
        XCTAssertEqual(seen.count, 5, "generation requests only; /api/tags is not an attempt")
        XCTAssertEqual(Set(seen.map(\.source)), ["looper"])
        XCTAssertEqual(Set(seen.compactMap(\.fingerprint)).count, 1, "identical bodies share a fingerprint")
        XCTAssertTrue(records.isEmpty, "errors carry no usage, so there is no record to rely on")
    }

    func test_streamedRequestRecordsTimeToFirstToken() async throws {
        let mockServer = MockHTTPServer(port: 19459, responseBody: #"{"model":"m","response":"hi","done":false}"# + "\n" + #"{"model":"m","done":true,"prompt_eval_count":1,"eval_count":1}"#)
        try await mockServer.startAndWaitReady()
        defer { mockServer.stop() }

        let proxy = ProxyServer(port: 19460, targetURL: URL(string: "http://127.0.0.1:19459")!)
        var records: [UsageRecord] = []
        // In-flight counts arrive from network threads, possibly two at once.
        let lock = NSLock()
        var inFlight: [Int] = []
        proxy.onRecord = { records.append($0) }
        proxy.onInFlightChange = { count in lock.withLock { inFlight.append(count) } }
        try await proxy.startAndWaitReady()
        defer { proxy.stop() }

        func post(_ body: String) async throws {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:19460/api/generate")!)
            req.httpMethod = "POST"
            req.httpBody = Data(body.utf8)
            _ = try await session.data(for: req)
        }
        try await post(#"{"model":"m","prompt":"hi"}"#)
        try await post(#"{"model":"m","prompt":"hi","stream":false}"#)
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(records.count, 2)
        XCTAssertNotNil(records.first?.ttftMs, "native requests stream by default")
        XCTAssertNil(records.last?.ttftMs, "a non-streamed reply has no first-token time")
        let reported = lock.withLock { inFlight }
        XCTAssertGreaterThanOrEqual(reported.max() ?? 0, 1)
        XCTAssertTrue(reported.contains(0))
        XCTAssertEqual(proxy.activeConnectionCount, 0, "every request has finished")
    }

    func test_cloudModelKeepsItsRequestedNameWhenTheReplyDropsTheSuffix() async throws {
        let mockServer = MockHTTPServer(port: 19461, responseBody: #"{"model":"gpt-oss:120b","done":true,"prompt_eval_count":4,"eval_count":2}"#)
        try await mockServer.startAndWaitReady()
        defer { mockServer.stop() }

        let proxy = ProxyServer(port: 19462, targetURL: URL(string: "http://127.0.0.1:19461")!)
        var receivedRecord: UsageRecord?
        proxy.onRecord = { receivedRecord = $0 }
        try await proxy.startAndWaitReady()
        defer { proxy.stop() }

        var req = URLRequest(url: URL(string: "http://127.0.0.1:19462/api/chat")!)
        req.httpMethod = "POST"
        req.httpBody = #"{"model":"gpt-oss:120b-cloud","messages":[]}"#.data(using: .utf8)
        _ = try await session.data(for: req)
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(receivedRecord?.model, "gpt-oss:120b-cloud")
    }

    func test_cloudBudgetRefusesCloudRequests() async throws {
        let proxy = ProxyServer(port: 19463, targetURL: URL(string: "http://127.0.0.1:11434")!)
        proxy.budgetSnapshot = BudgetSnapshot(dailyBudgetTokens: 0, todayTotalTokens: 0, budgetMode: .soft,
                                              cloudSpendToday: 12, cloudDailyBudgetDollars: 10)
        try await proxy.startAndWaitReady()
        defer { proxy.stop() }

        var req = URLRequest(url: URL(string: "http://127.0.0.1:19463/api/chat")!)
        req.httpMethod = "POST"
        req.httpBody = #"{"model":"qwen3.5:cloud","messages":[]}"#.data(using: .utf8)
        let (data, response) = try await session.data(for: req)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 429)
        XCTAssertTrue(String(data: data, encoding: .utf8)?.contains("Cloud budget") == true)
    }
}

// MARK: - ProxyServer async start helper

extension ProxyServer {
    func startAndWaitReady() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var resumed = false
            self.onReady = {
                guard !resumed else { return }
                resumed = true
                cont.resume()
            }
            do {
                try self.start()
            } catch {
                resumed = true
                cont.resume(throwing: error)
            }
        }
    }
}

// MARK: - MockHTTPServer

final class MockHTTPServer {
    private let port: NWEndpoint.Port
    private let responseBody: String
    private var listener: NWListener?
    private let lock = NSLock()
    private var requests: [Data] = []

    init(port: NWEndpoint.Port, responseBody: String) {
        self.port = port
        self.responseBody = responseBody
    }

    /// Every request received so far, head and body, in arrival order.
    var receivedRequests: [Data] { lock.withLock { requests } }

    /// The JSON body of the most recent request.
    var lastRequestJSON: [String: Any]? {
        guard let raw = receivedRequests.last,
              let end = raw.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        return (try? JSONSerialization.jsonObject(with: raw[end.upperBound...])) as? [String: Any]
    }

    func startAndWaitReady() async throws {
        listener = try NWListener(using: .tcp, on: port)
        listener?.newConnectionHandler = { [weak self] conn in
            guard let self else { return }
            conn.start(queue: .global())
            self.receive(on: conn, buffer: Data())
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            var resumed = false
            listener?.stateUpdateHandler = { state in
                if case .ready = state, !resumed {
                    resumed = true
                    cont.resume()
                }
            }
            listener?.start(queue: .global())
        }
    }

    func stop() { listener?.cancel() }

    /// Reads until the whole request (head plus Content-Length bytes) arrived, then answers.
    private func receive(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            guard Self.isComplete(buffer) || isComplete || error != nil else {
                self.receive(on: conn, buffer: buffer)
                return
            }
            self.lock.withLock { self.requests.append(buffer) }
            let body = self.responseBody
            let http = "HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            conn.send(content: http.data(using: .utf8), completion: .contentProcessed { _ in conn.cancel() })
        }
    }

    private static func isComplete(_ data: Data) -> Bool {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return false }
        let head = String(data: data[..<end.lowerBound], encoding: .utf8) ?? ""
        let length = head.components(separatedBy: "\r\n")
            .first { $0.lowercased().hasPrefix("content-length:") }
            .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
        return data.count - end.upperBound >= length
    }
}
