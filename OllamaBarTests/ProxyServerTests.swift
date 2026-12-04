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

    init(port: NWEndpoint.Port, responseBody: String) {
        self.port = port
        self.responseBody = responseBody
    }

    func startAndWaitReady() async throws {
        listener = try NWListener(using: .tcp, on: port)
        listener?.newConnectionHandler = { [weak self] conn in
            guard let self else { return }
            conn.start(queue: .global())
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                guard data != nil else { return }
                let body = self.responseBody
                let http = "HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                conn.send(content: http.data(using: .utf8), completion: .contentProcessed { _ in conn.cancel() })
            }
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
}
