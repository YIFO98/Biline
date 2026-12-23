import Foundation

struct BatchResponse<Item> {
    let items: [Item]
    let inputTokens: Int
    let cachedInputTokens: Int
    let outputTokens: Int
    var recorded = false
    var reusedUSD = 0.0
    var rejectedUsage = BatchUsage()

    static func decode(_ data: Data, provider: TranslationProvider, chunk: Int,
                       parse: (String) throws -> [Item]) throws -> Self {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TranslationError.malformedJSON(chunkIndex: chunk, detail: "响应不是有效 JSON")
        }
        // Read usage first. A 2xx response may already have been billed even if the model
        // failed to deliver a valid set of IDs and the text cannot be applied.
        let usage = BatchUsage(json: json, provider: provider)
        let text: String?
        switch provider {
        case .openAI:
            let first = (json["choices"] as? [[String: Any]])?.first
            text = (first?["message"] as? [String: Any])?["content"] as? String
        case .gemini:
            let first = (json["candidates"] as? [[String: Any]])?.first
            let content = first?["content"] as? [String: Any]
            let parts = content?["parts"] as? [[String: Any]]
            text = parts?.filter { $0["thought"] as? Bool != true }.compactMap { $0["text"] as? String }.joined()
        }
        do {
            guard let text, !text.isEmpty else {
                throw TranslationError.malformedJSON(chunkIndex: chunk, detail: "响应中缺少译文")
            }
            return try Self(items: parse(text), inputTokens: usage.input, cachedInputTokens: usage.cached, outputTokens: usage.output)
        } catch let error as TranslationError {
            throw RejectedBatch(reason: error, usage: usage)
        }
    }
}

struct BatchUsage: Sendable {
    var input = 0
    var cached = 0
    var output = 0

    init() {}
    init(json: [String: Any], provider: TranslationProvider) {
        func count(_ value: Any?) -> Int { min(1_000_000_000, max(0, value as? Int ?? 0)) }
        if provider == .openAI {
            let u = json["usage"] as? [String: Any]
            input = count(u?["prompt_tokens"])
            cached = min(input, count((u?["prompt_tokens_details"] as? [String: Any])?["cached_tokens"]))
            output = count(u?["completion_tokens"])
        } else {
            let u = json["usageMetadata"] as? [String: Any]
            input = count(u?["promptTokenCount"])
            cached = min(input, count(u?["cachedContentTokenCount"]))
            output = count(u?["candidatesTokenCount"]) + count(u?["thoughtsTokenCount"])
        }
    }

    func cost(_ pricing: ModelPricing) -> Double {
        pricing.costUSD(inputTokens: input, cachedInputTokens: cached, outputTokens: output)
    }
}

private struct RejectedBatch: Error {
    let reason: TranslationError
    let usage: BatchUsage
}

/// A malformed batch gets one stricter retry, then at most two levels of splitting.
/// Keep successful children independently, even when their sibling returns 429.
struct BatchRecovery {
    let store: SQLiteStore
    let project: BilineProject
    let provider: TranslationProvider
    let modelId: String
    let budget: Double
    let bypass: Bool
    let editorial: Bool

    func run<Item: Codable>(
        hash: String, count: Int,
        send: (Range<Int>, Bool) async throws -> BatchResponse<Item>
    ) async throws -> BatchResponse<Item> {
        let pricing = ModelPricing.find(provider: provider, modelId: modelId)
        let minimum = editorial ? 6 : 4
        var rejected = BatchUsage()
        let cacheModel = editorial ? "editorial:\(modelId)" : modelId

        func part(_ range: Range<Int>, depth: Int) async throws -> BatchResponse<Item> {
            try Task.checkCancellation()
            let key = TranslationPipeline.sha256Hex("partial-v1|\(hash)|\(range.lowerBound)|\(range.upperBound)")
            let cached = bypass ? nil : store.lookupTranslationCache(hash: key)
            if let cached, let raw = cached.translations.first,
               let items = try? JSONDecoder().decode([Item].self, from: Data(raw.utf8)),
               items.count == range.count {
                return BatchResponse(items: items, inputTokens: 0, cachedInputTokens: 0, outputTokens: 0,
                                     recorded: true, reusedUSD: cached.savedCostHintUSD)
            }

            let canDivide = range.count >= minimum && depth < 2
            if !(canDivide && cached?.translations == []) {
                for strict in [false, true] {
                    try Task.checkCancellation()
                    try store.checkBudget(budget)
                    do {
                        var response = try await send(range, strict)
                        if depth > 0 {
                            let cost = pricing.costUSD(inputTokens: response.inputTokens,
                                                       cachedInputTokens: response.cachedInputTokens,
                                                       outputTokens: response.outputTokens)
                            let encoded = String(decoding: try JSONEncoder().encode(response.items), as: UTF8.self)
                            let usage = UsageRecord(
                                projectId: project.id, projectTitle: project.title,
                                provider: editorial ? "editorial:\(provider.rawValue)" : provider.rawValue,
                                modelId: modelId, inputTokens: response.inputTokens,
                                cachedInputTokens: response.cachedInputTokens, outputTokens: response.outputTokens,
                                costUSD: cost
                            )
                            try store.savePartialBatch(hash: key, provider: provider, modelId: cacheModel,
                                                       encoded: encoded, usage: usage)
                            response.recorded = true
                        }
                        return response
                    } catch let failure as RejectedBatch {
                        let u = failure.usage
                        if u.input > 0 || u.output > 0 {
                            try store.appendUsage(UsageRecord(
                                projectId: project.id, projectTitle: project.title,
                                provider: editorial ? "editorial:\(provider.rawValue)" : provider.rawValue,
                                modelId: modelId, inputTokens: u.input, cachedInputTokens: u.cached,
                                outputTokens: u.output, costUSD: u.cost(pricing)
                            ))
                            rejected.input += u.input
                            rejected.cached += u.cached
                            rejected.output += u.output
                        }
                        guard case .malformedJSON = failure.reason, !strict || canDivide else { throw failure.reason }
                    } catch let error as TranslationError {
                        guard case .malformedJSON = error, !strict || canDivide else { throw error }
                    }
                }
                // An empty value in the partial namespace marks a previously split parent.
                try store.saveTranslationCache(hash: key, provider: provider, modelId: cacheModel,
                                               translations: [], costUSD: 0)
            }
            let mid = range.lowerBound + range.count / 2
            let left = try await part(range.lowerBound..<mid, depth: depth + 1)
            let right = try await part(mid..<range.upperBound, depth: depth + 1)
            return BatchResponse(items: left.items + right.items,
                                 inputTokens: left.inputTokens + right.inputTokens,
                                 cachedInputTokens: left.cachedInputTokens + right.cachedInputTokens,
                                 outputTokens: left.outputTokens + right.outputTokens,
                                 recorded: true, reusedUSD: left.reusedUSD + right.reusedUSD)
        }
        var result = try await part(0..<count, depth: 0)
        result.rejectedUsage = rejected
        return result
    }
}
