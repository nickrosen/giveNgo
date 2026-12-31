import Foundation

/// Billable tokens OpenAI reports for one call.
struct TokenUsage: Equatable {
    /// All input, including the cached and cache-write tokens below.
    var input = 0
    var cached = 0
    var cacheWrite = 0
    /// Includes reasoning.
    var output = 0
    /// The tier that served the call; nil when the response doesn't say.
    var tier: String?

    init(input: Int, cached: Int = 0, cacheWrite: Int = 0, output: Int = 0, tier: String? = nil) {
        self.input = input; self.cached = cached; self.cacheWrite = cacheWrite; self.output = output; self.tier = tier
    }

    /// From a Responses or Decisions response object; nil when it carries no usage.
    init?(response: [String: Any]?) {
        guard let usage = response?["usage"] as? [String: Any], let input = usage["input_tokens"] as? Int else { return nil }
        let details = usage["input_tokens_details"] as? [String: Any]
        self.init(input: input, cached: details?["cached_tokens"] as? Int ?? 0, cacheWrite: details?["cache_write_tokens"] as? Int ?? 0,
                  output: usage["output_tokens"] as? Int ?? 0, tier: response?["service_tier"] as? String)
    }
}

/// OpenAI's published prices, checked 2026-12-30: https://developers.openai.com/api/docs/pricing
/// Amounts are in billionths of a dollar, so $1 per million tokens is 1,000 per token and sums stay exact.
struct APIPrice {
    let input: Int
    let cached: Int
    /// The default 30-minute cache lifetime, the only one giveNgo uses.
    let cacheWrite: Int
    let output: Int

    private static let models: [String: APIPrice] = [
        "gpt-6-luna": APIPrice(input: 100, cached: 10, cacheWrite: 125, output: 500),
        "gpt-6.1-terra": APIPrice(input: 1_000, cached: 50, cacheWrite: 1_250, output: 5_000),
        "gpt-6-sol": APIPrice(input: 2_000, cached: 200, cacheWrite: 2_500, output: 10_000),
        "gpt-6.1-sol": APIPrice(input: 2_000, cached: 100, cacheWrite: 2_500, output: 10_000),
        "gpt-6.2-sol": APIPrice(input: 2_000, cached: 100, cacheWrite: 2_500, output: 10_000),
        "gpt-6-astra": APIPrice(input: 10_000, cached: 1_000, cacheWrite: 12_500, output: 50_000),
        "gpt-6.2-astra": APIPrice(input: 8_000, cached: 400, cacheWrite: 10_000, output: 40_000),
        "gpt-6.3-astra": APIPrice(input: 8_000, cached: 400, cacheWrite: 10_000, output: 40_000),
    ]
    private static let longContext = 272_000

    /// What a call cost, or nil when the model or tier has no known price. Decisions doesn't bill output.
    static func cost(of usage: TokenUsage, model: String, billsOutput: Bool = true) -> Int? {
        let base = model.replacingOccurrences(of: #"-\d{4}-\d{2}-\d{2}$"#, with: "", options: .regularExpression)
        guard let price = models[base] else { return nil }
        // In halves, since flex is half price.
        let tierHalves: Int
        switch usage.tier {
        case nil, "default", "standard", "auto": tierHalves = 2
        case "priority", "fast": tierHalves = 4
        case "flex": tierHalves = 1
        default: return nil
        }
        let plain = max(0, usage.input - usage.cached - usage.cacheWrite)
        var input = plain * price.input + usage.cached * price.cached + usage.cacheWrite * price.cacheWrite
        var output = billsOutput ? usage.output * price.output : 0
        // Past the threshold the whole request costs more: twice for input, half again for output.
        if usage.input > longContext { input *= 2; output = output * 3 / 2 }
        return (input + output) * tierHalves / 2
    }
}

/// What a request has cost so far, read from a message's stored metrics.
struct RequestCost: Equatable {
    let llm: Int
    let decisions: Int
    /// Calls that may have been billed without reporting what they used, e.g. stopped partway.
    let unknownCalls: Int
    var total: Int { llm + decisions }

    /// Nil for requests from before costs were recorded.
    init?(metrics: [String: Int]?) {
        guard let llm = metrics?["llm_cost_nanousd"], let decisions = metrics?["decisions_cost_nanousd"] else { return nil }
        self.llm = llm
        self.decisions = decisions
        unknownCalls = metrics?["unknown_cost_calls"] ?? 0
    }

    /// `finished` is false while the request runs, when a call in progress simply hasn't reported yet.
    func line(finished: Bool) -> String {
        var line = "\(Self.dollars(total)) total · \(Self.dollars(llm)) LLM · \(Self.dollars(decisions)) Decisions API"
        if finished, unknownCalls > 0 { line += " · plus \(unknownCalls) call\(unknownCalls == 1 ? "" : "s") of unknown cost" }
        return line
    }

    /// Five decimals, because one Decisions call costs a few thousandths of a cent.
    static func dollars(_ nano: Int) -> String {
        if nano > 0, nano < 5_000 { return "<$0.00001" }
        return nano == 0 ? "$0" : String(format: "$%.5f", Double(nano) / 1_000_000_000)
    }
}
