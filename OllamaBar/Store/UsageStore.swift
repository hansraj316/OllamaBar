import Foundation
import Observation

/// Usage history and every aggregate the UI shows.
///
/// Only three things live in memory: the raw requests from the last `recentDays` days (and at
/// least the newest `recentMinimum`), per-day totals for the last `dailyDays` days, and
/// all-time totals. Everything else stays in the database, so memory and per-request cost no
/// longer grow with history.
@Observable
@MainActor
final class UsageStore {
    /// Raw requests in the recent window, oldest first.
    private(set) var recent: [UsageRecord]
    /// Totals per local calendar day, keyed by start of day.
    private(set) var daily: [Date: UsageRollup]
    /// Totals across everything ever recorded, including requests older than the window.
    private(set) var allTime: UsageRollup
    /// Every agent name ever seen, to tell named agents from app-only sources.
    private(set) var namedAgents: Set<String>

    static let recentDays = 7
    static let recentMinimum = 200
    static let dailyDays = 92

    private let persistence: PersistenceManager
    private let database: UsageDatabase?
    @ObservationIgnored private var todayCache: (day: Date, count: Int, records: [UsageRecord])?

    /// - Parameters:
    ///   - records: Initial history. Used by tests and previews; the app passes none and calls `load()`.
    ///   - database: Where requests are stored. `nil` keeps everything in memory only.
    init(records: [UsageRecord] = [], persistence: PersistenceManager = PersistenceManager(),
         database: UsageDatabase? = nil) {
        let sorted = records.sorted { $0.timestamp < $1.timestamp }
        let calendar = Calendar.current
        var daily: [Date: UsageRollup] = [:]
        var allTime = UsageRollup()
        for record in sorted {
            allTime.add(record)
            daily[calendar.startOfDay(for: record.timestamp), default: UsageRollup()].add(record)
        }
        self.recent = sorted
        self.daily = daily
        self.allTime = allTime
        self.namedAgents = Set(sorted.compactMap(\.agent))
        self.persistence = persistence
        self.database = database
    }

    // MARK: - Storage

    /// Loads history from the database, first importing a pre-4.0 `usage.json` if one is left.
    func load() {
        guard let database else { return }
        importLegacyHistory(into: database)

        let calendar = Calendar.current
        let dayCutoff = calendar.date(byAdding: .day, value: -Self.dailyDays,
                                      to: calendar.startOfDay(for: Date())) ?? .distantPast
        var daily: [Date: UsageRollup] = [:]
        var allTime = UsageRollup()
        var agents = Set<String>()
        for row in database.rollups() {
            let source = row.agent ?? row.clientApp
            if let agent = row.agent { agents.insert(agent) }
            allTime.add(model: row.model, app: row.clientApp, source: source,
                        prompt: row.promptTokens, eval: row.evalTokens, requests: row.requests)
            if row.day >= dayCutoff {
                daily[row.day, default: UsageRollup()].add(
                    model: row.model, app: row.clientApp, source: source,
                    prompt: row.promptTokens, eval: row.evalTokens, requests: row.requests)
            }
        }
        self.daily = daily
        self.allTime = allTime
        self.namedAgents = agents

        let since = Date().addingTimeInterval(-Double(Self.recentDays) * 86_400)
        recent = database.records(since: since, minimumCount: Self.recentMinimum)
        todayCache = nil
    }

    /// Copies the records from a pre-4.0 `usage.json` into the database, then renames the file
    /// so it is not imported again. Records already stored are skipped, so a retry is harmless.
    private func importLegacyHistory(into database: UsageDatabase) {
        guard let legacy = try? persistence.loadUsageRecords(), !legacy.isEmpty else { return }
        do {
            try database.insertAndWait(legacy)
            persistence.archiveLegacyUsageRecords()
        } catch {
            // Leave usage.json where it is so the import is tried again next launch.
        }
    }

