import XCTest
@testable import OllamaBar

final class UsageDatabaseTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func record(daysAgo: Int = 0, model: String = "m", app: String = "curl",
                        agent: String? = nil, prompt: Int = 10, eval: Int = 5) -> UsageRecord {
        let ts = Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date())!
        return UsageRecord(timestamp: ts, model: model, clientApp: app, endpoint: "/api/chat",
                           promptTokens: prompt, evalTokens: eval, agent: agent)
    }

    func test_roundTripsEveryField() throws {
        let db = try UsageDatabase(url: nil)
        let original = UsageRecord(
            timestamp: Date(timeIntervalSince1970: 1_800_000_000), model: "qwen3-coder",
            clientApp: "Claude Code", endpoint: "/v1/messages", promptTokens: 1234, evalTokens: 56,
            durationMs: 789, cachedPromptTokens: 1000, loadDurationNs: 2_100_000_000,
            promptEvalDurationNs: 130_000_000, evalDurationNs: 320_000_000, agent: "aditya",
            ttftMs: 410, contextLength: 32_768, estimatedPromptTokens: 1300, fingerprint: "ab12cd34ef56ab78")
        try db.insertAndWait([original])
        XCTAssertEqual(db.allRecords(), [original])
    }

    func test_roundTripsMissingOptionals() throws {
        let db = try UsageDatabase(url: nil)
        let bare = UsageRecord(timestamp: Date(timeIntervalSince1970: 1_800_000_000), model: "m",
                               clientApp: "curl", endpoint: "/api/generate", promptTokens: 1, evalTokens: 2)
        try db.insertAndWait([bare])
        XCTAssertEqual(db.allRecords(), [bare])
    }

    func test_asyncInsertIsVisibleAfterFlush() throws {
        let db = try UsageDatabase(url: nil)
        db.insert(record())
        db.flush()
        XCTAssertEqual(db.count, 1)
    }

    func test_importingTheSameRecordsTwiceKeepsOneCopy() throws {
        let db = try UsageDatabase(url: nil)
        let records = [record(), record(daysAgo: 1)]
        try db.insertAndWait(records)
        try db.insertAndWait(records)
        XCTAssertEqual(db.count, 2)
    }

    func test_persistsAcrossReopen() throws {
        let url = tempDir.appendingPathComponent("usage.sqlite")
        do {
            let db = try UsageDatabase(url: url)
            db.insert(record())
            db.flush()
        }
        let reopened = try UsageDatabase(url: url)
        XCTAssertEqual(reopened.count, 1)
    }

    func test_recordsSinceAlsoKeepsTheNewestMinimum() throws {
        let db = try UsageDatabase(url: nil)
        let old = (1...5).map { record(daysAgo: 10 + $0, model: "old\($0)") }
        let fresh = [record(daysAgo: 1, model: "fresh1"), record(daysAgo: 0, model: "fresh2")]
        try db.insertAndWait(old + fresh)
        let since = Date().addingTimeInterval(-7 * 86_400)

        XCTAssertEqual(db.records(since: since, minimumCount: 0).map(\.model), ["fresh1", "fresh2"])
        XCTAssertEqual(db.records(since: since, minimumCount: 3).map(\.model), ["old1", "fresh1", "fresh2"],
                       "the newest old record is kept to reach the minimum, oldest first")
    }

    func test_rollupsGroupByLocalDayModelAppAndAgent() throws {
        let db = try UsageDatabase(url: nil)
        try db.insertAndWait([
            record(model: "a", prompt: 10, eval: 1),
            record(model: "a", prompt: 20, eval: 2),
            record(model: "b", prompt: 5, eval: 5),
            record(model: "a", agent: "aditya", prompt: 7, eval: 7),
            record(daysAgo: 3, model: "a", prompt: 100, eval: 100)
        ])
        let today = Calendar.current.startOfDay(for: Date())
        let rows = db.rollups()
        XCTAssertEqual(rows.count, 4)
        let todayA = rows.first { $0.day == today && $0.model == "a" && $0.agent == nil }
        XCTAssertEqual(todayA?.promptTokens, 30)
        XCTAssertEqual(todayA?.evalTokens, 3)
        XCTAssertEqual(todayA?.requests, 2)
        XCTAssertEqual(rows.first { $0.agent == "aditya" }?.promptTokens, 7)
        let threeDaysAgo = Calendar.current.date(byAdding: .day, value: -3, to: today)!
        XCTAssertEqual(rows.first { $0.day == threeDaysAgo }?.promptTokens, 100)
    }

    func test_deleteAllEmptiesTheLog() throws {
        let db = try UsageDatabase(url: nil)
        try db.insertAndWait([record(), record()])
        db.deleteAll()
        XCTAssertEqual(db.count, 0)
        XCTAssertTrue(db.rollups().isEmpty)
    }
}

