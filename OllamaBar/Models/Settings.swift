import Foundation

enum BudgetMode: String, Codable, CaseIterable { case soft, hard }

/// What OllamaBar does when an agent sends the same request over and over.
enum RunawayAction: String, Codable, CaseIterable {
    case off, notify, pause
}

/// Limits for one source: a named agent, or a client app when requests name no agent.
struct AgentRule: Codable, Equatable, Identifiable {
    var name: String
    /// Tokens per day before requests are refused. 0 means no limit.
    var dailyTokenLimit: Int = 0
    /// Tokens per rolling minute before requests are refused. 0 means no limit.
    var tokensPerMinute: Int = 0

    var id: String { name }
    var hasLimits: Bool { dailyTokenLimit > 0 || tokensPerMinute > 0 }
}

struct Settings: Codable, Equatable {
    var proxyPort: Int = 11435
    var targetURL: String = "http://localhost:11434"
    var dailyBudgetTokens: Int = 0
    var budgetMode: BudgetMode = .soft
    /// What a hosted API would charge, per 1k tokens, to show what running locally saves.
    var costPer1kInputTokens: Double = 0.0
    var costPer1kOutputTokens: Double = 0.0
    var notifyOnBudget: Bool = false
    var showTokensInMenuBar: Bool = true
    var showEdgeGauges: Bool = false
    var agentRules: [AgentRule] = []
    /// Sources whose generation requests are refused until resumed.
    var pausedSources: [String] = []
    var runawayAction: RunawayAction = .notify
    /// Context window to run native-API requests with, so long prompts aren't truncated. 0 = off.
    var contextGuardTokens: Int = 0
    /// Models OllamaBar keeps loaded so requests skip the cold start.
    var keepWarmModels: [String] = []
    /// Prices for Ollama Cloud models, in dollars per million tokens.
    var cloudPrices: [ModelPrice] = []
    /// Price for cloud models with no entry in `cloudPrices`. Unset when both rates are 0.
    var defaultCloudPrice = ModelPrice(model: "")
    /// Refuse cloud-model requests once today's cloud spend reaches this many dollars. 0 = off.
    var cloudDailyBudgetDollars: Double = 0
    /// Look for a newer release on GitHub once a day.
    var checkForUpdates: Bool = true

    init() {}

    private enum CodingKeys: String, CodingKey {
        case proxyPort, targetURL, dailyBudgetTokens, budgetMode
        case costPer1kInputTokens, costPer1kOutputTokens
        case notifyOnBudget, showTokensInMenuBar, showEdgeGauges
        case agentRules, pausedSources, runawayAction
        case contextGuardTokens, keepWarmModels
        case cloudPrices, defaultCloudPrice, cloudDailyBudgetDollars
        case checkForUpdates
    }

    /// Tolerant decoding: settings files written by older versions lack the newer keys,
    /// and each missing key falls back to its default instead of failing the whole load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Settings()
        proxyPort             = try c.decodeIfPresent(Int.self,        forKey: .proxyPort)             ?? d.proxyPort
        targetURL             = try c.decodeIfPresent(String.self,     forKey: .targetURL)             ?? d.targetURL
        dailyBudgetTokens     = try c.decodeIfPresent(Int.self,        forKey: .dailyBudgetTokens)     ?? d.dailyBudgetTokens
        budgetMode            = try c.decodeIfPresent(BudgetMode.self, forKey: .budgetMode)            ?? d.budgetMode
        costPer1kInputTokens  = try c.decodeIfPresent(Double.self,     forKey: .costPer1kInputTokens)  ?? d.costPer1kInputTokens
        costPer1kOutputTokens = try c.decodeIfPresent(Double.self,     forKey: .costPer1kOutputTokens) ?? d.costPer1kOutputTokens
        notifyOnBudget        = try c.decodeIfPresent(Bool.self,       forKey: .notifyOnBudget)        ?? d.notifyOnBudget
        showTokensInMenuBar   = try c.decodeIfPresent(Bool.self,       forKey: .showTokensInMenuBar)   ?? d.showTokensInMenuBar
        showEdgeGauges        = try c.decodeIfPresent(Bool.self,       forKey: .showEdgeGauges)        ?? d.showEdgeGauges
        agentRules            = (try? c.decodeIfPresent([AgentRule].self, forKey: .agentRules)) ?? d.agentRules
        pausedSources         = (try? c.decodeIfPresent([String].self,  forKey: .pausedSources))  ?? d.pausedSources
        runawayAction         = (try? c.decodeIfPresent(RunawayAction.self, forKey: .runawayAction)) ?? d.runawayAction
        contextGuardTokens    = (try? c.decodeIfPresent(Int.self,      forKey: .contextGuardTokens)) ?? d.contextGuardTokens
        keepWarmModels        = (try? c.decodeIfPresent([String].self, forKey: .keepWarmModels))     ?? d.keepWarmModels
        cloudPrices           = (try? c.decodeIfPresent([ModelPrice].self, forKey: .cloudPrices))   ?? d.cloudPrices
        defaultCloudPrice     = (try? c.decodeIfPresent(ModelPrice.self, forKey: .defaultCloudPrice)) ?? d.defaultCloudPrice
        cloudDailyBudgetDollars = (try? c.decodeIfPresent(Double.self, forKey: .cloudDailyBudgetDollars)) ?? d.cloudDailyBudgetDollars
        checkForUpdates       = (try? c.decodeIfPresent(Bool.self,     forKey: .checkForUpdates))    ?? d.checkForUpdates
    }
}
