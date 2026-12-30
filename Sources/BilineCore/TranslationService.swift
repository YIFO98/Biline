import Foundation
import CryptoKit

// MARK: - HTTP Transport Protocol (Mockable for Zero-Cost Offline Tests)

public struct HTTPResponseData: Sendable {
    public let statusCode: Int
    public let body: Data

    public init(statusCode: Int, body: Data) {
        self.statusCode = statusCode
        self.body = body
    }
}

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> HTTPResponseData
}

public struct URLSessionHTTPTransport: HTTPTransport {
    public init() {}

    public func send(_ request: URLRequest) async throws -> HTTPResponseData {
        #if BILINE_OFFLINE_TESTS
        throw URLError(.notConnectedToInternet)
        #else
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        return HTTPResponseData(statusCode: code, body: data)
        #endif
    }
}

// MARK: - Translation Errors & Progress

public enum TranslationError: LocalizedError, Sendable {
    case missingAPIKey(TranslationProvider)
    case budgetExceeded(currentUSD: Double, limitUSD: Double)
    case cacheInvalidatedRequiresApproval(chunkIndex: Int)
    case pendingReceiptRequiresReconciliation(scopeKey: String)
    case duplicateRequestInFlight(scopeKey: String)
    case rateLimited(chunkIndex: Int, totalChunks: Int, detail: String)
    case httpFailure(statusCode: Int, chunkIndex: Int, detail: String)
    case malformedJSON(chunkIndex: Int, detail: String)

    public static func describeHTTP429Body(_ body: Data, providerLabel: String) -> String {
        let rawText = LogRedactor.redact(String(decoding: body.prefix(600), as: UTF8.self))
        let low = rawText.lowercased()
        if low.contains("resource_exhausted")
            || low.contains("insufficient_quota")
            || low.contains("exceeded your current quota")
            || low.contains("quota")
            || low.contains("billing") {
            return "\(providerLabel) API 本月额度或配额已达上限（HTTP 429 Quota Exceeded），请切换另一引擎或检查官方账单额度"
        }
        return "\(providerLabel) 请求触发短时并发限流（HTTP 429 Rate Limit），请稍后重试"
    }

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let p):
            return "未配置 \(p.displayName) API Key，请在「设置 › 翻译引擎」填入并存入 macOS 钥匙串。"
        case .budgetExceeded(let cur, let limit):
            return String(format: "本月累计费用 $%.3f 已达到预算熔断上限 $%.2f，已自动暂停防超支。", cur, limit)
        case .cacheInvalidatedRequiresApproval(let idx):
            return "第 \(idx + 1) 块的稿件、缓存或费用上界已变化，请重新确认报价。"
        case .pendingReceiptRequiresReconciliation:
            return "存在未收到明确回执的超时或中断请求，已冻结预留额度并阻止无提示重复请求；请先在「设置 › 预算与账单」核对回执后再继续。"
        case .duplicateRequestInFlight:
            return "相同分段请求正在发送中，已阻止跨窗口重复发送与双重计费。"
        case .rateLimited(let idx, let total, let detail):
            if total <= 1 {
                return "\(detail)（已完成进度已安全保留，可切换另一引擎后重试）。"
            }
            return "第 \(idx + 1)/\(total) 块中止：\(detail)（已完成块可复用，未完成请求可切换引擎或稍后重试）。"
        case .httpFailure(let code, let idx, let detail):
            return "第 \(idx + 1) 块请求失败（HTTP \(code)），已完成块已安全落盘：\(detail)"
        case .malformedJSON(let idx, let detail):
            return "第 \(idx + 1) 块译文结构解析失败：\(detail)"
        }
    }
}

public struct TranslationRunSummary: Sendable {
    public var cueRevision: Double? = nil
    public var translatedCuesCount: Int
    public var cacheHitChunks: Int
    public var apiCalledChunks: Int
    public var totalInputTokens: Int
    public var totalCachedInputTokens: Int
    public var totalOutputTokens: Int
    public var actualCostUSD: Double
    public var savedByCacheUSD: Double
}

public struct TranslationProgressUpdate: Sendable {
    public var completedChunks: Int
    public var totalChunks: Int
    public var completedCues: Int
    public var totalCues: Int
    public var currentRangeLabel: String
    public var latestCueId: UUID?
    public var updatedCues: [SubtitleCue]?
    /// The revision committed with this chunk. A starting notification owns no revision.
    public var committedRevision: Double? = nil
    public var cacheHits: Int
    public var actualCostUSD: Double
    public var savedByCacheUSD: Double
    public var isStartingChunk: Bool
    public var message: String

    public init(
        completedChunks: Int,
        totalChunks: Int,
        completedCues: Int = 0,
        totalCues: Int = 0,
        currentRangeLabel: String = "",
        latestCueId: UUID? = nil,
        updatedCues: [SubtitleCue]? = nil,
        committedRevision: Double? = nil,
        cacheHits: Int = 0,
        actualCostUSD: Double = 0,
        savedByCacheUSD: Double = 0,
        isStartingChunk: Bool = false,
        message: String
    ) {
        self.completedChunks = completedChunks
        self.totalChunks = totalChunks
        self.completedCues = completedCues
        self.totalCues = totalCues
        self.currentRangeLabel = currentRangeLabel
        self.latestCueId = latestCueId
        self.updatedCues = updatedCues
        self.committedRevision = committedRevision
        self.cacheHits = cacheHits
        self.actualCostUSD = actualCostUSD
        self.savedByCacheUSD = savedByCacheUSD
        self.isStartingChunk = isStartingChunk
        self.message = message
    }
}

// MARK: - Dual-Engine Context-Aware Translation Pipeline with SHA-256 Anti-Double-Billing Shield

// Translation and editorial responses must use the same ID policy. Never
// silently assign a duplicate or a missing ID by its position in the array.
enum SubtitleBatch {
    static func ordered(_ items: [[String: Any]], expectedCount: Int, chunk: Int) throws -> [[String: Any]] {
        func malformed() -> TranslationError {
            .malformedJSON(chunkIndex: chunk, detail: "期望 \(expectedCount) 条有效字幕，实际收到 \(items.count) 条，编号缺失、重复或不连续")
        }
        guard expectedCount > 0 else {
            guard expectedCount == 0 && items.isEmpty else { throw malformed() }
            return []
        }
        guard items.count >= expectedCount else { throw malformed() }
        var byID: [Int: [String: Any]] = [:]
        for item in items {
            let id: Int?
            if let number = item["id"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                id = Int(number.stringValue)
            } else if let value = item["id"] as? String {
                id = Int(value.trimmingCharacters(in: .whitespaces))
            } else {
                id = nil
            }
            guard let id, byID[id] == nil else { throw malformed() }
            byID[id] = item
        }
        // Tolerate extra context after a complete local 0- or 1-based set.
        // Absolute cue numbers are safe only as a complete contiguous sequence.
        let first = byID[0] != nil ? 0 : (byID[1] != nil ? 1 : byID.keys.min() ?? -1)
        guard first >= 0, first <= Int.max - expectedCount,
              first <= 1 || items.count == expectedCount else { throw malformed() }
        return try (first..<(first + expectedCount)).map { id in
            guard let item = byID[id], let text = item["zh"] as? String,
                  !SegmentationAndQC.sanitizeSingleLine(text).isEmpty else { throw malformed() }
            return item
        }
    }