@MainActor
final class UsageStoreDatabaseTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func record(daysAgo: Int = 0, model: String = "m", prompt: Int = 10, eval: Int = 5) -> UsageRecord {
        let ts = Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date())!
        return UsageRecord(timestamp: ts, model: model, clientApp: "curl", endpoint: "/api/chat",
                           promptTokens: prompt, evalTokens: eval)
    }

    func test_load_importsPre4HistoryOnceAndKeepsABackup() throws {
        let persistence = PersistenceManager(directory: tempDir)
        try persistence.saveUsageRecords([record(), record(daysAgo: 40, prompt: 100, eval: 50)])
        let db = try UsageDatabase(url: persistence.databaseURL)

        let store = UsageStore(persistence: persistence, database: db)
        store.load()
        XCTAssertEqual(store.storedRequestCount, 2)
        XCTAssertEqual(store.allTimeTotalTokens, 165)
        XCTAssertEqual(store.todayTotalTokens, 15)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("usage.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: persistence.archivedRecordsURL.path))

        let relaunched = UsageStore(persistence: persistence, database: db)
        relaunched.load()
        XCTAssertEqual(relaunched.storedRequestCount, 2, "a second launch must not import again")
    }

    func test_appendIsPersistedAndSurvivesARelaunch() throws {
        let persistence = PersistenceManager(directory: tempDir)
        let db = try UsageDatabase(url: nil)
        let store = UsageStore(persistence: persistence, database: db)
        store.load()
        store.append(record(prompt: 40, eval: 2))

        let relaunched = UsageStore(persistence: persistence, database: db)
        relaunched.load()
        XCTAssertEqual(relaunched.todayTotalTokens, 42)
        XCTAssertEqual(relaunched.recentRecords(limit: 5).count, 1)
    }

    func test_allTimeCoversHistoryOlderThanTheInMemoryWindows() throws {
        let persistence = PersistenceManager(directory: tempDir)
        let db = try UsageDatabase(url: nil)
        try db.insertAndWait([
            record(daysAgo: 200, model: "ancient", prompt: 1000, eval: 0),
            record(daysAgo: 100, model: "old", prompt: 500, eval: 0),
            record(daysAgo: 0, model: "new", prompt: 10, eval: 0)
        ])
        let store = UsageStore(persistence: persistence, database: db)
        store.load()

        XCTAssertEqual(store.allTimeTotalTokens, 1510)
        XCTAssertEqual(store.breakdownByModel(in: .all).map(\.name), ["ancient", "old", "new"])
        XCTAssertEqual(store.breakdownByModel(in: .month).map(\.name), ["new"])
        XCTAssertEqual(store.heatmapData.count, 1, "the heatmap only spans 91 days")
        XCTAssertEqual(store.tokensByNormalizedModel["ancient"], 1000)
    }

    func test_exportReadsEveryStoredRequest() throws {
        let persistence = PersistenceManager(directory: tempDir)
        let db = try UsageDatabase(url: nil)
        try db.insertAndWait([record(daysAgo: 300), record(daysAgo: 30)])
        let store = UsageStore(persistence: persistence, database: db)
        store.load()
        store.append(record())
        XCTAssertEqual(store.exportRecords().count, 3)
    }

    func test_resetClearsTheDatabase() throws {
        let persistence = PersistenceManager(directory: tempDir)
        let db = try UsageDatabase(url: nil)
        let store = UsageStore(persistence: persistence, database: db)
        store.load()
        store.append(record())
        store.reset()
        XCTAssertEqual(db.count, 0)
        XCTAssertEqual(store.allTimeTotalTokens, 0)
        XCTAssertEqual(store.storedRequestCount, 0)
    }

    func test_recentWindowDropsStaleRequestsButKeepsTheMinimum() {
        let stale = (0..<(UsageStore.recentMinimum + 10)).map { _ in record(daysAgo: 10) }
        let store = UsageStore(records: stale)
        store.append(record())
        XCTAssertEqual(store.recentRecords(limit: 1000).count, UsageStore.recentMinimum)
        XCTAssertEqual(store.storedRequestCount, UsageStore.recentMinimum + 11, "totals keep everything")
    }

    func test_outOfOrderAppendStaysSorted() {
        let store = UsageStore(records: [])
        let now = Date()
        store.append(UsageRecord(timestamp: now, model: "later", clientApp: "a", endpoint: "/", promptTokens: 1, evalTokens: 1))
        store.append(UsageRecord(timestamp: now.addingTimeInterval(-1), model: "earlier", clientApp: "a", endpoint: "/", promptTokens: 1, evalTokens: 1))
        XCTAssertEqual(store.recentRecords(limit: 2).map(\.model), ["later", "earlier"])
    }
}