    func append(_ record: UsageRecord) {
        if let last = recent.last, record.timestamp < last.timestamp {
            // Requests finish out of order now and then; keep `recent` sorted.
            recent.insert(record, at: firstRecentIndex(atOrAfter: record.timestamp))
        } else {
            recent.append(record)
        }
        allTime.add(record)
        daily[Calendar.current.startOfDay(for: record.timestamp), default: UsageRollup()].add(record)
        if let agent = record.agent { namedAgents.insert(agent) }
        database?.insert(record)
        pruneIfNeeded()
    }

    func reset() {
        recent = []
        daily = [:]
        allTime = UsageRollup()
        namedAgents = []
        todayCache = nil
        database?.deleteAll()
    }

    /// Every stored request, oldest first, for export.
    func exportRecords() -> [UsageRecord] {
        guard let database else { return recent }
        database.flush()
        return database.allRecords()
    }

    /// Number of requests ever recorded.
    var storedRequestCount: Int { allTime.requests }

    /// Drops raw requests that fell out of the recent window, keeping at least `recentMinimum`.
    private func pruneIfNeeded() {
        let cutoff = Date().addingTimeInterval(-Double(Self.recentDays) * 86_400)
        if recent.count > Self.recentMinimum, let first = recent.first, first.timestamp < cutoff {
            let stale = firstRecentIndex(atOrAfter: cutoff)
            let dropCount = min(stale, recent.count - Self.recentMinimum)
            if dropCount > 0 {
                recent.removeFirst(dropCount)
                todayCache = nil
            }
        }
        let calendar = Calendar.current
        if let dayCutoff = calendar.date(byAdding: .day, value: -Self.dailyDays, to: calendar.startOfDay(for: Date())),
           daily.keys.contains(where: { $0 < dayCutoff }) {
            daily = daily.filter { $0.key >= dayCutoff }
        }
    }

    /// Index of the first request in `recent` at or after `date`. `recent` is sorted oldest first.
    private func firstRecentIndex(atOrAfter date: Date) -> Int {
        var low = 0
        var high = recent.count
        while low < high {
            let mid = (low + high) / 2
            if recent[mid].timestamp < date { low = mid + 1 } else { high = mid }
        }
        return low
    }

    // MARK: - Ranges

    /// Totals for a range, from the per-day rollups (or all-time totals for `.all`).
    func rollup(in range: UsageRange) -> UsageRollup {
        guard let start = range.startDate else { return allTime }
        var result = UsageRollup()
        for (day, rollup) in daily where day >= start { result.merge(rollup) }
        return result
    }

    func totalTokens(in range: UsageRange) -> Int { rollup(in: range).totalTokens }

    /// Totals since the first of this month, local time. Cloud plans bill monthly.
    func monthToDateRollup(now: Date = Date()) -> UsageRollup {
        guard let start = Calendar.current.dateInterval(of: .month, for: now)?.start else { return UsageRollup() }
        var result = UsageRollup()
        for (day, rollup) in daily where day >= start { result.merge(rollup) }
        return result
    }

    /// Tokens used on the calendar day `daysAgo` days before today.
    func totalTokens(daysAgo: Int) -> Int {
        let calendar = Calendar.current
        guard let day = calendar.date(byAdding: .day, value: -daysAgo, to: calendar.startOfDay(for: Date()))
        else { return 0 }
        return daily[day]?.totalTokens ?? 0
    }

    /// Tokens used since a point inside the recent window.
    func tokens(since date: Date) -> Int {
        recent[firstRecentIndex(atOrAfter: date)...].reduce(0) { $0 + $1.totalTokens }
    }

    /// Tokens per source (agent, or app) since a point inside the recent window.
    func tokensBySource(since date: Date) -> [String: Int] {
        var result: [String: Int] = [:]
        for record in recent[firstRecentIndex(atOrAfter: date)...] {
            result[record.source, default: 0] += record.totalTokens
        }
        return result
    }