    static func checkedIndices(_ indices: [Int]?, cues: [SubtitleCue]) -> [Int] {
        guard let indices else { return Array(cues.indices) }
        var seen: Set<Int> = []
        return indices.filter { cues.indices.contains($0) && seen.insert($0).inserted }.sorted()
    }
}

public final class TranslationPipeline: @unchecked Sendable {
    private let store: SQLiteStore
    private let keyStore: APIKeyStore
    private let transport: HTTPTransport

    public init(store: SQLiteStore, keyStore: APIKeyStore, transport: HTTPTransport = URLSessionHTTPTransport()) {
        self.store = store
        self.keyStore = keyStore
        self.transport = transport
    }

    // MARK: Content Fingerprinting (SHA-256)

    public static func glossaryFingerprint(_ entries: [GlossaryEntry]) -> String {
        let canonical = entries
            .sorted { $0.sourceTerm < $1.sourceTerm }
            .map { "\($0.sourceTerm)=\($0.targetTerm):\($0.policy.rawValue)" }
            .joined(separator: "|")
        return sha256Hex(canonical)
    }

    public static func chunkHash(
        sourceLines: [String],
        prevContext: [String],
        nextContext: [String],
        videoSummary: String,
        glossaryHash: String,
        provider: TranslationProvider,
        modelId: String,
        targetLanguage: String,
        maxZhChars: Int
    ) -> String {
        let joined = [
            "v1",
            provider.rawValue,
            modelId,
            targetLanguage,
            String(maxZhChars),
            glossaryHash,
            videoSummary,
            "PREV:" + prevContext.joined(separator: "\n"),
            "SRC:" + sourceLines.joined(separator: "\n"),
            "NEXT:" + nextContext.joined(separator: "\n"),
        ].joined(separator: "\u{1E}")
        return sha256Hex(joined)
    }

    public static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func isEnglishTarget(_ targetLanguage: String) -> Bool {
        TranslationTargetLanguage.from(code: targetLanguage) == .en
    }

    public static func effectiveSummary(_ summary: String, title: String) -> String {
        summary.isEmpty ? "视频标题：\(title)。请保持口语化影视字幕风格，简洁自然、避免翻译腔。" : summary
    }

    public static func maxOutputTokenCap(provider: TranslationProvider, expectedCount: Int) -> Int {
        let safeN = max(1, expectedCount)
        switch provider {
        case .openAI:
            return min(4_096, max(128, safeN * 85))
        case .gemini:
            return min(8_192, max(192, safeN * 125))
        }
    }

    public static func estimatePromptTokenCount(_ text: String) -> Int {
        var ascii = 0
        var nonAscii = 0
        for scalar in text.unicodeScalars {
            if scalar.isASCII {
                ascii += 1
            } else {
                nonAscii += 1
            }
        }
        return max(1, Int((Double(ascii) * 0.28 + Double(nonAscii) * 0.72).rounded(.up)))
    }

    // MARK: Pre-Call Cost Estimation (Cost Gate)

    public func estimateCost(
        cues: [SubtitleCue],
        indicesToTranslate: [Int]? = nil,
        videoSummary: String,
        glossary: [GlossaryEntry],
        provider: TranslationProvider,
        modelId: String,
        targetLanguage: String = "zh-Hans",
        maxZhChars: Int = 20,
        maxSourceChars: Int = 46,
        chunkSize: Int = 25,
        storeAsAlternateOnly: Bool = false,
        forceBypassCache: Bool = false
    ) -> CostEstimate {
        let pricing = ModelPricing.find(provider: provider, modelId: modelId)
        let targetIndices = SubtitleBatch.checkedIndices(indicesToTranslate, cues: cues).filter {
            storeAsAlternateOnly || !cues[$0].isProtectedFromAutomatedOverwrite
        }
        let chunks = makeIndexChunks(targetIndices, size: max(1, chunkSize))
        let gHash = Self.glossaryFingerprint(glossary)

        var cachedChunks = 0
        var cachedCues = 0
        var estIn = 0
        var estOut = 0
        var savedUSD = 0.0
        var inputKeys = ["direct", targetLanguage, String(storeAsAlternateOnly), String(forceBypassCache)]
        var quotedPaidIds: [UUID] = []
        var quotedCachedIds: [UUID] = []

        for chunk in chunks {
            let srcLines = chunk.map { cues[$0].sourceText }
            let (prevCtx, nextCtx) = slidingContext(cues: cues, chunkIndices: chunk)
            let hash = Self.chunkHash(
                sourceLines: srcLines,
                prevContext: prevCtx,
                nextContext: nextCtx,
                videoSummary: videoSummary,
                glossaryHash: gHash,
                provider: provider,
                modelId: modelId,
                targetLanguage: targetLanguage,
                maxZhChars: maxZhChars
            )
            let prompt = buildStructuredPrompt(
                sourceLines: srcLines,
                prevContext: prevCtx,
                nextContext: nextCtx,
                summary: videoSummary,
                glossary: glossary,
                targetLanguage: targetLanguage,
                maxZhChars: maxZhChars,
                maxSourceChars: maxSourceChars,
                strictRepairReminder: false
            )
            inputKeys.append(TaskLifecycleGuards.textFingerprint([prompt.system, prompt.user]))
            let chunkInTok = Self.estimatePromptTokenCount(prompt.system) + Self.estimatePromptTokenCount(prompt.user) + 80
            let chunkOutTok = Self.maxOutputTokenCap(provider: provider, expectedCount: chunk.count)

            if !forceBypassCache, let cached = store.lookupTranslationCache(hash: hash), cached.translations.count == chunk.count {
                cachedChunks += 1
                cachedCues += chunk.count
                quotedCachedIds.append(contentsOf: chunk.map { cues[$0].id })
                savedUSD += max(cached.savedCostHintUSD, pricing.costUSD(inputTokens: chunkInTok, cachedInputTokens: 0, outputTokens: chunkOutTok))
            } else {
                estIn += chunkInTok
                estOut += chunkOutTok
                quotedPaidIds.append(contentsOf: chunk.map { cues[$0].id })
            }
        }

        let estCost = pricing.costUSD(inputTokens: estIn, cachedInputTokens: 0, outputTokens: estOut)
        return CostEstimate(
            provider: provider,
            modelId: modelId,
            totalCues: targetIndices.count,
            cachedCues: cachedCues,
            cuesToTranslate: max(0, targetIndices.count - cachedCues),
            totalChunks: chunks.count,
            cachedChunks: cachedChunks,
            estimatedInputTokens: estIn,
            estimatedOutputTokens: estOut,
            estimatedCostUSD: estCost,
            savedByCacheUSD: savedUSD,
            targetCueIds: targetIndices.map { cues[$0].id },
            approvedChunkSize: max(1, chunkSize),
            quotedPaidCueIds: quotedPaidIds,
            quotedCachedCueIds: quotedCachedIds,
            requestFingerprint: TaskLifecycleGuards.textFingerprint(inputKeys)
        )
    }

    // MARK: Run Chunked Context Translation with Atomic Checkpointing

