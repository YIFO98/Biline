import Foundation

struct BatchResponse<Item> {
    let items: [Item]
    let inputTokens: Int
    let cachedInputTokens: Int
    let outputTokens: Int
    var usageSettleable: Bool = true
    var recorded = false
    var reusedUSD = 0.0
    var rejectedUsage = BatchUsage()
    var unsettledReservationId: UUID? = nil

    static func decode(_ data: Data, provider: TranslationProvider, chunk: Int,
                       parse: (String) throws -> [Item]) throws -> Self {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TranslationError.malformedJSON(chunkIndex: chunk, detail: "响应不是有效 JSON")
        }
        // Read usage first. A 2xx response may already have been billed even if the model
        // failed to deliver a valid set of IDs and the text cannot be applied.
        // Conversely, usable text without complete billable usage MUST stay pending (`unknown`).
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
            return try Self(
                items: parse(text),
                inputTokens: usage.input,
                cachedInputTokens: usage.cached,
                outputTokens: usage.output,
                usageSettleable: usage.isSettleable
            )
        } catch let error as TranslationError {
            throw RejectedBatch(reason: error, usage: usage)
        }
    }
}

struct BatchUsage: Sendable {
    var input = 0
    var cached = 0
    var output = 0
    var isPresent = false
    /// True ONLY when the provider returned complete, non-null, non-negative billable input AND output token counts.
    /// Partial payloads (e.g. `total_tokens` only, missing one side, or `null`) MUST remain pending reconciliation (`P0-C`).
    var isSettleable = false

