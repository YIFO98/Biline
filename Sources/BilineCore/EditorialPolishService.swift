import Foundation
import CryptoKit

// MARK: - Editorial Polish & Cross-Cue Narrative Flow Engine (Locked Timestamps!)

public struct EditorialPolishItem: Codable, Hashable, Sendable {
    public var zh: String
    public var src: String?
    public var changed: Bool
    public var note: String

    public init(zh: String, src: String? = nil, changed: Bool = false, note: String = "") {
        self.zh = zh
        self.src = src
        self.changed = changed
        self.note = note
    }
}

public struct EditorialPolishProgressUpdate: Sendable {
    public var completedChunks: Int
    public var totalChunks: Int
    public var completedCues: Int
    public var totalCues: Int
    public var modifiedCuesCount: Int
    public var currentRangeLabel: String
    public var latestCueId: UUID?
    public var updatedCues: [SubtitleCue]?
    /// The revision committed with this chunk. A starting notification owns no revision.
    public var committedRevision: Double? = nil
    public var actualCostUSD: Double
    public var savedByCacheUSD: Double
    public var isStartingChunk: Bool
    public var message: String
}

public struct EditorialPolishSummary: Sendable {
    public var cueRevision: Double? = nil
    public var totalReviewedCues: Int
    public var modifiedCuesCount: Int
    public var sourceFixedCount: Int
    public var cacheHitChunks: Int
    public var apiCalledChunks: Int
    public var actualCostUSD: Double
    public var savedByCacheUSD: Double
    public var stoppedByBudgetGuard: Bool = false
    public var budgetWarningMessage: String? = nil
}

public final class EditorialPolishPipeline: @unchecked Sendable {
    private let store: SQLiteStore
    private let keyStore: APIKeyStore
    private let transport: HTTPTransport

    public init(
        store: SQLiteStore,
        keyStore: APIKeyStore = KeychainAPIKeyStore.shared,
        transport: HTTPTransport = URLSessionHTTPTransport()
    ) {
        self.store = store
        self.keyStore = keyStore
        self.transport = transport
    }

    public static func maxOutputTokenCap(provider: TranslationProvider, expectedCount: Int) -> Int {
        let safeN = max(1, expectedCount)
        switch provider {
        case .openAI:
            return min(4_096, max(160, safeN * 110))
        case .gemini:
            return min(8_192, max(240, safeN * 160))
        }
    }

    public func estimateCost(
        cues: [SubtitleCue],
        indicesToPolish: [Int]?,
        videoSummary: String,
        glossary: [GlossaryEntry],
        provider: TranslationProvider,
        modelId: String,
        style: EditorialPolishStyle,
        fixObviousASRTypos: Bool,
        targetLanguage: String = "zh-Hans",
        maxZhChars: Int,
        maxSourceChars: Int = 46,
        windowSize: Int = 32,
        forceBypassCache: Bool = false
    ) -> CostEstimate {
        let targetIndices = SubtitleBatch.checkedIndices(indicesToPolish, cues: cues).filter {
            !cues[$0].isProtectedFromAutomatedOverwrite
        }
        let chunks = makeIndexChunks(targetIndices, size: max(12, windowSize))
        let pricing = ModelPricing.find(provider: provider, modelId: modelId)
        let effectiveTargetLanguage = style == .chineseTypoFix ? "zh-Hans" : targetLanguage

        var simulatedWorking = cues
        var cachedChunks = 0
        var cachedCues = 0
        var estInput = 0
        var estOutput = 0
        var savedUSD = 0.0
        var inputKeys = ["editorial", style.rawValue, String(fixObviousASRTypos), effectiveTargetLanguage, String(forceBypassCache)]
        var quotedPaidIds: [UUID] = []
        var quotedCachedIds: [UUID] = []

        for chunk in chunks {
            let hash = makeChunkHash(
                cues: simulatedWorking,
                chunkIndices: chunk,
                provider: provider,
                modelId: modelId,
                style: style,
                fixObviousASRTypos: fixObviousASRTypos,
                targetLanguage: effectiveTargetLanguage,
                maxZhChars: maxZhChars,
                glossary: glossary,
                summary: videoSummary
            )
            let (prevCtx, nextCtx) = slidingContext(cues: simulatedWorking, chunkIndices: chunk)
            let chunkCues = chunk.map { simulatedWorking[$0] }
            let prompt = buildEditorialPrompt(
                cues: chunkCues,
                allTimelineCues: simulatedWorking,
                originalIndices: chunk,
                prevContext: prevCtx,
                nextContext: nextCtx,
                summary: videoSummary,
                glossary: glossary,
                style: style,
                fixObviousASRTypos: fixObviousASRTypos,
                targetLanguageCode: effectiveTargetLanguage,
                maxZhChars: maxZhChars,
                maxSourceChars: maxSourceChars,
                strictRepairReminder: false
            )
            inputKeys.append(TaskLifecycleGuards.textFingerprint([prompt.system, prompt.user]))
            let inTok = TranslationPipeline.estimatePromptTokenCount(prompt.system)
                + TranslationPipeline.estimatePromptTokenCount(prompt.user) + 90
            let outTok = Self.maxOutputTokenCap(provider: provider, expectedCount: chunk.count)
            let chunkCost = pricing.costUSD(inputTokens: inTok, cachedInputTokens: 0, outputTokens: outTok)

            if !forceBypassCache,
               let cached = store.lookupTranslationCache(hash: hash),
               cached.translations.count == chunk.count,
               let decodedItems = decodeCachedItems(cached.translations) {
                // Simulate cache application onto `simulatedWorking` so downstream chunks compute the exact post-Chunk-k
                // sliding context hash that `polishCues` will compute at runtime (`P0-D` zero-quote accuracy)!
                _ = applyEditorialItems(
                    decodedItems,
                    to: &simulatedWorking,
                    indices: chunk,
                    fixSourceAllowed: fixObviousASRTypos,
                    isChineseTypoFix: style == .chineseTypoFix,
                    maxZhChars: maxZhChars,
                    engineTag: "editorial:\(provider.rawValue):\(modelId)"
                )
                cachedChunks += 1
                cachedCues += chunk.count
                quotedCachedIds.append(contentsOf: chunk.map { cues[$0].id })
                savedUSD += max(cached.savedCostHintUSD, chunkCost)
            } else {
                estInput += inTok
                estOutput += outTok
                quotedPaidIds.append(contentsOf: chunk.map { cues[$0].id })
            }
        }

        let totalEstUSD = pricing.costUSD(inputTokens: estInput, cachedInputTokens: 0, outputTokens: estOutput)
        return CostEstimate(
            provider: provider,
            modelId: modelId,
            totalCues: targetIndices.count,
            cachedCues: cachedCues,
            cuesToTranslate: targetIndices.count - cachedCues,
            totalChunks: chunks.count,
            cachedChunks: cachedChunks,
            estimatedInputTokens: estInput,
            estimatedOutputTokens: estOutput,
            estimatedCostUSD: totalEstUSD,
            savedByCacheUSD: savedUSD,
            targetCueIds: targetIndices.map { cues[$0].id },
            approvedChunkSize: max(12, windowSize),
            quotedPaidCueIds: quotedPaidIds,
            quotedCachedCueIds: quotedCachedIds,
            requestFingerprint: TaskLifecycleGuards.textFingerprint(inputKeys)
        )
    }