    public func translateCues(
        project: BilineProject,
        cues: [SubtitleCue],
        indicesToTranslate: [Int]? = nil,
        glossary: [GlossaryEntry],
        provider: TranslationProvider,
        modelId: String,
        settings: AppSettings,
        storeAsAlternateOnly: Bool = false,
        forceBypassCache: Bool = false,
        allowPaidNetworkCalls: Bool = true,
        authorizedPaidCueIds: Set<UUID>? = nil,
        verifyAttemptCost: (@Sendable (_ chunkIndex: Int, _ expectedRevision: Double?, _ costUSD: Double) async throws -> Void)? = nil,
        expectedCueRevision: Double? = nil,
        onUsageSettled: (@Sendable (Double) -> Void)? = nil,
        onPendingReceiptMarked: (@Sendable () -> Void)? = nil,
        onProgress: (@Sendable (TranslationProgressUpdate) -> Void)? = nil
    ) async throws -> (cues: [SubtitleCue], summary: TranslationRunSummary) {
        let pricing = ModelPricing.find(provider: provider, modelId: modelId)
        let targetIndices = SubtitleBatch.checkedIndices(indicesToTranslate, cues: cues).filter {
            storeAsAlternateOnly || !cues[$0].isProtectedFromAutomatedOverwrite
        }
        guard !targetIndices.isEmpty else {
            return (cues, TranslationRunSummary(
                cueRevision: expectedCueRevision ?? store.cueRevision(for: project.id),
                translatedCuesCount: 0,
                cacheHitChunks: 0,
                apiCalledChunks: 0,
                totalInputTokens: 0,
                totalCachedInputTokens: 0,
                totalOutputTokens: 0,
                actualCostUSD: 0,
                savedByCacheUSD: 0
            ))
        }
        let chunks = makeIndexChunks(targetIndices, size: max(1, settings.chunkSizeCues))
        let gHash = Self.glossaryFingerprint(glossary)
        let maxZh = project.customStyle.maxChineseCharsPerLine
        let maxSrc = project.customStyle.maxSourceCharsPerLine
        let targetLanguage = project.targetLanguage
        let hashCharLimit = TranslationTargetLanguage.isCJKCompact(forCode: targetLanguage) ? maxZh : maxSrc
        let summaryText = Self.effectiveSummary(project.videoSummary, title: project.title)
        var revision = expectedCueRevision ?? store.cueRevision(for: project.id)

        var working = cues
        var cacheHits = 0
        var apiCalls = 0
        var totalIn = 0
        var totalCachedIn = 0
        var totalOut = 0
        var totalCost = 0.0
        var totalSaved = 0.0

        var completedCuesCount = 0

        for (chunkPos, chunk) in chunks.enumerated() {
            try Task.checkCancellation()

            let firstCueNo = (chunk.first ?? 0) + 1
            let lastCueNo = (chunk.last ?? 0) + 1
            let rangeLabel = firstCueNo == lastCueNo ? "#\(firstCueNo)" : "#\(firstCueNo)–#\(lastCueNo)"
            let latestId = chunk.last.flatMap { $0 < working.count ? working[$0].id : nil }

            let srcLines = chunk.map { working[$0].sourceText }
            let (prevCtx, nextCtx) = slidingContext(cues: working, chunkIndices: chunk)
            let hash = Self.chunkHash(
                sourceLines: srcLines,
                prevContext: prevCtx,
                nextContext: nextCtx,
                videoSummary: summaryText,
                glossaryHash: gHash,
                provider: provider,
                modelId: modelId,
                targetLanguage: targetLanguage,
                maxZhChars: hashCharLimit
            )

            // 1. Check SHA-256 Idempotent Cache -> $0 Reuse (unless force retranslate requested)
            if !forceBypassCache, let cached = store.lookupTranslationCache(hash: hash), cached.translations.count == chunk.count {
                applyTranslations(
                    cached.translations,
                    to: &working,
                    indices: chunk,
                    provider: provider,
                    modelId: modelId,
                    hash: hash,
                    alternateOnly: storeAsAlternateOnly
                )
                cacheHits += 1
                completedCuesCount += chunk.count
                totalSaved += cached.savedCostHintUSD
                let cachedCueIds = chunk.map { working[$0].id }
                revision = try store.saveCuesAdvancingCheckpoint(
                    working,
                    for: project.id,
                    expectedRevision: revision,
                    completedCueIds: cachedCueIds
                )
                onProgress?(TranslationProgressUpdate(
                    completedChunks: chunkPos + 1,
                    totalChunks: chunks.count,
                    completedCues: completedCuesCount,
                    totalCues: targetIndices.count,
                    currentRangeLabel: rangeLabel,
                    latestCueId: latestId,
                    updatedCues: working,
                    committedRevision: revision,
                    cacheHits: cacheHits,
                    actualCostUSD: totalCost,
                    savedByCacheUSD: totalSaved,
                    isStartingChunk: false,
                    message: "第 \(chunkPos + 1)/\(chunks.count) 块（\(rangeLabel)）命中缓存 · $0.00 复用"
                ))
                continue
            }

            if !allowPaidNetworkCalls {
                throw TranslationError.cacheInvalidatedRequiresApproval(chunkIndex: chunkPos)
            }
            let chunkCueIds = chunk.map { working[$0].id }
            if let authorizedPaidCueIds, !chunkCueIds.allSatisfy({ authorizedPaidCueIds.contains($0) }) {
                throw TranslationError.cacheInvalidatedRequiresApproval(chunkIndex: chunkPos)
            }

            // 2. Verify API Key only when a live request is actually needed
            guard let key = keyStore.loadKey(for: provider), !key.isEmpty else {
                throw TranslationError.missingAPIKey(provider)
            }

            // 3. Re-verify live project revision & cue protection before sending/retrying (`P0-A`/`P0-B`)
            let expectedRevForAttempt = revision
            let attemptStore = store
            let attemptProjectId = project.id
            let attemptAlternateOnly = storeAsAlternateOnly
            try TaskLifecycleGuards.verifyTargetCuesStillWritable(
                in: attemptStore,
                projectId: attemptProjectId,
                expectedRevision: expectedRevForAttempt,
                cueIds: chunkCueIds,
                alternateOnly: attemptAlternateOnly
            )

            // 4. Re-check budget before every live chunk (full prompt + glossary + context + maxOutputTokens cap)
            let chunkPricing = ModelPricing.find(provider: provider, modelId: modelId)
            func estimateSubRangeCost(_ range: Range<Int>, _ strict: Bool) -> Double {
                let selection = Array(chunk[range])
                let (prev, next) = self.slidingContext(cues: working, chunkIndices: selection)
                let prompt = self.buildStructuredPrompt(
                    sourceLines: selection.map { working[$0].sourceText },
                    prevContext: strict ? [] : prev,
                    nextContext: strict ? [] : next,
                    summary: summaryText,
                    glossary: glossary,
                    targetLanguage: targetLanguage,
                    maxZhChars: maxZh,
                    maxSourceChars: maxSrc,
                    strictRepairReminder: strict
                )
                let fullInTok = Self.estimatePromptTokenCount(prompt.system) + Self.estimatePromptTokenCount(prompt.user) + 80
                let fullOutTok = Self.maxOutputTokenCap(provider: provider, expectedCount: selection.count)
                return chunkPricing.costUSD(inputTokens: fullInTok, cachedInputTokens: 0, outputTokens: fullOutTok)
            }
            try store.checkBudget(settings.monthlyBudgetLimitUSD, reserving: estimateSubRangeCost(0..<chunk.count, false))

            onProgress?(TranslationProgressUpdate(
                completedChunks: chunkPos,
                totalChunks: chunks.count,
                completedCues: completedCuesCount,
                totalCues: targetIndices.count,
                currentRangeLabel: rangeLabel,
                latestCueId: chunk.first.flatMap { $0 < working.count ? working[$0].id : nil },
                updatedCues: nil,
                cacheHits: cacheHits,
                actualCostUSD: totalCost,
                savedByCacheUSD: totalSaved,
                isStartingChunk: true,
                message: "正在翻译 \(rangeLabel)（第 \(chunkPos + 1)/\(chunks.count) 块）…"
            ))

            let recovery = BatchRecovery(store: store, project: project, provider: provider, modelId: modelId,
                                         budget: settings.monthlyBudgetLimitUSD, bypass: forceBypassCache, editorial: false)
            let callResult = try await recovery.run(
                hash: hash,
                cues: chunk.map { working[$0] },
                estimateCost: estimateSubRangeCost,
                beforeAttempt: { range in
                    let subCueIds = Array(chunkCueIds[range])
                    try TaskLifecycleGuards.verifyTargetCuesStillWritable(
                        in: attemptStore,
                        projectId: attemptProjectId,
                        expectedRevision: expectedRevForAttempt,
                        cueIds: subCueIds,
                        alternateOnly: attemptAlternateOnly
                    )
                },
                onUsageSettled: onUsageSettled,
                onPendingReceiptMarked: onPendingReceiptMarked
            ) { range, strict in
                // Every actual attempt, including repairs and bisected children, uses the same
                // prompt bound as the SQLite hold. Rejection releases that hold before any I/O.
                try await verifyAttemptCost?(chunkPos, expectedRevForAttempt, estimateSubRangeCost(range, strict))
                let selection = Array(chunk[range])
                let (prev, next) = self.slidingContext(cues: working, chunkIndices: selection)
                let prompt = self.buildStructuredPrompt(
                    sourceLines: selection.map { working[$0].sourceText },
                    prevContext: strict ? [] : prev, nextContext: strict ? [] : next,
                    summary: summaryText, glossary: glossary,
                    targetLanguage: targetLanguage,
                    maxZhChars: maxZh,
                    maxSourceChars: maxSrc,
                    strictRepairReminder: strict
                )
                return try await self.executeProviderCall(
                    provider: provider, modelId: modelId, apiKey: key, baseURL: settings.openAIBaseURL,
                    prompt: prompt, expectedCount: selection.count, chunkIndex: chunkPos, totalChunks: chunks.count
                )
            }
            totalSaved += callResult.reusedUSD

            let chunkCost = callResult.usageSettleable
                ? pricing.costUSD(
                    inputTokens: callResult.inputTokens,
                    cachedInputTokens: callResult.cachedInputTokens,
                    outputTokens: callResult.outputTokens
                )
                : 0.0

            // 5. Atomic Commit: Cache + Cues + Usage Ledger (keep reservation 'unknown' if usage was missing/incomplete!)
            applyTranslations(
                callResult.items,
                to: &working,
                indices: chunk,
                provider: provider,
                modelId: modelId,
                hash: hash,
                alternateOnly: storeAsAlternateOnly
            )
            let usage: UsageRecord? = (callResult.recorded || !callResult.usageSettleable) ? nil : UsageRecord(
                projectId: project.id,
                projectTitle: project.title,
                provider: provider.rawValue,
                modelId: modelId,
                inputTokens: callResult.inputTokens,
                cachedInputTokens: callResult.cachedInputTokens,
                outputTokens: callResult.outputTokens,
                costUSD: chunkCost,
                savedUSD: 0
            )
            let unknownDetail: String? = (!callResult.recorded && !callResult.usageSettleable)
                ? "HTTP 200 有效译文缺少完整可核算的 token 用量回执，已保留费用占用待人工核销"
                : nil
            do {
                revision = try store.saveTranslationCheckpoint(
                    hash: hash, provider: provider, modelId: modelId, translations: callResult.items,
                    costUSD: chunkCost + callResult.reusedUSD, cues: working, projectId: project.id, revision: revision,
                    usage: usage,
                    reservationId: callResult.unsettledReservationId,
                    markReservationUnknownDetail: unknownDetail,
                    completedCueIds: chunkCueIds
                )
                if let usage { onUsageSettled?(usage.costUSD) }
                else if unknownDetail != nil { onPendingReceiptMarked?() }
            } catch let writeErr as SQLiteStore.ProjectWriteError {
                // `saveTranslationCheckpoint` commits usage/pending receipt inside SQLite BEFORE throwing conflict/deleted (`F29`/`F30`).
                if let usage { onUsageSettled?(usage.costUSD) }
                else if unknownDetail != nil { onPendingReceiptMarked?() }
                throw writeErr
            }

            apiCalls += 1
            completedCuesCount += chunk.count
            totalIn += callResult.inputTokens + callResult.rejectedUsage.input
            totalCachedIn += callResult.cachedInputTokens + callResult.rejectedUsage.cached
            totalOut += callResult.outputTokens + callResult.rejectedUsage.output
            totalCost += chunkCost + callResult.rejectedUsage.cost(pricing)

            onProgress?(TranslationProgressUpdate(
                completedChunks: chunkPos + 1,
                totalChunks: chunks.count,
                completedCues: completedCuesCount,
                totalCues: targetIndices.count,
                currentRangeLabel: rangeLabel,
                latestCueId: latestId,
                updatedCues: working,
                committedRevision: revision,
                cacheHits: cacheHits,
                actualCostUSD: totalCost,
                savedByCacheUSD: totalSaved,
                isStartingChunk: false,
                message: String(format: "已完成 %d/%d 句（%d/%d 块）· 实花 $%.4f", completedCuesCount, targetIndices.count, chunkPos + 1, chunks.count, totalCost)
            ))
        }

        if totalSaved > 0 {
            try? store.appendUsage(UsageRecord(
                projectId: project.id,
                projectTitle: project.title,
                provider: provider.rawValue,
                modelId: modelId,
                costUSD: 0,
                savedUSD: totalSaved
            ))
        }

        let runSummary = TranslationRunSummary(
            cueRevision: revision,
            translatedCuesCount: targetIndices.count,
            cacheHitChunks: cacheHits,
            apiCalledChunks: apiCalls,
            totalInputTokens: totalIn,
            totalCachedInputTokens: totalCachedIn,
            totalOutputTokens: totalOut,
            actualCostUSD: totalCost,
            savedByCacheUSD: totalSaved
        )
        return (working, runSummary)
    }

