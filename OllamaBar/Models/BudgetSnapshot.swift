import Foundation

/// Everything the proxy needs to decide whether to forward a request, copied from the main
/// actor so connections can read it without hopping actors.
struct BudgetSnapshot {
    let dailyBudgetTokens: Int
    let todayTotalTokens: Int
    let budgetMode: BudgetMode
    /// Today's tokens per source (named agent, or app).
    var sourceToday: [String: Int] = [:]
    /// Tokens per source over the last 60 seconds.
    var sourceLastMinute: [String: Int] = [:]
    var rules: [String: AgentRule] = [:]
    var paused: Set<String> = []
    /// See `ContextGuard`. 0 = off.
    var contextGuardTokens: Int = 0
    /// Context window per loaded model, keyed by normalised model name.
    var loadedContext: [String: Int] = [:]
    /// Dollars spent on Ollama Cloud models today, and the cap. 0 = no cap.
    var cloudSpendToday: Double = 0
    var cloudDailyBudgetDollars: Double = 0

    var isExceeded: Bool { dailyBudgetTokens > 0 && todayTotalTokens >= dailyBudgetTokens }
}

enum BudgetDecision: Equatable {
    case allow
    /// Refuse with HTTP 429. `retryAfterSeconds` becomes the `Retry-After` header when set.
    case block(reason: String, retryAfterSeconds: Int?)
}

/// Decides which requests may be refused, and why.
/// Only generation endpoints consume tokens; listing models, pulling, or version
/// checks must keep working so clients like Open WebUI do not break when a limit is hit.
enum BudgetPolicy {
    static let meteredPaths: Set<String> = [
        "/api/generate", "/api/chat", "/api/embed", "/api/embeddings",
        "/v1/chat/completions", "/v1/completions", "/v1/embeddings",
        "/v1/messages", "/v1/responses"
    ]

    static func isMetered(method: String, path: String) -> Bool {
        guard method.uppercased() == "POST" else { return false }
        let clean = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? path
        return meteredPaths.contains(clean)
    }

    /// Paused sources and per-source limits always refuse. The global daily budget refuses only
    /// in hard mode.
    static func decide(_ snapshot: BudgetSnapshot, method: String, path: String,
                       source: String, model: String? = nil, now: Date = Date()) -> BudgetDecision {
        guard isMetered(method: method, path: path) else { return .allow }

        if snapshot.paused.contains(source) {
            return .block(reason: "OllamaBar has paused \(source). Resume it from the Agents tab.",
                          retryAfterSeconds: nil)
        }
        if snapshot.budgetMode == .hard && snapshot.isExceeded {
            return .block(reason: "Daily token budget exceeded",
                          retryAfterSeconds: secondsUntilMidnight(from: now))
        }
        if let rule = snapshot.rules[source] {
            if rule.dailyTokenLimit > 0, (snapshot.sourceToday[source] ?? 0) >= rule.dailyTokenLimit {
                return .block(reason: "\(source) reached its daily limit of \(rule.dailyTokenLimit) tokens",
                              retryAfterSeconds: secondsUntilMidnight(from: now))
            }
            if rule.tokensPerMinute > 0, (snapshot.sourceLastMinute[source] ?? 0) >= rule.tokensPerMinute {
                return .block(reason: "\(source) is over its limit of \(rule.tokensPerMinute) tokens per minute",
                              retryAfterSeconds: 60)
            }
        }
        if let model, CloudModels.isCloud(model), snapshot.cloudDailyBudgetDollars > 0,
           snapshot.cloudSpendToday >= snapshot.cloudDailyBudgetDollars {
            let cap = String(format: "$%.2f", snapshot.cloudDailyBudgetDollars)
            return .block(reason: "Today's Ollama Cloud budget of \(cap) is used up. Local models still work.",
                          retryAfterSeconds: secondsUntilMidnight(from: now))
        }
        return .allow
    }

    /// The global hard-budget check alone, for callers that have no source.
    static func shouldBlock(_ snapshot: BudgetSnapshot, method: String, path: String) -> Bool {
        snapshot.budgetMode == .hard && snapshot.isExceeded && isMetered(method: method, path: path)
    }

    static func secondsUntilMidnight(from now: Date) -> Int {
        let calendar = Calendar.current
        guard let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) else {
            return 3600
        }
        return max(1, Int(midnight.timeIntervalSince(now).rounded(.up)))
    }
}

/// Spots a source that keeps sending the same request: the loop an agent falls into when a
/// tool call fails and it retries forever.
struct RunawayMonitor {
    /// Identical requests from one source within `window` that count as a loop.
    var threshold = 5
    var window: TimeInterval = 120
    /// After alerting about a source, stay quiet about it for this long.
    var cooldown: TimeInterval = 600
    private(set) var lastAlert: [String: Date] = [:]
    /// Recent request attempts per source, oldest first, trimmed to `window`.
    private var attempts: [String: [(fingerprint: String, at: Date)]] = [:]

    /// Call for every generation request the proxy forwards, whether or not it succeeds, so a
    /// loop of failing retries (a missing model, a bad tool call) is caught too. Returns how many
    /// identical requests the source sent within the window when that makes it a runaway and it
    /// is not in its cooldown, otherwise `nil`.
    mutating func observe(source: String, fingerprint: String?, at date: Date = Date()) -> Int? {
        guard let fingerprint else { return nil }
        let since = date.addingTimeInterval(-window)
        var list = attempts[source, default: []].filter { $0.at >= since }
        list.append((fingerprint: fingerprint, at: date))
        attempts[source] = list
        let repeats = list.filter { $0.fingerprint == fingerprint }.count
        guard repeats >= threshold else { return nil }
        if let last = lastAlert[source], date.timeIntervalSince(last) < cooldown { return nil }
        lastAlert[source] = date
        return repeats
    }
}
