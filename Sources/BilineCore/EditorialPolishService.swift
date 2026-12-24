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
        windowSize: Int = 32,
        forceBypassCache: Bool = false
    ) -> CostEstimate {
        let targetIndices = SubtitleBatch.checkedIndices(indicesToPolish, cues: cues)
        let chunks = makeIndexChunks(targetIndices, size: max(12, windowSize))
        let pricing = ModelPricing.find(provider: provider, modelId: modelId)

        var cachedChunks = 0
        var cachedCues = 0
        var estInput = 0
        var estOutput = 0
        var savedUSD = 0.0

        for chunk in chunks {
            let hash = makeChunkHash(
                cues: cues,
                chunkIndices: chunk,
                provider: provider,
                modelId: modelId,
                style: style,
                fixObviousASRTypos: fixObviousASRTypos,
                targetLanguage: targetLanguage,
                maxZhChars: maxZhChars,
                glossary: glossary,
                summary: videoSummary
            )
            let chunkChars = chunk.reduce(0) { $0 + cues[$1].sourceText.count + cues[$1].targetText.count + 24 }
            let inTok = max(280, Int(Double(chunkChars) * 0.55) + 420)
            let outTok = max(180, Int(Double(chunkChars) * 0.65) + 120)
            let chunkCost = pricing.costUSD(inputTokens: inTok, cachedInputTokens: 0, outputTokens: outTok)

            if !forceBypassCache,
               let cached = store.lookupTranslationCache(hash: hash),
               cached.translations.count == chunk.count, decodeCachedItems(cached.translations) != nil {
                cachedChunks += 1
                cachedCues += chunk.count
                savedUSD += max(cached.savedCostHintUSD, chunkCost)
            } else {
                estInput += inTok
                estOutput += outTok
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
            savedByCacheUSD: savedUSD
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
        expectedCueRevision: Double? = nil,
        onProgress: (@Sendable (EditorialPolishProgressUpdate) -> Void)? = nil
    ) async throws -> ([SubtitleCue], EditorialPolishSummary) {
        let targetIndices = SubtitleBatch.checkedIndices(indicesToPolish, cues: cues)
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

        for (chunkPos, chunkIndices) in chunks.enumerated() {
            try Task.checkCancellation()
            let firstNum = (chunkIndices.first.map { working[$0].index }) ?? (chunkPos * windowSize + 1)
            let lastNum = (chunkIndices.last.map { working[$0].index }) ?? firstNum
            let rangeLabel = "#\(firstNum)–#\(lastNum)"
            let latestCueId = chunkIndices.last.map { working[$0].id }

            let hash = makeChunkHash(
                cues: cues,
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
                    engineTag: "editorial:\(provider.rawValue):\(modelId)"
                )
                modifiedTotal += stats.modified
                sourceFixedTotal += stats.sourceFixed
                cacheHits += 1
                completedCues += chunkIndices.count
                let estSaved = max(cached.savedCostHintUSD, pricing.costUSD(inputTokens: 900, cachedInputTokens: 0, outputTokens: 700))
                totalSaved += estSaved
                revision = try store.saveCues(working, for: project.id, expectedRevision: revision)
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

            guard let key = keyStore.loadKey(for: provider), !key.isEmpty else {
                throw TranslationError.missingAPIKey(provider)
            }

            // Monthly budget guardrail
            try store.checkBudget(settings.monthlyBudgetLimitUSD)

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

            let (prevCtx, nextCtx) = slidingContext(cues: cues, chunkIndices: chunkIndices)
            let chunkCues = chunkIndices.map { working[$0] }

            let recovery = BatchRecovery(store: store, project: project, provider: provider, modelId: modelId,
                                         budget: settings.monthlyBudgetLimitUSD, bypass: forceBypassCache, editorial: true)
            let callRes = try await recovery.run(hash: hash, count: chunkCues.count) { range, strict in
                let includeContext = !strict && range.count == chunkCues.count
                let prompt = self.buildEditorialPrompt(
                    cues: Array(chunkCues[range]), prevContext: includeContext ? prevCtx : [],
                    nextContext: includeContext ? nextCtx : [], summary: summaryText, glossary: glossary,
                    style: style, fixObviousASRTypos: fixObviousASRTypos,
                    targetLanguageCode: effectiveTargetLanguage,
                    maxZhChars: maxZh, maxSourceChars: maxSrc,
                    strictRepairReminder: strict
                )
                return try await self.callProviderWithBackoff(
                    provider: provider, modelId: modelId, apiKey: key, baseURL: settings.openAIBaseURL,
                    prompt: prompt, expectedCount: range.count, chunkIndex: chunkPos, totalChunks: chunks.count
                )
            }
            totalSaved += callRes.reusedUSD

            let stats = applyEditorialItems(
                callRes.items,
                to: &working,
                indices: chunkIndices,
                fixSourceAllowed: fixObviousASRTypos,
                engineTag: "editorial:\(provider.rawValue):\(modelId)"
            )
            modifiedTotal += stats.modified
            sourceFixedTotal += stats.sourceFixed

            let callCost = pricing.costUSD(
                inputTokens: callRes.inputTokens,
                cachedInputTokens: callRes.cachedInputTokens,
                outputTokens: callRes.outputTokens
            )
            let encodedCache = encodeCachedItems(callRes.items)
            totalCost += callCost + callRes.rejectedUsage.cost(pricing)
            apiCalls += 1
            completedCues += chunkIndices.count

            let usage = UsageRecord(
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
            revision = try store.saveTranslationCheckpoint(
                hash: hash, provider: provider, modelId: "editorial:\(modelId)", translations: encodedCache,
                costUSD: callCost + callRes.reusedUSD, cues: working, projectId: project.id, revision: revision,
                usage: callRes.recorded ? nil : usage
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
                message: String(format: "第 %d/%d 段（%@）已审校落盘 · 累计优化 %d 句 · 实花 $%.4f", chunkPos + 1, chunks.count, rangeLabel, modifiedTotal, totalCost)
            ))
        }

        return (working, EditorialPolishSummary(
            cueRevision: revision,
            totalReviewedCues: totalCuesCount,
            modifiedCuesCount: modifiedTotal,
            sourceFixedCount: sourceFixedTotal,
            cacheHitChunks: cacheHits,
            apiCalledChunks: apiCalls,
            actualCostUSD: totalCost,
            savedByCacheUSD: totalSaved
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
        expectedCount: Int,
        chunkIndex: Int,
        totalChunks: Int
    ) async throws -> EditorialCallResult {
        let retryDelaysNs: [UInt64] = [1_500_000_000, 4_000_000_000]
        var attempt = 0
        while true {
            do {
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
            } catch let err as TranslationError {
                if case .httpFailure(let code, _, _) = err,
                   (code == 500 || code == 502 || code == 503 || code == 504 || code == 529),
                   attempt < retryDelaysNs.count {
                    try await Task.sleep(nanoseconds: retryDelaysNs[attempt])
                    attempt += 1
                    continue
                }
                throw err
            }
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
    ) async throws -> EditorialCallResult {
        let cleanBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(cleanBase)/chat/completions") else {
            throw TranslationError.httpFailure(statusCode: 0, chunkIndex: chunkIndex, detail: "无效的 OpenAI Base URL")
        }

        let bodyObj: [String: Any] = [
            "model": modelId,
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
            try Self.parseEditorialItems(from: text, expectedCount: expectedCount, chunkIndex: chunkIndex)
        }
    }

    private func callGemini(
        modelId: String,
        apiKey: String,
        prompt: (system: String, user: String),
        expectedCount: Int,
        chunkIndex: Int,
        totalChunks: Int
    ) async throws -> EditorialCallResult {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(modelId):generateContent") else {
            throw TranslationError.httpFailure(statusCode: 0, chunkIndex: chunkIndex, detail: "无效的 Gemini 模型 ID")
        }

        var genConfig: [String: Any] = [
            "responseMimeType": "application/json",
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
            try Self.parseEditorialItems(from: text, expectedCount: expectedCount, chunkIndex: chunkIndex)
        }
    }

    // MARK: Cinema-Grade Editorial Prompt & Lenient Parser

    private func buildEditorialPrompt(
        cues: [SubtitleCue],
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
        let glossaryBlock: String = glossary.isEmpty
            ? "（无额外术语约束）"
            : glossary.map { "- \($0.sourceTerm) => \($0.targetTerm) [\($0.policy.label)]" }.joined(separator: "\n")

        let repairExtra = strictRepairReminder
            ? "\n重要提醒：items 长度必须精确等于 \(cues.count)，id 严格从 0 到 \(cues.count - 1)！"
            : ""

        let targetLanguage = TranslationTargetLanguage.from(code: targetLanguageCode)
        if style != .chineseTypoFix && targetLanguage != .zhHans && targetLanguage != .none {
            let langName = TranslationTargetLanguage.promptName(forCode: targetLanguageCode)
            let isCJKLimit = TranslationTargetLanguage.isCJKCompact(forCode: targetLanguageCode)
            let limitRule = isCJKLimit
                ? "控制在 \(maxZhChars) 字以内"
                : "控制在 \(maxSourceChars) 个字符以内"
            let srcRule = fixObviousASRTypos
                ? "若原文（SRC）存在明显的语音听写同音错别字或拼写错误（如 偷偷加/豆家 → 抖加、老版 → 老板、chachapiti → ChatGPT 或与术语表明显同音拼错），请在 src 字段返回修正后的原文；若无错字，src 必须留空字符串 \"\"。绝不改写正常原话措辞！"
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
                rows.append("[\(idx)] (dur=\(dur)\(gapNote)) SRC: \(cue.sourceText) || CUR_TGT: \(curOut)")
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
            ? "若原文（src）存在极明显的语音听写错词（如 chachapiti → ChatGPT、Klingon 4.5 → Kling 4.5、Geeksfield → Higgsfield 或与术语表明显同音拼错），请在 src 字段返回修正后的原文；若无明显听写错误，src 必须留空字符串 \"\"（表示保留原样）。绝不改写正常英文措辞！"
            : "src 字段一律返回空字符串 \"\"，严禁修改原文。"

        let system = """
        你是资深影视字幕审校总监（人工精校级）。你的任务是在【完全锁死时间轴入出点】的前提下，通读整段双语字幕，做段落级上下文理解、跨句自然顺语序与单行节奏打磨。
        \(styleGuidance)
        硬性规则：
        1. 输出 items 必须与【待审校段落】一一对应，长度严格等于 \(cues.count)（id 为 0...\(cues.count - 1)），不合并、不删减、不移动时间轴。若某条 CUR_ZH 为 (尚无译文)，请直接结合前后语境一步生成地道流畅的中文译文并设 changed 为 true。
        2. 【严格单行】每条 zh 必须单行完整表达、控制在 \(maxZhChars) 个汉字以内，严禁输出任何换行符（\\n），且字数与该槽时长（dur）相匹配（短槽写短词，长槽承接主干），尽量不把一个词生硬劈开。
        3. 严格遵守术语表。
        4. \(srcRule)
        5. 若某条确实做了优化或新译，changed 设为 true，并用 ≤18 字中文在 note 写清改了什么（如「顺倒装语序，与下句自然衔接」或「一步意译并精简成单行」）；若原译已经很顺畅无需改动，zh 原样返回、changed 设为 false、note 设为 ""。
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
            let curZh = cue.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "(尚无译文)" : cue.targetText
            rows.append("[\(idx)] (dur=\(dur)\(gapNote)) SRC: \(cue.sourceText) || CUR_ZH: \(curZh)")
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
        engineTag: String
    ) -> (modified: Int, sourceFixed: Int) {
        var modified = 0
        var sourceFixed = 0

        for (offset, cueIdx) in indices.enumerated() where cueIdx < cues.count && offset < items.count {
            let item = items[offset]
            let oldZh = cues[cueIdx].targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            let newZh = item.zh.trimmingCharacters(in: .whitespacesAndNewlines)
            let zhChanged = !newZh.isEmpty && newZh != oldZh

            let oldSrc = cues[cueIdx].sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidateSrc = fixSourceAllowed ? (item.src?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") : ""
            let srcChanged = !candidateSrc.isEmpty && candidateSrc != oldSrc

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
                let fallbackNote = srcChanged && zhChanged ? "优化上下文衔接并修正听写错词" : (srcChanged ? "修正明显听写错词" : "优化段落衔接与语序")
                cues[cueIdx].polishNote = item.note.isEmpty ? fallbackNote : item.note
                cues[cueIdx].flags.remove(.glossaryAffected)
                modified += 1
            }
        }
        return (modified, sourceFixed)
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
        let gaps = zip(chunkIndices, chunkIndices.dropFirst()).map { a, b in
            let gap = max(0, cues[b].startMs - cues[a].endMs)
            return gap >= 1200 ? String(format: "%.1f", Double(gap) / 1000) : ""
        }
        let context = (prev.isEmpty && next.isEmpty && gaps.allSatisfy(\.isEmpty)) ? ""
            : TranslationPipeline.sha256Hex(String(decoding: (try? JSONEncoder().encode([prev, next, gaps])) ?? Data(), as: UTF8.self))
        let trimmedLang = targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedLang = TranslationTargetLanguage.from(code: trimmedLang)
        let langTag = parsedLang == .zhHans ? "" : "|lang=\(parsedLang == .custom ? trimmedLang : parsedLang.rawValue)"
        let raw = "editorial_v1|\(provider.rawValue)|\(modelId)|\(style.rawValue)\(langTag)|fix=\(fixObviousASRTypos)|\(maxZhChars)|\(summary)|\(gHash)|\(body)"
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