    // MARK: Provider HTTP Implementations (OpenAI & Gemini Structured JSON)

    private typealias ProviderCallResult = BatchResponse<String>

    private func executeProviderCall(
        provider: TranslationProvider,
        modelId: String,
        apiKey: String,
        baseURL: String,
        prompt: (system: String, user: String),
        expectedCount: Int,
        chunkIndex: Int,
        totalChunks: Int
    ) async throws -> ProviderCallResult {
        switch provider {
        case .openAI:
            return try await callOpenAI(
                modelId: modelId,
                apiKey: apiKey,
                baseURL: baseURL,
                prompt: prompt,
                expectedCount: expectedCount,
                chunkIndex: chunkIndex,
                totalChunks: totalChunks
            )
        case .gemini:
            return try await callGemini(
                modelId: modelId,
                apiKey: apiKey,
                prompt: prompt,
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
        expectedCount: Int,
        chunkIndex: Int,
        totalChunks: Int
    ) async throws -> ProviderCallResult {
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
                    "name": "subtitle_translation_batch",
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
                                    ],
                                    "required": ["id", "zh"],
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
        req.timeoutInterval = 90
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

        return try ProviderCallResult.decode(resp.body, provider: .openAI, chunk: chunkIndex) { text in
            try Self.parseTranslatedItemsStatic(from: text, expectedCount: expectedCount, chunkIndex: chunkIndex)
        }
    }

    private func callGemini(
        modelId: String,
        apiKey: String,
        prompt: (system: String, user: String),
        expectedCount: Int,
        chunkIndex: Int,
        totalChunks: Int
    ) async throws -> ProviderCallResult {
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
                            ],
                            "required": ["id", "zh"],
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
        req.timeoutInterval = 90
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

        return try ProviderCallResult.decode(resp.body, provider: .gemini, chunk: chunkIndex) { text in
            try Self.parseTranslatedItemsStatic(from: text, expectedCount: expectedCount, chunkIndex: chunkIndex)
        }
    }