    /// Rolling last 60 minutes.
    var lastHourTokens: Int { tokens(since: Date().addingTimeInterval(-3600)) }

    /// Busiest clock hour so far today, used to scale the "last hour" bar.
    var peakHourTokensToday: Int {
        let cal = Calendar.current
        var buckets: [Int: Int] = [:]
        for r in todayRecords {
            buckets[cal.component(.hour, from: r.timestamp), default: 0] += r.totalTokens
        }
        return buckets.values.max() ?? 0
    }

    // MARK: - Today

    /// Today's raw requests, oldest first. Cached until `recent` changes or the day rolls over.
    var todayRecords: [UsageRecord] {
        let today = Calendar.current.startOfDay(for: Date())
        let count = recent.count
        if let cache = todayCache, cache.day == today, cache.count == count { return cache.records }
        let records = Array(recent[firstRecentIndex(atOrAfter: today)...])
        todayCache = (today, count, records)
        return records
    }

    private var todayRollup: UsageRollup { daily[Calendar.current.startOfDay(for: Date())] ?? UsageRollup() }

    var todayPromptTokens: Int { todayRollup.promptTokens }
    var todayEvalTokens:   Int { todayRollup.evalTokens }
    var todayTotalTokens:  Int { todayRollup.totalTokens }
    var todayRequestCount: Int { todayRollup.requests }
    var yesterdayTotalTokens: Int { totalTokens(daysAgo: 1) }

    /// Change versus yesterday as a fraction (0.25 = up 25%). `nil` when yesterday had no usage.
    var todayVersusYesterday: Double? {
        let yesterday = yesterdayTotalTokens
        guard yesterday > 0 else { return nil }
        return Double(todayTotalTokens - yesterday) / Double(yesterday)
    }

    // MARK: - All time
    var allTimePromptTokens: Int { allTime.promptTokens }
    var allTimeEvalTokens:   Int { allTime.evalTokens }
    var allTimeTotalTokens:  Int { allTime.totalTokens }

    // MARK: - Breakdown
    var breakdownByModel: [(name: String, tokens: TokenPair)] { breakdownByModel(in: .all) }
    var breakdownByApp:   [(name: String, tokens: TokenPair)] { breakdownByApp(in: .all) }

    func breakdownByModel(in range: UsageRange) -> [(name: String, tokens: TokenPair)] {
        UsageRollup.sorted(rollup(in: range).byModel)
    }

    func breakdownByApp(in range: UsageRange) -> [(name: String, tokens: TokenPair)] {
        UsageRollup.sorted(rollup(in: range).byApp)
    }

    /// By named agent, or by app for requests that named none.
    func breakdownBySource(in range: UsageRange) -> [(name: String, tokens: TokenPair)] {
        UsageRollup.sorted(rollup(in: range).bySource)
    }

    /// All-time tokens per model keyed on the normalised model name, for matching
    /// against Ollama's own model list.
    var tokensByNormalizedModel: [String: Int] {
        var dict: [String: Int] = [:]
        for (model, pair) in allTime.byModel {
            dict[ModelName.normalize(model), default: 0] += pair.total
        }
        return dict
    }

    // MARK: - Daily trend

    struct DailyTotal: Identifiable, Equatable {
        let date: Date
        let prompt: Int
        let eval: Int
        var total: Int { prompt + eval }
        var id: Date { date }
    }

