import XCTest
@testable import OllamaBar

final class CloudPricingTests: XCTestCase {

    func test_recognisesBothCloudSuffixes() {
        XCTAssertTrue(CloudModels.isCloud("gpt-oss:120b-cloud"))
        XCTAssertTrue(CloudModels.isCloud("qwen3.5:cloud"))
        XCTAssertTrue(CloudModels.isCloud("DeepSeek-V3.1:671B-CLOUD"))
        XCTAssertFalse(CloudModels.isCloud("llama3.2"))
        XCTAssertFalse(CloudModels.isCloud("cloudy-llama:7b"), "only a suffix counts")
    }

    func test_priceIsPerMillionTokens() {
        let price = ModelPrice(model: "m", inputPerMillion: 2, outputPerMillion: 8)
        XCTAssertEqual(price.cost(TokenPair(prompt: 500_000, eval: 250_000)), 3, accuracy: 0.0001)
    }

    func test_ownPriceWinsOverTheDefault() {
        let pricing = CloudPricing(
            prices: [ModelPrice(model: "gpt-oss:120b-cloud", inputPerMillion: 1, outputPerMillion: 1)],
            fallback: ModelPrice(model: "", inputPerMillion: 9, outputPerMillion: 9))
        XCTAssertEqual(pricing.price(for: "gpt-oss:120b-cloud")?.inputPerMillion, 1)
        XCTAssertEqual(pricing.price(for: "qwen3.5:cloud")?.inputPerMillion, 9)
    }

    func test_spendIgnoresLocalModelsAndListsUnpricedOnes() {
        let pricing = CloudPricing(prices: [ModelPrice(model: "a:cloud", inputPerMillion: 1, outputPerMillion: 2)],
                                   fallback: ModelPrice(model: ""))
        let spend = pricing.spend([
            "a:cloud": TokenPair(prompt: 1_000_000, eval: 1_000_000),
            "b-cloud": TokenPair(prompt: 10, eval: 10),
            "llama3.2": TokenPair(prompt: 9_999_999, eval: 9_999_999)
        ])
        XCTAssertEqual(spend.dollars, 3, accuracy: 0.0001)
        XCTAssertEqual(spend.unpriced, ["b-cloud"], "never priced silently at zero")
    }

    func test_cloudBudgetRefusesOnlyCloudModels() {
        let snapshot = BudgetSnapshot(dailyBudgetTokens: 0, todayTotalTokens: 0, budgetMode: .soft,
                                      cloudSpendToday: 5, cloudDailyBudgetDollars: 5)
        XCTAssertNotEqual(BudgetPolicy.decide(snapshot, method: "POST", path: "/api/chat", source: "a",
                                              model: "gpt-oss:120b-cloud"), .allow)
        XCTAssertEqual(BudgetPolicy.decide(snapshot, method: "POST", path: "/api/chat", source: "a",
                                           model: "llama3.2"), .allow, "local models keep working")
        let under = BudgetSnapshot(dailyBudgetTokens: 0, todayTotalTokens: 0, budgetMode: .soft,
                                   cloudSpendToday: 4.99, cloudDailyBudgetDollars: 5)
        XCTAssertEqual(BudgetPolicy.decide(under, method: "POST", path: "/api/chat", source: "a",
                                           model: "x:cloud"), .allow)
    }

    func test_settingsDecodeCloudDefaultsAndRoundTrip() throws {
        let legacy = try JSONDecoder().decode(Settings.self, from: Data(#"{"proxyPort":11435}"#.utf8))
        XCTAssertEqual(legacy.cloudPrices, [])
        XCTAssertFalse(legacy.defaultCloudPrice.isSet)
        XCTAssertEqual(legacy.cloudDailyBudgetDollars, 0)

        var settings = Settings()
        settings.cloudPrices = [ModelPrice(model: "a:cloud", inputPerMillion: 0.5, outputPerMillion: 2)]
        settings.defaultCloudPrice = ModelPrice(model: "", inputPerMillion: 1, outputPerMillion: 4)
        settings.cloudDailyBudgetDollars = 10
        XCTAssertEqual(try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings)), settings)
    }
}

@MainActor
final class CloudUsageStoreTests: XCTestCase {
    private func record(model: String, daysAgo: Int = 0, prompt: Int, eval: Int = 0) -> UsageRecord {
        let ts = Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date())!
        return UsageRecord(timestamp: ts, model: model, clientApp: "curl", endpoint: "/api/chat",
                           promptTokens: prompt, evalTokens: eval)
    }

    func test_splitsLocalAndCloudTokens() {
        let store = UsageStore(records: [
            record(model: "llama3.2", prompt: 100, eval: 10),
            record(model: "gpt-oss:120b-cloud", prompt: 50, eval: 5),
            record(model: "qwen3.5:cloud", prompt: 20)
        ])
        let today = store.rollup(in: .today)
        XCTAssertEqual(today.localTokens, TokenPair(prompt: 100, eval: 10))
        XCTAssertEqual(today.cloudTokens, TokenPair(prompt: 70, eval: 5))
    }

    func test_monthToDateExcludesEarlierMonths() {
        let store = UsageStore(records: [
            record(model: "a:cloud", prompt: 10),
            record(model: "a:cloud", daysAgo: 40, prompt: 1000)
        ])
        XCTAssertEqual(store.monthToDateRollup().cloudTokens.prompt, 10)
    }
}