    // MARK: Helpers

    private func buildStructuredPrompt(
        sourceLines: [String],
        prevContext: [String],
        nextContext: [String],
        summary: String,
        glossary: [GlossaryEntry],
        targetLanguage: String = "zh-Hans",
        maxZhChars: Int,
        maxSourceChars: Int = 46,
        strictRepairReminder: Bool = false
    ) -> (system: String, user: String) {
        let glossaryBlock: String
        if glossary.isEmpty {
            glossaryBlock = "（无额外术语约束）"
        } else {
            glossaryBlock = glossary.map { g in
                "- \(g.sourceTerm) => \(g.targetTerm) [\(g.policy.label)]"
            }.joined(separator: "\n")
        }

        let repairExtra = strictRepairReminder
            ? "\n重要提醒：items 数组长度必须精确等于 \(sourceLines.count)，id 严格从 0 到 \(sourceLines.count - 1)，禁止增删条数！"
            : ""

        let targetLang = TranslationTargetLanguage.from(code: targetLanguage)
        let langPromptName = TranslationTargetLanguage.promptName(forCode: targetLanguage)
        let isCJKLimit = TranslationTargetLanguage.isCJKCompact(forCode: targetLanguage)
        let system: String
        switch targetLang {
        case .zhHans, .none:
            system = """
            你是专业影视与视频创作者字幕译者。请将给定视频字幕精确翻译为自然、紧凑、有口语节奏的简体中文。
            规则：
            1. 严格 1:1 翻译【目标字幕条目】中的全部 \(sourceLines.count) 条（id 严格为 0 到 \(sourceLines.count - 1)），不合并、不拆分、不漏译，绝不把背景语境放进 items。
            2. 【严格单行】每条中文必须控制在 \(maxZhChars) 个汉字以内、单行完整表达，严禁在 zh 内输出任何换行符（\\n），拒绝生硬翻译腔。
            3. 严格遵守术语表：标为「保留原词」的英文专名保持原文不翻；标为「强制统一」的必须采用指定译法。
            4. 仅输出 JSON 对象 {"items":[{"id":0,"zh":"..."}]}，items 长度必须正好为 \(sourceLines.count)。\(repairExtra)
            """
        case .en:
            system = """
            你是专业影视与双语视频字幕译者。请将给定的字幕精确翻译为自然、地道、紧凑的单行英文字幕。
            规则：
            1. 严格 1:1 翻译【目标字幕条目】中的全部 \(sourceLines.count) 条（id 严格为 0 到 \(sourceLines.count - 1)），不合并、不拆分、不漏译，绝不把背景语境放进 items。
            2. 【严格单行】每条英文必须控制在 \(maxSourceChars) 个字符以内、口语自然流畅、拒绝中式直译，严禁输出任何换行符（\\n）。
            3. 严格遵守术语表：品牌词、专名与英文缩写（如 DOU+、Kling、Higgsfield）保持准确英文表达。
            4. 仅输出 JSON 对象 {"items":[{"id":0,"zh":"<English subtitle>"}]}（沿用 zh 键名存放英文译文），items 长度必须正好为 \(sourceLines.count)。\(repairExtra)
            """
        default:
            let limitRule = isCJKLimit
                ? "控制在 \(maxZhChars) 字以内"
                : "控制在 \(maxSourceChars) 个字符以内"
            system = """
            你是专业影视与双语视频字幕译者。请将给定的字幕精确翻译为自然、地道、紧凑的单行\(langPromptName)字幕。
            规则：
            1. 严格 1:1 翻译【目标字幕条目】中的全部 \(sourceLines.count) 条（id 严格为 0 到 \(sourceLines.count - 1)），不合并、不拆分、不漏译，绝不把背景语境放进 items。
            2. 【严格单行】每条译文\(limitRule)、口语自然流畅，严禁输出任何换行符（\\n）。
            3. 严格遵守术语表中的专名与译法约定。
            4. 仅输出 JSON 对象 {"items":[{"id":0,"zh":"<\(langPromptName)字幕>"}]}（沿用 zh 键名存放译文），items 长度必须正好为 \(sourceLines.count)。\(repairExtra)
            """
        }

        let indexedSrc = sourceLines.enumerated().map { "[\($0.offset)] \($0.element)" }.joined(separator: "\n")
        var contextParts: [String] = []
        if !prevContext.isEmpty {
            contextParts.append("前一句语境（仅供理解衔接，切勿翻译输出）：“\(prevContext.joined(separator: " "))”")
        }
        if !nextContext.isEmpty {
            contextParts.append("后一句语境（仅供理解衔接，切勿翻译输出）：“\(nextContext.joined(separator: " "))”")
        }
        let contextSection = contextParts.isEmpty ? "" : "\n【前后语境参考（严禁放进输出）】\n" + contextParts.joined(separator: "\n") + "\n"

        let user = """
        【全片背景摘要】
        \(summary)

        【术语表】
        \(glossaryBlock)\(contextSection)
        【目标字幕条目（共 \(sourceLines.count) 条，仅翻译以下 id 0...\(sourceLines.count - 1)】
        \(indexedSrc)
        """
        return (system, user)
    }

    public static func parseTranslatedItemsStatic(from jsonText: String, expectedCount: Int, chunkIndex: Int) throws -> [String] {
        guard let data = jsonText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = obj["items"] as? [[String: Any]] else {
            throw TranslationError.malformedJSON(chunkIndex: chunkIndex, detail: "返回文本不是合法的 items JSON")
        }
        return try SubtitleBatch.ordered(items, expectedCount: expectedCount, chunk: chunkIndex)
            .map { SegmentationAndQC.sanitizeSingleLine($0["zh"] as? String ?? "") }
    }

