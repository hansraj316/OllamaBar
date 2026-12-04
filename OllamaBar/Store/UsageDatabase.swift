import Foundation
import SQLite3

/// Append-only request log in SQLite (the system library; no extra dependency).
///
/// Every request used to rewrite the whole history as one JSON file, on the main thread,
/// so the cost of each request grew with everything recorded before it. Here a request is
/// one `INSERT` on a background queue, and the in-memory views are rebuilt at launch
/// from a single grouped query.
///
/// All access goes through one serial queue, so the connection is never used from two
/// threads at once.
final class UsageDatabase: @unchecked Sendable {
    enum DatabaseError: Error, CustomStringConvertible {
        case open(String)
        case statement(String)

        var description: String {
            switch self {
            case .open(let message): return "Could not open the usage database: \(message)"
            case .statement(let message): return "Usage database error: \(message)"
            }
        }
    }

    /// Per-day totals for one model / app / agent combination, from `rollups()`.
    struct RollupRow: Equatable {
        let day: Date
        let model: String
        let clientApp: String
        let agent: String?
        let promptTokens: Int
        let evalTokens: Int
        let requests: Int
    }

    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "com.ollamabar.database", qos: .utility)

    /// The schema version this build writes. Bump it and add a step to `migrate()` when
    /// the table changes.
    static let schemaVersion: Int32 = 1

    /// Opens (creating if needed) the database at `url`, or an in-memory database for `nil`.
    init(url: URL?) throws {
        let path = url?.path ?? ":memory:"
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(handle)
            throw DatabaseError.open(message)
        }
        db = handle
        try queue.sync {
            if url != nil { try execute("PRAGMA journal_mode = WAL") }
            try execute("PRAGMA synchronous = NORMAL")
            try migrate()
        }
    }

    deinit {
        // No queued work can be pending here: every queued block holds a reference to self.
        // Closing directly also avoids a deadlock when the last reference is released by a
        // block running on `queue` itself.
        _ = sqlite3_close_v2(db)
    }

    // MARK: - Schema

    private func migrate() throws {
        let version = try scalarInt("PRAGMA user_version") ?? 0
        if version < 1 {
            try execute("""
                CREATE TABLE IF NOT EXISTS usage (
                    id TEXT PRIMARY KEY NOT NULL,
                    ts REAL NOT NULL,
                    model TEXT NOT NULL,
                    client_app TEXT NOT NULL,
                    endpoint TEXT NOT NULL,
                    agent TEXT,
                    prompt_tokens INTEGER NOT NULL,
                    eval_tokens INTEGER NOT NULL,
                    duration_ms INTEGER,
                    cached_prompt_tokens INTEGER,
                    load_ns INTEGER,
                    prompt_eval_ns INTEGER,
                    eval_ns INTEGER,
                    ttft_ms INTEGER,
                    context_length INTEGER,
                    estimated_prompt_tokens INTEGER,
                    fingerprint TEXT
                )
                """)
            try execute("CREATE INDEX IF NOT EXISTS usage_ts ON usage(ts)")
            try execute("PRAGMA user_version = \(Self.schemaVersion)")
        }
    }

    // MARK: - Writes

    /// Records one request. Returns immediately; the write happens on the database queue.
    func insert(_ record: UsageRecord) {
        queue.async { [self] in _ = try? insertRows([record]) }
    }

    /// Records many requests in one transaction and waits for them to be written.
    /// Rows whose `id` is already stored are skipped, so importing twice is harmless.
    func insertAndWait(_ records: [UsageRecord]) throws {
        try queue.sync {
            try execute("BEGIN IMMEDIATE")
            do {
                try insertRows(records)
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }
    }

    /// Blocks until every queued write has been applied.
    func flush() { queue.sync {} }

    func deleteAll() {
        queue.sync { _ = try? execute("DELETE FROM usage") }
    }

    private static let insertSQL = """
        INSERT OR IGNORE INTO usage (
            id, ts, model, client_app, endpoint, agent, prompt_tokens, eval_tokens,
            duration_ms, cached_prompt_tokens, load_ns, prompt_eval_ns, eval_ns,
            ttft_ms, context_length, estimated_prompt_tokens, fingerprint
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """

    private func insertRows(_ records: [UsageRecord]) throws {
        let statement = try prepare(Self.insertSQL)
        defer { sqlite3_finalize(statement) }
        for r in records {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            bind(statement, 1, r.id.uuidString)
            sqlite3_bind_double(statement, 2, r.timestamp.timeIntervalSince1970)
            bind(statement, 3, r.model)
            bind(statement, 4, r.clientApp)
            bind(statement, 5, r.endpoint)
            bind(statement, 6, r.agent)
            sqlite3_bind_int64(statement, 7, Int64(r.promptTokens))
            sqlite3_bind_int64(statement, 8, Int64(r.evalTokens))
            bind(statement, 9, r.durationMs)
            bind(statement, 10, r.cachedPromptTokens)
            bind(statement, 11, r.loadDurationNs)
            bind(statement, 12, r.promptEvalDurationNs)
            bind(statement, 13, r.evalDurationNs)
            bind(statement, 14, r.ttftMs)
            bind(statement, 15, r.contextLength)
            bind(statement, 16, r.estimatedPromptTokens)
            bind(statement, 17, r.fingerprint)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw lastError() }
        }
    }

    // MARK: - Reads

    var count: Int {
        queue.sync {
            guard let value = try? scalarInt("SELECT COUNT(*) FROM usage") else { return 0 }
            return Int(value)
        }
    }

    /// Requests at or after `since`, plus at least the newest `minimumCount` requests,
    /// oldest first. This is the raw window the app keeps in memory.
    func records(since: Date, minimumCount: Int) -> [UsageRecord] {
        queue.sync {
            let sql = """
                SELECT \(Self.columns) FROM usage
                WHERE ts >= ?1
                   OR id IN (SELECT id FROM usage ORDER BY ts DESC LIMIT ?2)
                ORDER BY ts ASC
                """
            return (try? query(sql) { statement in
                sqlite3_bind_double(statement, 1, since.timeIntervalSince1970)
                sqlite3_bind_int64(statement, 2, Int64(minimumCount))
            }) ?? []
        }
    }

    /// Every stored request, oldest first. Used for export.
    func allRecords() -> [UsageRecord] {
        queue.sync {
            (try? query("SELECT \(Self.columns) FROM usage ORDER BY ts ASC") { _ in }) ?? []
        }
    }

    /// Totals per local calendar day and model / app / agent, across all history.
    /// SQLite's `localtime` follows the system time zone, as `Calendar.current` does.
    func rollups() -> [RollupRow] {
        queue.sync {
            let sql = """
                SELECT date(ts, 'unixepoch', 'localtime') AS day, model, client_app, agent,
                       SUM(prompt_tokens), SUM(eval_tokens), COUNT(*)
                FROM usage
                GROUP BY day, model, client_app, agent
                """
            guard let statement = try? prepare(sql) else { return [] }
            defer { sqlite3_finalize(statement) }
            let parser = DateFormatter()
            parser.calendar = Calendar(identifier: .gregorian)
            parser.locale = Locale(identifier: "en_US_POSIX")
            parser.timeZone = .current
            parser.dateFormat = "yyyy-MM-dd"
            var rows: [RollupRow] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let dayText = text(statement, 0), let parsed = parser.date(from: dayText) else { continue }
                rows.append(RollupRow(
                    day: Calendar.current.startOfDay(for: parsed),
                    model: text(statement, 1) ?? "unknown",
                    clientApp: text(statement, 2) ?? "Unknown",
                    agent: text(statement, 3),
                    promptTokens: Int(sqlite3_column_int64(statement, 4)),
                    evalTokens: Int(sqlite3_column_int64(statement, 5)),
                    requests: Int(sqlite3_column_int64(statement, 6))
                ))
            }
            return rows
        }
    }

    // MARK: - Row mapping

    private static let columns = """
        id, ts, model, client_app, endpoint, agent, prompt_tokens, eval_tokens,
        duration_ms, cached_prompt_tokens, load_ns, prompt_eval_ns, eval_ns,
        ttft_ms, context_length, estimated_prompt_tokens, fingerprint
        """

    private func query(_ sql: String, bind: (OpaquePointer) -> Void) throws -> [UsageRecord] {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(statement)
        var result: [UsageRecord] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            result.append(UsageRecord(
                id: text(statement, 0).flatMap(UUID.init(uuidString:)) ?? UUID(),
                timestamp: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                model: text(statement, 2) ?? "unknown",
                clientApp: text(statement, 3) ?? "Unknown",
                endpoint: text(statement, 4) ?? "",
                promptTokens: Int(sqlite3_column_int64(statement, 6)),
                evalTokens: Int(sqlite3_column_int64(statement, 7)),
                durationMs: int(statement, 8),
                cachedPromptTokens: int(statement, 9),
                loadDurationNs: int(statement, 10),
                promptEvalDurationNs: int(statement, 11),
                evalDurationNs: int(statement, 12),
                agent: text(statement, 5),
                ttftMs: int(statement, 13),
                contextLength: int(statement, 14),
                estimatedPromptTokens: int(statement, 15),
                fingerprint: text(statement, 16)
            ))
        }
        return result
    }

    // MARK: - SQLite helpers (call only on `queue`)

    /// Tells SQLite to copy bound strings, since Swift may free them before the step runs.
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw lastError() }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw lastError()
        }
        return statement
    }

    private func scalarInt(_ sql: String) throws -> Int64? {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(statement, 0)
    }

    private func lastError() -> DatabaseError {
        .statement(db.map { String(cString: sqlite3_errmsg($0)) } ?? "no connection")
    }

    private func bind(_ statement: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(statement, index, value, -1, Self.transient)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    private func bind(_ statement: OpaquePointer, _ index: Int32, _ value: Int?) {
        if let value {
            sqlite3_bind_int64(statement, index, Int64(value))
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    private func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL,
              let pointer = sqlite3_column_text(statement, column) else { return nil }
        return String(cString: pointer)
    }

    private func int(_ statement: OpaquePointer, _ column: Int32) -> Int? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        return Int(sqlite3_column_int64(statement, column))
    }
}