    /// One entry per calendar day for the last `days` days, oldest first, zero-filled.
    func dailyTotals(days: Int) -> [DailyTotal] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        guard days > 0, let start = cal.date(byAdding: .day, value: -(days - 1), to: today) else { return [] }
        return (0..<days).compactMap { offset -> DailyTotal? in
            guard let day = cal.date(byAdding: .day, value: offset, to: start) else { return nil }
            let rollup = daily[day]
            return DailyTotal(date: day, prompt: rollup?.promptTokens ?? 0, eval: rollup?.evalTokens ?? 0)
        }
    }

    // MARK: - Activity

    /// Most recent requests, newest first.
    func recentRecords(limit: Int) -> [UsageRecord] {
        Array(recent.suffix(limit).reversed())
    }

    /// Mean output speed across today's requests that recorded a duration.
    var averageTokensPerSecond: Double? {
        let rates = todayRecords.compactMap(\.tokensPerSecond)
        guard !rates.isEmpty else { return nil }
        return rates.reduce(0, +) / Double(rates.count)
    }

    /// True when at least one of today's speeds came from Ollama's generation timer.
    var todayHasMeasuredSpeed: Bool { todayRecords.contains(where: \.hasMeasuredSpeed) }

    // MARK: - Prompt cache

    /// Today's requests whose response reported a cached-token count.
    private var todayCacheReporting: [UsageRecord] {
        todayRecords.filter { $0.cachedPromptTokens != nil && $0.promptTokens > 0 }
    }

    /// Share of today's prompt tokens served from cache, over requests that report it.
    /// Requests that cannot report a cache count are left out rather than counted as misses.
    var todayCacheHitRate: Double? {
        let reporting = todayCacheReporting
        let prompt = reporting.reduce(0) { $0 + $1.promptTokens }
        guard prompt > 0 else { return nil }
        let cached = reporting.reduce(0) { $0 + ($1.cachedPromptTokens ?? 0) }
        return min(1, Double(cached) / Double(prompt))
    }

    var todayCachedPromptTokens: Int {
        todayCacheReporting.reduce(0) { $0 + ($1.cachedPromptTokens ?? 0) }
    }

    // MARK: - Model loads

    /// True when at least one of today's responses reported a load time, so a zero
    /// cold-load count means "all warm" rather than "not measured".
    var todayHasLoadTimings: Bool { todayRecords.contains { $0.loadDurationNs != nil } }

    var todayColdLoadCount: Int { todayRecords.filter(\.isColdLoad).count }

    /// Seconds spent loading models from disk today, across cold loads.
    var todayColdLoadSeconds: Double {
        todayRecords.filter(\.isColdLoad)
            .reduce(0) { $0 + Double($1.loadDurationNs ?? 0) / 1_000_000_000 }
    }

    /// Mean wall-clock time across today's requests that recorded a duration.
    var averageLatencyMs: Int? {
        let durations = todayRecords.compactMap(\.durationMs)
        guard !durations.isEmpty else { return nil }
        return durations.reduce(0, +) / durations.count
    }

    // MARK: - Context window

    struct TruncationSummary: Identifiable, Equatable {
        let model: String
        let source: String
        let truncated: Int
        let requests: Int
        let contextLength: Int
        var id: String { "\(source)|\(model)" }
    }

    /// Today's likely truncations per source and model, worst first. Only requests whose model's
    /// context window was known count toward `requests`.
    var todayTruncations: [TruncationSummary] {
        var groups: [String: (model: String, source: String, truncated: Int, requests: Int, context: Int)] = [:]
        for record in todayRecords {
            guard let context = record.contextLength else { continue }
            let key = "\(record.source)|\(record.model)"
            var group = groups[key] ?? (record.model, record.source, 0, 0, context)
            group.requests += 1
            group.context = context
            if record.isLikelyTruncated { group.truncated += 1 }
            groups[key] = group
        }
        return groups.values
            .filter { $0.truncated > 0 }
            .map { TruncationSummary(model: $0.model, source: $0.source, truncated: $0.truncated,
                                     requests: $0.requests, contextLength: $0.context) }
            .sorted { $0.truncated != $1.truncated ? $0.truncated > $1.truncated : $0.id < $1.id }
    }

    var todayTruncatedCount: Int { todayRecords.filter(\.isLikelyTruncated).count }

    // MARK: - Performance

    struct ModelPerformance: Identifiable, Equatable {
        let model: String
        let requests: Int
        /// Median output tokens per second.
        let generationSpeed: Double?
        /// The speed came from Ollama's generation timer, not wall-clock time.
        let measuredSpeed: Bool
        let medianTTFTMs: Int?
        /// Median uncached prompt tokens processed per second.
        let prefillSpeed: Double?
        let coldLoads: Int
        let truncations: Int
        var id: String { model }
    }

    /// Per-model figures over the last 7 days, busiest first. `recent` can hold older requests
    /// (it keeps at least `recentMinimum`), so they are filtered out here.
    var modelPerformance: [ModelPerformance] { performance(now: Date()) }

    func performance(now: Date) -> [ModelPerformance] {
        let cutoff = now.addingTimeInterval(-Double(Self.recentDays) * 86_400)
        let window = recent.filter { $0.timestamp >= cutoff }
        return Dictionary(grouping: window, by: \.model).map { model, records in
            let measured = records.filter(\.hasMeasuredSpeed).compactMap(\.tokensPerSecond)
            let speeds = measured.isEmpty ? records.compactMap(\.tokensPerSecond) : measured
            return ModelPerformance(
                model: model,
                requests: records.count,
                generationSpeed: Self.median(speeds),
                measuredSpeed: !measured.isEmpty,
                medianTTFTMs: Self.median(records.compactMap(\.ttftMs).map(Double.init)).map { Int($0.rounded()) },
                prefillSpeed: Self.median(records.compactMap(\.prefillTokensPerSecond)),
                coldLoads: records.filter(\.isColdLoad).count,
                truncations: records.filter(\.isLikelyTruncated).count
            )
        }
        .sorted { $0.requests != $1.requests ? $0.requests > $1.requests : $0.model < $1.model }
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    // MARK: - Heatmap (91 days)
    var heatmapData: [Date: Int] {
        let today = Calendar.current.startOfDay(for: Date())
        guard let cutoff = Calendar.current.date(byAdding: .day, value: -91, to: today) else { return [:] }
        var result: [Date: Int] = [:]
        for (day, rollup) in daily where day >= cutoff && rollup.totalTokens > 0 {
            result[day] = rollup.totalTokens
        }
        return result
    }

    /// Days with any usage in the heatmap window.
    var activeDayCount: Int { heatmapData.values.filter { $0 > 0 }.count }

    /// Busiest day in the heatmap window.
    var peakDayTokens: Int { heatmapData.values.max() ?? 0 }

    /// Consecutive days with usage ending today (or yesterday, if today is still quiet).
    var usageStreakDays: Int {
        let data = heatmapData
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        var cursor = today
        if (data[today] ?? 0) == 0 {
            guard let yesterday = cal.date(byAdding: .day, value: -1, to: today) else { return 0 }
            cursor = yesterday
        }
        var streak = 0
        while (data[cursor] ?? 0) > 0 {
            streak += 1
            guard let previous = cal.date(byAdding: .day, value: -1, to: cursor) else { break }
            cursor = previous
        }
        return streak
    }

    // MARK: - Burn rate
    var burnRate: Double? {
        guard todayRecords.count >= 2 else { return nil }
        let cal = Calendar.current
        let now = Date()
        let minutes = cal.component(.hour, from: now) * 60 + cal.component(.minute, from: now)
        let elapsedHours = max(1.0 / 60.0, Double(minutes) / 60.0)
        return Double(todayTotalTokens) / elapsedHours
    }

    var projectedDayTotal: Int? {
        guard let rate = burnRate else { return nil }
        let cal = Calendar.current
        let now = Date()
        let remainingMinutes = (23 - cal.component(.hour, from: now)) * 60
            + (59 - cal.component(.minute, from: now))
        let remainingHours = Double(remainingMinutes) / 60.0
        return todayTotalTokens + Int(rate * remainingHours)
    }

    // MARK: - Efficiency
    var efficiencyScore: Double? {
        guard todayPromptTokens > 0 else { return nil }
        return Double(todayEvalTokens) / Double(todayPromptTokens)
    }
}