    private func applyTranslations(
        _ lines: [String],
        to cues: inout [SubtitleCue],
        indices: [Int],
        provider: TranslationProvider,
        modelId: String,
        hash: String,
        alternateOnly: Bool
    ) {
        let engineKey = "\(provider.rawValue):\(modelId)"
        for (offset, cueIdx) in indices.enumerated() where cueIdx < cues.count && offset < lines.count {
            let text = lines[offset]
            cues[cueIdx].altTranslations[engineKey] = text
            let isProtected = cues[cueIdx].isProtectedFromAutomatedOverwrite
            if !alternateOnly && !isProtected {
                cues[cueIdx].targetText = text
                cues[cueIdx].lastEngineUsed = engineKey
                cues[cueIdx].chunkHash = hash
                cues[cueIdx].flags.remove(.glossaryAffected)
            }
        }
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
        let prev = prevStart < first ? cues[prevStart..<first].map(\.sourceText) : []
        let nextEnd = min(cues.count, last + 1 + 2)
        let next = (last + 1) < nextEnd ? cues[(last + 1)..<nextEnd].map(\.sourceText) : []
        return (prev, next)
    }

    private func estimateTokens(_ text: String) -> Int {
        max(1, Int(Double(text.count) * 0.42))
    }

}

// MARK: - Live API Model Auto-Discovery ($0.00 Read-Only Model Catalog Sync)

public enum ModelDiscoveryError: LocalizedError, Sendable {
    case missingAPIKey(TranslationProvider)
    case invalidEndpoint(String)
    case httpFailure(provider: TranslationProvider, statusCode: Int, detail: String)
    case malformedPayload(provider: TranslationProvider)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let p):
            return "未填写 \(p.displayName) API Key，无法获取模型列表。"
        case .invalidEndpoint(let url):
            return "无效的 API 地址：\(url)"
        case .httpFailure(let p, let code, let detail):
            return "\(p.displayName) 模型探测失败（HTTP \(code)）：\(detail)"
        case .malformedPayload(let p):
            return "\(p.displayName) 返回的模型列表结构无法解析。"
        }
    }
}

public enum ModelDiscoveryService {

    public static func fetchAvailableModels(
        provider: TranslationProvider,
        apiKey: String,
        openAIBaseURL: String = "https://api.openai.com/v1",
        transport: HTTPTransport = URLSessionHTTPTransport()
    ) async throws -> [DiscoveredModel] {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw ModelDiscoveryError.missingAPIKey(provider)
        }