    /// Runs paragraph-level editorial polish & natural cross-cue flow reordering while keeping every cue's startMs/endMs 100% locked!
    public func polishCues(
        project: BilineProject,
        cues: [SubtitleCue],
        indicesToPolish: [Int]? = nil,
        glossary: [GlossaryEntry],
        provider: TranslationProvider,
        modelId: String,
        style: EditorialPolishStyle,
        fixObviousASRTypos: Bool,
        settings: AppSettings,
        windowSize: Int = 32,
        forceBypassCache: Bool = false,
        allowPaidNetworkCalls: Bool = true,
        authorizedPaidCueIds: Set<UUID>? = nil,
        batchProofreadScope: String? = nil,
        verifyAttemptCost: (@Sendable (_ chunkIndex: Int, _ expectedRevision: Double?, _ costUSD: Double) async throws -> Void)? = nil,
        expectedCueRevision: Double? = nil,
        onUsageSettled: (@Sendable (Double) -> Void)? = nil,
        onPendingReceiptMarked: (@Sendable () -> Void)? = nil,
        onProgress: (@Sendable (EditorialPolishProgressUpdate) -> Void)? = nil
    ) async throws -> ([SubtitleCue], EditorialPolishSummary) {
        let targetIndices = SubtitleBatch.checkedIndices(indicesToPolish, cues: cues).filter {
            !cues[$0].isProtectedFromAutomatedOverwrite
        }
        guard !targetIndices.isEmpty else {
            return (cues, EditorialPolishSummary(
                totalReviewedCues: 0,
                modifiedCuesCount: 0,
                sourceFixedCount: 0,
                cacheHitChunks: 0,
                apiCalledChunks: 0,
                actualCostUSD: 0,
                savedByCacheUSD: 0
            ))
        }

        let chunks = makeIndexChunks(targetIndices, size: max(12, windowSize))
        let pricing = ModelPricing.find(provider: provider, modelId: modelId)
        let maxZh = project.customStyle.maxChineseCharsPerLine
        let maxSrc = project.customStyle.maxSourceCharsPerLine
        let targetLangCode = project.targetLanguage
        let effectiveTargetLanguage = style == .chineseTypoFix ? "zh-Hans" : targetLangCode
        let effectiveCharLimit = TranslationTargetLanguage.isCJKCompact(forCode: effectiveTargetLanguage) ? maxZh : maxSrc
        var working = cues

        func markProofread(_ indices: [Int]) {
            guard style == .chineseTypoFix, let scope = batchProofreadScope else { return }
            for index in indices {
                let mark = TaskLifecycleGuards.proofreadStamp(scope: scope, cue: working[index])
                working[index].batchProofreadStamp = mark
            }
        }

        var cacheHits = 0
        var apiCalls = 0
        var totalCost = 0.0
        var totalSaved = 0.0
        var completedCues = 0
        var modifiedTotal = 0
        var sourceFixedTotal = 0
        let totalCuesCount = targetIndices.count

        let summaryText = project.videoSummary.isEmpty ? project.title : project.videoSummary
        var revision = expectedCueRevision ?? store.cueRevision(for: project.id)
        var stoppedByBudget = false
        var budgetWarning: String? = nil

        for (chunkPos, chunkIndices) in chunks.enumerated() {
            try Task.checkCancellation()
            let firstNum = (chunkIndices.first.map { working[$0].index }) ?? (chunkPos * windowSize + 1)
            let lastNum = (chunkIndices.last.map { working[$0].index }) ?? firstNum
            let rangeLabel = "#\(firstNum)–#\(lastNum)"
            let latestCueId = chunkIndices.last.map { working[$0].id }

            let hash = makeChunkHash(
                cues: working,
                chunkIndices: chunkIndices,
                provider: provider,
                modelId: modelId,
                style: style,
                fixObviousASRTypos: fixObviousASRTypos,
                targetLanguage: effectiveTargetLanguage,
                maxZhChars: effectiveCharLimit,
                glossary: glossary,
                summary: summaryText
            )

            // 1. Check cache first ($0 reuse!)
            if !forceBypassCache,
               let cached = store.lookupTranslationCache(hash: hash),
               cached.translations.count == chunkIndices.count,
               let decodedItems = decodeCachedItems(cached.translations) {
                let stats = applyEditorialItems(
                    decodedItems,
                    to: &working,
                    indices: chunkIndices,
                    fixSourceAllowed: fixObviousASRTypos,
                    isChineseTypoFix: style == .chineseTypoFix,
                    maxZhChars: effectiveCharLimit,
                    engineTag: "editorial:\(provider.rawValue):\(modelId)"
                )
                modifiedTotal += stats.modified
                sourceFixedTotal += stats.sourceFixed
                cacheHits += 1
                completedCues += chunkIndices.count
                let estSaved = max(cached.savedCostHintUSD, pricing.costUSD(inputTokens: 900, cachedInputTokens: 0, outputTokens: 700))
                totalSaved += estSaved
                markProofread(chunkIndices)
                let cachedIds = chunkIndices.map { working[$0].id }
                revision = try store.saveCuesAdvancingCheckpoint(
                    working,
                    for: project.id,
                    expectedRevision: revision,
                    completedCueIds: cachedIds
                )
                onProgress?(EditorialPolishProgressUpdate(
                    completedChunks: chunkPos + 1,
                    totalChunks: chunks.count,
                    completedCues: completedCues,
                    totalCues: totalCuesCount,
                    modifiedCuesCount: modifiedTotal,
                    currentRangeLabel: rangeLabel,
                    latestCueId: latestCueId,
                    updatedCues: working,
                    committedRevision: revision,
                    actualCostUSD: totalCost,
                    savedByCacheUSD: totalSaved,
                    isStartingChunk: false,
                    message: "第 \(chunkPos + 1)/\(chunks.count) 段（\(rangeLabel)）命中审校缓存（$0）· 已优化 \(modifiedTotal) 句"
                ))
                continue
            }

            if !allowPaidNetworkCalls {
                throw TranslationError.cacheInvalidatedRequiresApproval(chunkIndex: chunkPos)
            }
            let chunkCues = chunkIndices.map { working[$0] }
            let chunkCueIds = chunkCues.map(\.id)
            if let authorizedPaidCueIds, !chunkCueIds.allSatisfy({ authorizedPaidCueIds.contains($0) }) {
                throw TranslationError.cacheInvalidatedRequiresApproval(chunkIndex: chunkPos)
            }

            guard let key = keyStore.loadKey(for: provider), !key.isEmpty else {
                throw TranslationError.missingAPIKey(provider)
            }

            let expectedRevForAttempt = revision
            let attemptStore = store
            let attemptProjectId = project.id
            try TaskLifecycleGuards.verifyTargetCuesStillWritable(
                in: attemptStore,
                projectId: attemptProjectId,
                expectedRevision: expectedRevForAttempt,
                cueIds: chunkCueIds,
                alternateOnly: false
            )

            let (prevCtx, nextCtx) = slidingContext(cues: working, chunkIndices: chunkIndices)

            func estimateSubRangeCost(_ range: Range<Int>, _ strict: Bool) -> Double {
                let includeContext = !strict && range.count == chunkCues.count
                let subOrigIndices = Array(chunkIndices[range])
                let prompt = self.buildEditorialPrompt(
                    cues: Array(chunkCues[range]),
                    allTimelineCues: working,
                    originalIndices: subOrigIndices,
                    prevContext: includeContext ? prevCtx : [],
                    nextContext: includeContext ? nextCtx : [],
                    summary: summaryText,
                    glossary: glossary,
                    style: style,
                    fixObviousASRTypos: fixObviousASRTypos,
                    targetLanguageCode: effectiveTargetLanguage,
                    maxZhChars: maxZh,
                    maxSourceChars: maxSrc,
                    strictRepairReminder: strict
                )
                let fullInTok = TranslationPipeline.estimatePromptTokenCount(prompt.system)
                    + TranslationPipeline.estimatePromptTokenCount(prompt.user) + 90
                let fullOutTok = Self.maxOutputTokenCap(provider: provider, expectedCount: range.count)
                return pricing.costUSD(inputTokens: fullInTok, cachedInputTokens: 0, outputTokens: fullOutTok)
            }

            // Monthly budget guardrail: evaluate against the live effective limit in SQLite so lowering the monthly
            // cap from another window stops all subsequent windows & strict repairs immediately (`R5 #08`).
            let estChunkCost = estimateSubRangeCost(0..<chunkCues.count, false)
            let liveEffectiveLimit = store.effectiveMonthlyBudgetLimit(callerLimit: settings.monthlyBudgetLimitUSD)
            if liveEffectiveLimit > 0 {
                let committed = (try store.monthSpendUSD()) + (try store.heldBudgetUSD())
                if committed >= liveEffectiveLimit {
                    throw TranslationError.budgetExceeded(currentUSD: committed, limitUSD: liveEffectiveLimit)
                }
                if committed + estChunkCost > liveEffectiveLimit + 1e-9 {
                    stoppedByBudget = true
                    budgetWarning = TranslationError.budgetExceeded(
                        currentUSD: committed,
                        limitUSD: liveEffectiveLimit
                    ).errorDescription
                    break
                }
            }

            onProgress?(EditorialPolishProgressUpdate(
                completedChunks: chunkPos,
                totalChunks: chunks.count,
                completedCues: completedCues,
                totalCues: totalCuesCount,
                modifiedCuesCount: modifiedTotal,
                currentRangeLabel: rangeLabel,
                latestCueId: chunkIndices.first.map { working[$0].id },
                updatedCues: nil,
                actualCostUSD: totalCost,
                savedByCacheUSD: totalSaved,
                isStartingChunk: true,
                message: "正在通读并智能顺排第 \(chunkPos + 1)/\(chunks.count) 段（\(rangeLabel) · 锁时间轴）…"
            ))

            let recovery = BatchRecovery(store: store, project: project, provider: provider, modelId: modelId,
                                         budget: liveEffectiveLimit, bypass: forceBypassCache, editorial: true)
            let callRes = try await recovery.run(
                hash: hash,
                cues: chunkCues,
                estimateCost: estimateSubRangeCost,
                beforeAttempt: { range in
                    let subIds = Array(chunkCueIds[range])
                    try TaskLifecycleGuards.verifyTargetCuesStillWritable(
                        in: attemptStore,
                        projectId: attemptProjectId,
                        expectedRevision: expectedRevForAttempt,
                        cueIds: subIds,
                        alternateOnly: false
                    )
                },
                onUsageSettled: onUsageSettled,
                onPendingReceiptMarked: onPendingReceiptMarked
            ) { range, strict in
                // Every actual attempt, including repairs and bisected children, uses the same
                // prompt bound as the SQLite hold. Rejection releases that hold before any I/O.
                try await verifyAttemptCost?(chunkPos, expectedRevForAttempt, estimateSubRangeCost(range, strict))
                let includeContext = !strict && range.count == chunkCues.count
                let subOrigIndices = Array(chunkIndices[range])
                let subCues = Array(chunkCues[range])
                let prompt = self.buildEditorialPrompt(
                    cues: subCues,
                    allTimelineCues: working,
                    originalIndices: subOrigIndices,
                    prevContext: includeContext ? prevCtx : [],
                    nextContext: includeContext ? nextCtx : [], summary: summaryText, glossary: glossary,
                    style: style, fixObviousASRTypos: fixObviousASRTypos,
                    targetLanguageCode: effectiveTargetLanguage,
                    maxZhChars: maxZh, maxSourceChars: maxSrc,
                    strictRepairReminder: strict
                )
                return try await self.callProviderWithBackoff(
                    provider: provider, modelId: modelId, apiKey: key, baseURL: settings.openAIBaseURL,
                    prompt: prompt, subCues: subCues, expectedCount: range.count, chunkIndex: chunkPos, totalChunks: chunks.count
                )
            }
            totalSaved += callRes.reusedUSD

            let stats = applyEditorialItems(
                callRes.items,
                to: &working,
                indices: chunkIndices,
                fixSourceAllowed: fixObviousASRTypos,
                isChineseTypoFix: style == .chineseTypoFix,
                maxZhChars: effectiveCharLimit,
                engineTag: "editorial:\(provider.rawValue):\(modelId)"
            )
            modifiedTotal += stats.modified
            sourceFixedTotal += stats.sourceFixed

            let callCost = callRes.usageSettleable
                ? pricing.costUSD(
                    inputTokens: callRes.inputTokens,
                    cachedInputTokens: callRes.cachedInputTokens,
                    outputTokens: callRes.outputTokens
                )
                : 0.0
            if callRes.usageSettleable { markProofread(chunkIndices) }
            let encodedCache = encodeCachedItems(callRes.items)
            totalCost += callCost + callRes.rejectedUsage.cost(pricing)
            apiCalls += 1
            completedCues += chunkIndices.count

            let usage: UsageRecord? = (callRes.recorded || !callRes.usageSettleable) ? nil : UsageRecord(
                projectId: project.id,
                projectTitle: project.title,
                provider: "editorial:\(provider.rawValue)",
                modelId: modelId,
                inputTokens: callRes.inputTokens,
                cachedInputTokens: callRes.cachedInputTokens,
                outputTokens: callRes.outputTokens,
                costUSD: callCost,
                savedUSD: 0
            )
            let unknownDetail: String? = (!callRes.recorded && !callRes.usageSettleable)
                ? "HTTP 200 有效审校回复缺少完整可核算的 token 用量回执，已保留费用占用待人工核销"
                : nil
            do {
                revision = try store.saveTranslationCheckpoint(
                    hash: hash, provider: provider, modelId: "editorial:\(modelId)", translations: encodedCache,
                    costUSD: callCost + callRes.reusedUSD, cues: working, projectId: project.id, revision: revision,
                    usage: usage,
                    reservationId: callRes.unsettledReservationId,
                    markReservationUnknownDetail: unknownDetail,
                    completedCueIds: chunkCueIds
                )
                if let usage { onUsageSettled?(usage.costUSD) }
                else if unknownDetail != nil { onPendingReceiptMarked?() }
            } catch let writeErr as SQLiteStore.ProjectWriteError {
                if let usage { onUsageSettled?(usage.costUSD) }
                else if unknownDetail != nil { onPendingReceiptMarked?() }
                throw writeErr
            }

            onProgress?(EditorialPolishProgressUpdate(
                completedChunks: chunkPos + 1,
                totalChunks: chunks.count,
                completedCues: completedCues,
                totalCues: totalCuesCount,
                modifiedCuesCount: modifiedTotal,
                currentRangeLabel: rangeLabel,
                latestCueId: latestCueId,
                updatedCues: working,
                committedRevision: revision,
                actualCostUSD: totalCost,
                savedByCacheUSD: totalSaved,
                isStartingChunk: false,
                message: String(format: "第 %d/%d 段（%@）已审校落盘 · 累计优化 %d 句 · 实花 $%.4f", chunkPos + 1, chunks.count, rangeLabel, modifiedTotal, totalCost)
            ))
        }

        return (working, EditorialPolishSummary(
            cueRevision: revision,
            totalReviewedCues: completedCues,
            modifiedCuesCount: modifiedTotal,
            sourceFixedCount: sourceFixedTotal,
            cacheHitChunks: cacheHits,
            apiCalledChunks: apiCalls,
            actualCostUSD: totalCost,
            savedByCacheUSD: totalSaved,
            stoppedByBudgetGuard: stoppedByBudget,
            budgetWarningMessage: budgetWarning
        ))
    }

