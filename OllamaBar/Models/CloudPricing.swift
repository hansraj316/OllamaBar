import Foundation

/// Ollama Cloud models run on ollama.com but are requested through the local daemon, so they
/// pass through the proxy like any other. Their names end in `:cloud` or `-cloud`
/// (`qwen3.5:cloud`, `gpt-oss:120b-cloud`), and since late 2026 they are billed per token.
enum CloudModels {
    static func isCloud(_ model: String) -> Bool {
        let name = model.lowercased().trimmingCharacters(in: .whitespaces)
        return name.hasSuffix(":cloud") || name.hasSuffix("-cloud")
    }
}

/// A per-token price, in dollars per million tokens, the way providers quote them.
struct ModelPrice: Codable, Equatable, Identifiable {
    var model: String
    var inputPerMillion: Double = 0
    var outputPerMillion: Double = 0

    var id: String { model }
    var isSet: Bool { inputPerMillion > 0 || outputPerMillion > 0 }

    func cost(_ tokens: TokenPair) -> Double {
        Double(tokens.prompt) / 1_000_000 * inputPerMillion + Double(tokens.eval) / 1_000_000 * outputPerMillion
    }
}

/// Prices cloud usage from the user's price list, falling back to a default price.
struct CloudPricing {
    var prices: [ModelPrice]
    /// Used for cloud models with no price of their own. Unset when both rates are 0.
    var fallback: ModelPrice

    func price(for model: String) -> ModelPrice? {
        let key = ModelName.normalize(model)
        if let own = prices.first(where: { ModelName.normalize($0.model) == key && $0.isSet }) { return own }
        return fallback.isSet ? fallback : nil
    }

    struct Spend: Equatable {
        var dollars: Double = 0
        /// Cloud models with usage but no price, so `dollars` leaves them out.
        var unpriced: [String] = []
    }

    /// Dollars for the cloud models in `byModel`; local models are ignored.
    func spend(_ byModel: [String: TokenPair]) -> Spend {
        var result = Spend()
        for (model, tokens) in byModel where CloudModels.isCloud(model) && tokens.total > 0 {
            if let price = price(for: model) {
                result.dollars += price.cost(tokens)
            } else {
                result.unpriced.append(model)
            }
        }
        result.unpriced.sort()
        return result
    }
}