        switch provider {
        case .openAI:
            let cleanBase = openAIBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let url = URL(string: "\(cleanBase)/models") else {
                throw ModelDiscoveryError.invalidEndpoint(cleanBase)
            }
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.timeoutInterval = 20
            req.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")

            let resp = try await transport.send(req)
            guard (200..<300).contains(resp.statusCode) else {
                let err = LogRedactor.redact(String(decoding: resp.body.prefix(200), as: UTF8.self))
                throw ModelDiscoveryError.httpFailure(provider: .openAI, statusCode: resp.statusCode, detail: err)
            }
            return try parseOpenAIModelsJSON(resp.body)

        case .gemini:
            var allRawModels: [[String: Any]] = []
            var nextPageToken: String? = nil
            for _ in 0..<5 {
                var urlStr = "https://generativelanguage.googleapis.com/v1beta/models?pageSize=100"
                if let token = nextPageToken,
                   let encoded = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                    urlStr += "&pageToken=\(encoded)"
                }
                guard let url = URL(string: urlStr) else {
                    throw ModelDiscoveryError.invalidEndpoint("Gemini models")
                }
                var req = URLRequest(url: url)
                req.httpMethod = "GET"
                req.timeoutInterval = 20
                req.setValue(trimmedKey, forHTTPHeaderField: "x-goog-api-key")

                let resp = try await transport.send(req)
                guard (200..<300).contains(resp.statusCode) else {
                    let err = LogRedactor.redact(String(decoding: resp.body.prefix(200), as: UTF8.self))
                    throw ModelDiscoveryError.httpFailure(provider: .gemini, statusCode: resp.statusCode, detail: err)
                }
                guard let root = try? JSONSerialization.jsonObject(with: resp.body) as? [String: Any],
                      let pageList = root["models"] as? [[String: Any]] else {
                    throw ModelDiscoveryError.malformedPayload(provider: .gemini)
                }
                allRawModels.append(contentsOf: pageList)
                if let tok = root["nextPageToken"] as? String, !tok.isEmpty {
                    nextPageToken = tok
                } else {
                    break
                }
            }
            return parseGeminiModelsList(allRawModels)
        }
    }

    public static func parseOpenAIModelsJSON(_ data: Data) throws -> [DiscoveredModel] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]] else {
            throw ModelDiscoveryError.malformedPayload(provider: .openAI)
        }

        let excludedSubstrings = [
            "realtime", "audio", "tts", "image", "dall-e", "embedding",
            "moderation", "search", "codex", "instruct", "babbage",
            "davinci", "sora", "vision-preview", "omni-moderation", "diarize", "live",
            "healthcare", "medical", "finance", "legal"
        ]

        var results: [DiscoveredModel] = []
        var seen: Set<String> = []

        for item in list {
            guard let id = (item["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { continue }
            let low = id.lowercased()
            guard !seen.contains(low) else { continue }

            let isAudioASR = low == "whisper-1"
                || (low.contains("transcribe") && !low.contains("realtime") && !low.contains("diarize") && !low.contains("live"))
            let matchesChatFamily = low.range(of: #"^(gpt-\d|o\d|chatgpt-)"#, options: .regularExpression) != nil
            let isChatModel = matchesChatFamily
                && !excludedSubstrings.contains(where: { low.contains($0) })
                && !low.contains("transcribe")
                && !low.contains("whisper")

            guard isAudioASR || isChatModel else { continue }

            let isDatedSnapshot = low.range(of: #"-\d{4}-\d{2}-\d{2}"#, options: .regularExpression) != nil
            if isDatedSnapshot && !low.contains("latest") { continue }

            seen.insert(low)
            results.append(DiscoveredModel(
                id: id,
                displayName: openAIDisplayName(for: id, isAudioASR: isAudioASR),
                provider: .openAI,
                supportsTranslation: isChatModel,
                supportsAudioTranscription: isAudioASR,
                isRecommended: false,
                tierNote: openAITierNote(for: id, isAudioASR: isAudioASR)
            ))
        }

        var sorted = results.sorted { lhs, rhs in
            if lhs.supportsTranslation != rhs.supportsTranslation {
                return lhs.supportsTranslation
            }
            if lhs.supportsTranslation {
                return openAIChatSortKey(lhs.id) > openAIChatSortKey(rhs.id)
            } else {
                return openAIASRSortKey(lhs.id) > openAIASRSortKey(rhs.id)
            }
        }

        // Tag the #1 newest balanced translation model & #1 recommended ASR model
        if let recId = recommendedTranslationModel(for: .openAI, from: sorted),
           let recIdx = sorted.firstIndex(where: { $0.id == recId }) {
            sorted[recIdx].isRecommended = true
            if !sorted[recIdx].displayName.contains("推荐") {
                sorted[recIdx].displayName = "\(sorted[recIdx].id)（推荐 · 最新主力）"
            }
            // Bubble the recommended everyday workhorse to the very top of its generation
            if recIdx > 0 {
                let item = sorted.remove(at: recIdx)
                sorted.insert(item, at: 0)
            }
        }
        if let topASRIdx = sorted.firstIndex(where: \.supportsAudioTranscription) {
            sorted[topASRIdx].isRecommended = true
        }
        return sorted
    }

    public static func parseGeminiModelsJSON(_ data: Data) throws -> [DiscoveredModel] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["models"] as? [[String: Any]] else {
            throw ModelDiscoveryError.malformedPayload(provider: .gemini)
        }
        return parseGeminiModelsList(list)
    }

    private static func parseGeminiModelsList(_ list: [[String: Any]]) -> [DiscoveredModel] {
        let excludedSubstrings = [
            "embedding", "imagen", "veo", "aqa", "tts", "robotics",
            "computer-use", "deep-research", "gemma", "live",
            "native-audio", "image-generation", "-image", "exp-03-25",
            "customtools", "thinking-exp", "nano-banana", "banana"
        ]

        var results: [DiscoveredModel] = []
        var seen: Set<String> = []

        for item in list {
            guard let rawName = item["name"] as? String else { continue }
            let methods = item["supportedGenerationMethods"] as? [String] ?? []
            guard methods.contains("generateContent") else { continue }

            let id = rawName.hasPrefix("models/") ? String(rawName.dropFirst("models/".count)) : rawName
            let low = id.lowercased()
            guard low.hasPrefix("gemini-") else { continue }
            guard !low.hasPrefix("gemini-1.") && !low.hasPrefix("gemini-1-") else { continue }
            guard !excludedSubstrings.contains(where: { low.contains($0) }) else { continue }
            // Skip redundant generic aliases when concrete versions are present
            if low == "gemini-pro-latest" || low == "gemini-flash-latest" || low == "gemini-flash-lite-latest" || low == "gemini-helium" {
                continue
            }
            guard !seen.contains(low) else { continue }
            seen.insert(low)

            let isTranscribeDedicated = low.contains("transcribe")
            let apiDisplay = (item["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = geminiDisplayName(for: id, apiDisplay: apiDisplay)

            results.append(DiscoveredModel(
                id: id,
                displayName: label,
                provider: .gemini,
                supportsTranslation: !isTranscribeDedicated,
                supportsAudioTranscription: true,
                isRecommended: false,
                tierNote: geminiTierNote(for: id)
            ))
        }

        var sorted = results.sorted { lhs, rhs in
            geminiSortKey(lhs.id) > geminiSortKey(rhs.id)
        }

        if let topChatIdx = sorted.firstIndex(where: \.supportsTranslation) {
            sorted[topChatIdx].isRecommended = true
            if !sorted[topChatIdx].displayName.contains("推荐") {
                sorted[topChatIdx].displayName += " · 推荐"
            }
        }
        return sorted
    }

    public static func recommendedTranslationModel(for provider: TranslationProvider, from discovered: [DiscoveredModel]) -> String? {
        let pool = discovered.filter { $0.provider == provider && $0.supportsTranslation }
        guard !pool.isEmpty else { return nil }
        switch provider {
        case .openAI:
            // Find the highest major generation (e.g., 6 for gpt-6.*), then pick its balanced workhorse (terra > sol > luna > mini > first)
            let topMajor = pool.map { extractMajorMinor($0.id).0 }.max() ?? 0
            let genPool = pool.filter { extractMajorMinor($0.id).0 == topMajor }
            if let terra = genPool.first(where: { $0.id.lowercased().contains("terra") }) { return terra.id }
            if let mini = genPool.first(where: { $0.id.lowercased().contains("mini") }) { return mini.id }
            if let sol = genPool.first(where: { $0.id.lowercased().contains("sol") }) { return sol.id }
            if let luna = genPool.first(where: { $0.id.lowercased().contains("luna") }) { return luna.id }
            return genPool.first?.id ?? pool.first?.id
        case .gemini:
            if let helium = pool.first(where: { $0.id.lowercased() == "gemini-4-helium" }) { return helium.id }
            if let flash = pool.first(where: { $0.id.lowercased() == "gemini-3.8-flash" }) { return flash.id }
            return pool.first?.id
        }
    }

    public static func recommendedEditorialModel(for provider: TranslationProvider, from discovered: [DiscoveredModel]) -> String? {
        let pool = discovered.filter { $0.provider == provider && $0.supportsTranslation }
        guard !pool.isEmpty else { return nil }
        switch provider {
        case .openAI:
            // Prefer flagship editorial taste (sol > terra > pro > first) within newest generation
            let topMajor = pool.map { extractMajorMinor($0.id).0 }.max() ?? 0
            let genPool = pool.filter { extractMajorMinor($0.id).0 == topMajor }
            if let sol = genPool.first(where: { $0.id.lowercased().contains("sol") }) { return sol.id }
            if let terra = genPool.first(where: { $0.id.lowercased().contains("terra") }) { return terra.id }
            if let pro = genPool.first(where: { $0.id.lowercased().contains("pro") }) { return pro.id }
            return genPool.first?.id ?? pool.first?.id
        case .gemini:
            // Prefer Gemini 4 Neon (deep paragraph nuance & flow) > Carbon > Helium > Pro
            if let neon = pool.first(where: { $0.id.lowercased() == "gemini-4-neon" }) { return neon.id }
            if let carbon = pool.first(where: { $0.id.lowercased() == "gemini-4-carbon" }) { return carbon.id }
            if let helium = pool.first(where: { $0.id.lowercased() == "gemini-4-helium" }) { return helium.id }
            if let pro = pool.first(where: { $0.id.lowercased().contains("pro") }) { return pro.id }
            return pool.first?.id
        }
    }

    public static func recommendedASRModel(for engine: TranscriptionEngine, from discovered: [DiscoveredModel]) -> String? {
        switch engine {
        case .geminiAPI:
            let pool = discovered.filter { $0.provider == .gemini && $0.supportsAudioTranscription }
            // Prefer gemini-3.8-flash (battle-tested tight timestamps & low cost), then newest 4-helium, then transcribe
            if let f = pool.first(where: { $0.id == "gemini-3.8-flash" }) { return f.id }
            if let h = pool.first(where: { $0.id == "gemini-4-helium" }) { return h.id }
            if let t = pool.first(where: { $0.id.contains("transcribe") }) { return t.id }
            return pool.first?.id
        case .openAIWhisper:
            let pool = discovered.filter { $0.provider == .openAI && $0.supportsAudioTranscription }
            // Prefer whisper-1 for native word-level timestamps until deprecation, else newest gpt-transcribe
            if let w = pool.first(where: { $0.id == "whisper-1" }) { return w.id }
            if let g = pool.first(where: { $0.id == "gpt-transcribe" }) { return g.id }
            return pool.first?.id
        case .localWhisper, .localAppleSpeech:
            return nil
        }
    }

    // MARK: Semantic Version Ranking (Newest First!)

    private static func extractMajorMinor(_ id: String) -> (Int, Int) {
        let low = id.lowercased()
        if let range = low.range(of: #"(\d+)\.(\d+)"#, options: .regularExpression) {
            let parts = low[range].split(separator: ".")
            if parts.count == 2, let maj = Int(parts[0]), let min = Int(parts[1]) {
                return (maj, min)
            }
        }
        if let range = low.range(of: #"(?:gpt-|gemini-|o)(\d+)"#, options: .regularExpression) {
            let digits = low[range].filter(\.isNumber)
            if let maj = Int(digits) {
                return (maj, 0)
            }
        }
        return (0, 0)
    }

    private static func openAIChatSortKey(_ id: String) -> (Int, Int, Int, Int, String) {
        let low = id.lowercased()
        let (maj, min) = extractMajorMinor(low)
        let isGPT = low.hasPrefix("gpt-") ? 2 : (low.hasPrefix("o") ? 1 : 0)
        // Within the same major generation: rank terra/sol/luna balanced family cleanly ahead of ultra-expensive astra, and newer minor first
        let tierRank: Int
        if low.contains("terra") { tierRank = 85 }
        else if low.contains("sol") { tierRank = 75 }
        else if low.contains("luna") { tierRank = 65 }
        else if low.contains("mini") { tierRank = 60 }
        else if low.contains("astra") { tierRank = 50 }
        else if low.contains("nano") { tierRank = 45 }
        else if low.contains("pro") { tierRank = 35 }
        else if low.contains("preview") { tierRank = 10 }
        else { tierRank = 40 }
        return (isGPT, maj, tierRank, min, id)
    }

    private static func openAIASRSortKey(_ id: String) -> (Int, String) {
        let low = id.lowercased()
        if low == "whisper-1" { return (100, id) }
        if low == "gpt-transcribe" { return (90, id) }
        if low == "gpt-4o-transcribe" { return (80, id) }
        if low == "gpt-4o-mini-transcribe" { return (70, id) }
        return (50, id)
    }

    private static func geminiSortKey(_ id: String) -> (Int, Int, Int, Int, String) {
        let low = id.lowercased()
        let (maj, min) = extractMajorMinor(low)
        let stableBonus = low.contains("preview") ? 0 : 10
        // Gemini 4 elemental series ranking: Helium (latest everyday) > Neon (balanced depth) > Carbon (flagship) > Hydrogen > Argon
        let tierRank: Int
        if maj >= 4 {
            if low.contains("helium") { tierRank = 90 }
            else if low.contains("neon") { tierRank = 80 }
            else if low.contains("carbon") { tierRank = 70 }
            else if low.contains("hydrogen") { tierRank = 55 }
            else if low.contains("argon") { tierRank = 50 }
            else { tierRank = 60 }
        } else if low.contains("transcribe") {
            tierRank = 75
        } else if low.contains("omni") {
            tierRank = 25
        } else if low.contains("flash-lite") {
            tierRank = 45
        } else if low.contains("flash") {
            tierRank = 70
        } else if low.contains("pro") {
            tierRank = 60
        } else {
            tierRank = 30
        }
        return (maj, min, stableBonus, tierRank, id)
    }

    private static func openAIDisplayName(for id: String, isAudioASR: Bool) -> String {
        let low = id.lowercased()
        if isAudioASR {
            if low == "whisper-1" { return "whisper-1（词级时间戳 · 片头先试听）" }
            if low == "gpt-transcribe" { return "gpt-transcribe（最新高准确 · 自动对轴）" }
            if low == "gpt-4o-transcribe" { return "gpt-4o-transcribe（多语种 · 自动对轴）" }
            if low == "gpt-4o-mini-transcribe" { return "gpt-4o-mini-transcribe（轻量省钱 · 自动对轴）" }
            return id
        }
        if let exact = ModelPricing.catalog2026.first(where: { $0.provider == .openAI && $0.modelId == id }) {
            return exact.displayName
        }
        if low.contains("terra") { return "\(id)（最新均衡主力）" }
        if low.contains("sol") { return "\(id)（最新旗舰精译）" }
        if low.contains("luna") { return "\(id)（最新极省快翻）" }
        if low.contains("astra") { return "\(id)（顶级深度精译）" }
        if low.contains("mini") { return "\(id)（均衡省钱）" }
        if low.contains("nano") { return "\(id)（轻量快翻）" }
        if low.contains("pro") { return "\(id)（高阶精译）" }
        return id
    }

    private static func openAITierNote(for id: String, isAudioASR: Bool) -> String {
        let low = id.lowercased()
        if isAudioASR {
            if low == "whisper-1" { return "支持原生词级时间戳。发现片头缺口时，先试听再决定是否补听。" }
            if low == "gpt-transcribe" { return "OpenAI 最新一代转写；自动协商时间戳并用本机 Metal / 声纹强制对轴（$0 补轴）" }
            return "OpenAI 音频转写模型（按停顿短块切分并自动强制对轴）"
        }
        if low.contains("terra") { return "均衡主力：速度与口语自然度最佳，日常首选" }
        if low.contains("sol") { return "旗舰精译：复杂对白、文学与访谈表现更强" }
        if low.contains("luna") || low.contains("nano") { return "极省快翻：超低成本，适合长片快速出初稿" }
        if low.contains("astra") { return "顶级推理旗舰：单价较高，非复杂文学片无需选用" }
        return "通用对话翻译模型"
    }

    private static func geminiDisplayName(for id: String, apiDisplay: String?) -> String {
        let low = id.lowercased()
        if low == "gemini-4-helium" { return "Gemini 4 Helium（推荐 · 最新主力）" }
        if low == "gemini-4-neon" { return "Gemini 4 Neon（最新均衡精译）" }
        if low == "gemini-4-carbon" { return "Gemini 4 Carbon（最新旗舰精译）" }
        if low == "gemini-4-hydrogen" { return "Gemini 4 Hydrogen（日常轻量）" }
        if low == "gemini-4-argon" { return "Gemini 4 Argon（早期 4 代）" }
        if low == "gemini-3.8-flash" { return "Gemini 3.8 Flash（极速省钱 · 推荐转写）" }
        if low == "gemini-3.5-transcribe" { return "Gemini 3.5 Transcribe（最新专用语音转写）" }
        if low == "gemini-transcribe-1" { return "Gemini Transcribe 1（专用语音转写）" }
        if let exact = ModelPricing.catalog2026.first(where: { $0.provider == .gemini && $0.modelId == id }) {
            return exact.displayName
        }
        if let apiDisplay, !apiDisplay.isEmpty, apiDisplay.lowercased() != low {
            return "\(apiDisplay) (\(id))"
        }
        return id
    }

    private static func geminiTierNote(for id: String) -> String {
        let low = id.lowercased()
        if low.contains("helium") { return "2026-12 最新日常主力，速度快、口语自然，翻译首选" }
        if low.contains("neon") { return "均衡深度精译，理解长视频上下文更稳" }
        if low.contains("carbon") { return "顶级旗舰理解力，单价较高，适合高难度精校" }
        if low == "gemini-3.8-flash" { return "极速高性价比，音视频时间轴实测最稳，转写首选" }
        if low.contains("transcribe") { return "Google 专用 85+ 语种语音转写模型" }
        if low.contains("lite") { return "极省快翻，批量长片预算友好" }
        if low.contains("2.5") { return "上一代稳定模型（新版 Gemini 4 / 3.8 更优）" }
        return "Gemini 多模态模型"
    }
}