    // MARK: Self-Healing Retry + Bisect Recovery (Never Stalls Mid-File!)

    private typealias EditorialCallResult = BatchResponse<EditorialPolishItem>

    private func callProviderWithBackoff(
        provider: TranslationProvider,
        modelId: String,
        apiKey: String,
        baseURL: String,
        prompt: (system: String, user: String),
        subCues: [SubtitleCue],
        expectedCount: Int,
        chunkIndex: Int,
        totalChunks: Int
    ) async throws -> EditorialCallResult {
        switch provider {
        case .openAI:
            return try await callOpenAI(
                modelId: modelId,
                apiKey: apiKey,
                baseURL: baseURL,
                prompt: prompt,
                subCues: subCues,
                expectedCount: expectedCount,
                chunkIndex: chunkIndex,
                totalChunks: totalChunks
            )
        case .gemini:
            return try await callGemini(
                modelId: modelId,
                apiKey: apiKey,
                prompt: prompt,
                subCues: subCues,
                expectedCount: expectedCount,
                chunkIndex: chunkIndex,
                totalChunks: totalChunks
            )
        }
    }

    private func callOpenAI(
        modelId: String,
        apiKey: String,
        baseURL: String,
        prompt: (system: String, user: String),
        subCues: [SubtitleCue],
        expectedCount: Int,
        chunkIndex: Int,
        totalChunks: Int
    ) async throws -> EditorialCallResult {
        let cleanBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(cleanBase)/chat/completions") else {
            throw TranslationError.httpFailure(statusCode: 0, chunkIndex: chunkIndex, detail: "无效的 OpenAI Base URL")
        }

        let maxCompletionTokens = Self.maxOutputTokenCap(provider: .openAI, expectedCount: expectedCount)
        let bodyObj: [String: Any] = [
            "model": modelId,
            "max_completion_tokens": maxCompletionTokens,
            "messages": [
                ["role": "system", "content": prompt.system],
                ["role": "user", "content": prompt.user],
            ],
            "response_format": [
                "type": "json_schema",
                "json_schema": [
                    "name": "subtitle_editorial_polish",
                    "strict": true,
                    "schema": [
                        "type": "object",
                        "properties": [
                            "items": [
                                "type": "array",
                                "items": [
                                    "type": "object",
                                    "properties": [
                                        "id": ["type": "integer"],
                                        "zh": ["type": "string"],
                                        "src": ["type": "string"],
                                        "changed": ["type": "boolean"],
                                        "note": ["type": "string"],
                                    ],
                                    "required": ["id", "zh", "src", "changed", "note"],
                                    "additionalProperties": false,
                                ],
                            ],
                        ],
                        "required": ["items"],
                        "additionalProperties": false,
                    ],
                ],
            ],
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)

        let resp = try await transport.send(req)
        if resp.statusCode == 429 {
            throw TranslationError.rateLimited(
                chunkIndex: chunkIndex,
                totalChunks: totalChunks,
                detail: TranslationError.describeHTTP429Body(resp.body, providerLabel: "OpenAI")
            )
        }
        guard (200..<300).contains(resp.statusCode) else {
            let errText = LogRedactor.redact(String(decoding: resp.body.prefix(240), as: UTF8.self))
            throw TranslationError.httpFailure(statusCode: resp.statusCode, chunkIndex: chunkIndex, detail: errText)
        }