    init() {}
    init(json: [String: Any], provider: TranslationProvider) {
        if provider == .openAI {
            if let u = json["usage"] as? [String: Any] {
                isPresent = (u["prompt_tokens"] != nil || u["completion_tokens"] != nil || u["total_tokens"] != nil)
                if let inTok = TaskLifecycleGuards.strictNonNegativeInt(u["prompt_tokens"]),
                   let outTok = TaskLifecycleGuards.strictNonNegativeInt(u["completion_tokens"]) {
                    var valid = true
                    if let rawTotal = u["total_tokens"], !(rawTotal is NSNull) {
                        if let tot = TaskLifecycleGuards.strictNonNegativeInt(rawTotal) {
                            if tot < inTok + outTok || (inTok + outTok == 0 && tot > 0) {
                                valid = false
                            }
                        } else {
                            valid = false
                        }
                    }
                    let details = u["prompt_tokens_details"] as? [String: Any]
                    var cachedTok = 0
                    if let rawCached = details?["cached_tokens"], !(rawCached is NSNull) {
                        if let c = TaskLifecycleGuards.strictNonNegativeInt(rawCached), c <= inTok {
                            cachedTok = c
                        } else {
                            valid = false
                        }
                    }
                    if valid {
                        input = inTok
                        cached = cachedTok
                        output = outTok
                        isSettleable = true
                    }
                }
            }
        } else {
            if let u = json["usageMetadata"] as? [String: Any] {
                isPresent = (u["promptTokenCount"] != nil || u["candidatesTokenCount"] != nil || u["totalTokenCount"] != nil)
                if let inTok = TaskLifecycleGuards.strictNonNegativeInt(u["promptTokenCount"]),
                   let candTok = TaskLifecycleGuards.strictNonNegativeInt(u["candidatesTokenCount"]) {
                    var valid = true
                    var thoughtTok = 0
                    if let rawThoughts = u["thoughtsTokenCount"], !(rawThoughts is NSNull) {
                        if let t = TaskLifecycleGuards.strictNonNegativeInt(rawThoughts) {
                            thoughtTok = t
                        } else {
                            valid = false
                        }
                    }
                    var cachedTok = 0
                    if let rawCached = u["cachedContentTokenCount"], !(rawCached is NSNull) {
                        if let c = TaskLifecycleGuards.strictNonNegativeInt(rawCached), c <= inTok {
                            cachedTok = c
                        } else {
                            valid = false
                        }
                    }
                    if let rawTotal = u["totalTokenCount"], !(rawTotal is NSNull) {
                        if let tot = TaskLifecycleGuards.strictNonNegativeInt(rawTotal) {
                            if tot < inTok + candTok + thoughtTok || (inTok + candTok + thoughtTok == 0 && tot > 0) {
                                valid = false
                            }
                        } else {
                            valid = false
                        }
                    }
                    if valid {
                        input = inTok
                        cached = cachedTok
                        output = candTok + thoughtTok
                        isSettleable = true
                    }
                }
            }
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
        hash: String,
        cues: [SubtitleCue],
        estimateCost: (Range<Int>, Bool) -> Double = { _, _ in 0 },
        beforeAttempt: ((Range<Int>) throws -> Void)? = nil,
        onUsageSettled: (@Sendable (Double) -> Void)? = nil,
        onPendingReceiptMarked: (@Sendable () -> Void)? = nil,
        send: (Range<Int>, Bool) async throws -> BatchResponse<Item>
    ) async throws -> BatchResponse<Item> {
        let pricing = ModelPricing.find(provider: provider, modelId: modelId)
        let minimum = editorial ? 6 : 4
        var rejected = BatchUsage()
        let cacheModel = editorial ? "editorial:\(modelId)" : modelId
        let providerLabel = editorial ? "editorial:\(provider.rawValue)" : provider.rawValue

        // Keep the range and all its evidence together. Separate optional arrays
        // previously allowed a mismatch to silently drop spans on a repair call.
        let count = cues.count
        func logicalScopeKey(for range: Range<Int>, partialKey: String) -> String {
            ReceiptScope(cues: cues[range]).batchKey(hash: hash, part: partialKey)
        }

        func part(_ range: Range<Int>, depth: Int) async throws -> BatchResponse<Item> {
            try Task.checkCancellation()
            let key = TranslationPipeline.sha256Hex("partial-v1|\(hash)|\(range.lowerBound)|\(range.upperBound)")
            let cached = bypass ? nil : store.lookupTranslationCache(hash: key)
            if let cached, let raw = cached.translations.first,
               let items = try? JSONDecoder().decode([Item].self, from: Data(raw.utf8)),
               items.count == range.count {
                return BatchResponse(items: items, inputTokens: 0, cachedInputTokens: 0, outputTokens: 0,
                                     usageSettleable: true, recorded: true, reusedUSD: cached.savedCostHintUSD)
            }

            let scopeKey = logicalScopeKey(for: range, partialKey: key)
            let canDivide = range.count >= minimum && depth < 2
            if !(canDivide && cached?.translations == []) {
                for strict in [false, true] {
                    try Task.checkCancellation()
                    // Re-verify live project revision & cue protection before EVERY attempt (initial, strict, bisect).
                    try beforeAttempt?(range)
                    let estUSD = max(0, estimateCost(range, strict))
                    let reservationId = try store.reserveBudget(
                        limitUSD: budget,
                        amountUSD: estUSD,
                        projectId: project.id,
                        provider: providerLabel,
                        modelId: modelId,
                        scopeKey: scopeKey
                    )
                    do {
                        var response = try await send(range, strict)
                        if depth > 0 {
                            let encoded = String(decoding: try JSONEncoder().encode(response.items), as: UTF8.self)
                            if response.usageSettleable {
                                let cost = pricing.costUSD(inputTokens: response.inputTokens,
                                                           cachedInputTokens: response.cachedInputTokens,
                                                           outputTokens: response.outputTokens)
                                let usage = UsageRecord(
                                    projectId: project.id, projectTitle: project.title,
                                    provider: providerLabel,
                                    modelId: modelId, inputTokens: response.inputTokens,
                                    cachedInputTokens: response.cachedInputTokens, outputTokens: response.outputTokens,
                                    costUSD: cost
                                )
                                try store.savePartialBatch(hash: key, provider: provider, modelId: cacheModel,
                                                           encoded: encoded, usage: usage, reservationId: reservationId)
                                onUsageSettled?(cost)
                            } else {
                                try store.savePartialBatch(
                                    hash: key, provider: provider, modelId: cacheModel,
                                    encoded: encoded, usage: nil, reservationId: reservationId,
                                    markReservationUnknownDetail: "HTTP 200 分块有效回复缺少完整 token 用量，已保留占用待核销"
                                )
                                onPendingReceiptMarked?()
                            }
                            response.recorded = true
                        } else {
                            response.unsettledReservationId = reservationId
                        }
                        return response
                    } catch let failure as RejectedBatch {
                        let u = failure.usage
                        guard u.isSettleable else {
                            store.markBudgetReservationUnknown(
                                reservationId,
                                detail: "HTTP 200 异常回复缺少完整可核算 token 用量回执：\(failure.reason.localizedDescription)"
                            )
                            onPendingReceiptMarked?()
                            throw failure.reason
                        }
                        if u.input > 0 || u.output > 0 {
                            let settledRejectedCost = u.cost(pricing)
                            let rec = UsageRecord(
                                projectId: project.id, projectTitle: project.title,
                                provider: providerLabel,
                                modelId: modelId, inputTokens: u.input, cachedInputTokens: u.cached,
                                outputTokens: u.output, costUSD: settledRejectedCost
                            )
                            try store.settleBudgetReservation(reservationId, usage: rec)
                            onUsageSettled?(settledRejectedCost)
                            rejected.input += u.input
                            rejected.cached += u.cached
                            rejected.output += u.output
                        } else {
                            store.releaseBudgetReservation(reservationId)
                        }
                        guard case .malformedJSON = failure.reason, !strict || canDivide else { throw failure.reason }
                    } catch let error as TranslationError {
                        store.settleOrFlagReservationOnError(reservationId, error: error)
                        if reservationId != nil && !SQLiteStore.isDefinitelyUnchargedError(error) {
                            onPendingReceiptMarked?()
                        }
                        throw error
                    } catch {
                        store.settleOrFlagReservationOnError(reservationId, error: error)
                        if reservationId != nil && !SQLiteStore.isDefinitelyUnchargedError(error) {
                            onPendingReceiptMarked?()
                        }
                        throw error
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
                                 usageSettleable: left.usageSettleable && right.usageSettleable,
                                 recorded: true, reusedUSD: left.reusedUSD + right.reusedUSD)
        }
        var result = try await part(0..<count, depth: 0)
        result.rejectedUsage = rejected
        return result
    }
}
