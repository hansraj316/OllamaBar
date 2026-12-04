import Foundation

/// Token totals for a slice of usage (a day, a range, or all time), broken down by model,
/// client app and source (the named agent, or the app when the request named none).
struct UsageRollup: Equatable {
    var promptTokens = 0
    var evalTokens = 0
    var requests = 0
    var byModel: [String: TokenPair] = [:]
    var byApp: [String: TokenPair] = [:]
    var bySource: [String: TokenPair] = [:]

    var totalTokens: Int { promptTokens + evalTokens }

    /// Tokens on Ollama Cloud models, and on everything else (run on this machine).
    var cloudTokens: TokenPair { byModel.filter { CloudModels.isCloud($0.key) }.values.reduce(.zero, +) }
    var localTokens: TokenPair { byModel.filter { !CloudModels.isCloud($0.key) }.values.reduce(.zero, +) }

    mutating func add(model: String, app: String, source: String, prompt: Int, eval: Int, requests count: Int) {
        let pair = TokenPair(prompt: prompt, eval: eval)
        promptTokens += prompt
        evalTokens += eval
        requests += count
        byModel[model] = (byModel[model] ?? .zero) + pair
        byApp[app] = (byApp[app] ?? .zero) + pair
        bySource[source] = (bySource[source] ?? .zero) + pair
    }

    mutating func add(_ record: UsageRecord) {
        add(model: record.model, app: record.clientApp, source: record.source,
            prompt: record.promptTokens, eval: record.evalTokens, requests: 1)
    }

    mutating func merge(_ other: UsageRollup) {
        promptTokens += other.promptTokens
        evalTokens += other.evalTokens
        requests += other.requests
        byModel.merge(other.byModel, uniquingKeysWith: +)
        byApp.merge(other.byApp, uniquingKeysWith: +)
        bySource.merge(other.bySource, uniquingKeysWith: +)
    }

    /// Rows for a breakdown list, largest first.
    static func sorted(_ dict: [String: TokenPair]) -> [(name: String, tokens: TokenPair)] {
        dict.map { (name: $0.key, tokens: $0.value) }
            .sorted { $0.tokens.total != $1.tokens.total ? $0.tokens.total > $1.tokens.total : $0.name < $1.name }
    }
}