        return try EditorialCallResult.decode(resp.body, provider: .openAI, chunk: chunkIndex) { text in
            let parsed = try Self.parseEditorialItems(from: text, expectedCount: expectedCount, chunkIndex: chunkIndex)
            if let shiftReason = Self.detectCrossRowDominoShift(cues: subCues, items: parsed) {
                throw TranslationError.malformedJSON(chunkIndex: chunkIndex, detail: shiftReason)
            }
            return parsed
        }
    }

    private func callGemini(
        modelId: String,
        apiKey: String,
        prompt: (system: String, user: String),
        subCues: [SubtitleCue],
        expectedCount: Int,
        chunkIndex: Int,
        totalChunks: Int
    ) async throws -> EditorialCallResult {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(modelId):generateContent") else {
            throw TranslationError.httpFailure(statusCode: 0, chunkIndex: chunkIndex, detail: "无效的 Gemini 模型 ID")
        }

        var genConfig: [String: Any] = [
            "responseMimeType": "application/json",
            "maxOutputTokens": Self.maxOutputTokenCap(provider: .gemini, expectedCount: expectedCount),
            "responseSchema": [
                "type": "OBJECT",
                "properties": [
                    "items": [
                        "type": "ARRAY",
                        "items": [
                            "type": "OBJECT",
                            "properties": [
                                "id": ["type": "INTEGER"],
                                "zh": ["type": "STRING"],
                                "src": ["type": "STRING"],
                                "changed": ["type": "BOOLEAN"],
                                "note": ["type": "STRING"],
                            ],
                            "required": ["id", "zh", "src", "changed", "note"],
                        ],
                    ],
                ],
                "required": ["items"],
            ],
        ]
        let lowerModel = modelId.lowercased()
        if lowerModel.contains("gemini-4") || lowerModel.contains("gemini-helium") || lowerModel.contains("gemini-3") {
            genConfig["thinkingConfig"] = ["thinkingLevel": "LOW"]
        } else if lowerModel.contains("gemini-2.5") {
            genConfig["thinkingConfig"] = ["thinkingBudget": 0]
        }

        let bodyObj: [String: Any] = [
            "systemInstruction": [
                "parts": [["text": prompt.system]],
            ],
            "contents": [
                ["role": "user", "parts": [["text": prompt.user]]],
            ],
            "generationConfig": genConfig,
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)

        let resp = try await transport.send(req)
        if resp.statusCode == 429 {
            throw TranslationError.rateLimited(
                chunkIndex: chunkIndex,
                totalChunks: totalChunks,
                detail: TranslationError.describeHTTP429Body(resp.body, providerLabel: "Google Gemini")
            )
        }
        guard (200..<300).contains(resp.statusCode) else {
            let errText = LogRedactor.redact(String(decoding: resp.body.prefix(240), as: UTF8.self))
            throw TranslationError.httpFailure(statusCode: resp.statusCode, chunkIndex: chunkIndex, detail: errText)
        }

        return try EditorialCallResult.decode(resp.body, provider: .gemini, chunk: chunkIndex) { text in
            let parsed = try Self.parseEditorialItems(from: text, expectedCount: expectedCount, chunkIndex: chunkIndex)
            if let shiftReason = Self.detectCrossRowDominoShift(cues: subCues, items: parsed) {
                throw TranslationError.malformedJSON(chunkIndex: chunkIndex, detail: shiftReason)
            }
            return parsed
        }
    }

    // MARK: Cinema-Grade Editorial Prompt & Lenient Parser

    private func buildEditorialPrompt(
        cues: [SubtitleCue],
        allTimelineCues: [SubtitleCue]? = nil,
        originalIndices: [Int]? = nil,
        prevContext: [String],
        nextContext: [String],
        summary: String,
        glossary: [GlossaryEntry],
        style: EditorialPolishStyle,
        fixObviousASRTypos: Bool,
        targetLanguageCode: String = "zh-Hans",
        maxZhChars: Int,
        maxSourceChars: Int = 46,
        strictRepairReminder: Bool
    ) -> (system: String, user: String) {
        func localReadOnlyNeighborNote(at pos: Int) -> String {
            guard let all = allTimelineCues, let origs = originalIndices, pos < origs.count else { return "" }
            let origIdx = origs[pos]
            let prevDisconnected = (pos > 0 && origs[pos - 1] < origIdx - 1)
            let nextDisconnected = (pos + 1 < origs.count && origs[pos + 1] > origIdx + 1)
            guard prevDisconnected || nextDisconnected else { return "" }
            var parts: [String] = []
            if prevDisconnected, origIdx > 0, origIdx - 1 < all.count {
                let p = all[origIdx - 1]
                parts.append("前邻只读:“\(p.sourceText) → \(p.targetText)”")
            }
            if nextDisconnected, origIdx + 1 < all.count {
                let n = all[origIdx + 1]
                parts.append("后邻只读:“\(n.sourceText) → \(n.targetText)”")
            }
            return parts.isEmpty ? "" : " {\(parts.joined(separator: " ; "))}"
        }
        let glossaryBlock: String = glossary.isEmpty
            ? "（无额外术语约束）"
            : glossary.map { "- \($0.sourceTerm) => \($0.targetTerm) [\($0.policy.label)]" }.joined(separator: "\n")

        let repairExtra = strictRepairReminder
            ? "\n重要提醒：items 长度必须精确等于 \(cues.count)，id 严格从 0 到 \(cues.count - 1) 一一对齐当条 SRC，严禁把前一条的内容顺延拆到下一条！"
            : ""

        let targetLanguage = TranslationTargetLanguage.from(code: targetLanguageCode)
        if style != .chineseTypoFix && targetLanguage != .zhHans && targetLanguage != .none {
            let langName = TranslationTargetLanguage.promptName(forCode: targetLanguageCode)
            let isCJKLimit = TranslationTargetLanguage.isCJKCompact(forCode: targetLanguageCode)
            let limitRule = isCJKLimit
                ? "控制在 \(maxZhChars) 字以内"
                : "控制在 \(maxSourceChars) 个字符以内"
            let srcRule = fixObviousASRTypos
                ? "若原文（SRC）存在明显的语音听写同音错别字或专名拼写错误（如与术语表明显同音拼错），请在 src 字段返回修正后的原文；若无错字，src 必须留空字符串 \"\"。绝不改写正常原话措辞！"
                : "src 字段一律返回空字符串 \"\"，严禁修改原文。"

            let system = """
            你是资深双语影视字幕审校总监。你的任务是在【完全锁死时间轴入出点】的前提下，通读整段原文字幕，结合上下文产出自然、地道、紧凑的单行\(langName)字幕（必要时顺手修正原文听写错字）。
            硬性规则：
            1. 输出 items 必须与【待审校段落】一一对应，长度严格等于 \(cues.count)（id 为 0...\(cues.count - 1)），不合并、不删减、不移动时间轴。
            2. 【严格单行】请将每条\(langName)译文放入 JSON 的 zh 字段（复用 schema 键名），单行完整表达、\(limitRule)，严禁换行（\\n），拒绝生硬直译。
            3. 严格遵守术语表。
            4. \(srcRule)
            5. 若某条做了译文生成、润色或原文错字修正，changed 设为 true，并用 ≤18 字中文在 note 说明改动；若无需改动，zh 返回原译文、changed 设为 false、note 设为 ""。
            6. 仅输出符合 schema 的 JSON 对象。\(repairExtra)
            """

            var rows: [String] = []
            for (idx, cue) in cues.enumerated() {
                let dur = String(format: "%.1fs", max(0.2, cue.durationSeconds))
                let gapNote: String
                if idx > 0 {
                    let gapSec = Double(max(0, cue.startMs - cues[idx - 1].endMs)) / 1000.0
                    gapNote = gapSec >= 1.2 ? " [停顿\(String(format: "%.1fs", gapSec))]" : ""
                } else {
                    gapNote = ""
                }
                let curOut = cue.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "(尚无译文)" : cue.targetText
                rows.append("[\(idx)] (dur=\(dur)\(gapNote)) SRC: \(cue.sourceText) || CUR_TGT: \(curOut)\(localReadOnlyNeighborNote(at: idx))")
            }

            var contextParts: [String] = []
            if !prevContext.isEmpty {
                contextParts.append("前段衔接参考（仅供理解，严禁放进 items）：“\(prevContext.joined(separator: " / "))”")
            }
            if !nextContext.isEmpty {
                contextParts.append("后段衔接参考（仅供理解，严禁放进 items）：“\(nextContext.joined(separator: " / "))”")
            }
            let ctxBlock = contextParts.isEmpty ? "" : "\n【前后语境参考（严禁放进输出）】\n" + contextParts.joined(separator: "\n") + "\n"

            let user = """
            【全片背景摘要】
            \(summary)

            【术语表】
            \(glossaryBlock)\(ctxBlock)
            【待审校段落（共 \(cues.count) 条，仅输出 id 0...\(cues.count - 1)】
            \(rows.joined(separator: "\n"))
            """
            return (system, user)
        }

        let styleGuidance: String
        switch style {
        case .cinemaFlow:
            styleGuidance = """
            【审校风格：影视字幕组（自然流畅 · 跨句顺语序）】
            - 先通读相邻几句组成的完整段落意思，绝不要机械逐行直译！
            - 如果同一句完整英文被时间轴切成了连续 2–4 个短槽（相邻间隔 ≤ 1.2 秒），请按地道中文语序重新组织整句话，再按每个时间槽的停留秒数（dur）自然分配到对应 id 上，让观众一眼顺读下来。
            - 遇到中英文倒装（如原因在后、定语从句、条件从句在后）时，只要相邻两三槽属于同一句话且间隔紧凑，可跨相邻槽顺成自然中文语序；绝不跨越长停顿或不同场景乱串。
            - 消除僵硬翻译腔，用电影字幕般的简练、传神口语表达。
            """
        case .vlogPunchy:
            styleGuidance = """
            【审校风格：口语精炼（YouTube / Vlog 节奏）】
            - 保留说话人干脆利落的节奏，去掉冗余连接词和书面语腔调，结合整段语境把断裂的跨槽长句顺成利落的中文单行。
            - 优先保证每条都在 \(maxZhChars) 字以内、一目了然。
            """
        case .faithfulSmooth:
            styleGuidance = """
            【审校风格：忠实微调】
            - 尽量保留当前译文原貌，只在上下文衔接断裂、指代不明、语法别扭或明显超单行时做轻量顺句调整。
            """
        case .chineseTypoFix:
            styleGuidance = """
            【审校风格：中文原片错别字轻校（不改原意）】
            - 原片本身就是中文语音转写，请只修正明显的同音错别字、漏字、口语标点与术语拼写，绝不要意译改写说话人的原话措辞！
            - 保持原有简体中文表达与单行长度（≤ \(maxZhChars) 字），没有错字的条目原样返回且 changed 设为 false。
            """
        }

        let srcRule = fixObviousASRTypos
            ? "若原文（src）存在极明显的语音听写同音错词或专名误拼（如与术语表明显同音拼错、运动/专业动作词被误听为同音常见词），请在 src 字段返回修正后的原文；若无明显听写错误，src 必须留空字符串 \"\"（表示保留原样）。绝不改写正常外语措辞！"
            : "src 字段一律返回空字符串 \"\"，严禁修改原文。"

        let system = """
        你是资深影视字幕审校总监（人工精校级）。你的任务是在【完全锁死时间轴入出点】的前提下，通读整段双语字幕，做段落级上下文理解、跨句自然顺语序与单行节奏打磨。
        \(styleGuidance)
        硬性规则：
        1. 输出 items 必须与【待审校段落】一一对应，长度严格等于 \(cues.count)（id 为 0...\(cues.count - 1)），不合并、不删减、不移动时间轴。若某条 CUR_ZH 为 (尚无译文)，请直接结合前后语境一步生成地道流畅的中文译文并设 changed 为 true。
        2. 【严禁跨槽错位顺延】每一条 [k] 的 zh 必须精确承载第 [k] 条自身的 SRC 语义（仅在未完残句内部微调语序）；绝不允许把第 [k] 条完整句拆成两行占用 [k+1]、导致后续台词整体向下错行！凡遇 [停顿≥1.2s]、句末问号/句号独立收尾、或下一条已是新主谓句时，必须在当条 [k] 内完整收束。
        3. 【严格单行与地道影视术语】每条 zh 必须单行完整表达、控制在 \(maxZhChars) 个汉字以内，严禁输出换行符（\\n）；遇到影视拍摄、创作者与行业惯用语（如真人出镜口播、画外音等）请用自然行业中文表达，避免生硬身体部位字面直译。
        4. 【语义、数值与极性守恒（严禁虚夸、篡改金额或漏限定）】：
           - 严禁放大代词指代范围：遇到泛指代动词短语（如 `does it`、`do that`、`handles this`）时，必须严格对齐前邻只读句与 `CUR_ZH` 已指明的具体任务范围，绝不可夸大或泛化为全能包办表述；
           - 严禁丢掉领域/类目/地域/数量限定：原文含介词或定语限定（如特定行业、细分榜单、国家/地区或局部数量条件）时，译文必须完整保留该限定词，绝不可删减为无限定总称或绝对化断言；
           - 严格核准数字、金额、小数点与否定极性：原文中的金额、倍数、百分比、分数及否定词（如 `not`/`don't`/`can't`/`never`）必须与当条 `zh` 精确一致，严禁四舍五入臆造其他金额或反转肯定/否定含义；
           - 保护否定省略与上下文谓语衔接：遇到承接上文谓语的并列否定或省略短句时，必须结合上文译出完整连贯的语义，绝不可退化为脱离上文的字面孤立残句；
           - 严禁跨镜头硬串：快节奏混剪或不同场景切换处必须各自独立成句，严禁把相邻两镜的不相干事物拼成同一短语。
        5. 严格遵守术语表中的专名保留与译法约定。
        6. \(srcRule)
        7. 【宁稳勿滥】当 `CUR_ZH` 已经语义准确、指代具体且未超单行字数时，仅顺排真正存在合并接缝或倒装断层的句子；若原译已准确顺畅无需改动，zh 必须原样返回 `CUR_ZH`、changed 设为 false、note 设为 ""。
        8. 仅输出符合 schema 的 JSON 对象。\(repairExtra)
        """

        var rows: [String] = []
        for (idx, cue) in cues.enumerated() {
            let dur = String(format: "%.1fs", max(0.2, cue.durationSeconds))
            let gapNote: String
            if idx > 0 {
                let gapSec = Double(max(0, cue.startMs - cues[idx - 1].endMs)) / 1000.0
                gapNote = gapSec >= 1.2 ? " [停顿\(String(format: "%.1fs", gapSec))]" : ""
            } else {
                gapNote = ""
            }
            let curZh = cue.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "(尚无译文)" : cue.targetText
            rows.append("[\(idx)] (dur=\(dur)\(gapNote)) SRC: \(cue.sourceText) || CUR_ZH: \(curZh)\(localReadOnlyNeighborNote(at: idx))")
        }

        var contextParts: [String] = []
        if !prevContext.isEmpty {
            contextParts.append("前段衔接参考（仅供理解，严禁放进 items）：“\(prevContext.joined(separator: " / "))”")
        }
        if !nextContext.isEmpty {
            contextParts.append("后段衔接参考（仅供理解，严禁放进 items）：“\(nextContext.joined(separator: " / "))”")
        }
        let ctxBlock = contextParts.isEmpty ? "" : "\n【前后语境参考（严禁放进输出）】\n" + contextParts.joined(separator: "\n") + "\n"

        let user = """
        【全片背景摘要】
        \(summary)

        【术语表】
        \(glossaryBlock)\(ctxBlock)
        【待审校段落（共 \(cues.count) 条，仅输出 id 0...\(cues.count - 1)】
        \(rows.joined(separator: "\n"))
        """
        return (system, user)
    }

    public static func parseEditorialItems(from jsonText: String, expectedCount: Int, chunkIndex: Int) throws -> [EditorialPolishItem] {
        guard let data = jsonText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawItems = obj["items"] as? [[String: Any]] else {
            throw TranslationError.malformedJSON(chunkIndex: chunkIndex, detail: "审校返回不是合法的 items JSON")
        }
        return try SubtitleBatch.ordered(rawItems, expectedCount: expectedCount, chunk: chunkIndex).map { raw in
            let zh = SegmentationAndQC.sanitizeSingleLine(raw["zh"] as? String ?? "")
            let rawSrc = SegmentationAndQC.sanitizeSingleLine(raw["src"] as? String ?? "")
            let changed = (raw["changed"] as? Bool) ?? false
            let note = SegmentationAndQC.sanitizeSingleLine(raw["note"] as? String ?? "")
            return EditorialPolishItem(
                zh: zh,
                src: rawSrc.isEmpty ? nil : rawSrc,
                changed: changed,
                note: note
            )
        }
    }

    // MARK: Non-Destructive Application (Preserves Timestamps + Pre-Polish Snapshot for 1-Click Revert!)

    @discardableResult
    private func applyEditorialItems(
        _ items: [EditorialPolishItem],
        to cues: inout [SubtitleCue],
        indices: [Int],
        fixSourceAllowed: Bool,
        isChineseTypoFix: Bool = false,
        maxZhChars: Int = 22,
        engineTag: String
    ) -> (modified: Int, sourceFixed: Int) {
        var modified = 0
        var sourceFixed = 0

        for (offset, cueIdx) in indices.enumerated() where cueIdx < cues.count && offset < items.count {
            // Never overwrite a cue that is locked or manually finalized while a background request was in flight!
            if cues[cueIdx].isProtectedFromAutomatedOverwrite {
                continue
            }
            let item = items[offset]
            let oldSrc = cues[cueIdx].sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
            let newZh = item.zh.trimmingCharacters(in: .whitespacesAndNewlines)

            if isChineseTypoFix {
                // Chinese monolingual typo proofread operates strictly on the approved Chinese `sourceText`.
                // When `changed == false`, keep `sourceText` verbatim and NEVER copy any unrelated old English `targetText` into `sourceText` (`R5 #06`)!
                guard item.changed else {
                    if cues[cueIdx].targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        cues[cueIdx].targetText = cues[cueIdx].sourceText
                    }
                    continue
                }
                let candidateSource = !newZh.isEmpty
                    ? newZh
                    : (item.src?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
                if !candidateSource.isEmpty && candidateSource != oldSrc {
                    if cues[cueIdx].prePolishSourceText == nil {
                        cues[cueIdx].prePolishSourceText = cues[cueIdx].sourceText
                    }
                    if cues[cueIdx].prePolishTargetText == nil {
                        cues[cueIdx].prePolishTargetText = cues[cueIdx].targetText
                    }
                    cues[cueIdx].sourceText = candidateSource
                    cues[cueIdx].targetText = candidateSource
                    cues[cueIdx].altTranslations[engineTag] = candidateSource
                    cues[cueIdx].lastEngineUsed = engineTag
                    cues[cueIdx].polishNote = item.note.isEmpty ? "修正明显听写错别字" : item.note
                    cues[cueIdx].reviewStateOverride = .aiPolished
                    cues[cueIdx].flags.remove(.needsReview)
                    sourceFixed += 1
                    modified += 1
                }
                continue
            }

            let oldZh = cues[cueIdx].targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            // When `oldZh` is non-empty and the model explicitly reported `changed == false`, never overwrite `targetText` or `sourceText`!
            let allowEdit = oldZh.isEmpty || item.changed
            let zhChanged = allowEdit && !newZh.isEmpty && newZh != oldZh

            let candidateSrc = (fixSourceAllowed && item.changed) ? (item.src?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") : ""
            let srcChanged = !candidateSrc.isEmpty && candidateSrc != oldSrc

            if zhChanged,
               let guardReason = Self.detectSemanticRegression(
                   source: oldSrc,
                   existingZh: oldZh,
                   candidateZh: newZh,
                   maxZhChars: maxZhChars
               ) {
                // Keep the more accurate existing translation and stash AI candidate for side-by-side manual review!
                cues[cueIdx].altTranslations["\(engineTag):候选"] = newZh
                cues[cueIdx].polishNote = "\(guardReason)（模型候选：\(newZh)）"
                cues[cueIdx].reviewStateOverride = .needsPolishReview
                cues[cueIdx].flags.insert(.needsReview)
                continue
            }

            if zhChanged || srcChanged {
                // Save original pre-polish snapshot ONLY once so user can always revert back to pre-polish state
                if cues[cueIdx].prePolishTargetText == nil {
                    cues[cueIdx].prePolishTargetText = cues[cueIdx].targetText
                }
                if srcChanged && cues[cueIdx].prePolishSourceText == nil {
                    cues[cueIdx].prePolishSourceText = cues[cueIdx].sourceText
                }
                if zhChanged {
                    cues[cueIdx].targetText = newZh
                    cues[cueIdx].altTranslations[engineTag] = newZh
                    cues[cueIdx].lastEngineUsed = engineTag
                }
                if srcChanged {
                    cues[cueIdx].sourceText = candidateSrc
                    sourceFixed += 1
                }
                let effectiveSrcNow = srcChanged ? candidateSrc : oldSrc
                if let directWarn = Self.detectDirectAlignmentOrNumericAnomaly(
                    source: effectiveSrcNow,
                    candidateZh: zhChanged ? newZh : oldZh,
                    allCues: cues,
                    cueIndex: cueIdx
                ) {
                    cues[cueIdx].polishNote = directWarn
                    cues[cueIdx].reviewStateOverride = .needsPolishReview
                    cues[cueIdx].flags.insert(.needsReview)
                } else {
                    let fallbackNote = srcChanged && zhChanged ? "优化上下文衔接并修正听写错词" : (srcChanged ? "修正明显听写错词" : "优化段落衔接与语序")
                    cues[cueIdx].polishNote = item.note.isEmpty ? fallbackNote : item.note
                    cues[cueIdx].reviewStateOverride = .aiPolished
                    cues[cueIdx].flags.remove(.glossaryAffected)
                    cues[cueIdx].flags.remove(.needsReview)
                }
                modified += 1
            } else if !oldZh.isEmpty {
                if let directWarn = Self.detectDirectAlignmentOrNumericAnomaly(
                    source: oldSrc,
                    candidateZh: oldZh,
                    allCues: cues,
                    cueIndex: cueIdx
                ) {
                    cues[cueIdx].polishNote = directWarn
                    cues[cueIdx].reviewStateOverride = .needsPolishReview
                    cues[cueIdx].flags.insert(.needsReview)
                } else {
                    // Model reviewed this cue and confirmed it needs no edits -> transition out of `needsPolishReview` so it is never re-billed!
                    if cues[cueIdx].polishNote == nil || cues[cueIdx].polishNote?.isEmpty == true {
                        cues[cueIdx].polishNote = item.note.isEmpty ? "审校确认衔接顺畅" : item.note
                    }
                    cues[cueIdx].reviewStateOverride = .aiPolished
                    cues[cueIdx].flags.remove(.needsReview)
                }
            }
        }
        return (modified, sourceFixed)
    }

    private static let englishNumberWordMap: [String: String] = [
        "two": "2", "three": "3", "four": "4", "five": "5", "six": "6",
        "seven": "7", "eight": "8", "nine": "9", "ten": "10", "eleven": "11",
        "twelve": "12", "fifteen": "15", "twenty": "20", "twenty-five": "25",
        "thirty": "30", "forty": "40", "fifty": "50", "sixty": "60",
        "seventy": "70", "eighty": "80", "ninety": "90",
        "hundred": "100", "thousand": "1000", "million": "1000000",
    ]

    private static let chineseNumeralTokenPairs: [(pattern: String, canonical: String)] = [
        ("一百万", "1000000"), ("十万", "100000"), ("一万", "10000"),
        ("一千", "1000"), ("两千", "2000"), ("三千", "3000"), ("五千", "5000"),
        ("九百", "900"), ("八百", "800"), ("七百", "700"), ("六百", "600"),
        ("五百", "500"), ("四百", "400"), ("三百", "300"), ("两百", "200"), ("二百", "200"), ("一百", "100"),
        ("九十", "90"), ("八十", "80"), ("七十", "70"), ("六十", "60"),
        ("五十", "50"), ("四十", "40"), ("三十", "30"), ("二十五", "25"), ("二十", "20"),
        ("十五", "15"), ("十二", "12"), ("十一", "11"), ("十分", "10"),
    ]

    public static func extractCanonicalEnglishNumbers(_ source: String) -> Set<String> {
        var nums = Set<String>()
        let ns = source as NSString
        // Exclude bare synthetic row/line/item/cue identifier labels (e.g. "Row 32", "line 2", "Cue 5") while
        // capturing all real monetary, percentage, decimal, ratio, score, time, and unit-bearing quantities.
        let indexLabelPattern = #"\b(?:row|line|cue|item|id|part|chunk|test|fixture|step)\s+\d+\b"#
        var masked = source
        if let maskRegex = try? NSRegularExpression(pattern: indexLabelPattern, options: [.caseInsensitive]) {
            masked = maskRegex.stringByReplacingMatches(
                in: source,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: " "
            )
        }
        let maskedNS = masked as NSString
        if let regex = try? NSRegularExpression(pattern: #"(?:\$\s*)?\b\d+(?:\.\d+)?%?"#) {
            for m in regex.matches(in: masked, range: NSRange(location: 0, length: maskedNS.length)) {
                let token = maskedNS.substring(with: m.range)
                    .replacingOccurrences(of: "$", with: "")
                    .replacingOccurrences(of: "%", with: "")
                    .replacingOccurrences(of: ",", with: "")
                    .trimmingCharacters(in: .whitespaces)
                if let val = Double(token), val >= 2 {
                    nums.insert(val.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(val)) : String(val))
                }
            }
        }
        let lowWords = masked.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-")).inverted)
            .filter { !$0.isEmpty }
        for w in lowWords {
            if let mapped = englishNumberWordMap[w] {
                nums.insert(mapped)
            }
        }
        return nums
    }

    public static func extractCanonicalChineseNumbers(_ zh: String) -> Set<String> {
        var nums = Set<String>()
        // Mask ordinal / synthetic fixture labels like "第 1 句", "旧译 32", "翻译-3-0" before extracting semantic quantities.
        var masked = zh
        let maskPatterns = [
            #"第\s*\d+\s*[句条段块行项]"#,
            #"(?:旧译|译文|翻译|输出)[-:\s]*\d+(?:-\d+)?"#,
        ]
        for pat in maskPatterns {
            if let r = try? NSRegularExpression(pattern: pat) {
                masked = r.stringByReplacingMatches(
                    in: masked,
                    range: NSRange(location: 0, length: (masked as NSString).length),
                    withTemplate: " "
                )
            }
        }
        let ns = masked as NSString
        if let regex = try? NSRegularExpression(pattern: #"\d+(?:\.\d+)?"#) {
            for m in regex.matches(in: masked, range: NSRange(location: 0, length: ns.length)) {
                let raw = ns.substring(with: m.range)
                if let val = Double(raw), val >= 2 {
                    nums.insert(val.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(val)) : String(val))
                }
            }
        }
        var working = masked
        for pair in chineseNumeralTokenPairs where working.contains(pair.pattern) {
            nums.insert(pair.canonical)
            working = working.replacingOccurrences(of: pair.pattern, with: " ")
        }
        // Single-digit Chinese quantities followed by measure/unit characters (avoiding idioms like "一切"/"一直")
        let singleMap: [(Character, String)] = [
            ("两", "2"), ("二", "2"), ("三", "3"), ("四", "4"), ("五", "5"),
            ("六", "6"), ("七", "7"), ("八", "8"), ("九", "9"), ("十", "10"),
        ]
        let unitChars = Set("个条次天周月年倍分秒点块元美金刀位名种样件套台张家项步折成")
        let chars = Array(working)
        for i in chars.indices {
            if let hit = singleMap.first(where: { $0.0 == chars[i] }) {
                let nextIsUnit = (i + 1 < chars.count && unitChars.contains(chars[i + 1]))
                if nextIsUnit {
                    nums.insert(hit.1)
                }
            }
        }
        return nums
    }

    private static func hasExplicitEnglishNegation(_ lowSrc: String, words: Set<String>) -> Bool {
        let negWords: Set<String> = [
            "not", "no", "never", "none", "neither", "nobody", "nothing", "nowhere", "without", "cannot",
            "cant", "dont", "doesnt", "didnt", "wont", "wouldnt", "couldnt", "shouldnt", "isnt", "arent", "wasnt", "werent",
        ]
        if !words.isDisjoint(with: negWords) { return true }
        return lowSrc.contains("n't") || lowSrc.contains("n’t")
    }

    private static func hasChineseNegation(_ zh: String) -> Bool {
        let negChars = Set("不没无未别勿非莫休难免禁")
        return zh.contains { negChars.contains($0) }
    }

    /// Detects direct factual/numeric/polarity anomalies even on first-pass empty-target cues (e.g. `$500` -> `六百`, colloquial `around 450` decimal ambiguity, or dropped negation).
    public static func detectDirectAlignmentOrNumericAnomaly(
        source: String,
        candidateZh: String,
        allCues: [SubtitleCue] = [],
        cueIndex: Int = -1
    ) -> String? {
        let srcTrim = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let zhTrim = candidateZh.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !srcTrim.isEmpty, !zhTrim.isEmpty else { return nil }

        // 1. Explicit currency / multi-digit quantity contradiction (e.g. "$500" -> "六百美元", or "$12 to $19" -> "12 到 190")
        let srcNums = extractCanonicalEnglishNumbers(srcTrim)
        let zhNums = extractCanonicalChineseNumbers(zhTrim)
        if !srcNums.isEmpty && !zhNums.isEmpty {
            var neighborSrcNums = Set<String>()
            var neighborZhNums = Set<String>()
            if cueIndex >= 0 && cueIndex < allCues.count {
                if cueIndex > 0, allCues[cueIndex].startMs - allCues[cueIndex - 1].endMs < 1_000 {
                    neighborSrcNums.formUnion(extractCanonicalEnglishNumbers(allCues[cueIndex - 1].sourceText))
                    neighborZhNums.formUnion(extractCanonicalChineseNumbers(allCues[cueIndex - 1].targetText))
                }
                if cueIndex + 1 < allCues.count, allCues[cueIndex + 1].startMs - allCues[cueIndex].endMs < 1_000 {
                    neighborSrcNums.formUnion(extractCanonicalEnglishNumbers(allCues[cueIndex + 1].sourceText))
                    neighborZhNums.formUnion(extractCanonicalChineseNumbers(allCues[cueIndex + 1].targetText))
                }
            }
            let unexplainedMissingSrc = srcNums.subtracting(zhNums).subtracting(neighborZhNums)
            let unexplainedExtraZh = zhNums.subtracting(srcNums).subtracting(neighborSrcNums)
            if !unexplainedMissingSrc.isEmpty && !unexplainedExtraZh.isEmpty {
                return "数值待人工复核：原文数值 (\(srcNums.sorted().joined(separator: "/"))) 与译文 (\(zhNums.sorted().joined(separator: "/"))) 不一致"
            }
        }

        // 2. Colloquial 3-digit `*50` spoken decimal price ambiguity (e.g. "around 450" in a nearby cents/price comparison context)
        let lowSrc = srcTrim.lowercased()
        if let regex = try? NSRegularExpression(pattern: #"\b(?:around|about|like|costs?|for|under|over)\s+([1-9]50)\b"#, options: [.caseInsensitive]) {
            let ns = srcTrim as NSString
            if let m = regex.firstMatch(in: srcTrim, range: NSRange(location: 0, length: ns.length)),
               !lowSrc.contains("dollar") && !lowSrc.contains("buck") && !srcTrim.contains("$") {
                let rawDigits = ns.substring(with: m.range(at: 1))
                var nearbyHasSubDollarContext = false
                if cueIndex >= 0 && cueIndex < allCues.count {
                    let curStart = allCues[cueIndex].startMs
                    let lo = max(0, cueIndex - 4)
                    let hi = min(allCues.count - 1, cueIndex + 3)
                    let moneyCueWords: Set<String> = ["cent", "cents", "cheaper", "price", "pricing", "cost", "costs", "dollar", "dollars"]
                    for k in lo...hi where k != cueIndex {
                        guard abs(allCues[k].startMs - curStart) <= 20_000 else { continue }
                        let nRaw = allCues[k].sourceText
                        let nLow = nRaw.lowercased()
                        let nWords = Set(nLow.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
                        if !nWords.isDisjoint(with: moneyCueWords)
                            || nRaw.contains("$")
                            || nLow.range(of: #"\b0\.\d{2}\b"#, options: .regularExpression) != nil {
                            nearbyHasSubDollarContext = true
                            break
                        }
                    }
                }
                if nearbyHasSubDollarContext, let val = Int(rawDigits) {
                    let decimalHint = String(format: "%.2f", Double(val) / 100.0)
                    return "口语金额小数点待复核：原文 \(rawDigits) 结合上下文可能指 \(decimalHint)，请核听原声"
                }
            }
        }

        // 3. Explicit negation dropped on standalone sentence
        let srcWords = Set(lowSrc.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        let endsComplete = srcTrim.hasSuffix(".") || srcTrim.hasSuffix("!") || srcTrim.hasSuffix("?")
        if endsComplete && hasExplicitEnglishNegation(lowSrc, words: srcWords) && !hasChineseNegation(zhTrim) {
            let prevJoined = (cueIndex > 0 && cueIndex < allCues.count && allCues[cueIndex].startMs - allCues[cueIndex - 1].endMs < 800)
                ? allCues[cueIndex - 1].targetText : ""
            if !hasChineseNegation(prevJoined) {
                return "否定极性待复核：原文含否定词，译文未见否定表达"
            }
        }

        // 4. Video production idiom literalism (e.g. "talking head" -> literal "说话头" instead of 口播镜头/真人出镜)
        if lowSrc.contains("talking head") && zhTrim.contains("说话头") {
            return "影视术语直译待复核：talking head 在视频语境通常指「真人出镜/口播镜头」，请确认是否保留字面「说话头」"
        }

        return nil
    }

    /// Detects batch-level cross-row domino misalignment (e.g. row `k` split across `k` and `k+1`, shifting subsequent rows down by +1,
    /// or even a 2-cue batch where a numeric/brand anchor spills across a >=1.5s silent pause).
    public static func detectCrossRowDominoShift(cues: [SubtitleCue], items: [EditorialPolishItem]) -> String? {
        guard cues.count == items.count, cues.count >= 2 else { return nil }
        let commonNonBrandWords: Set<String> = [
            "this", "that", "these", "those", "what", "when", "where", "which", "while", "with", "from", "into",
            "just", "only", "even", "also", "then", "than", "they", "them", "their", "there", "here", "have",
            "will", "would", "could", "should", "about", "after", "before", "because", "think", "know", "make",
            "like", "look", "some", "more", "most", "many", "much", "very", "well", "good", "best", "same",
            "next", "last", "first", "back", "down", "over", "under", "again", "still", "right", "now", "yeah",
            "okay", "sure", "maybe", "probably", "actually", "really", "never", "always", "every", "other",
            "another", "people", "video", "videos", "model", "models", "brand", "brands", "page", "post",
            "posting", "content", "work", "working", "start", "take", "need", "want", "going", "say", "said",
        ]

        func distinctiveBrandAnchors(in src: String) -> Set<String> {
            var anchors = Set<String>()
            let rawTokens = src.components(separatedBy: .whitespacesAndNewlines)
            for (idx, raw) in rawTokens.enumerated() {
                let clean = raw.trimmingCharacters(in: .punctuationCharacters)
                guard clean.count >= 4, clean.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0)) }) else {
                    continue
                }
                let hasUpper = clean.first?.isUppercase == true
                guard hasUpper else { continue }
                let low = clean.lowercased()
                guard !commonNonBrandWords.contains(low) else { continue }
                // Accept mid-sentence capitalized proper nouns, or sentence-initial proper nouns with internal capitals/uncommon stems
                if idx > 0 || clean.dropFirst().contains(where: \.isUppercase) || !low.hasSuffix("ing") {
                    anchors.insert(low)
                }
            }
            return anchors
        }

        var plusOneAnchorShifts = 0
        var silenceBoundarySpills = 0

        for k in 0..<(cues.count - 1) {
            let srcK = cues[k].sourceText
            let srcNext = cues[k + 1].sourceText
            let zhK = items[k].zh
            let zhNext = items[k + 1].zh
            let gapToNextMs = max(0, cues[k + 1].startMs - cues[k].endMs)

            // A) Numeric anchor displaced from row k into row k+1
            let numsK = extractCanonicalEnglishNumbers(srcK).subtracting(extractCanonicalEnglishNumbers(srcNext))
            if !numsK.isEmpty {
                let zhNumsK = extractCanonicalChineseNumbers(zhK)
                let zhNumsNext = extractCanonicalChineseNumbers(zhNext)
                if numsK.isDisjoint(with: zhNumsK) && !numsK.isDisjoint(with: zhNumsNext) {
                    plusOneAnchorShifts += 1
                    if gapToNextMs >= 1_500 {
                        silenceBoundarySpills += 1
                    }
                    continue
                }
            }

            // B) Proper-noun / brand anchor preserved in Latin script displaced from row k into row k+1
            let brandsK = distinctiveBrandAnchors(in: srcK).subtracting(distinctiveBrandAnchors(in: srcNext))
            if !brandsK.isEmpty {
                let zhLowK = zhK.lowercased()
                let zhLowNext = zhNext.lowercased()
                let nextSrcLow = srcNext.lowercased()
                let shiftedBrand = brandsK.contains { b in
                    !nextSrcLow.contains(b) && !zhLowK.contains(b) && zhLowNext.contains(b)
                }
                if shiftedBrand {
                    plusOneAnchorShifts += 1
                    if gapToNextMs >= 1_500 {
                        silenceBoundarySpills += 1
                    }
                    continue
                }
            }

            // C) Standalone question displaced onto a non-question short reply row
            let srcTrimK = srcK.trimmingCharacters(in: .whitespacesAndNewlines)
            let srcTrimNext = srcNext.trimmingCharacters(in: .whitespacesAndNewlines)
            if srcTrimK.hasSuffix("?") && !srcTrimNext.contains("?") && srcTrimNext.count <= 24 {
                let zhHasQuestionK = zhK.contains("？") || zhK.contains("?") || zhK.hasSuffix("吗") || zhK.hasSuffix("呢")
                let zhHasQuestionNext = zhNext.contains("？") || zhNext.contains("?") || zhNext.hasSuffix("吗") || zhNext.hasSuffix("吗。")
                if !zhHasQuestionK && zhHasQuestionNext {
                    plusOneAnchorShifts += 1
                }
            }
        }

        if silenceBoundarySpills >= 1 {
            return "检测到译文跨越长静音停顿错位顺延至下一句，已拦截并触发严格逐行重排"
        }
        if plusOneAnchorShifts >= 2 {
            return "检测到段落内多处数值/专名/问句整体下移错行（\(plusOneAnchorShifts) 处），已拦截并触发严格逐行重排"
        }
        return nil
    }

    /// Detects low-confidence AI rewrites that drop explicit domain/regional qualifiers, inflate vague pronouns, alter numbers/negation,
    /// or regress negative ellipsis on an already single-line-compliant `existingZh`, preserving `existingZh` and surfacing the candidate for manual comparison.
    public static func detectSemanticRegression(
        source: String,
        existingZh: String,
        candidateZh: String,
        maxZhChars: Int
    ) -> String? {
        let oldTrim = existingZh.trimmingCharacters(in: .whitespacesAndNewlines)
        let newTrim = candidateZh.trimmingCharacters(in: .whitespacesAndNewlines)
        let oldAsciiCount = oldTrim.unicodeScalars.filter { $0.isASCII }.count
        let oldNonAsciiCount = max(0, oldTrim.unicodeScalars.count - oldAsciiCount)
        let oldDisplayUnits = oldNonAsciiCount + (oldAsciiCount + 1) / 2
        guard !oldTrim.isEmpty, oldDisplayUnits <= maxZhChars + 6, oldTrim != newTrim else {
            return nil
        }
        let lowSrc = source.lowercased()
        let srcWords = Set(
            lowSrc.components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
        )

        // 1. General anaphoric scope-inflation guard (strictly whole-word tokenized so "small" never matches "all"!):
        let universalQuantifierTokens: Set<String> = [
            "everything", "all", "anything", "every", "entire", "universal", "everyone", "everybody",
        ]
        let srcHasUniversal = !srcWords.isDisjoint(with: universalQuantifierTokens) || lowSrc.contains("100%")
        if !srcHasUniversal,
           let overclaimRegex = try? NSRegularExpression(
               pattern: #"(所有事|全部事|一切|所有工作|全部工作|所有问题|全部问题|所有任务|全部任务|所有活|全部活|万事|百事|无所不能|包办所有|搞定所有)"#
           ) {
            let newNS = newTrim as NSString
            let oldNS = oldTrim as NSString
            if overclaimRegex.firstMatch(in: newTrim, range: NSRange(location: 0, length: newNS.length)) != nil,
               overclaimRegex.firstMatch(in: oldTrim, range: NSRange(location: 0, length: oldNS.length)) == nil {
                return "已保护原译具体指代范围，拦截泛化夸大改写"
            }
        }

        // 2. General domain / category / geographic region qualifier conservation on rankings & superlatives:
        let superlativeTokens: Set<String> = ["rank", "ranks", "ranked", "ranking", "top", "first", "best", "leading", "leader"]
        let hasSuperlative = !srcWords.isDisjoint(with: superlativeTokens)
            || lowSrc.contains("number one")
            || lowSrc.contains("no. 1")
            || lowSrc.contains("no.1")
            || lowSrc.contains("#1")
        let domainPrepositions: Set<String> = ["for", "in", "on", "among", "within", "across", "at"]
        let hasDomainPreposition = !srcWords.isDisjoint(with: domainPrepositions)
        if hasSuperlative && hasDomainPreposition && !srcWords.contains("overall") && !lowSrc.contains("every category") && !lowSrc.contains("all categories") {
            let srcIsOverall = srcWords.contains("overall") || srcWords.contains("global") || srcWords.contains("worldwide") || srcWords.contains("general")
            let globalClaims = ["总榜", "全榜", "全场第一", "全领域第一", "综合总榜", "总排名第一"]
            if !srcIsOverall,
               globalClaims.contains(where: { newTrim.contains($0) && !oldTrim.contains($0) }) {
                return "已保护原译细分限定，拦截虚构总榜改写"
            }
            let genericPrefixes: Set<String> = ["总", "全", "本", "该", "此", "当前", "目前", "世界", "排行", "综合", "目前在", "现在"]
            if !srcIsOverall {
                // 2a. Category/domain suffix pattern (`<X>榜/赛道/领域/...`)
                if let qualRegex = try? NSRegularExpression(
                    pattern: #"([\p{Han}A-Za-z0-9]{2,10}?)(?:榜|排名|分榜|赛道|领域|分类|类目|行业|专项|市场|地区)"#
                ) {
                    let oldNS = oldTrim as NSString
                    let matches = qualRegex.matches(in: oldTrim, range: NSRange(location: 0, length: oldNS.length))
                    for m in matches where m.numberOfRanges >= 2 {
                        var prefix = oldNS.substring(with: m.range(at: 1))
                        while let first = prefix.first, "在居排位列占夺拿属".contains(first), prefix.count > 2 {
                            prefix.removeFirst()
                        }
                        if prefix.count >= 2,
                           !genericPrefixes.contains(prefix),
                           !prefix.hasSuffix("总"),
                           !prefix.hasSuffix("全"),
                           !newTrim.contains(prefix) {
                            return "已保护原译「\(prefix)」领域限定，防止丢失限定词"
                        }
                    }
                }
                // 2b. Prepositional/locative scope pattern (`在<加拿大>位列第一` / `在<北美>排第一` / `于<...>名列`)
                if let locRegex = try? NSRegularExpression(
                    pattern: #"(?:在|于|针对|面向|按)([\p{Han}A-Za-z0-9]{2,12}?)(?:位列|排在|排名|排第|名列|居|稳居|高居|排|夺得|拿到|拿下|占|上|里|中|内)"#
                ) {
                    let oldNS = oldTrim as NSString
                    let matches = locRegex.matches(in: oldTrim, range: NSRange(location: 0, length: oldNS.length))
                    for m in matches where m.numberOfRanges >= 2 {
                        let scope = oldNS.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
                        if scope.count >= 2,
                           !genericPrefixes.contains(scope),
                           !newTrim.contains(scope) {
                            return "已保护原译「\(scope)」地域/范围限定，防止丢失限定词"
                        }
                    }
                }
            }
        }

        // 3. Numeric & currency conservation (prevents "$500" / "五百" -> "六百" or dropping numbers already accurate in `existingZh`)
        let srcNums = extractCanonicalEnglishNumbers(source)
        if !srcNums.isEmpty {
            let oldNums = extractCanonicalChineseNumbers(oldTrim)
            let newNums = extractCanonicalChineseNumbers(newTrim)
            let preservedBefore = srcNums.intersection(oldNums)
            if !preservedBefore.isEmpty {
                if !preservedBefore.isSubset(of: newNums) {
                    return "已保护原译准确数值 (\(preservedBefore.sorted().joined(separator: "/")))，拦截数字丢失或篡改"
                }
                let hallucinatedNew = newNums.subtracting(srcNums).subtracting(oldNums)
                if !hallucinatedNew.isEmpty {
                    return "已保护原译准确数值，拦截新增失真数字 (\(hallucinatedNew.sorted().joined(separator: "/")))"
                }
            }
        }

        // 4. Negation polarity conservation (prevents dropping negation present in both source and `existingZh`)
        if hasExplicitEnglishNegation(lowSrc, words: srcWords)
            && hasChineseNegation(oldTrim)
            && !hasChineseNegation(newTrim) {
            return "已保护原译否定极性，拦截肯定化失真改写"
        }

        // 5. Negative ellipsis literalization (e.g. "Not the hatches. Not the windows.")
        if let regex = try? NSRegularExpression(pattern: #"^not\s+[^.!?,;:]+[.!?,;:]\s*not\s+[^.!?]+[.!?]?$"#, options: [.caseInsensitive]) {
            let ns = source.trimmingCharacters(in: .whitespacesAndNewlines) as NSString
            if regex.firstMatch(in: source.trimmingCharacters(in: .whitespacesAndNewlines), range: NSRange(location: 0, length: ns.length)) != nil {
                let bareLiteral = (newTrim.hasPrefix("不是") && (newTrim.contains("也不是") || newTrim.contains("不是"))) && newTrim.count <= 16
                let oldHasPredicate = !oldTrim.hasPrefix("不是") && oldTrim.count >= 6
                if bareLiteral && oldHasPredicate {
                    return "已保护原译上下文谓语衔接，拦截脱离上文的字面断句"
                }
            }
        }

        return nil
    }

    // MARK: Cache Serialization & Helpers

    private func encodeCachedItems(_ items: [EditorialPolishItem]) -> [String] {
        let enc = JSONEncoder()
        return items.map { item in
            guard let data = try? enc.encode(item), let str = String(data: data, encoding: .utf8) else {
                return item.zh
            }
            return str
        }
    }

    private func decodeCachedItems(_ raw: [String]) -> [EditorialPolishItem]? {
        let dec = JSONDecoder()
        var out: [EditorialPolishItem] = []
        for s in raw {
            guard let data = s.data(using: .utf8),
                  let item = try? dec.decode(EditorialPolishItem.self, from: data) else {
                return nil
            }
            out.append(item)
        }
        return out
    }

    private func inlineReadOnlyNeighbors(allCues: [SubtitleCue], chunkIndices: [Int]) -> [String] {
        var notes: [String] = []
        for pos in chunkIndices.indices {
            let origIdx = chunkIndices[pos]
            let prevDisconnected = (pos > 0 && chunkIndices[pos - 1] < origIdx - 1)
            let nextDisconnected = (pos + 1 < chunkIndices.count && chunkIndices[pos + 1] > origIdx + 1)
            guard prevDisconnected || nextDisconnected else { continue }
            var parts: [String] = []
            if prevDisconnected, origIdx > 0, origIdx - 1 < allCues.count {
                let p = allCues[origIdx - 1]
                parts.append("P\(origIdx - 1):\(p.sourceText)->\(p.targetText)")
            }
            if nextDisconnected, origIdx + 1 < allCues.count {
                let n = allCues[origIdx + 1]
                parts.append("N\(origIdx + 1):\(n.sourceText)->\(n.targetText)")
            }
            if !parts.isEmpty {
                notes.append("\(pos):\(parts.joined(separator: ";"))")
            }
        }
        return notes
    }

    private func makeChunkHash(
        cues: [SubtitleCue],
        chunkIndices: [Int],
        provider: TranslationProvider,
        modelId: String,
        style: EditorialPolishStyle,
        fixObviousASRTypos: Bool,
        targetLanguage: String = "zh-Hans",
        maxZhChars: Int,
        glossary: [GlossaryEntry],
        summary: String
    ) -> String {
        let gHash = glossary.map { "\($0.sourceTerm)=\($0.targetTerm):\($0.policy.rawValue)" }.sorted().joined(separator: ";")
        let body = chunkIndices.map { idx in
            let c = cues[idx]
            return "\(c.durationMs)|\(c.sourceText)|\(c.targetText)"
        }.joined(separator: "\n")
        let (prev, next) = slidingContext(cues: cues, chunkIndices: chunkIndices)
        let inlineNeighbors = inlineReadOnlyNeighbors(allCues: cues, chunkIndices: chunkIndices)
        let gaps = zip(chunkIndices, chunkIndices.dropFirst()).map { a, b in
            let gap = max(0, cues[b].startMs - cues[a].endMs)
            return gap >= 1200 ? String(format: "%.1f", Double(gap) / 1000) : ""
        }
        let context = (prev.isEmpty && next.isEmpty && inlineNeighbors.isEmpty && gaps.allSatisfy(\.isEmpty)) ? ""
            : TranslationPipeline.sha256Hex(String(decoding: (try? JSONEncoder().encode([prev, next, inlineNeighbors, gaps])) ?? Data(), as: UTF8.self))
        let trimmedLang = targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedLang = TranslationTargetLanguage.from(code: trimmedLang)
        let langTag = parsedLang == .zhHans ? "" : "|lang=\(parsedLang == .custom ? trimmedLang : parsedLang.rawValue)"
        let raw = "editorial_v2|\(provider.rawValue)|\(modelId)|\(style.rawValue)\(langTag)|fix=\(fixObviousASRTypos)|\(maxZhChars)|\(summary)|\(gHash)|\(body)"
        let digest = SHA256.hash(data: Data((raw + context).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func makeIndexChunks(_ indices: [Int], size: Int) -> [[Int]] {
        guard !indices.isEmpty else { return [] }
        var chunks: [[Int]] = []
        var i = 0
        while i < indices.count {
            let end = min(indices.count, i + size)
            chunks.append(Array(indices[i..<end]))
            i = end
        }
        return chunks
    }

    private func slidingContext(cues: [SubtitleCue], chunkIndices: [Int]) -> ([String], [String]) {
        guard let first = chunkIndices.first, let last = chunkIndices.last else { return ([], []) }
        let prevStart = max(0, first - 3)
        let prev = prevStart < first ? cues[prevStart..<first].map { "\($0.sourceText) → \($0.targetText)" } : []
        let nextEnd = min(cues.count, last + 1 + 2)
        let next = (last + 1) < nextEnd ? cues[(last + 1)..<nextEnd].map { "\($0.sourceText) → \($0.targetText)" } : []
        return (prev, next)
    }
}
