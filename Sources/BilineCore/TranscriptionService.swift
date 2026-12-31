import Foundation
import AVFoundation
import Speech
import CryptoKit

// MARK: - Unified Cloud (Gemini / OpenAI) + Local Apple Silicon Speech-to-Text Engine

public struct TranscriptionResult: Sendable {
    public var cues: [SubtitleCue]
    public var words: [WordTiming]
    public var engineUsed: String
    public var modelUsed: String
    public var audioDurationSeconds: Double
    public var actualCostUSD: Double
    public var savedByCacheUSD: Double
    public var inputTokens: Int
    public var outputTokens: Int
    public var cacheHitChunks: Int
    public var apiCalledChunks: Int
    public var rescuedIntroCueCount: Int
    public var rejectedNonSpeechCount: Int = 0
    public var hasPendingReceipt = false
    public var alignmentMethod: String
    public var warningMessage: String?

    public init(
        cues: [SubtitleCue],
        words: [WordTiming],
        engineUsed: String,
        modelUsed: String,
        audioDurationSeconds: Double,
        actualCostUSD: Double = 0,
        savedByCacheUSD: Double = 0,
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        cacheHitChunks: Int = 0,
        apiCalledChunks: Int = 0,
        rescuedIntroCueCount: Int = 0,
        alignmentMethod: String = "",
        warningMessage: String? = nil
    ) {
        self.cues = cues
        self.words = words
        self.engineUsed = engineUsed
        self.modelUsed = modelUsed
        self.audioDurationSeconds = audioDurationSeconds
        self.actualCostUSD = actualCostUSD
        self.savedByCacheUSD = savedByCacheUSD
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheHitChunks = cacheHitChunks
        self.apiCalledChunks = apiCalledChunks
        self.rescuedIntroCueCount = rescuedIntroCueCount
        self.alignmentMethod = alignmentMethod
        self.warningMessage = warningMessage
    }
}

public struct OpenAIASRUsage: Codable, Equatable, Sendable {
    public enum BillingUnit: String, Codable, Equatable, Sendable {
        case duration
        case tokens
        case none
    }

    public var unit: BillingUnit
    public var seconds: Double?
    public var audioInputTokens: Int
    public var textInputTokens: Int
    public var inputTokens: Int
    public var outputTokens: Int
    public var hasCompleteBillableUnits: Bool

    public init(
        unit: BillingUnit = .none,
        seconds: Double? = nil,
        audioInputTokens: Int = 0,
        textInputTokens: Int = 0,
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        hasCompleteBillableUnits: Bool = true
    ) {
        self.unit = unit
        self.seconds = seconds
        self.audioInputTokens = max(0, audioInputTokens)
        self.textInputTokens = max(0, textInputTokens)
        self.inputTokens = max(0, inputTokens)
        self.outputTokens = max(0, outputTokens)
        self.hasCompleteBillableUnits = hasCompleteBillableUnits
    }

    public var hasBillableReport: Bool {
        guard hasCompleteBillableUnits else { return false }
        switch unit {
        case .duration:
            return (seconds ?? 0) > 0
        case .tokens:
            return inputTokens > 0 || outputTokens > 0 || audioInputTokens > 0 || textInputTokens > 0
        case .none:
            return false
        }
    }
}

public struct OpenAIChunkParseResult: Sendable {
    public var words: [WordTiming]
    public var fallbackCues: [SubtitleCue]
    public var plainText: String?
    public var hadNativeTimestamps: Bool
    public var billedDurationSeconds: Double?
    public var asrUsage: OpenAIASRUsage
    public var screening = ASRScreeningReport()

    public init(
        words: [WordTiming],
        fallbackCues: [SubtitleCue],
        plainText: String?,
        hadNativeTimestamps: Bool,
        billedDurationSeconds: Double? = nil,
        asrUsage: OpenAIASRUsage = OpenAIASRUsage()
    ) {
        self.words = words
        self.fallbackCues = fallbackCues
        self.plainText = plainText
        self.hadNativeTimestamps = hadNativeTimestamps
        self.billedDurationSeconds = billedDurationSeconds
        self.asrUsage = asrUsage
    }
}

private struct RejectedOpenAIASRPayload: Error {
    let reason: TranslationError
    let asrUsage: OpenAIASRUsage
}

public struct AudioChunkSlice: Sendable {
    public let url: URL
    public let offsetMs: Int
    public let durationSeconds: Double
    public let mimeType: String
}

public enum TranscriptionService {

    // MARK: Pre-Call Cost Estimation (Cost Gate for Cloud ASR)

    public static func estimateCost(
        durationSeconds: Double,
        engine: TranscriptionEngine,
        settings: AppSettings
    ) -> ASRCostEstimate {
        let dur = max(0, durationSeconds)
        switch engine {
        case .geminiAPI:
            let modelId = settings.geminiASRModel.isEmpty ? "gemini-3.8-flash" : settings.geminiASRModel
            let chunkSec = Double(max(60, engine.defaultChunkSeconds))
            let chunks = max(1, Int(ceil(dur / chunkSec)))
            let pricing = ModelPricing.find(provider: .gemini, modelId: modelId)
            // Official Gemini audio billing: ~25 input tokens/sec + ~350 prompt tokens/chunk + JSON/low-thinking output
            let estInTok = Int((dur * 25.0).rounded()) + chunks * 350
            let outPerMin = modelId.lowercased().contains("gemini-3") ? 950.0 : 360.0
            let estOutTok = max(140, Int((dur / 60.0 * outPerMin).rounded()))
            let estCost = pricing.costUSD(inputTokens: estInTok, cachedInputTokens: 0, outputTokens: estOutTok)
            return ASRCostEstimate(
                engine: engine,
                modelId: modelId,
                durationSeconds: dur,
                totalChunks: chunks,
                estimatedCostUSD: estCost
            )
        case .openAIWhisper:
            let modelId = settings.openAIASRModel.isEmpty ? "whisper-1" : settings.openAIASRModel
            // Non-whisper-1 models (e.g. gpt-transcribe) use tight ~60s pause-valley chunks for drift-free alignment
            let chunkSec: Double = modelId.lowercased() == "whisper-1"
                ? Double(max(60, engine.defaultChunkSeconds))
                : 60.0
            let chunks = max(1, Int(ceil(dur / chunkSec)))
            let estCost: Double
            if dur <= 0 {
                estCost = 0
            } else if isTokenBilledOpenAIASRModel(modelId) {
                let perChunkDur = dur / Double(chunks)
                estCost = Double(chunks) * estimateOpenAIASRHoldUSD(modelId: modelId, durationSeconds: perChunkDur, promptText: "transcribe", keywordCount: 4)
            } else {
                let ratePerMin = modelId.lowercased().contains("mini") ? 0.003 : 0.006
                estCost = (dur / 60.0) * ratePerMin
            }
            return ASRCostEstimate(
                engine: engine,
                modelId: modelId,
                durationSeconds: dur,
                totalChunks: chunks,
                estimatedCostUSD: estCost
            )
        case .localWhisper:
            let modelName = discoverWhisperModels(extraPath: settings.whisperModelPath).first?.lastPathComponent ?? "local-whisper"
            return ASRCostEstimate(engine: engine, modelId: modelName, durationSeconds: dur, totalChunks: 1, estimatedCostUSD: 0)
        case .localAppleSpeech:
            let chunks = max(1, Int(ceil(dur / 45.0)))
            return ASRCostEstimate(engine: engine, modelId: "Apple Speech", durationSeconds: dur, totalChunks: chunks, estimatedCostUSD: 0)
        }
    }

    private static func usage(
        _ project: BilineProject?, engine: String, model: String, cost: Double, input: Int = 0, output: Int = 0
    ) -> UsageRecord? {
        project.map {
            UsageRecord(projectId: $0.id, projectTitle: $0.title, provider: engine, modelId: model,
                        inputTokens: input, outputTokens: output, costUSD: cost)
        }
    }

    private static func confirmIntro(
        audio: Data, chunk: AudioChunkSlice, model: String, provider: TranslationProvider,
        settings: AppSettings, cached: Bool, enhanced: Bool = false,
        terms: Int, title: Bool, review: IntroReviewer?
    ) async throws {
        try Task.checkCancellation()
        guard let review, !audio.isEmpty else { throw IntroReviewError.skipped }
        let estimate = estimateCost(durationSeconds: chunk.durationSeconds,
                                    engine: provider == .openAI ? .openAIWhisper : .geminiAPI, settings: settings)
        let host = provider == .openAI ? (URL(string:settings.openAIBaseURL)?.host ?? "自定义地址")
                                       : "generativelanguage.googleapis.com"
        let offer = IntroOffer(audio: audio, startMs: chunk.offsetMs,
                               endMs: chunk.offsetMs + Int((chunk.durationSeconds * 1000).rounded()),
                               provider: provider, model: model, endpointHost: host,
                               estimateUSD: estimate.estimatedCostUSD, cached: cached, enhanced: enhanced,
                               glossaryTerms: terms, includesTitle: title)
        let decision = await review(offer)
        try Task.checkCancellation()
        guard decision == .approve(offer.id) else { throw IntroReviewError.skipped }
    }

    // MARK: Unified Transcription Entry Point (Cloud Gemini / OpenAI + Local Offline)

    public static func isTokenBilledOpenAIASRModel(_ modelId: String) -> Bool {
        let low = modelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return low.hasPrefix("gpt-4o-transcribe") || low.hasPrefix("gpt-4o-mini-transcribe")
    }

    public static func openAIASRTokenRates(for modelId: String) -> (audioInPerM: Double, textInPerM: Double, textOutPerM: Double)? {
        let low = modelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if low.hasPrefix("gpt-4o-mini-transcribe") {
            return (3.0, 1.25, 5.0)
        }
        if low.hasPrefix("gpt-4o-transcribe") {
            return (6.0, 2.5, 10.0)
        }
        return nil
    }

    /// Conservative pre-send hold estimate for OpenAI audio transcription:
    /// - `whisper-1`: official `$0.006 / minute` rounded up to whole seconds.
    /// - `gpt-4o-transcribe` / `gpt-4o-mini-transcribe`: audio input (`~16 tok/s` ceiling) + prompt text tokens + output text tokens (`~8 tok/s`, min 24),
    ///   guaranteeing `heldUSD >= computedUSD` across short and long windows (`P0-D`).
    public static func estimateOpenAIASRHoldUSD(
        modelId: String,
        durationSeconds: Double,
        promptText: String = "",
        keywordCount: Int = 0
    ) -> Double {
        let safeDur = max(0.2, durationSeconds)
        if let rates = openAIASRTokenRates(for: modelId) {
            let estAudioTokens = max(16, Int(ceil(safeDur * 16.0)))
            let promptTok = promptText.isEmpty ? 0 : TranslationPipeline.estimatePromptTokenCount(promptText)
            let estTextTokens = promptTok + max(0, keywordCount) * 4 + 28
            let estOutTokens = max(24, Int(ceil(safeDur * 8.0)))
            return (Double(estAudioTokens) * rates.audioInPerM
                    + Double(estTextTokens) * rates.textInPerM
                    + Double(estOutTokens) * rates.textOutPerM) / 1_000_000.0
        }
        let low = modelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ratePerMin = low.contains("mini") ? 0.003 : 0.006
        return (max(1.0, ceil(safeDur)) / 60.0) * ratePerMin
    }

    /// Exact server-usage pricing for OpenAI audio endpoints (`whisper-1` duration vs `gpt-4o-transcribe` / `gpt-4o-mini-transcribe` audio/text/output tokens).
    /// If an unrecognized model reports token-based usage without a known rate table, returns `costUSD: nil` + `requiresManualReconciliation: true`
    /// while preserving raw token counts so the reservation stays `'unknown'` for manual verification (`P0-D`).
    public static func computeOpenAIASRCost(
        modelId: String,
        usage: OpenAIASRUsage,
        fallbackDurationSeconds: Double
    ) -> (costUSD: Double?, inputTokens: Int, outputTokens: Int, requiresManualReconciliation: Bool) {
        let low = modelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch usage.unit {
        case .tokens:
            let totalIn = max(usage.inputTokens, usage.audioInputTokens + usage.textInputTokens)
            guard usage.hasCompleteBillableUnits else {
                return (nil, totalIn, usage.outputTokens, true)
            }
            guard let rates = openAIASRTokenRates(for: modelId) else {
                return (nil, totalIn, usage.outputTokens, true)
            }
            let explicitText = min(totalIn, usage.textInputTokens)
            let effectiveAudio = max(usage.audioInputTokens, totalIn - explicitText)
            let cost = (Double(effectiveAudio) * rates.audioInPerM
                        + Double(explicitText) * rates.textInPerM
                        + Double(usage.outputTokens) * rates.textOutPerM) / 1_000_000.0
            return (cost, totalIn, usage.outputTokens, false)
        case .duration:
            guard usage.hasCompleteBillableUnits, let secs = usage.seconds else {
                // Provider returned `"type":"duration"` without valid `seconds` -> require manual reconciliation!
                return (nil, 0, 0, true)
            }
            let safeSecs = max(0, secs)
            if low == "whisper-1" || low.contains("whisper") {
                return ((safeSecs / 60.0) * 0.006, 0, 0, false)
            }
            if let rates = openAIASRTokenRates(for: modelId) {
                let approxAudioTok = safeSecs * 12.5
                return ((approxAudioTok * rates.audioInPerM) / 1_000_000.0, 0, 0, false)
            }
            return (nil, 0, 0, true)
        case .none:
            if low == "whisper-1" || low.contains("whisper") {
                return ((max(0, fallbackDurationSeconds) / 60.0) * 0.006, 0, 0, false)
            }
            if isTokenBilledOpenAIASRModel(modelId) {
                // Response omitted usage object on a token-billed model -> flag unknown for manual verification!
                return (nil, 0, 0, true)
            }
            return (nil, 0, 0, true)
        }
    }

    public static func parseOpenAIASRUsage(from root: [String: Any]) -> OpenAIASRUsage {
        if let usageObj = root["usage"] as? [String: Any] {
            let rawType = (usageObj["type"] as? String)?.lowercased() ?? ""
            if rawType == "duration" || usageObj["seconds"] != nil {
                if let secs = TaskLifecycleGuards.strictNonNegativeDouble(usageObj["seconds"]) {
                    return OpenAIASRUsage(unit: .duration, seconds: secs, hasCompleteBillableUnits: true)
                }
                return OpenAIASRUsage(unit: .duration, seconds: nil, hasCompleteBillableUnits: false)
            }
            let details = usageObj["input_token_details"] as? [String: Any]
            let parsedAudio = TaskLifecycleGuards.strictNonNegativeInt(details?["audio_tokens"])
            let parsedText = TaskLifecycleGuards.strictNonNegativeInt(details?["text_tokens"])
            let parsedIn = TaskLifecycleGuards.strictNonNegativeInt(usageObj["input_tokens"])
            let parsedOut = TaskLifecycleGuards.strictNonNegativeInt(usageObj["output_tokens"])
            let parsedTotal = TaskLifecycleGuards.strictNonNegativeInt(usageObj["total_tokens"])
            let hasAnyTokenField = rawType == "tokens"
                || details != nil
                || usageObj["input_tokens"] != nil
                || usageObj["output_tokens"] != nil
                || usageObj["total_tokens"] != nil
            if hasAnyTokenField {
                let hasInvalidInputField = usageObj["input_tokens"] != nil && !(usageObj["input_tokens"] is NSNull) && parsedIn == nil
                let hasInvalidOutputField = usageObj["output_tokens"] != nil && !(usageObj["output_tokens"] is NSNull) && parsedOut == nil
                let hasInvalidTotalField = usageObj["total_tokens"] != nil && !(usageObj["total_tokens"] is NSNull) && parsedTotal == nil
                let hasInvalidAudioField = details?["audio_tokens"] != nil && !(details?["audio_tokens"] is NSNull) && parsedAudio == nil
                let hasInvalidTextField = details?["text_tokens"] != nil && !(details?["text_tokens"] is NSNull) && parsedText == nil
                let anyInvalidField = hasInvalidInputField || hasInvalidOutputField || hasInvalidTotalField || hasInvalidAudioField || hasInvalidTextField

                let effectiveIn: Int? = {
                    guard !hasInvalidInputField else { return nil }
                    if let pIn = parsedIn { return pIn }
                    if parsedAudio != nil || parsedText != nil {
                        return (parsedAudio ?? 0) + (parsedText ?? 0)
                    }
                    return nil
                }()
                let audioTok = parsedAudio ?? 0
                let textTok = parsedText ?? 0
                let isComplete: Bool = {
                    guard !anyInvalidField, let validIn = effectiveIn, let validOut = parsedOut else { return false }
                    if audioTok + textTok > validIn { return false }
                    if let tot = parsedTotal {
                        if tot < validIn + validOut || (validIn + validOut == 0 && tot > 0) {
                            return false
                        }
                    }
                    return true
                }()
                return OpenAIASRUsage(
                    unit: .tokens,
                    seconds: nil,
                    audioInputTokens: audioTok,
                    textInputTokens: textTok,
                    inputTokens: effectiveIn ?? 0,
                    outputTokens: parsedOut ?? 0,
                    hasCompleteBillableUnits: isComplete
                )
            }
        }
        if let dur = TaskLifecycleGuards.strictNonNegativeDouble(root["duration"]), dur > 0 {
            return OpenAIASRUsage(unit: .duration, seconds: dur, hasCompleteBillableUnits: true)
        }
        return OpenAIASRUsage(unit: .none, hasCompleteBillableUnits: false)
    }

    /// A transport failure after dispatch remains ambiguous. Only the local guard
    /// below can prove the reserved request never reached the provider.
    struct UnsentRequest: LocalizedError, Sendable {
        let underlying: Error
        var errorDescription: String? { underlying.localizedDescription }
    }

    private struct CheckedAudioTransport: HTTPTransport {
        let network: HTTPTransport
        let input: TaskLifecycleGuards.TranscriptionInput?
        let onSettled: (@Sendable (Double) -> Void)?
        let onPending: (@Sendable () -> Void)?

        func send(_ request: URLRequest) async throws -> HTTPResponseData {
            do {
                try Task.checkCancellation()
                try input?.verify()
            } catch {
                throw UnsentRequest(underlying: error)
            }
            // No catch around the real transport. A dropped reply must stay pending.
            return try await network.send(request)
        }

        func accountForFailure(_ error: Error, reservation: UUID?, store: SQLiteStore?) {
            store?.settleOrFlagReservationOnError(reservation, error: error)
            if reservation != nil && !SQLiteStore.isDefinitelyUnchargedError(error) { onPending?() }
        }
    }

    public static func transcribe(
        videoURL: URL,
        engine: TranscriptionEngine,
        language: String = "auto",
        videoTitle: String = "",
        glossary: [GlossaryEntry] = [],
        timeRangeMs: (startMs: Int, endMs: Int)? = nil,
        recognitionPreRollMs: Int = 0,
        settings: AppSettings,
        preset: SubtitleStylePreset,
        workingDir: URL,
        store: SQLiteStore? = nil,
        keyStore: APIKeyStore = KeychainAPIKeyStore.shared,
        transport: HTTPTransport = URLSessionHTTPTransport(),
        allowCloudIntroForLocal: Bool = false,
        usageProject: BilineProject? = nil,
        input: TaskLifecycleGuards.TranscriptionInput? = nil,
        onUsageSettled: (@Sendable (Double) -> Void)? = nil,
        onPendingReceiptMarked: (@Sendable () -> Void)? = nil,
        reviewIntro: IntroReviewer? = nil,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> TranscriptionResult {
        try Task.checkCancellation()
        if let input {
            guard input.matches(project: usageProject, store: store, source: videoURL) else {
                throw MediaPreflightError.sourceChanged
            }
            try input.verify()
        }
        let transport = CheckedAudioTransport(network: transport, input: input,
                                              onSettled: onUsageSettled, onPending: onPendingReceiptMarked)
        try FileManager.default.createDirectory(at: workingDir, withIntermediateDirectories: true)

        let pasteRangeMs = timeRangeMs
        let safePreRollMs: Int = {
            guard let r = pasteRangeMs, recognitionPreRollMs > 0 else { return 0 }
            return max(0, min(r.startMs, recognitionPreRollMs))
        }()
        let recognitionRangeMs: (startMs: Int, endMs: Int)? = pasteRangeMs.map {
            (startMs: $0.startMs - safePreRollMs, endMs: $0.endMs)
        }

        func clampToPasteRange(_ raw: TranscriptionResult) -> TranscriptionResult {
            guard let paste = pasteRangeMs, safePreRollMs > 0 else { return raw }
            var copy = raw
            copy.words = raw.words.compactMap { w in
                guard w.endMs > paste.startMs + 25, w.startMs < paste.endMs else { return nil }
                let cs = max(paste.startMs, min(paste.endMs - 30, w.startMs))
                let ce = max(cs + 30, min(paste.endMs, w.endMs))
                return WordTiming(word: w.word, startMs: cs, endMs: ce, confidence: w.confidence)
            }
            copy.cues = raw.cues.compactMap { c in
                guard c.endMs > paste.startMs + 35, c.startMs < paste.endMs else { return nil }
                var cc = c
                cc.startMs = max(paste.startMs, min(paste.endMs - 80, cc.startMs))
                cc.endMs = max(cc.startMs + 80, min(paste.endMs, cc.endMs))
                return cc
            }
            return copy
        }

        switch engine {
        case .geminiAPI:
            let raw = try await runGeminiAPITranscription(
                videoURL: videoURL,
                language: language,
                videoTitle: videoTitle,
                glossary: glossary,
                timeRangeMs: recognitionRangeMs,
                settings: settings,
                preset: preset,
                workingDir: workingDir,
                store: store,
                usageProject: usageProject,
                reviewIntro: reviewIntro,
                keyStore: keyStore,
                transport: transport,
                onProgress: onProgress
            )
            return clampToPasteRange(raw)
        case .openAIWhisper:
            let raw = try await runOpenAIWhisperTranscription(
                videoURL: videoURL,
                language: language,
                videoTitle: videoTitle,
                glossary: glossary,
                timeRangeMs: recognitionRangeMs,
                settings: settings,
                preset: preset,
                workingDir: workingDir,
                store: store,
                usageProject: usageProject,
                reviewIntro: reviewIntro,
                keyStore: keyStore,
                transport: transport,
                onProgress: onProgress
            )
            return clampToPasteRange(raw)
        case .localWhisper:
            var localSettings = settings
            localSettings.localASREngine = .whisperCLI
            var result = try await transcribeLocal(
                videoURL: videoURL,
                language: language,
                glossary: glossary,
                timeRangeMs: recognitionRangeMs,
                settings: localSettings,
                preset: preset,
                workingDir: workingDir,
                onProgress: onProgress
            )
            result = clampToPasteRange(result)
            if timeRangeMs == nil && allowCloudIntroForLocal {
                let (energyBins, _) = await ForcedAligner.extractAudioEnergyBins(from: videoURL, timeRangeMs: nil, binMs: 100)
                result = await attemptOpeningIntroRescue(
                    baseResult: result,
                    videoURL: videoURL,
                    energyBins: energyBins,
                    glossary: glossary,
                    settings: settings,
                    preset: preset,
                    workingDir: workingDir,
                    store: store,
                    usageProject: usageProject,
                    reviewIntro: reviewIntro,
                    keyStore: keyStore,
                    transport: transport,
                    onProgress: onProgress
                )
            }
            return result
        case .localAppleSpeech:
            var localSettings = settings
            localSettings.localASREngine = .appleSpeech
            let raw = try await transcribeLocal(
                videoURL: videoURL,
                language: language,
                glossary: glossary,
                timeRangeMs: recognitionRangeMs,
                settings: localSettings,
                preset: preset,
                workingDir: workingDir,
                onProgress: onProgress
            )
            return clampToPasteRange(raw)
        }
    }

    // MARK: Cloud Route A — Google Gemini API Multimodal Audio Transcription (Glossary + Strict JSON Timestamps)

    private static func runGeminiAPITranscription(
        videoURL: URL,
        language: String,
        videoTitle: String,
        glossary: [GlossaryEntry],
        timeRangeMs: (startMs: Int, endMs: Int)? = nil,
        settings: AppSettings,
        preset: SubtitleStylePreset,
        workingDir: URL,
        store: SQLiteStore?,
        usageProject: BilineProject?,
        reviewIntro: IntroReviewer?,
        keyStore: APIKeyStore,
        transport: CheckedAudioTransport,
        onProgress: (@Sendable (Double, String) -> Void)?
    ) async throws -> TranscriptionResult {
        let modelId = settings.geminiASRModel.isEmpty ? "gemini-3.8-flash" : settings.geminiASRModel
        let pricing = ModelPricing.find(provider: .gemini, modelId: modelId)

        onProgress?(0.05, timeRangeMs == nil ? "正在按 3 分钟分段提取音频…" : "正在切取目标区间音频…")
        let chunkDir = workingDir.appendingPathComponent("asr_gemini_chunks", isDirectory: true)
        let (chunks, totalDuration) = try await extractCompressedAudioChunks(
            from: videoURL,
            chunkSeconds: Double(TranscriptionEngine.geminiAPI.defaultChunkSeconds),
            timeRangeMs: timeRangeMs,
            outputDir: chunkDir
        )

        let gHash = TranslationPipeline.glossaryFingerprint(glossary)
        var allCues: [SubtitleCue] = []
        var prevTailLines: [String] = []
        var legacyTail: [String]?
        var totalCost = 0.0
        var totalSaved = 0.0
        var totalInTok = 0
        var totalOutTok = 0
        var cacheHits = 0
        var apiCalls = 0
        var rejectedCount = 0
        var pendingReceipt = false

        for (idx, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            let pct = 0.10 + 0.85 * (Double(idx) / Double(max(1, chunks.count)))
            let audioData = try Data(contentsOf: chunk.url)
            func fingerprint(tail: [String]) throws -> String {
                let context = [videoTitle, String(preset.maxSourceCharsPerLine), String(preset.maxChineseCharsPerLine)]
                    + tail + glossary.prefix(40).map { "\($0.sourceTerm) (\($0.notes))" }
                let contextTag = TranslationPipeline.sha256Hex(String(decoding: try JSONEncoder().encode(context), as: UTF8.self))
                return chunkFingerprint(audioData: audioData, engine: "gemini_api", modelId: modelId,
                                        language: language, glossaryHash: gHash, extraTag: contextTag)
            }
            // Before screening, a noisy tail was part of the next checkpoint's identity.
            // Reuse its already-paid result or hold, without sending that tail again.
            let hash = try fingerprint(tail: prevTailLines)
            let legacyHash = try legacyTail.map(fingerprint)
            legacyTail = nil
            let current = store?.lookupASRCache(hash: hash)
            let cached = current ?? legacyHash.flatMap { store?.lookupASRCache(hash: $0) }
            if timeRangeMs?.startMs == 0 {
                try await confirmIntro(audio: audioData, chunk: chunk, model: modelId, provider: .gemini,
                                       settings: settings, cached: cached != nil,
                                       terms: min(40, glossary.count), title: !videoTitle.isEmpty, review: reviewIntro)
            }
            if let cached {
                let savedKey = current == nil ? (legacyHash ?? hash) : hash
                if store?.isAwaitingASRReceipt(for: savedKey) == true { pendingReceipt = true }
                let screened = ASRScreening.review(cached.cues)
                rejectedCount += (cached.screening?.rejectedCount ?? 0) + screened.rejectedCount
                let shifted = shiftCues(screened.cues, byOffsetMs: chunk.offsetMs)
                allCues.append(contentsOf: shifted)
                prevTailLines = shifted.suffix(2).map(\.sourceText)
                let prior = cached.cues.suffix(2).map(\.sourceText)
                if prior != prevTailLines { legacyTail = prior }
                cacheHits += 1
                totalSaved += cached.savedCostHintUSD
                onProgress?(pct, "Gemini 转写第 \(idx + 1)/\(chunks.count) 块命中缓存（$0.00 复用）")
                continue
            }

            onProgress?(pct, "Gemini \(modelId) 正在转写第 \(idx + 1)/\(chunks.count) 块…")

            try Task.checkCancellation()
            guard let apiKey = keyStore.loadKey(for: .gemini), !apiKey.isEmpty else {
                throw TranslationError.missingAPIKey(.gemini)
            }
            let estGemIn = Int((chunk.durationSeconds * 25.0).rounded()) + 350
            let estGemOut = max(140, Int((chunk.durationSeconds / 60.0 * 950.0).rounded()))
            let estGemCost = pricing.costUSD(inputTokens: estGemIn, cachedInputTokens: 0, outputTokens: estGemOut)
            let reservationId = try store?.reserveBudget(
                limitUSD: settings.monthlyBudgetLimitUSD,
                amountUSD: estGemCost,
                projectId: usageProject?.id,
                provider: "gemini_api",
                modelId: modelId,
                scopeKey: hash,
                previousScopeKey: legacyHash
            )
            let rawSegments: [RawASRSegment]
            let inTok: Int
            let outTok: Int
            let hasUsageMetadata: Bool
            do {
                (rawSegments, inTok, outTok, hasUsageMetadata) = try await callGeminiAudioChunk(
                    audioData: audioData,
                    mimeType: chunk.mimeType,
                    chunkDurationSec: chunk.durationSeconds,
                    modelId: modelId,
                    apiKey: apiKey,
                    language: language,
                    videoTitle: videoTitle,
                    glossary: glossary,
                    prevTailLines: prevTailLines,
                    preset: preset,
                    chunkIndex: idx,
                    totalChunks: chunks.count,
                    transport: transport
                )
            } catch let rejected as RejectedGeminiASRPayload {
                if rejected.inputTokens > 0 || rejected.outputTokens > 0 {
                    let billedCost = pricing.costUSD(
                        inputTokens: rejected.inputTokens,
                        cachedInputTokens: 0,
                        outputTokens: rejected.outputTokens
                    )
                    let rec = usage(
                        usageProject,
                        engine: "gemini_api",
                        model: modelId,
                        cost: billedCost,
                        input: rejected.inputTokens,
                        output: rejected.outputTokens
                    ) ?? UsageRecord(
                        projectId: nil,
                        projectTitle: videoTitle.isEmpty ? "Gemini Audio" : videoTitle,
                        provider: "gemini_api",
                        modelId: modelId,
                        inputTokens: rejected.inputTokens,
                        outputTokens: rejected.outputTokens,
                        costUSD: billedCost
                    )
                    try? store?.settleBudgetReservation(reservationId, usage: rec)
                    transport.onSettled?(billedCost)
                } else if rejected.hasUsageMetadata {
                    store?.releaseBudgetReservation(reservationId)
                } else {
                    transport.onPending?()
                    store?.markBudgetReservationUnknown(
                        reservationId,
                        detail: "Gemini 音频 HTTP 200 异常回复缺少 usageMetadata：\(rejected.reason.localizedDescription)"
                    )
                }
                throw rejected.reason
            } catch {
                transport.accountForFailure(error, reservation: reservationId, store: store)
                throw (error as? UnsentRequest)?.underlying ?? error
            }

            let chunkCost = pricing.costUSD(inputTokens: inTok, cachedInputTokens: 0, outputTokens: outTok)
            let screened = ASRScreening.review(buildSanitizedCuesFromSegments(
                rawSegments, maxChunkDurationMs: Int((chunk.durationSeconds * 1000.0).rounded())))
            let localCues = displayedSegments(screened.cues, durationMs: Int((chunk.durationSeconds * 1000.0).rounded()))
            let report = ASRScreeningReport(rejectedCount: screened.rejectedCount)
            rejectedCount += screened.rejectedCount
            if hasUsageMetadata {
                try store?.saveASRCheckpoint(
                    hash: hash, engine: "gemini_api", modelId: modelId, cues: localCues, words: [], costUSD: chunkCost,
                    usage: usage(usageProject, engine: "gemini_api", model: modelId, cost: chunkCost, input: inTok, output: outTok),
                    reservationId: reservationId, screening: report
                )
                transport.onSettled?(chunkCost)
            } else {
                pendingReceipt = true
                transport.onPending?()
                store?.markBudgetReservationUnknown(
                    reservationId,
                    detail: "Gemini 音频 HTTP 200 回复缺少 usageMetadata (\(modelId))"
                )
                try store?.saveASRCache(hash: hash, engine: "gemini_api", modelId: modelId, cues: localCues, words: [], costUSD: 0, screening: report)
            }

            let shifted = shiftCues(localCues, byOffsetMs: chunk.offsetMs)
            allCues.append(contentsOf: shifted)
            prevTailLines = shifted.suffix(2).map(\.sourceText)

            apiCalls += 1
            totalInTok += inTok
            totalOutTok += outTok
            totalCost += chunkCost
        }

        let pass = ASRScreening.review(allCues)
        let cleaned = SegmentationAndQC.splitAllOverlongCues(pass.cues, preset: preset)
        onProgress?(1.0, String(format: "Gemini 转写完成（%d 句 · 实花 $%.4f）", cleaned.count, totalCost))
        var result = TranscriptionResult(
            cues: cleaned,
            words: [],
            engineUsed: "gemini_api",
            modelUsed: modelId,
            audioDurationSeconds: totalDuration,
            actualCostUSD: totalCost,
            savedByCacheUSD: totalSaved,
            inputTokens: totalInTok,
            outputTokens: totalOutTok,
            cacheHitChunks: cacheHits,
            apiCalledChunks: apiCalls
        )
        result.rejectedNonSpeechCount = rejectedCount + pass.rejectedCount
        result.hasPendingReceipt = pendingReceipt
        return result
    }

    private struct RejectedGeminiASRPayload: Error {
        let reason: Error
        let inputTokens: Int
        let outputTokens: Int
        let hasUsageMetadata: Bool
    }
    private struct RawASRSegment {
        let startSec: Double
        let endSec: Double
        let text: String
    }

    private static func callGeminiAudioChunk(
        audioData: Data,
        mimeType: String,
        chunkDurationSec: Double,
        modelId: String,
        apiKey: String,
        language: String,
        videoTitle: String,
        glossary: [GlossaryEntry],
        prevTailLines: [String],
        preset: SubtitleStylePreset,
        chunkIndex: Int,
        totalChunks: Int,
        transport: HTTPTransport
    ) async throws -> (segments: [RawASRSegment], inputTokens: Int, outputTokens: Int, hasUsageMetadata: Bool) {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(modelId):generateContent") else {
            throw TranslationError.httpFailure(statusCode: 0, chunkIndex: chunkIndex, detail: "无效的 Gemini 模型 ID")
        }

        let prioritizedTerms = prioritizedGlossaryTerms(for: videoTitle, glossary: glossary, language: language, limit: 40)
        let glossaryHint = prioritizedTerms.joined(separator: ", ")

        let langInstruction: String
        if language.isEmpty || language == "auto" {
            langInstruction = "The audio may contain MULTIPLE spoken languages (for example, Japanese anime/movie voice acting mixed with English or Chinese commentary). Transcribe EVERY spoken utterance verbatim in its own original spoken language & script (e.g., Japanese in 日本語, English in English, Chinese in 中文) without translating or skipping secondary languages."
        } else {
            langInstruction = "The primary spoken language is '\(language)', though embedded clips, hooks, or quotes may briefly use another language (such as Japanese, Chinese, or English). Transcribe ALL spoken dialogue verbatim in whatever language is actually spoken — NEVER skip or drop non-primary language lines."
        }

        let prevHint = prevTailLines.isEmpty ? "" : "\nPrevious clip ended with: \(prevTailLines.joined(separator: " / "))"
        let titleHint = videoTitle.isEmpty ? "" : "\nVideo title: \(videoTitle)"
        let termsHint = glossaryHint.isEmpty ? "" : "\nExact spellings & creator terminology to recognize accurately: \(glossaryHint)"

        let promptText = """
        You are an ultra-accurate multilingual broadcast subtitle transcription engine.
        \(langInstruction)\(titleHint)\(termsHint)\(prevHint)

        Audio clip duration: \(String(format: "%.2f", chunkDurationSec)) seconds (timestamps MUST be in seconds from 0.00 to \(String(format: "%.2f", chunkDurationSec))).
        Rules:
        1. Output ALL audible human speech segments with accurate `start_sec` and `end_sec` matching when the speaker actually speaks those exact words.
        2. Transcribe EVERY spoken line — including opening hooks, embedded anime/movie character dialogue, whispers, and lines spoken over loud background music or combat sound effects. Only omit intervals with ZERO spoken words (pure instrumental music or silence), and NEVER stretch silence onto a spoken word.
        3. Keep every segment a clean single-line subtitle (about 1.0–4.5 seconds; max ~\(preset.maxSourceCharsPerLine) English chars or ~\(preset.maxChineseCharsPerLine) CJK/Japanese chars). Break naturally at clause/breath boundaries.
        4. Spell brand names, AI tools, and version numbers accurately. Whenever spoken audio resembles a product name, version number, or proper noun appearing in the Video title or glossary (e.g., Kling 4.5, Higgsfield, Seedance, ChatGPT, Midjourney, DaVinci Resolve), prefer the exact spelling and version from the Video title or glossary.
        5. Return ONLY JSON matching the schema {"segments":[{"start_sec":0.0,"end_sec":2.4,"text":"..."}]}.
        """

        var genConfig: [String: Any] = [
            "temperature": 0.1,
            "responseMimeType": "application/json",
            "responseSchema": [
                "type": "OBJECT",
                "properties": [
                    "segments": [
                        "type": "ARRAY",
                        "items": [
                            "type": "OBJECT",
                            "properties": [
                                "start_sec": ["type": "NUMBER"],
                                "end_sec": ["type": "NUMBER"],
                                "text": ["type": "STRING"],
                            ],
                            "required": ["start_sec", "end_sec", "text"],
                        ],
                    ],
                ],
                "required": ["segments"],
            ],
        ]
        // Keep reasoning lightweight on audio transcription for faster & cheaper output
        let lowerModel = modelId.lowercased()
        if !lowerModel.contains("transcribe") {
            if lowerModel.contains("gemini-4") || lowerModel.contains("gemini-helium") || lowerModel.contains("gemini-3") {
                genConfig["thinkingConfig"] = ["thinkingLevel": "LOW"]
            } else if lowerModel.contains("gemini-2.5") {
                genConfig["thinkingConfig"] = ["thinkingBudget": 0]
            }
        }

        let bodyObj: [String: Any] = [
            "contents": [
                [
                    "role": "user",
                    "parts": [
                        ["text": promptText],
                        [
                            "inlineData": [
                                "mimeType": mimeType,
                                "data": audioData.base64EncodedString(),
                            ],
                        ],
                    ],
                ],
            ],
            "generationConfig": genConfig,
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 180
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)

        let resp = try await sendWithTransient5xxRetry(req, transport: transport, chunkIndex: chunkIndex, totalChunks: totalChunks, providerLabel: "Gemini")

        guard let root = try? JSONSerialization.jsonObject(with: resp.body) as? [String: Any] else {
            throw TranslationError.malformedJSON(chunkIndex: chunkIndex, detail: "Gemini 音频转写响应不是合法 JSON")
        }
        // Extract billable token usage FIRST on any HTTP 2xx payload so rejected/malformed replies still get charged (`P0-D`)!
        let usage = root["usageMetadata"] as? [String: Any]
        let parsedIn = TaskLifecycleGuards.strictNonNegativeInt(usage?["promptTokenCount"])
        let parsedCand = TaskLifecycleGuards.strictNonNegativeInt(usage?["candidatesTokenCount"])
        let parsedThoughts = TaskLifecycleGuards.strictNonNegativeInt(usage?["thoughtsTokenCount"]) ?? 0
        let hasUsageMetadata = (parsedIn != nil && parsedCand != nil)
        let inTok = parsedIn ?? 0
        let outTok = (parsedCand ?? 0) + parsedThoughts

        guard let candidates = root["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]],
              let text = parts.filter({ $0["thought"] as? Bool != true }).compactMap({ $0["text"] as? String }).first,
              !text.isEmpty else {
            throw RejectedGeminiASRPayload(
                reason: TranslationError.malformedJSON(chunkIndex: chunkIndex, detail: "Gemini 音频转写未返回有效 JSON 文本"),
                inputTokens: inTok,
                outputTokens: outTok,
                hasUsageMetadata: hasUsageMetadata
            )
        }

        do {
            let segments = try parseGeminiASRRawSegments(text, chunkIndex: chunkIndex)
            return (segments, inTok, outTok, hasUsageMetadata)
        } catch {
            throw RejectedGeminiASRPayload(reason: error, inputTokens: inTok, outputTokens: outTok, hasUsageMetadata: hasUsageMetadata)
        }
    }

    public static func parseGeminiASRJSON(_ jsonText: String, chunkIndex: Int = 0) throws -> [SubtitleCue] {
        let raw = try parseGeminiASRRawSegments(jsonText, chunkIndex: chunkIndex)
        let checked = ASRScreening.review(buildSanitizedCuesFromSegments(raw, maxChunkDurationMs: Int.max))
        return displayedSegments(checked.cues, durationMs: Int.max)
    }

    private static func parseGeminiASRRawSegments(_ jsonText: String, chunkIndex: Int) throws -> [RawASRSegment] {
        guard let data = jsonText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = obj["segments"] as? [[String: Any]] else {
            throw TranslationError.malformedJSON(chunkIndex: chunkIndex, detail: "缺少 segments 数组")
        }
        var out: [RawASRSegment] = []
        for item in arr {
            let text = (item["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            guard let start = TaskLifecycleGuards.strictNonNegativeDouble(item["start_sec"]),
                  let end = TaskLifecycleGuards.strictNonNegativeDouble(item["end_sec"]), end > start,
                  end < Double(Int.max / 2) / 1_000 else {
                throw TranslationError.malformedJSON(chunkIndex: chunkIndex, detail: "语音片段时间无效")
            }
            out.append(RawASRSegment(startSec: start, endSec: end, text: text))
        }
        return out
    }

    // Apply a readable minimum only after deciding whether the original sound was speech.
    private static func displayedSegments(_ cues: [SubtitleCue], durationMs: Int) -> [SubtitleCue] {
        var shown = boundedCues(cues, durationMs: durationMs)
        for i in shown.indices {
            shown[i].index = i + 1
            shown[i].endMs = min(durationMs, max(shown[i].endMs, shown[i].startMs + 280))
        }
        return shown
    }

    private static func buildSanitizedCuesFromSegments(_ raw: [RawASRSegment], maxChunkDurationMs: Int) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        for seg in raw.sorted(by: { $0.startSec < $1.startSec }) {
            let clean = SegmentationAndQC.sanitizeSingleLine(seg.text)
            guard !clean.isEmpty else { continue }
            guard seg.startSec < Double(maxChunkDurationMs) / 1000 else { continue }
            let startMs = max(0, Int((seg.startSec * 1000.0).rounded()))
            let endMs = min(maxChunkDurationMs, Int((seg.endSec * 1000.0).rounded()))
            cues.append(SubtitleCue(index: cues.count + 1, startMs: startMs, endMs: endMs, sourceText: clean))
        }
        return cues
    }

    // MARK: Cloud Route B — OpenAI API Audio Transcription (whisper-1 + gpt-transcribe Auto-Align + Opening Rescue)

    private static func runOpenAIWhisperTranscription(
        videoURL: URL,
        language: String,
        videoTitle: String,
        glossary: [GlossaryEntry],
        timeRangeMs: (startMs: Int, endMs: Int)? = nil,
        settings: AppSettings,
        preset: SubtitleStylePreset,
        workingDir: URL,
        store: SQLiteStore?,
        usageProject: BilineProject?,
        reviewIntro: IntroReviewer?,
        keyStore: APIKeyStore,
        transport: CheckedAudioTransport,
        onProgress: (@Sendable (Double, String) -> Void)?
    ) async throws -> TranscriptionResult {
        let modelId = settings.openAIASRModel.isEmpty ? "whisper-1" : settings.openAIASRModel
        let isWhisper1 = modelId.lowercased() == "whisper-1"

        onProgress?(0.04, "正在查找人声停顿和片头对白…")
        let energyBinMs = 100
        let (energyBins, energyDurationMs) = await ForcedAligner.extractAudioEnergyBins(
            from: videoURL,
            timeRangeMs: timeRangeMs,
            binMs: energyBinMs
        )
        try Task.checkCancellation()
        let baseRangeStartMs = max(0, timeRangeMs?.startMs ?? 0)

        let customRangesMs: [(startMs: Int, endMs: Int)]?
        if !isWhisper1 && energyDurationMs > 500 {
            let localPlanned = ForcedAligner.planVADSpeechChunkRanges(
                totalDurationMs: energyDurationMs,
                energyBins: energyBins,
                binMs: energyBinMs,
                targetChunkMs: 60_000,
                minChunkMs: 35_000,
                maxChunkMs: 85_000
            )
            if !localPlanned.isEmpty {
                customRangesMs = localPlanned.map { (baseRangeStartMs + $0.startMs, baseRangeStartMs + $0.endMs) }
            } else {
                customRangesMs = nil
            }
        } else {
            customRangesMs = nil
        }

        let isTargetedOpeningRange = (timeRangeMs?.startMs == 0 && (timeRangeMs?.endMs ?? Int.max) <= 45_000)
        let isTargetedShortGapRange: Bool = {
            guard let r = timeRangeMs else { return false }
            let span = r.endMs - r.startMs
            return span > 0 && span <= 60_000
        }()
        onProgress?(0.07, timeRangeMs == nil
            ? (isWhisper1 ? "正在提取音频，准备逐词对轴…" : "正按停顿切分音频，每段约 60 秒…")
            : "正在切取目标区间音频…")
        let chunkDir = workingDir.appendingPathComponent("asr_openai_chunks", isDirectory: true)
        var (chunks, totalDuration) = try await extractCompressedAudioChunks(
            from: videoURL,
            chunkSeconds: isWhisper1 ? Double(TranscriptionEngine.openAIWhisper.defaultChunkSeconds) : 60.0,
            timeRangeMs: timeRangeMs,
            customRangesMs: customRangesMs,
            voiceIsolateFilter: isTargetedOpeningRange,
            outputDir: chunkDir
        )

        let gHash = TranslationPipeline.glossaryFingerprint(glossary)
        let glossaryKeywords = prioritizedGlossaryTerms(
            for: videoTitle,
            glossary: glossary,
            language: language,
            limit: 16
        )

        // Check once if local Metal whisper-cli is ready for $0 millisecond anchor alignment
        let localCLI = settings.whisperCLIPath == "__disabled__" || isWhisper1 ? nil
            : ShellRunner.locateBinary("whisper-cli", preferred: settings.whisperCLIPath)
        let localModelURL = localCLI == nil ? nil : discoverWhisperModels(extraPath: settings.whisperModelPath).first
        let canUseLocalMetalAnchors = (localCLI != nil && localModelURL != nil && settings.whisperCLIPath != "__disabled__")

        // Pre-probe Chunk #0 with $0 local Metal anchors BEFORE calling OpenAI:
        // If Chunk #0 begins with a mixed-language cold open (e.g. 00:00->00:16.2 Japanese anime intro over BGM followed by English narration),
        // majority English would otherwise suppress Japanese in both OpenAI and Whisper. Splitting Chunk #0 right at the detected first
        // main-narration word isolates the pure cold open ($0.00 extra OpenAI cost!) so both Japanese & English transcribe cleanly.
        var precomputedAnchorsByIndex: [Int: [WordTiming]] = [:]
        if timeRangeMs == nil, !isWhisper1, canUseLocalMetalAnchors,
           let cli = localCLI, let modelURL = localModelURL,
           let firstChunk = chunks.first, firstChunk.offsetMs == 0, firstChunk.durationSeconds >= 18.0 {
            let chunk0DurMs = max(1, Int((firstChunk.durationSeconds * 1000.0).rounded()))
            onProgress?(0.09, "本机正在检查片头语种和时间…")
            let initialAnchors = await extractLocalWhisperAnchorWords(
                cliPath: cli,
                modelURL: modelURL,
                audioURL: firstChunk.url,
                language: language,
                workingDir: chunkDir.appendingPathComponent("anchor_pre0", isDirectory: true)
            )
            if let firstAnchorStartMs = initialAnchors.first?.startMs,
               firstAnchorStartMs >= 3_000,
               firstAnchorStartMs + 4_000 < chunk0DurMs {
                let c0Bins = sliceEnergyBins(energyBins, binMs: energyBinMs, relativeStartMs: 0, durationMs: chunk0DurMs)
                let probeCue = [SubtitleCue(index: 1, startMs: firstAnchorStartMs, endMs: firstAnchorStartMs + 400, sourceText: "probe")]
                if ForcedAligner.detectOpeningSpeechGap(cues: probeCue, energyBins: c0Bins, binMs: energyBinMs, minGapMs: 3_000) != nil {
                    let splitMs = max(2_500, firstAnchorStartMs - 120)
                    let splitDir = chunkDir.appendingPathComponent("cold_open_split", isDirectory: true)
                    let (introSlices, _) = (try? await extractCompressedAudioChunks(
                        from: videoURL,
                        chunkSeconds: 60.0,
                        timeRangeMs: (startMs: 0, endMs: splitMs),
                        customRangesMs: [(0, splitMs)],
                        voiceIsolateFilter: true,
                        outputDir: splitDir
                    )) ?? ([], 0)
                    let (bodySlices, _) = (try? await extractCompressedAudioChunks(
                        from: videoURL,
                        chunkSeconds: 60.0,
                        timeRangeMs: (startMs: splitMs, endMs: chunk0DurMs),
                        customRangesMs: [(splitMs, chunk0DurMs)],
                        voiceIsolateFilter: false,
                        outputDir: splitDir
                    )) ?? ([], 0)
                    if let introSlice = introSlices.first, let bodySlice = bodySlices.first {
                        chunks = [introSlice, bodySlice] + Array(chunks.dropFirst())
                    } else {
                        precomputedAnchorsByIndex[0] = initialAnchors
                    }
                } else {
                    precomputedAnchorsByIndex[0] = initialAnchors
                }
            } else if !initialAnchors.isEmpty {
                precomputedAnchorsByIndex[0] = initialAnchors
            }
        }

        var allWords: [WordTiming] = []
        var allCues: [SubtitleCue] = []
        var totalCost = 0.0
        var totalSaved = 0.0
        var cacheHits = 0
        var apiCalls = 0
        var rejectedCount = 0
        var pendingReceipt = false
        var usedNativeTimestamps = false
        var usedMetalAnchors = false
        var usedEnergyIslands = false
        var negotiatedProfileHint: Int? = nil

        for (idx, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            let pct = 0.10 + 0.80 * (Double(idx) / Double(max(1, chunks.count)))
            let audioData = try Data(contentsOf: chunk.url)
            let isOpeningChunk = (chunk.offsetMs == 0 && idx == 0)
            let isMultilingualShortGap = isTargetedShortGapRange && !isOpeningChunk && (language.isEmpty || language.lowercased() == "auto")
            let chunkPromptHint = buildWhisperPromptHint(
                videoTitle: videoTitle,
                glossary: glossary,
                language: language,
                modelId: modelId,
                isOpeningChunk: isOpeningChunk,
                isMultilingualGapRescue: isMultilingualShortGap
            )
            let hash = chunkFingerprint(
                audioData: audioData,
                engine: "openai_whisper",
                modelId: modelId,
                language: language,
                glossaryHash: gHash,
                extraTag: (isOpeningChunk ? "open" : "body")
                    + (chunkPromptHint.isEmpty ? "" : "|" + TranslationPipeline.sha256Hex(chunkPromptHint))
            )

            let cached = store?.lookupASRCache(hash: hash)
            if timeRangeMs?.startMs == 0 {
                try await confirmIntro(audio: audioData, chunk: chunk, model: modelId, provider: .openAI,
                                       settings: settings, cached: cached != nil,
                                       enhanced: isTargetedOpeningRange && chunk.mimeType == "audio/mp3",
                                       terms: chunkPromptHint.isEmpty ? 0 : min(35, glossary.count), title: !videoTitle.isEmpty && !isOpeningChunk && chunkPromptHint.contains(videoTitle), review: reviewIntro)
            }
            if let cached {
                if store?.isAwaitingASRReceipt(for: hash) == true { pendingReceipt = true }
                // Re-check legacy results locally. Keep the original cache identity and receipt.
                let screened = ASRScreening.review(cached.cues, words: cached.words)
                rejectedCount += (cached.screening?.rejectedCount ?? 0) + screened.rejectedCount
                let localCues: [SubtitleCue]
                if screened.words.isEmpty {
                    localCues = screened.cues
                } else {
                    localCues = ASRScreening.regroup(screened.words, segments: screened.cues, preset: preset)
                }
                allWords.append(contentsOf: shiftWords(screened.words, byOffsetMs: chunk.offsetMs))
                allCues.append(contentsOf: shiftCues(localCues, byOffsetMs: chunk.offsetMs))
                cacheHits += 1
                totalSaved += cached.savedCostHintUSD
                onProgress?(pct, "OpenAI 转写第 \(idx + 1)/\(chunks.count) 块命中缓存（$0.00 复用）")
                continue
            }

            onProgress?(pct, "OpenAI \(modelId) 正在转写第 \(idx + 1)/\(chunks.count) 块…")
            try Task.checkCancellation()
            guard let apiKey = keyStore.loadKey(for: .openAI), !apiKey.isEmpty else {
                throw TranslationError.missingAPIKey(.openAI)
            }
            let activeKeywords = isWhisper1 || chunkPromptHint.isEmpty ? [] : glossaryKeywords
            let estOpenAICost = estimateOpenAIASRHoldUSD(
                modelId: modelId,
                durationSeconds: chunk.durationSeconds,
                promptText: chunkPromptHint,
                keywordCount: activeKeywords.count
            )
            let reservationId = try store?.reserveBudget(
                limitUSD: settings.monthlyBudgetLimitUSD,
                amountUSD: estOpenAICost,
                projectId: usageProject?.id,
                provider: "openai_whisper",
                modelId: modelId,
                scopeKey: hash
            )
            let parsed: OpenAIChunkParseResult
            let winningProfileIdx: Int
            do {
                (parsed, winningProfileIdx) = try await callOpenAIWhisperChunkWithProfileHint(
                    audioData: audioData,
                    filename: chunk.url.lastPathComponent,
                    mimeType: chunk.mimeType,
                    modelId: modelId,
                    apiKey: apiKey,
                    baseURL: settings.openAIBaseURL,
                    language: language,
                    promptHint: chunkPromptHint,
                    keywords: activeKeywords,
                    chunkDurationSec: chunk.durationSeconds,
                    chunkIndex: idx,
                    totalChunks: chunks.count,
                    preferredProfileIndex: negotiatedProfileHint,
                    transport: transport
                )
            } catch let rejected as RejectedOpenAIASRPayload {
                if rejected.asrUsage.hasBillableReport {
                    let priced = computeOpenAIASRCost(
                        modelId: modelId,
                        usage: rejected.asrUsage,
                        fallbackDurationSeconds: chunk.durationSeconds
                    )
                    if let billedCost = priced.costUSD, !priced.requiresManualReconciliation {
                        let rec = usage(
                            usageProject,
                            engine: "openai_whisper",
                            model: modelId,
                            cost: billedCost,
                            input: priced.inputTokens,
                            output: priced.outputTokens
                        ) ?? UsageRecord(
                            projectId: nil,
                            projectTitle: videoTitle.isEmpty ? "OpenAI Audio" : videoTitle,
                            provider: "openai_whisper",
                            modelId: modelId,
                            inputTokens: priced.inputTokens,
                            outputTokens: priced.outputTokens,
                            costUSD: billedCost
                        )
                        try? store?.settleBudgetReservation(reservationId, usage: rec)
                        transport.onSettled?(billedCost)
                    } else {
                        transport.onPending?()
                        store?.markBudgetReservationUnknown(
                            reservationId,
                            detail: "OpenAI 音频未知计价模型 (\(modelId)) 异常回复：audio_in=\(rejected.asrUsage.audioInputTokens), text_in=\(rejected.asrUsage.textInputTokens), in=\(priced.inputTokens), out=\(priced.outputTokens)"
                        )
                    }
                } else {
                    transport.onPending?()
                    store?.markBudgetReservationUnknown(
                        reservationId,
                        detail: "OpenAI 音频 HTTP 200 异常回复缺少用量明细：\(rejected.reason.localizedDescription)"
                    )
                }
                throw rejected.reason
            } catch {
                transport.accountForFailure(error, reservation: reservationId, store: store)
                throw (error as? UnsentRequest)?.underlying ?? error
            }
            if negotiatedProfileHint == nil {
                negotiatedProfileHint = winningProfileIdx
            }

            let chunkDurMs = max(1, Int((chunk.durationSeconds * 1000.0).rounded()))
            let chunkEnergyBins = sliceEnergyBins(
                energyBins,
                binMs: energyBinMs,
                relativeStartMs: max(0, chunk.offsetMs - baseRangeStartMs),
                durationMs: chunkDurMs
            )

            var finalChunkWords = parsed.words
            var finalChunkCues = parsed.fallbackCues

            if parsed.hadNativeTimestamps {
                usedNativeTimestamps = true
                if !finalChunkWords.isEmpty {
                    finalChunkCues = ASRScreening.regroup(finalChunkWords, segments: parsed.fallbackCues, preset: preset)
                } else if !finalChunkCues.isEmpty {
                    finalChunkCues = SegmentationAndQC.splitAllOverlongCues(finalChunkCues, preset: preset)
                }
            } else if let plainText = parsed.plainText, !plainText.isEmpty {
                // Model returned accurate punctuated text without native timestamps -> Force-align!
                var anchorWords: [WordTiming] = precomputedAnchorsByIndex[idx] ?? []
                if anchorWords.isEmpty, canUseLocalMetalAnchors, let cli = localCLI, let modelURL = localModelURL {
                    onProgress?(min(0.90, pct + 0.01), "第 \(idx + 1)/\(chunks.count) 块正在本机免费对轴…")
                    anchorWords = await extractLocalWhisperAnchorWords(
                        cliPath: cli,
                        modelURL: modelURL,
                        audioURL: chunk.url,
                        language: language,
                        transcriptHint: plainText,
                        chunkDurationMs: chunkDurMs,
                        workingDir: chunkDir.appendingPathComponent("anchor_\(idx)", isDirectory: true)
                    )
                } else if !anchorWords.isEmpty, SegmentationAndQC.usesUnspacedScript(plainText),
                          canUseLocalMetalAnchors, let cli = localCLI, let modelURL = localModelURL {
                    // Enrich precomputed Chunk #0 anchors if it still contains large multi-second foreign sub-gaps
                    anchorWords = await enrichAnchorsWithForeignSubGaps(
                        baseAnchors: anchorWords,
                        cliPath: cli,
                        modelURL: modelURL,
                        audioURL: chunk.url,
                        transcriptHint: plainText,
                        chunkDurationMs: chunkDurMs,
                        workingDir: chunkDir.appendingPathComponent("anchor_\(idx)_sub", isDirectory: true)
                    )
                }
                if !anchorWords.isEmpty {
                    usedMetalAnchors = true
                    finalChunkWords = ForcedAligner.alignTokensToAnchors(
                        transcriptText: plainText,
                        anchorWords: anchorWords,
                        chunkDurationMs: chunkDurMs,
                        energyBins: chunkEnergyBins,
                        binMs: energyBinMs
                    )
                    finalChunkCues = SegmentationAndQC.segmentWordsIntoCues(
                        words: finalChunkWords,
                        maxSourceChars: preset.maxSourceCharsPerLine,
                        maxChineseChars: preset.maxChineseCharsPerLine
                    )
                } else {
                    usedEnergyIslands = true
                    let aligned = ForcedAligner.alignTranscriptToSpeechIslands(
                        transcriptText: plainText,
                        energyBins: chunkEnergyBins,
                        binMs: energyBinMs,
                        chunkDurationMs: chunkDurMs,
                        maxSourceChars: preset.maxSourceCharsPerLine,
                        maxChineseChars: preset.maxChineseCharsPerLine
                    )
                    finalChunkWords = aligned.words
                    finalChunkCues = aligned.cues
                }
            } else if finalChunkCues.isEmpty, parsed.screening.rejectedCount == 0,
                      timeRangeMs == nil,
                      canUseLocalMetalAnchors,
                      let cli = localCLI,
                      let modelURL = localModelURL {
                // Safety fallback: if gpt-transcribe returned an empty string on an audible chunk (e.g. heavy fight SFX / music),
                // recover speech with $0 local Metal whisper-cli instead of leaving a 55-second blank hole!
                let activeMs = chunkEnergyBins.filter { $0 >= 0.018 }.count * energyBinMs
                if activeMs >= 2_200 {
                    onProgress?(min(0.90, pct + 0.01), "第 \(idx + 1)/\(chunks.count) 块没有云端结果，正在本机免费补听…")
                    let fallbackWords = await extractLocalWhisperAnchorWords(
                        cliPath: cli,
                        modelURL: modelURL,
                        audioURL: chunk.url,
                        language: language,
                        transcriptHint: "",
                        chunkDurationMs: chunkDurMs,
                        workingDir: chunkDir.appendingPathComponent("anchor_\(idx)", isDirectory: true)
                    )
                    if !fallbackWords.isEmpty {
                        usedMetalAnchors = true
                        finalChunkWords = ForcedAligner.boundedWords(fallbackWords, durationMs: chunkDurMs)
                        finalChunkCues = SegmentationAndQC.segmentWordsIntoCues(
                            words: finalChunkWords,
                            maxSourceChars: preset.maxSourceCharsPerLine,
                            maxChineseChars: preset.maxChineseCharsPerLine
                        )
                    }
                }
            }

            let priced = computeOpenAIASRCost(
                modelId: modelId,
                usage: parsed.asrUsage,
                fallbackDurationSeconds: chunk.durationSeconds
            )
            let chunkCost = priced.costUSD ?? 0
            finalChunkWords = ForcedAligner.boundedWords(finalChunkWords, durationMs: chunkDurMs)
            let screened = ASRScreening.review(
                boundedCues(finalChunkCues, durationMs: chunkDurMs),
                words: finalChunkWords)
            finalChunkCues = screened.cues
            finalChunkWords = screened.words
            var report = parsed.screening
            report.rejectedCount += screened.rejectedCount
            rejectedCount += report.rejectedCount
            if priced.requiresManualReconciliation {
                pendingReceipt = true
                transport.onPending?()
                store?.markBudgetReservationUnknown(
                    reservationId,
                    detail: "OpenAI 音频未知计价或缺少用量回执 (\(modelId))：audio_in=\(parsed.asrUsage.audioInputTokens), text_in=\(parsed.asrUsage.textInputTokens), in=\(priced.inputTokens), out=\(priced.outputTokens)"
                )
                try store?.saveASRCache(hash: hash, engine: "openai_whisper", modelId: modelId, cues: finalChunkCues, words: finalChunkWords, costUSD: 0, screening: report)
            } else {
                try store?.saveASRCheckpoint(
                    hash: hash, engine: "openai_whisper", modelId: modelId, cues: finalChunkCues,
                    words: finalChunkWords, costUSD: chunkCost,
                    usage: usage(
                        usageProject,
                        engine: "openai_whisper",
                        model: modelId,
                        cost: chunkCost,
                        input: priced.inputTokens,
                        output: priced.outputTokens
                    ),
                    reservationId: reservationId, screening: report
                )
                transport.onSettled?(chunkCost)
            }

            let shiftedWords = shiftWords(finalChunkWords, byOffsetMs: chunk.offsetMs)
            allWords.append(contentsOf: shiftedWords)
            allCues.append(contentsOf: shiftCues(finalChunkCues, byOffsetMs: chunk.offsetMs))
            apiCalls += 1
            totalCost += chunkCost
        }

        // Strict single-line + overlap sanitization across the entire timeline
        let pass = ASRScreening.review(allCues, words: allWords)
        let mergedCues = SegmentationAndQC.splitAllOverlongCues(pass.cues, preset: preset)

        let alignmentLabel: String = {
            if usedMetalAnchors && usedNativeTimestamps { return "逐词时间与本机补轴" }
            if usedMetalAnchors { return "本机逐词对轴" }
            if usedEnergyIslands { return "本机按停顿对轴" }
            if usedNativeTimestamps { return "原生时间戳" }
            return cacheHits > 0 ? "缓存复用" : ""
        }()

        var result = TranscriptionResult(
            cues: mergedCues,
            words: pass.words,
            engineUsed: "openai_whisper",
            modelUsed: modelId,
            audioDurationSeconds: totalDuration,
            actualCostUSD: totalCost,
            savedByCacheUSD: totalSaved,
            cacheHitChunks: cacheHits,
            apiCalledChunks: apiCalls,
            rescuedIntroCueCount: 0,
            alignmentMethod: alignmentLabel
        )

        result.rejectedNonSpeechCount = rejectedCount + pass.rejectedCount
        result.hasPendingReceipt = pendingReceipt

        // Automatic Mixed-Language / Japanese Opening Gap Rescue (00:00 -> firstCue.startMs)
        if timeRangeMs == nil && settings.autoRescueIntroGap {
            result = await attemptOpeningIntroRescue(
                baseResult: result,
                videoURL: videoURL,
                energyBins: energyBins,
                glossary: glossary,
                settings: settings,
                preset: preset,
                workingDir: workingDir,
                store: store,
                usageProject: usageProject,
                reviewIntro: reviewIntro,
                keyStore: keyStore,
                transport: transport,
                onProgress: onProgress
            )
        }

        let alignSuffix = result.alignmentMethod.isEmpty ? "" : " · \(result.alignmentMethod)"
        let rescueSuffix = result.rescuedIntroCueCount > 0 ? " · 已确认补听片头 \(result.rescuedIntroCueCount) 句" : ""
        onProgress?(1.0, String(format: "OpenAI 转写完成（%d 句%@%@ · 实花 $%.4f）", result.cues.count, alignSuffix, rescueSuffix, result.actualCostUSD))
        return result
    }

    /// Offers a local audition for possible opening dialogue missed by ASR (e.g., 00:00–00:15.8 Japanese anime intro over loud BGM).
    /// Prefers Gemini API when configured (~$0.001 or $0 cache); falls back to voice-isolated OpenAI retry otherwise.
    private static func attemptOpeningIntroRescue(
        baseResult: TranscriptionResult,
        videoURL: URL,
        energyBins: [Float],
        glossary: [GlossaryEntry],
        settings: AppSettings,
        preset: SubtitleStylePreset,
        workingDir: URL,
        store: SQLiteStore?,
        usageProject: BilineProject?,
        reviewIntro: IntroReviewer?,
        keyStore: APIKeyStore,
        transport: CheckedAudioTransport,
        onProgress: (@Sendable (Double, String) -> Void)?
    ) async -> TranscriptionResult {
        guard reviewIntro != nil, !Task.isCancelled, !energyBins.isEmpty, let gap = ForcedAligner.detectOpeningSpeechGap(
            cues: baseResult.cues,
            energyBins: energyBins,
            binMs: 100,
            minGapMs: 2_500,
            maxRescueEndMs: 45_000
        ) else {
            return baseResult
        }

        let firstExistingStartMs = baseResult.cues.map(\.startMs).min() ?? gap.endMs
        let gapLabel = String(format: "00:00–00:%04.1f", Double(gap.endMs) / 1000.0)
        var updated = baseResult
        var rescuedCues: [SubtitleCue] = []

        // Route 1: Gemini API key ready (native Japanese/English/Chinese mixed-language recognition over loud BGM)
        if keyStore.hasKey(for: .gemini) {
            onProgress?(0.93, "片头 \(gapLabel) 缺字幕，正在准备试听…")
            do {
                let rescueDir = workingDir.appendingPathComponent("intro_rescue_gemini", isDirectory: true)
                let gemRes = try await runGeminiAPITranscription(
                    videoURL: videoURL,
                    language: "auto",
                    videoTitle: "",
                    glossary: glossary,
                    timeRangeMs: (startMs: 0, endMs: gap.endMs),
                    settings: settings,
                    preset: preset,
                    workingDir: rescueDir,
                    store: store,
                    usageProject: usageProject,
                    reviewIntro: reviewIntro,
                    keyStore: keyStore,
                    transport: transport,
                    onProgress: nil
                )
                rescuedCues = gemRes.cues
                updated.rejectedNonSpeechCount += gemRes.rejectedNonSpeechCount
                updated.hasPendingReceipt = updated.hasPendingReceipt || gemRes.hasPendingReceipt
                updated.actualCostUSD += gemRes.actualCostUSD
                updated.savedByCacheUSD += gemRes.savedByCacheUSD
                updated.inputTokens += gemRes.inputTokens
                updated.outputTokens += gemRes.outputTokens
                updated.cacheHitChunks += gemRes.cacheHitChunks
                updated.apiCalledChunks += gemRes.apiCalledChunks
            } catch is IntroReviewError {
                return updated
            } catch let err as TranslationError {
                let reason = err.localizedDescription
                updated.warningMessage = "Gemini 片头补听未完成：\(reason)"
                onProgress?(0.94, "Gemini 片头补听未完成（\(reason)）")
                let canOfferOpenAIFallback: Bool = {
                    switch err {
                    case .rateLimited, .missingAPIKey, .budgetExceeded:
                        return true
                    case .cacheInvalidatedRequiresApproval,
                         .pendingReceiptRequiresReconciliation,
                         .duplicateRequestInFlight:
                        return false
                    case .httpFailure(let code, _, _):
                        return code == 400 || code == 401 || code == 403 || code == 404 || code == 429
                    case .malformedJSON:
                        return false
                    }
                }()
                if !canOfferOpenAIFallback {
                    return updated
                }
            } catch {
                // Ambiguous transport/timeout error: do not cascade to another service, but surface warning explicitly.
                updated.warningMessage = "Gemini 片头补听未收到明确回执：\(error.localizedDescription)"
                onProgress?(0.94, "已保留正文，重试片头补听前请先核对回执。")
                return updated
            }
        }

        // Route 2: OpenAI voice-isolated rescue (bandpass 120–7500Hz + dynaudnorm + multilingual instruction for gpt-* models)
        if !Task.isCancelled, rescuedCues.isEmpty, keyStore.hasKey(for: .openAI) {
            onProgress?(0.94, "片头 \(gapLabel) 缺字幕，正在准备增强试听…")
            do {
                let rescueDir = workingDir.appendingPathComponent("intro_rescue_openai", isDirectory: true)
                let (isoSlices, _) = try await extractCompressedAudioChunks(
                    from: videoURL,
                    chunkSeconds: 60.0,
                    timeRangeMs: (startMs: 0, endMs: gap.endMs),
                    customRangesMs: [(0, gap.endMs)],
                    voiceIsolateFilter: true,
                    outputDir: rescueDir
                )
                if let slice = isoSlices.first {
                    let audioData = try Data(contentsOf: slice.url)
                    let rescueModel = settings.openAIASRModel.isEmpty ? "whisper-1" : settings.openAIASRModel
                    let rescuePrompt = buildWhisperPromptHint(videoTitle: "", glossary: [], language: "auto", modelId: rescueModel, isOpeningChunk: true)
                    let hash = chunkFingerprint(audioData: audioData, engine: "openai_whisper", modelId: rescueModel,
                                                language: "auto", glossaryHash: "", extraTag: "isolated-intro-v2")
                    let saved = store?.lookupASRCache(hash: hash)
                    try await confirmIntro(audio: audioData, chunk: slice, model: rescueModel, provider: .openAI,
                                           settings: settings, cached: saved != nil, enhanced: slice.mimeType == "audio/mp3",
                                           terms: 0, title: false, review: reviewIntro)
                    if let saved {
                        if store?.isAwaitingASRReceipt(for: hash) == true { updated.hasPendingReceipt = true }
                        let checked = ASRScreening.review(saved.cues)
                        rescuedCues = checked.cues
                        updated.rejectedNonSpeechCount += (saved.screening?.rejectedCount ?? 0) + checked.rejectedCount
                        updated.savedByCacheUSD += saved.savedCostHintUSD
                        updated.cacheHitChunks += 1
                    } else {
                        guard let openAIKey = keyStore.loadKey(for: .openAI), !openAIKey.isEmpty else { return updated }
                        let estIntroCost = estimateOpenAIASRHoldUSD(
                            modelId: rescueModel,
                            durationSeconds: slice.durationSeconds,
                            promptText: rescuePrompt
                        )
                        let introResId = try store?.reserveBudget(
                            limitUSD: settings.monthlyBudgetLimitUSD,
                            amountUSD: estIntroCost,
                            projectId: usageProject?.id,
                            provider: "openai_whisper",
                            modelId: rescueModel,
                            scopeKey: hash
                        )
                        let parsed: OpenAIChunkParseResult
                        do {
                            parsed = try await callOpenAIWhisperChunk(
                                audioData: audioData,
                                filename: slice.url.lastPathComponent,
                                mimeType: slice.mimeType,
                                modelId: rescueModel,
                                apiKey: openAIKey,
                                baseURL: settings.openAIBaseURL,
                                language: "auto",
                                promptHint: rescuePrompt,
                                keywords: [],
                                chunkDurationSec: slice.durationSeconds,
                                chunkIndex: 0,
                                totalChunks: 1,
                                transport: transport
                            )
                        } catch let rejected as RejectedOpenAIASRPayload {
                            if rejected.asrUsage.hasBillableReport {
                                let priced = computeOpenAIASRCost(
                                    modelId: rescueModel,
                                    usage: rejected.asrUsage,
                                    fallbackDurationSeconds: slice.durationSeconds
                                )
                                if let billedCost = priced.costUSD, !priced.requiresManualReconciliation {
                                    let rec = usage(
                                        usageProject,
                                        engine: "openai_whisper",
                                        model: rescueModel,
                                        cost: billedCost,
                                        input: priced.inputTokens,
                                        output: priced.outputTokens
                                    ) ?? UsageRecord(
                                        projectId: nil,
                                        projectTitle: "OpenAI Intro Rescue",
                                        provider: "openai_whisper",
                                        modelId: rescueModel,
                                        inputTokens: priced.inputTokens,
                                        outputTokens: priced.outputTokens,
                                        costUSD: billedCost
                                    )
                                    try? store?.settleBudgetReservation(introResId, usage: rec)
                                    transport.onSettled?(billedCost)
                                } else {
                                    transport.onPending?()
                                    store?.markBudgetReservationUnknown(
                                        introResId,
                                        detail: "OpenAI 片头音频未知计价模型 (\(rescueModel))：in=\(priced.inputTokens), out=\(priced.outputTokens)"
                                    )
                                }
                            } else {
                                transport.onPending?()
                                store?.markBudgetReservationUnknown(
                                    introResId,
                                    detail: "OpenAI 片头音频 HTTP 200 异常回复缺少用量回执"
                                )
                            }
                            throw rejected.reason
                        } catch {
                            transport.accountForFailure(error, reservation: introResId, store: store)
                            throw (error as? UnsentRequest)?.underlying ?? error
                        }
                        let introPriced = computeOpenAIASRCost(
                            modelId: rescueModel,
                            usage: parsed.asrUsage,
                            fallbackDurationSeconds: slice.durationSeconds
                        )
                        let cost = introPriced.costUSD ?? 0
                        updated.actualCostUSD += cost
                        updated.apiCalledChunks += 1

                        let gapDurMs = max(500, Int((slice.durationSeconds * 1000.0).rounded()))
                        if !parsed.words.isEmpty {
                            rescuedCues = ASRScreening.regroup(parsed.words, segments: parsed.fallbackCues, preset: preset)
                        } else if !parsed.fallbackCues.isEmpty {
                            rescuedCues = SegmentationAndQC.splitAllOverlongCues(parsed.fallbackCues, preset: preset)
                        } else if let plainText = parsed.plainText, !plainText.isEmpty {
                            let gapBins = sliceEnergyBins(energyBins, binMs: 100, relativeStartMs: 0, durationMs: gapDurMs)
                            let localCLI = settings.whisperCLIPath == "__disabled__" ? nil
                                : ShellRunner.locateBinary("whisper-cli", preferred: settings.whisperCLIPath)
                            let localModel = localCLI == nil ? nil : discoverWhisperModels(extraPath: settings.whisperModelPath).first
                            var introAnchors: [WordTiming] = []
                            if let cli = localCLI, let modelURL = localModel {
                                introAnchors = await extractLocalWhisperAnchorWords(
                                    cliPath: cli,
                                    modelURL: modelURL,
                                    audioURL: slice.url,
                                    language: "auto",
                                    workingDir: rescueDir.appendingPathComponent("anchor_intro", isDirectory: true)
                                )
                            }
                            if !introAnchors.isEmpty {
                                let alignedWords = ForcedAligner.alignTokensToAnchors(
                                    transcriptText: plainText,
                                    anchorWords: introAnchors,
                                    chunkDurationMs: gapDurMs,
                                    energyBins: gapBins,
                                    binMs: 100
                                )
                                rescuedCues = SegmentationAndQC.segmentWordsIntoCues(words: alignedWords, maxSourceChars: preset.maxSourceCharsPerLine)
                            } else {
                                let aligned = ForcedAligner.alignTranscriptToSpeechIslands(
                                    transcriptText: plainText,
                                    energyBins: gapBins,
                                    binMs: 100,
                                    chunkDurationMs: gapDurMs,
                                    maxSourceChars: preset.maxSourceCharsPerLine
                                )
                                rescuedCues = aligned.cues
                            }
                        }
                        let checked = ASRScreening.review(
                            rescuedCues, words: parsed.words)
                        rescuedCues = checked.cues
                        var report = parsed.screening
                        report.rejectedCount += checked.rejectedCount
                        updated.rejectedNonSpeechCount += report.rejectedCount
                        if introPriced.requiresManualReconciliation {
                            updated.hasPendingReceipt = true
                            transport.onPending?()
                            store?.markBudgetReservationUnknown(
                                introResId,
                                detail: "OpenAI 片头音频未知计价或缺少用量回执 (\(rescueModel))：in=\(introPriced.inputTokens), out=\(introPriced.outputTokens)"
                            )
                        } else {
                            try store?.saveASRCheckpoint(
                                hash: hash, engine: "openai_whisper", modelId: rescueModel, cues: rescuedCues,
                                words: checked.words, costUSD: cost,
                                usage: usage(
                                    usageProject,
                                    engine: "openai_whisper",
                                    model: rescueModel,
                                    cost: cost,
                                    input: introPriced.inputTokens,
                                    output: introPriced.outputTokens
                                ),
                                reservationId: introResId, screening: report
                            )
                            transport.onSettled?(cost)
                        }
                    }
                    if !rescuedCues.isEmpty, updated.warningMessage != nil {
                        updated.warningMessage = "Google Gemini 额度受限未完成，已改用 OpenAI 增强人声补听片头。"
                    }
                }
            } catch is IntroReviewError {
                // Keep any existing Gemini failure warning visible so the user knows why Gemini didn't run.
            } catch {
                let openAIErr = "OpenAI 片头补听未完成：\(error.localizedDescription)"
                if let prev = updated.warningMessage, !prev.isEmpty {
                    updated.warningMessage = "\(prev)；\(openAIErr)"
                } else {
                    updated.warningMessage = openAIErr
                }
            }
        }

        // Filter strictly before firstExistingStartMs and prepend cleanly
        let filtered: [SubtitleCue] = rescuedCues.compactMap { raw in
            guard raw.startMs < max(300, firstExistingStartMs - 150) else { return nil }
            var copy = raw
            copy.id = UUID()
            copy.endMs = min(copy.endMs, max(copy.startMs + 220, firstExistingStartMs - 40))
            return copy
        }

        guard !filtered.isEmpty else { return updated }

        var combined = filtered + updated.cues
        combined = SegmentationAndQC.splitAllOverlongCues(combined, preset: preset)
        combined = SegmentationAndQC.fixOverlaps(combined, minGapMs: 40)
        updated.cues = combined
        updated.rescuedIntroCueCount = filtered.count
        return updated
    }

    private static func sliceEnergyBins(
        _ bins: [Float],
        binMs: Int,
        relativeStartMs: Int,
        durationMs: Int
    ) -> [Float] {
        guard !bins.isEmpty else { return [] }
        let safeBinMs = max(1, binMs)
        let lo = max(0, min(bins.count - 1, relativeStartMs / safeBinMs))
        let hi = max(lo + 1, min(bins.count, (relativeStartMs + durationMs + safeBinMs - 1) / safeBinMs))
        return Array(bins[lo..<hi])
    }

    /// Runs local Metal `whisper-cli` ($0) on a single short audio chunk to obtain millisecond word anchors for forced alignment,
    /// and automatically runs isolated multi-language sub-gap passes when embedded foreign/anime dialogue clips (>= 4.2s) were skipped by primary language detection.
    private static func extractLocalWhisperAnchorWords(
        cliPath: String,
        modelURL: URL,
        audioURL: URL,
        language: String,
        transcriptHint: String = "",
        chunkDurationMs: Int = 0,
        workingDir: URL
    ) async -> [WordTiming] {
        do {
            try FileManager.default.createDirectory(at: workingDir, withIntermediateDirectories: true)
            let wavURL: URL
            if audioURL.pathExtension.lowercased() == "wav" {
                wavURL = audioURL
            } else {
                wavURL = workingDir.appendingPathComponent("anchor_16k.wav")
                if !FileManager.default.fileExists(atPath: wavURL.path) {
                    _ = try await extractAudio16kWAV(from: audioURL, to: wavURL, timeRangeMs: nil)
                }
            }
            let outBase = workingDir.appendingPathComponent("anchor_out").path
            let jsonURL = URL(fileURLWithPath: outBase + ".json")
            var words: [WordTiming] = []
            if FileManager.default.fileExists(atPath: jsonURL.path),
               let cachedData = try? Data(contentsOf: jsonURL) {
                words = parseWhisperFullJSONWords(cachedData)
            }
            if words.isEmpty {
                var args = [
                    "-m", modelURL.path,
                    "-f", wavURL.path,
                    "-ojf",
                    "-sow",
                    "-of", outBase,
                    "-l", language.isEmpty ? "auto" : language,
                ]
                if language.lowercased().hasPrefix("zh") {
                    args.append(contentsOf: ["--prompt", "以下是普通话简体中文字幕，请使用标准简体中文。"])
                }
                if let dtwPreset = detectWhisperDTWPreset(modelURL: modelURL) {
                    args.append(contentsOf: ["-dtw", dtwPreset])
                }
                let res = try await ShellRunner.run(executable: cliPath, arguments: args, timeoutSeconds: 180)
                guard res.exitCode == 0, FileManager.default.fileExists(atPath: jsonURL.path) else {
                    return []
                }
                let data = try Data(contentsOf: jsonURL)
                words = parseWhisperFullJSONWords(data)
            }

            if chunkDurationMs >= 8_000 && !words.isEmpty {
                words = await enrichAnchorsWithForeignSubGaps(
                    baseAnchors: words,
                    cliPath: cliPath,
                    modelURL: modelURL,
                    audioURL: wavURL,
                    transcriptHint: transcriptHint,
                    chunkDurationMs: chunkDurationMs,
                    workingDir: workingDir
                )
            }
            return words
        } catch {
            return []
        }
    }

    /// Slices large unanchored intervals (>= 4.2s) inside a 16kHz WAV and runs `$0` local `whisper-cli -l auto`
    /// so embedded Japanese/Chinese anime clips inside an English tutorial get true millisecond word anchors instead of getting skipped!
    private static func enrichAnchorsWithForeignSubGaps(
        baseAnchors: [WordTiming],
        cliPath: String,
        modelURL: URL,
        audioURL: URL,
        transcriptHint: String,
        chunkDurationMs: Int,
        workingDir: URL
    ) async -> [WordTiming] {
        guard !baseAnchors.isEmpty, chunkDurationMs >= 8_000 else { return baseAnchors }
        // Only run secondary multi-language sub-gap Whisper passes when the transcript actually contains unspaced CJK/Japanese/Korean text!
        // Running sub-gap Whisper on pure-English chunks only risks injecting BGM hallucinations into silent anime/music intervals.
        guard SegmentationAndQC.usesUnspacedScript(transcriptHint) else { return baseAnchors }
        let minGapMs = 3_600

        var candidateGaps: [(startMs: Int, endMs: Int)] = []
        let sorted = baseAnchors.sorted { $0.startMs < $1.startMs }
        if let first = sorted.first, first.startMs >= minGapMs {
            candidateGaps.append((0, first.startMs - 40))
        }
        if sorted.count >= 2 {
            for i in 0..<(sorted.count - 1) {
                let gStart = sorted[i].endMs
                let gEnd = sorted[i + 1].startMs
                if gEnd - gStart >= minGapMs {
                    candidateGaps.append((gStart + 30, gEnd - 30))
                }
            }
        }
        if let last = sorted.last, chunkDurationMs - last.endMs >= minGapMs {
            candidateGaps.append((last.endMs + 30, chunkDurationMs))
        }
        guard !candidateGaps.isEmpty else { return baseAnchors }

        // Resolve 16kHz WAV once
        let wavURL: URL
        if audioURL.pathExtension.lowercased() == "wav" {
            wavURL = audioURL
        } else {
            let candidateWav = workingDir.appendingPathComponent("anchor_16k.wav")
            if FileManager.default.fileExists(atPath: candidateWav.path) {
                wavURL = candidateWav
            } else {
                try? FileManager.default.createDirectory(at: workingDir, withIntermediateDirectories: true)
                guard (try? await extractAudio16kWAV(from: audioURL, to: candidateWav, timeRangeMs: nil)) != nil else {
                    return baseAnchors
                }
                wavURL = candidateWav
            }
        }

        // Probe up to 2 largest unanchored intervals per chunk
        let topGaps = candidateGaps
            .sorted { ($0.endMs - $0.startMs) > ($1.endMs - $1.startMs) }
            .prefix(2)

        var merged = sorted
        let dtwPreset = detectWhisperDTWPreset(modelURL: modelURL)
        for (gIdx, gap) in topGaps.enumerated() {
            if Task.isCancelled { break }
            let subWav = workingDir.appendingPathComponent("subgap_\(gap.startMs)_\(gap.endMs)_\(gIdx).wav")
            let subOutBase = workingDir.appendingPathComponent("subgap_\(gap.startMs)_\(gap.endMs)_\(gIdx)_out").path
            let subJSON = URL(fileURLWithPath: subOutBase + ".json")

            var subWords: [WordTiming] = []
            if FileManager.default.fileExists(atPath: subJSON.path),
               let cached = try? Data(contentsOf: subJSON) {
                subWords = parseWhisperFullJSONWords(cached)
            } else if (try? sliceWAVTimeRange(wavURL: wavURL, startMs: gap.startMs, endMs: gap.endMs, outputURL: subWav)) == true {
                var args = [
                    "-m", modelURL.path,
                    "-f", subWav.path,
                    "-ojf",
                    "-sow",
                    "-of", subOutBase,
                    "-l", "auto",
                ]
                if let dtwPreset {
                    args.append(contentsOf: ["-dtw", dtwPreset])
                }
                if let res = try? await ShellRunner.run(executable: cliPath, arguments: args, timeoutSeconds: 90),
                   res.exitCode == 0,
                   let data = try? Data(contentsOf: subJSON) {
                    subWords = parseWhisperFullJSONWords(data)
                }
            }
            let spanMs = max(200, gap.endMs - gap.startMs)
            let shifted = ForcedAligner.boundedWords(subWords, durationMs: spanMs).map { w in
                WordTiming(
                    word: w.word,
                    startMs: gap.startMs + w.startMs,
                    endMs: min(gap.endMs, max(gap.startMs + w.startMs + 30, gap.startMs + w.endMs)),
                    confidence: w.confidence
                )
            }
            if !shifted.isEmpty {
                merged.append(contentsOf: shifted)
            }
        }
        return merged.sorted { $0.startMs < $1.startMs }
    }

    private static func sliceWAVTimeRange(wavURL: URL, startMs: Int, endMs: Int, outputURL: URL) throws -> Bool {
        guard endMs > startMs + 300 else { return false }
        let inFile = try AVAudioFile(forReading: wavURL)
        let sr = inFile.processingFormat.sampleRate
        let totalFrames = inFile.length
        let startFrame = min(totalFrames, max(0, AVAudioFramePosition((Double(startMs) / 1000.0 * sr).rounded())))
        let endFrame = min(totalFrames, max(startFrame, AVAudioFramePosition((Double(endMs) / 1000.0 * sr).rounded())))
        let count = AVAudioFrameCount(max(0, endFrame - startFrame))
        guard count > AVAudioFrameCount(sr * 0.25),
              let buffer = AVAudioPCMBuffer(pcmFormat: inFile.processingFormat, frameCapacity: count) else {
            return false
        }
        inFile.framePosition = startFrame
        try inFile.read(into: buffer, frameCount: count)
        let outFile = try AVAudioFile(forWriting: outputURL, settings: inFile.fileFormat.settings)
        try outFile.write(from: buffer)
        return true
    }

    private struct OpenAIRequestProfile {
        let responseFormat: String
        let includeTimestampGranularities: Bool
        let chunkingStrategyAuto: Bool
        let includeKeywords: Bool
    }

    private static func callOpenAIWhisperChunk(
        audioData: Data,
        filename: String,
        mimeType: String,
        modelId: String,
        apiKey: String,
        baseURL: String,
        language: String,
        promptHint: String,
        keywords: [String] = [],
        chunkDurationSec: Double,
        chunkIndex: Int,
        totalChunks: Int,
        transport: HTTPTransport
    ) async throws -> OpenAIChunkParseResult {
        let (parsed, _) = try await callOpenAIWhisperChunkWithProfileHint(
            audioData: audioData,
            filename: filename,
            mimeType: mimeType,
            modelId: modelId,
            apiKey: apiKey,
            baseURL: baseURL,
            language: language,
            promptHint: promptHint,
            keywords: keywords,
            chunkDurationSec: chunkDurationSec,
            chunkIndex: chunkIndex,
            totalChunks: totalChunks,
            preferredProfileIndex: nil,
            transport: transport
        )
        return parsed
    }

    private static func callOpenAIWhisperChunkWithProfileHint(
        audioData: Data,
        filename: String,
        mimeType: String,
        modelId: String,
        apiKey: String,
        baseURL: String,
        language: String,
        promptHint: String,
        keywords: [String] = [],
        chunkDurationSec: Double,
        chunkIndex: Int,
        totalChunks: Int,
        preferredProfileIndex: Int?,
        transport: HTTPTransport
    ) async throws -> (OpenAIChunkParseResult, Int) {
        let cleanBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(cleanBase)/audio/transcriptions") else {
            throw TranslationError.httpFailure(statusCode: 0, chunkIndex: chunkIndex, detail: "无效的 OpenAI Base URL")
        }

        let low = modelId.lowercased()
        let profiles: [OpenAIRequestProfile]
        if low == "whisper-1" {
            profiles = [
                OpenAIRequestProfile(responseFormat: "verbose_json", includeTimestampGranularities: true, chunkingStrategyAuto: false, includeKeywords: false),
            ]
        } else if low.hasPrefix("gpt-4o-") {
            profiles = [
                OpenAIRequestProfile(responseFormat: "json", includeTimestampGranularities: false, chunkingStrategyAuto: true, includeKeywords: false),
                OpenAIRequestProfile(responseFormat: "json", includeTimestampGranularities: false, chunkingStrategyAuto: false, includeKeywords: false),
            ]
        } else {
            profiles = [
                OpenAIRequestProfile(responseFormat: "verbose_json", includeTimestampGranularities: true, chunkingStrategyAuto: true, includeKeywords: !keywords.isEmpty),
                OpenAIRequestProfile(responseFormat: "diarized_json", includeTimestampGranularities: false, chunkingStrategyAuto: true, includeKeywords: false),
                OpenAIRequestProfile(responseFormat: "json", includeTimestampGranularities: false, chunkingStrategyAuto: true, includeKeywords: false),
                OpenAIRequestProfile(responseFormat: "json", includeTimestampGranularities: false, chunkingStrategyAuto: false, includeKeywords: false),
            ]
        }

        var orderedIndices = Array(profiles.indices)
        if let hint = preferredProfileIndex, profiles.indices.contains(hint) {
            orderedIndices.removeAll { $0 == hint }
            orderedIndices.insert(hint, at: 0)
        }

        var lastError: Error?
        for (attemptPos, pIdx) in orderedIndices.enumerated() {
            let profile = profiles[pIdx]
            let req = buildOpenAITranscriptionRequest(
                url: url,
                apiKey: apiKey,
                audioData: audioData,
                filename: filename,
                mimeType: mimeType,
                modelId: modelId,
                profile: profile,
                language: language,
                promptHint: promptHint,
                keywords: keywords
            )
            do {
                let resp = try await sendWithTransient5xxRetry(req, transport: transport, chunkIndex: chunkIndex, totalChunks: totalChunks, providerLabel: "OpenAI")
                let parsed = try parseOpenAITranscriptionPayload(resp.body, chunkDurationSec: chunkDurationSec, chunkIndex: chunkIndex)
                return (parsed, pIdx)
            } catch TranslationError.httpFailure(let statusCode, _, _) where statusCode == 400 && attemptPos < orderedIndices.count - 1 {
                continue
            } catch {
                lastError = error
                throw error
            }
        }
        throw lastError ?? TranslationError.httpFailure(statusCode: 400, chunkIndex: chunkIndex, detail: "OpenAI 音频转写参数协商失败")
    }

    private static func buildOpenAITranscriptionRequest(
        url: URL,
        apiKey: String,
        audioData: Data,
        filename: String,
        mimeType: String,
        modelId: String,
        profile: OpenAIRequestProfile,
        language: String,
        promptHint: String,
        keywords: [String]
    ) -> URLRequest {
        let boundary = "BilineBoundary-\(UUID().uuidString)"
        var body = Data()

        func appendField(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }

        appendField("model", modelId)
        appendField("response_format", profile.responseFormat)
        if profile.includeTimestampGranularities {
            appendField("timestamp_granularities[]", "word")
            appendField("timestamp_granularities[]", "segment")
        }
        if profile.chunkingStrategyAuto {
            appendField("chunking_strategy", "auto")
        }
        if profile.includeKeywords {
            for kw in keywords.prefix(16) {
                appendField("keywords[]", kw)
            }
        }
        if !language.isEmpty && language != "auto" {
            let shortLang = String(language.prefix(2)).lowercased()
            appendField("language", shortLang)
        }
        if !promptHint.isEmpty {
            appendField("prompt", promptHint)
        }

        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n".utf8))
        body.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(audioData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 180
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.httpBody = body
        return req
    }

    /// Parses OpenAI `verbose_json`, `diarized_json`, or plain `json` responses without fabricating fake linear timestamps.
    /// Extracts server-reported `usage.seconds` first so HTTP 200 billed responses are never lost from the usage ledger on malformed text.
    public static func parseOpenAITranscriptionPayload(_ data: Data, chunkDurationSec: Double = 60, chunkIndex: Int = 0) throws -> OpenAIChunkParseResult {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TranslationError.malformedJSON(chunkIndex: chunkIndex, detail: "OpenAI 音频返回 JSON 解析失败")
        }
        let asrUsage = parseOpenAIASRUsage(from: root)
        let billedSeconds: Double? = (asrUsage.unit == .duration) ? asrUsage.seconds : nil

        guard chunkDurationSec.isFinite, chunkDurationSec > 0,
              chunkDurationSec < Double(Int.max / 2) / 1_000,
              root["text"] is String || root["words"] is [[String: Any]] || root["segments"] is [[String: Any]] else {
            let err = TranslationError.malformedJSON(chunkIndex: chunkIndex, detail: "缺少有效的转写正文或时长")
            throw RejectedOpenAIASRPayload(reason: err, asrUsage: asrUsage)
        }
        let durationMs = max(1, Int((chunkDurationSec * 1000).rounded()))
        func times(_ obj: [String: Any], fallback: Int, minimum: Int) -> (Int, Int)? {
            guard let start = TaskLifecycleGuards.strictNonNegativeDouble(obj["start"]), start < chunkDurationSec else { return nil }
            let s = min(durationMs - 1, Int((start * 1000).rounded()))
            let end = TaskLifecycleGuards.strictNonNegativeDouble(obj["end"]) ?? 0
            let e = end > start ? Int((min(end, chunkDurationSec) * 1000).rounded()) : s + fallback
            return (s, min(durationMs, max(s + minimum, e)))
        }
        var words: [WordTiming] = []
        if let rawWords = root["words"] as? [[String: Any]] {
            for item in rawWords {
                let text = SegmentationAndQC.sanitizeSingleLine(item["word"] as? String ?? "")
                guard !text.isEmpty else { continue }
                guard let (s, e) = times(item, fallback: 200, minimum: 1) else { continue }
                words.append(WordTiming(word: text, startMs: s, endMs: e, confidence: 0.96))
            }
        }
        var segments: [SubtitleCue] = []
        var quality: [ASRSegmentQuality] = []
        let segmentsJSON = root["segments"] as? [[String: Any]] ?? []
        for (index, seg) in segmentsJSON.enumerated() {
            guard let (s, e) = times(seg, fallback: 1000, minimum: 1) else { continue }
            // A display fallback of 1 s is not evidence that the next line was noise.
            var limit = e
            if (TaskLifecycleGuards.strictNonNegativeDouble(seg["end"]) ?? 0) * 1000 <= Double(s) {
                for next in segmentsJSON.dropFirst(index + 1) {
                    guard let text = next["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          let start = times(next, fallback: 1, minimum: 1)?.0, start > s else { continue }
                    limit = min(start, e)
                    break
                }
            }
            let text = SegmentationAndQC.sanitizeSingleLine(seg["text"] as? String ?? "")
            let metrics = ASRSegmentQuality(segment: seg, startMs: s, endMs: limit)
            // A missing transcript must not discard valid word timestamps on its own.
            guard !text.isEmpty || metrics.shouldReject else { continue }
            quality.append(metrics)
            segments.append(SubtitleCue(index: segments.count + 1, startMs: s, endMs: limit, sourceText: text))
        }
        let hadTimes = !words.isEmpty || !segments.isEmpty
        let screened = ASRScreening.review(segments, words: words, quality: quality)
        var fallbackCues = screened.cues
        for i in fallbackCues.indices { fallbackCues[i].index = i + 1 }
        let restored = restorePunctuationFromSegments(words: screened.words, segmentTexts: fallbackCues.map(\.sourceText))
        var plainText = (root["text"] as? String).map(SegmentationAndQC.sanitizeSingleLine)
        var rejected = screened.rejectedCount
        if rejected > 0 {
            // Never re-align the provider's unfiltered top-level text after rejecting every segment.
            plainText = fallbackCues.map(\.sourceText).joined(separator: " ")
        } else if !hadTimes, let text = plainText, !text.isEmpty {
            let plain = SubtitleCue(index: 1, startMs: 0, endMs: durationMs, sourceText: text)
            if ASRScreening.review([plain]).cues.isEmpty {
                plainText = nil
                rejected = 1
            }
        }
        var result = OpenAIChunkParseResult(
            words: ForcedAligner.boundedWords(restored, durationMs: durationMs),
            fallbackCues: boundedCues(fallbackCues, durationMs: durationMs),
            plainText: (plainText?.isEmpty == false) ? plainText : nil,
            hadNativeTimestamps: hadTimes,
            billedDurationSeconds: billedSeconds,
            asrUsage: asrUsage
        )
        result.screening = ASRScreeningReport(rejectedCount: rejected, segments: quality)
        return result
    }

    public static func parseOpenAIVerboseJSON(_ data: Data, chunkDurationSec: Double = 60, chunkIndex: Int = 0) throws -> (words: [WordTiming], fallbackCues: [SubtitleCue]) {
        let parsed = try parseOpenAITranscriptionPayload(data, chunkDurationSec: chunkDurationSec, chunkIndex: chunkIndex)
        if parsed.hadNativeTimestamps {
            return (parsed.words, parsed.fallbackCues)
        }
        if let plainText = parsed.plainText, !plainText.isEmpty {
            let chunkMs = max(1000, Int((chunkDurationSec * 1000.0).rounded()))
            let aligned = ForcedAligner.alignTranscriptToSpeechIslands(
                transcriptText: plainText,
                energyBins: [],
                binMs: 100,
                chunkDurationMs: chunkMs
            )
            return (aligned.words, aligned.cues)
        }
        return ([], [])
    }

    /// Re-attaches commas, periods, hyphens, and decimal points (e.g. "4" + "5" -> "4.5") from OpenAI's punctuated `segments` onto `words[]` while keeping millisecond word timestamps intact.
    private static func restorePunctuationFromSegments(words: [WordTiming], segmentTexts: [String]) -> [WordTiming] {
        guard !words.isEmpty, !segmentTexts.isEmpty else { return words }
        let punctTokens = segmentTexts
            .joined(separator: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !punctTokens.isEmpty else { return words }

        func norm(_ s: String) -> String {
            s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
        }

        var result: [WordTiming] = []
        var wi = 0
        var pi = 0

        while wi < words.count {
            let wNorm = norm(words[wi].word)
            if pi < punctTokens.count && !wNorm.isEmpty {
                let pTok = punctTokens[pi]
                let pNorm = norm(pTok)
                // Case 1: 1-to-1 match (e.g. "Itokiri" -> "Itokiri,", "myself" -> "myself,")
                if pNorm == wNorm {
                    var w = words[wi]
                    w.word = pTok
                    result.append(w)
                    wi += 1
                    pi += 1
                    continue
                }
                // Case 2: 2 words merge into 1 punctuated token (e.g. "4" + "5" -> "4.5", "don" + "t" -> "don't")
                if wi + 1 < words.count {
                    let twoNorm = wNorm + norm(words[wi + 1].word)
                    if pNorm == twoNorm {
                        let merged = WordTiming(
                            word: pTok,
                            startMs: words[wi].startMs,
                            endMs: max(words[wi].endMs, words[wi + 1].endMs),
                            confidence: min(words[wi].confidence, words[wi + 1].confidence)
                        )
                        result.append(merged)
                        wi += 2
                        pi += 1
                        continue
                    }
                }
                // Case 3: Look ahead 1-2 punctuated tokens to resync if a standalone symbol appeared
                var resynced = false
                for look in 1...2 where pi + look < punctTokens.count {
                    if norm(punctTokens[pi + look]) == wNorm {
                        var w = words[wi]
                        w.word = punctTokens[pi + look]
                        result.append(w)
                        wi += 1
                        pi = pi + look + 1
                        resynced = true
                        break
                    }
                }
                if resynced { continue }
            }
            result.append(words[wi])
            wi += 1
        }
        // Preserve terminal punctuation (e.g. `?` in unspaced Japanese `"この艶、見える?"`) when `words` are sub-word tokens
        if !result.isEmpty,
           let lastSegChar = segmentTexts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines).last,
           "?！？!。.".contains(lastSegChar),
           let lastWordChar = result[result.count - 1].word.last,
           !"?！？!。.".contains(lastWordChar) {
            func cjkAlphaNorm(_ s: String) -> String {
                s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0.value > 0x2E80 }.map(String.init).joined()
            }
            let segNorm = cjkAlphaNorm(segmentTexts.joined())
            let wordNorm = cjkAlphaNorm(result.map(\.word).joined())
            if !wordNorm.isEmpty && (segNorm == wordNorm || segNorm.hasSuffix(wordNorm)) {
                result[result.count - 1].word.append(lastSegChar)
            }
        }
        return result
    }

    // MARK: Shared Cloud ASR Utilities (Compression, Hashing, Retry, Offset Shift)

    public static func extractCompressedAudioChunks(
        from videoURL: URL,
        chunkSeconds: Double,
        timeRangeMs: (startMs: Int, endMs: Int)? = nil,
        customRangesMs: [(startMs: Int, endMs: Int)]? = nil,
        voiceIsolateFilter: Bool = false,
        outputDir: URL
    ) async throws -> (chunks: [AudioChunkSlice], totalDurationSeconds: Double) {
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let asset = AVURLAsset(url: videoURL)
        let durCM = try await asset.load(.duration)
        let mediaDuration = CMTimeGetSeconds(durCM)
        guard mediaDuration.isFinite, mediaDuration > 0 else {
            throw NSError(domain: "Biline.ASR", code: 51, userInfo: [NSLocalizedDescriptionKey: "无法读取音视频时长。"])
        }
        let mediaDurationMs = max(1, Int((mediaDuration * 1000.0).rounded()))
        if let requested = timeRangeMs {
            if requested.startMs < 0
                || requested.endMs <= requested.startMs
                || (requested.endMs - requested.startMs) < 200
                || requested.startMs >= mediaDurationMs - 50 {
                throw NSError(domain: "Biline.ASR", code: 52, userInfo: [NSLocalizedDescriptionKey: "补转区间无效、过短（需 ≥200ms）或超出音视频实际时长。"])
            }
        }
        let startMsClamped = max(0, min(mediaDurationMs, timeRangeMs?.startMs ?? 0))
        let endMsClamped: Int = {
            if let r = timeRangeMs, r.endMs > r.startMs {
                return min(mediaDurationMs, r.endMs)
            }
            return mediaDurationMs
        }()
        let effectiveDurationMs = endMsClamped - startMsClamped
        if timeRangeMs != nil && effectiveDurationMs < 200 {
            throw NSError(domain: "Biline.ASR", code: 52, userInfo: [NSLocalizedDescriptionKey: "有效补转区间不足 200ms，已停止发送。"])
        }
        let rangeStart = Double(startMsClamped) / 1000.0
        let rangeEnd = Double(endMsClamped) / 1000.0
        let effectiveDuration = Double(effectiveDurationMs) / 1000.0
        let step = max(30.0, chunkSeconds)

        let plannedRangesSec: [(start: Double, len: Double)] = {
            if let custom = customRangesMs, !custom.isEmpty {
                return custom.compactMap { r in
                    let s = max(rangeStart, Double(r.startMs) / 1000.0)
                    let e = min(rangeEnd, Double(r.endMs) / 1000.0)
                    guard e > s else { return nil }
                    return (s, e - s)
                }
            }
            var list: [(Double, Double)] = []
            var cursor = rangeStart
            while cursor < rangeEnd {
                let remaining = rangeEnd - cursor
                // Attach a sub-150 ms tail to the preceding chunk rather than lose or bill it separately.
                let len = remaining <= step + 0.15 ? remaining : step
                list.append((cursor, len))
                if len == remaining { break }
                cursor += len
            }
            return list
        }()

        guard !plannedRangesSec.isEmpty else {
            throw NSError(domain: "Biline.ASR", code: 53, userInfo: [NSLocalizedDescriptionKey: "没有可用的分块区间。"])
        }
        let isShortLosslessSubWindow = (timeRangeMs != nil && (timeRangeMs?.startMs ?? 0) > 0 && !voiceIsolateFilter && effectiveDuration <= 25.0)
        if let ffmpeg = ShellRunner.locateBinary("ffmpeg") {
            var slices: [AudioChunkSlice] = []
            let isoTag = voiceIsolateFilter ? "_iso" : ""
            for (idx, item) in plannedRangesSec.enumerated() {
                try Task.checkCancellation()
                let startTag = Int((item.start * 1000.0).rounded())
                let ext = isShortLosslessSubWindow ? "wav" : "mp3"
                let mime = isShortLosslessSubWindow ? "audio/wav" : "audio/mp3"
                let outAudio = outputDir.appendingPathComponent(String(format: "asr_chunk_%d_%04d%@.%@", startTag, idx, isoTag, ext))
                var args: [String] = [
                    "-y",
                    "-ss", String(format: "%.3f", item.start),
                    "-t", String(format: "%.3f", item.len),
                    "-i", videoURL.path,
                    "-vn", "-ac", "1", "-ar", "16000",
                ]
                if voiceIsolateFilter {
                    // Opening BGM rescue only: band-pass human voice & normalize dynamic range
                    args += ["-af", "highpass=f=120,lowpass=f=7500,dynaudnorm=f=150:g=15"]
                }
                if isShortLosslessSubWindow {
                    // Uncompressed 16kHz PCM WAV (~32 KB/s): zero MP3 encoder priming delay, zero consonant smearing on short multilingual inserts!
                    args += ["-c:a", "pcm_s16le", outAudio.path]
                } else {
                    args += ["-b:a", "64k", outAudio.path]
                }
                let res = try await ShellRunner.run(
                    executable: ffmpeg,
                    arguments: args,
                    timeoutSeconds: 120
                )
                if res.exitCode == 0 && FileManager.default.fileExists(atPath: outAudio.path) {
                    slices.append(AudioChunkSlice(
                        url: outAudio,
                        offsetMs: startTag,
                        durationSeconds: item.len,
                        mimeType: mime
                    ))
                } else {
                    throw NSError(domain: "Biline.ASR", code: 50, userInfo: [
                        NSLocalizedDescriptionKey: "音频分块压缩失败（第 \(idx + 1) 块）：\(res.stderr.prefix(200))",
                    ])
                }
            }
            if !slices.isEmpty {
                return (slices, effectiveDuration)
            }
        }

        // Fallback to native 16k WAV slices if ffmpeg is absent
        if let custom = customRangesMs, !custom.isEmpty {
            var wavMapped: [AudioChunkSlice] = []
            for (idx, r) in custom.enumerated() {
                let outWav = outputDir.appendingPathComponent(String(format: "asr_custom_%d_%04d.wav", r.startMs, idx))
                let d = try await extractAudio16kWAV(from: videoURL, to: outWav, timeRangeMs: r)
                wavMapped.append(AudioChunkSlice(url: outWav, offsetMs: r.startMs, durationSeconds: d, mimeType: "audio/wav"))
            }
            if !wavMapped.isEmpty { return (wavMapped, effectiveDuration) }
        }
        let fullWav = outputDir.appendingPathComponent("full_16k.wav")
        _ = try await extractAudio16kWAV(from: videoURL, to: fullWav, timeRangeMs: timeRangeMs)
        let wavSlices = try sliceWAVIntoChunks(wavURL: fullWav, chunkSeconds: step, outputDir: outputDir)
        let baseOffsetMs = Int((rangeStart * 1000.0).rounded())
        let mapped = wavSlices.enumerated().map { _, item in
            let minFloor = timeRangeMs != nil ? 0.20 : 0.5
            let remaining = max(minFloor, effectiveDuration - Double(item.offsetMs) / 1000.0)
            return AudioChunkSlice(url: item.url, offsetMs: baseOffsetMs + item.offsetMs, durationSeconds: min(step, remaining), mimeType: "audio/wav")
        }
        return (mapped, effectiveDuration)
    }

    private static func sendWithTransient5xxRetry(
        _ req: URLRequest,
        transport: HTTPTransport,
        chunkIndex: Int,
        totalChunks: Int,
        providerLabel: String
    ) async throws -> HTTPResponseData {
        if Task.isCancelled { throw UnsentRequest(underlying: CancellationError()) }
        let resp = try await transport.send(req)
        if resp.statusCode == 429 {
            throw TranslationError.rateLimited(
                chunkIndex: chunkIndex,
                totalChunks: totalChunks,
                detail: TranslationError.describeHTTP429Body(resp.body, providerLabel: providerLabel)
            )
        }
        if (200..<300).contains(resp.statusCode) {
            return resp
        }
        let errText = LogRedactor.redact(String(decoding: resp.body.prefix(260), as: UTF8.self))
        throw TranslationError.httpFailure(statusCode: resp.statusCode, chunkIndex: chunkIndex, detail: errText)
    }

    private static func chunkFingerprint(
        audioData: Data,
        engine: String,
        modelId: String,
        language: String,
        glossaryHash: String,
        extraTag: String = ""
    ) -> String {
        let ver: String
        if engine == "openai_whisper" {
            ver = "asr-v6"
        } else if engine == "gemini_api" {
            ver = "asr-v2"
        } else {
            ver = "asr-v1"
        }
        var hasher = SHA256()
        hasher.update(data: Data("\(ver)|\(engine)|\(modelId)|\(language)|\(glossaryHash)|\(extraTag)|".utf8))
        hasher.update(data: audioData)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Prioritizes glossary & title terms so large 180+ term glossaries never drop domain terms (like `抖加` / `DOU+`)
    /// past OpenAI/Gemini prompt caps. Matches against `videoTitle` and hashtags first, then CJK/user-pack terms.
    public static func prioritizedGlossaryTerms(
        for videoTitle: String,
        glossary: [GlossaryEntry],
        language: String = "auto",
        limit: Int = 35
    ) -> [String] {
        guard limit > 0 else { return [] }
        let shortLang = String(language.prefix(2)).lowercased()
        let isZh = (shortLang == "zh")
        let lowerTitle = videoTitle.lowercased()

        // Extract crisp hashtag & brand tokens directly from videoTitle (e.g. `#抖加小助手`, `DOU+`, `抖+`)
        var titleHints: [String] = []
        if !videoTitle.isEmpty {
            let cleanedTitle = videoTitle
                .replacingOccurrences(of: "展开", with: "")
                .replacingOccurrences(of: "　", with: " ")
            // Extract `#hashtag` tokens
            for piece in cleanedTitle.split(whereSeparator: { $0.isWhitespace }) {
                let s = String(piece)
                if s.hasPrefix("#") {
                    let tag = s.dropFirst().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces))
                    if tag.count >= 2 && tag.count <= 14 {
                        titleHints.append(tag)
                    }
                }
            }
            // Extract ASCII/mixed brand tokens with `+` or uppercase letters (e.g. DOU+, 抖+, Kling, CapCut)
            if let regex = try? NSRegularExpression(pattern: "([\\p{Han}]{1,4}\\+|[A-Za-z][A-Za-z0-9\\+\\.-]{1,16})") {
                let ns = cleanedTitle as NSString
                for m in regex.matches(in: cleanedTitle, range: NSRange(location: 0, length: ns.length)) {
                    let tok = ns.substring(with: m.range)
                    if tok.count >= 2 { titleHints.append(tok) }
                }
            }
        }

        // Score glossary entries: title-overlapping entries jump straight to #1!
        let scored: [(entry: GlossaryEntry, score: Int, idx: Int)] = glossary.enumerated().map { idx, g in
            let src = g.sourceTerm.trimmingCharacters(in: .whitespacesAndNewlines)
            let tgt = g.targetTerm.trimmingCharacters(in: .whitespacesAndNewlines)
            var score = 0
            if !lowerTitle.isEmpty {
                let srcLow = src.lowercased()
                let tgtLow = tgt.lowercased()
                if !srcLow.isEmpty && lowerTitle.contains(srcLow) { score += 120 }
                if !tgtLow.isEmpty && lowerTitle.contains(tgtLow) { score += 120 }
                // Cross-alias boost (e.g. title has "DOU+" or "抖+" and glossary has "抖加" or "DOU+")
                if (lowerTitle.contains("dou+") || lowerTitle.contains("dou") || lowerTitle.contains("抖+") || lowerTitle.contains("抖＋") || lowerTitle.contains("抖加"))
                    && (srcLow.contains("dou") || srcLow.contains("抖") || tgtLow.contains("dou") || tgtLow.contains("抖")) {
                    score += 110
                }
                if !g.notes.isEmpty && !lowerTitle.isEmpty {
                    let nLow = g.notes.lowercased()
                    if titleHints.contains(where: { nLow.contains($0.lowercased()) }) {
                        score += 60
                    }
                }
            }
            if isZh {
                if SubtitleCodec.containsCJK(src) || SubtitleCodec.containsCJK(tgt) {
                    score += 30
                }
                if g.packId != GlossaryPack.defaultPack.id || g.scope == .project {
                    score += 20
                }
            } else if g.scope == .project {
                score += 25
            }
            return (g, score, idx)
        }
        .sorted { a, b in
            if a.score != b.score { return a.score > b.score }
            return a.idx < b.idx
        }

        var result: [String] = []
        var seen: Set<String> = []
        func appendUnique(_ raw: String) {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return }
            let key = clean.lowercased()
            guard !seen.contains(key) else { return }
            seen.insert(key)
            result.append(clean)
        }

        // First: high-relevance glossary matches (score >= 60)
        for item in scored where item.score >= 60 {
            if isZh {
                appendUnique(item.entry.targetTerm)
                appendUnique(item.entry.sourceTerm)
            } else {
                appendUnique(item.entry.sourceTerm)
            }
            if result.count >= limit { return Array(result.prefix(limit)) }
        }

        // Second: title-extracted hashtag/brand terms (critical even when a creator hasn't added a term to glossary yet!)
        if isZh {
            for hint in titleHints {
                appendUnique(hint)
                if result.count >= limit { return Array(result.prefix(limit)) }
            }
        }

        // Third: remaining glossary entries in priority order
        for item in scored where item.score < 60 {
            if isZh {
                appendUnique(item.entry.targetTerm)
                appendUnique(item.entry.sourceTerm)
            } else {
                appendUnique(item.entry.sourceTerm)
            }
            if result.count >= limit { break }
        }
        return Array(result.prefix(limit))
    }

    public static func buildWhisperPromptHint(
        videoTitle: String,
        glossary: [GlossaryEntry],
        language: String = "auto",
        modelId: String = "whisper-1",
        isOpeningChunk: Bool = false,
        isMultilingualGapRescue: Bool = false
    ) -> String {
        let shortLang = String(language.prefix(2)).lowercased()
        let isGPTTranscribe = modelId.lowercased().contains("gpt-")
        let avoidPrimaryLanguageBias = isOpeningChunk || isMultilingualGapRescue

        // Explicit Chinese transcription (e.g. 中文直出 / Douyin / Mandarin):
        // ALWAYS include Simplified Chinese instruction + video title + prioritized glossary terms on ALL chunks including Chunk #0!
        // Short clips (<60s) only have Chunk #0; suppressing title/glossary there caused homophone errors like 抖加 -> 偷偷加 / 豆家.
        if shortLang == "zh" {
            let cleanTitle = videoTitle
                .replacingOccurrences(of: "展开", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let terms = prioritizedGlossaryTerms(for: videoTitle, glossary: glossary, language: "zh", limit: 32)
            if isGPTTranscribe {
                var parts: [String] = [
                    "请使用简体中文逐字准确转写全部口播内容，保留准确中文标点与专有名词，避免同音错别字。"
                ]
                if !cleanTitle.isEmpty {
                    parts.append("视频标题：\(String(cleanTitle.prefix(120)))。")
                }
                if !terms.isEmpty {
                    parts.append("重点术语与准确写法（请优先采用）：\(terms.joined(separator: "、"))。")
                }
                return String(parts.joined(separator: " ").prefix(640))
            } else {
                var parts: [String] = ["以下是普通话简体中文字幕，请使用标准简体中文和自然标点。"]
                if !cleanTitle.isEmpty {
                    parts.append(String(cleanTitle.prefix(100)))
                }
                if !terms.isEmpty {
                    parts.append(terms.joined(separator: "，"))
                }
                return String(parts.joined(separator: " ").prefix(420))
            }
        }

        if isGPTTranscribe {
            // gpt-transcribe / gpt-4o-transcribe treat `prompt` as an explicit transcription instruction rather than Whisper token continuation.
            if avoidPrimaryLanguageBias && (language.isEmpty || language == "auto" || ["ja", "ko"].contains(shortLang)) {
                return "Transcribe every spoken line verbatim in its original spoken language (such as Japanese, Korean, English, or Chinese), even quiet voices over music or sound effects. Never skip or translate non-English speech."
            }
            var parts: [String] = [
                "Transcribe all spoken speech verbatim in its original spoken language without skipping mixed-language quotes."
            ]
            if !videoTitle.isEmpty && !avoidPrimaryLanguageBias {
                parts.append("Title: \(videoTitle).")
            }
            let terms = prioritizedGlossaryTerms(for: videoTitle, glossary: glossary, language: language, limit: 28)
            if !terms.isEmpty {
                parts.append("Spell terms accurately: \(terms.joined(separator: ", ")).")
            }
            return String(parts.joined(separator: " ").prefix(640))
        }

        // Classic Whisper (`whisper-1` / `whisper-cli`): never inject English prompt bias on Japanese/Korean or auto-detected opening/gap hooks
        if ["ja", "ko"].contains(shortLang) {
            return ""
        }
        if language.isEmpty || language == "auto" {
            if avoidPrimaryLanguageBias {
                return ""
            }
            let terms = prioritizedGlossaryTerms(for: videoTitle, glossary: glossary, language: language, limit: 25)
            return String(terms.joined(separator: ", ").prefix(360))
        }
        var parts: [String] = []
        if !videoTitle.isEmpty && !isOpeningChunk {
            parts.append(videoTitle)
        }
        let terms = prioritizedGlossaryTerms(for: videoTitle, glossary: glossary, language: language, limit: 35)
        if !terms.isEmpty {
            parts.append(terms.joined(separator: ", "))
        }
        let joined = parts.joined(separator: ", ")
        return String(joined.prefix(640))
    }

    /// Only replace the chosen half-open interval. Never retime adjacent manually edited cues outside the rescue scope.
    /// When `mutableDraftCueIds` is provided (cues previously produced by an incomplete parent rescue), bleeding edges of
    /// adjacent draft rescue cues are trimmed cleanly so targeted sub-window rescues keep exact millisecond bounds.
    public static func replacingCues(
        existing: [SubtitleCue],
        incoming: [SubtitleCue],
        range: (startMs: Int, endMs: Int),
        wholeFile: Bool,
        mutableDraftCueIds: Set<UUID> = []
    ) throws -> (cues: [SubtitleCue], inserted: [SubtitleCue]) {
        var low = range.startMs
        var high = range.endMs
        var preserved: [SubtitleCue] = []
        var immutableCues: [SubtitleCue] = []
        if !wholeFile {
            for cue in existing {
                // Human-confirmed or locked cues are strictly immutable across all sub-window / gap rescue splices (`P0-B`)!
                if cue.isLocked || cue.effectiveReviewState == .humanConfirmed {
                    preserved.append(cue)
                    immutableCues.append(cue)
                    continue
                }
                if mutableDraftCueIds.contains(cue.id) {
                    let overlapStart = max(range.startMs, cue.startMs)
                    let overlapEnd = min(range.endMs, cue.endMs)
                    let overlap = max(0, overlapEnd - overlapStart)
                    let dur = max(1, cue.durationMs)
                    let mid = cue.startMs + dur / 2
                    // Replace draft cue if its midpoint falls in sub-window or >= 45% of it is covered
                    if (mid >= range.startMs && mid < range.endMs) || Double(overlap) / Double(dur) >= 0.45 {
                        continue
                    }
                    // Otherwise trim slight boundary bleed on the sibling draft cue without squeezing `low`/`high`
                    var trimmed = cue
                    if trimmed.startMs < range.startMs && trimmed.endMs > range.startMs {
                        trimmed.endMs = max(trimmed.startMs + 80, range.startMs - 40)
                    } else if trimmed.startMs < range.endMs && trimmed.endMs > range.endMs {
                        trimmed.startMs = min(trimmed.endMs - 80, range.endMs + 40)
                    }
                    if trimmed.endMs > trimmed.startMs + 60 {
                        preserved.append(trimmed)
                    }
                    continue
                }

                let mid = cue.startMs + (cue.endMs - cue.startMs) / 2
                if mid < range.startMs {
                    low = max(low, cue.endMs)
                    preserved.append(cue)
                } else if mid >= range.endMs {
                    high = min(high, cue.startMs)
                    preserved.append(cue)
                }
            }
        }
        func normKey(_ s: String) -> String {
            s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0.value > 0x2E80 }.map(String.init).joined()
        }
        let preservedWithNorms: [(cue: SubtitleCue, norm: String)] = preserved.compactMap { p in
            let n = normKey(p.sourceText)
            return n.count >= 6 ? (p, n) : nil
        }

        let inserted = incoming.compactMap { cue -> SubtitleCue? in
            var c = cue
            c.startMs = max(low, c.startMs)
            c.endMs = min(high, c.endMs)
            // Carve around any immutable (locked / humanConfirmed) cues inside the sub-window so we never overwrite or overlap them
            for imm in immutableCues {
                let blockLo = imm.startMs - 40
                let blockHi = imm.endMs + 40
                if c.startMs < blockHi && c.endMs > blockLo {
                    let leftRoom = blockLo - c.startMs
                    let rightRoom = c.endMs - blockHi
                    if leftRoom >= rightRoom && leftRoom >= 160 {
                        c.endMs = blockLo
                    } else if rightRoom >= 160 {
                        c.startMs = blockHi
                    } else {
                        return nil
                    }
                }
            }
            let cleanSrc = c.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard c.startMs < c.endMs, !cleanSrc.isEmpty else { return nil }
            let nk = normKey(cleanSrc)
            // Only deduplicate against preserved cues that sit immediately adjacent to or overlap THIS incoming cue (±450ms),
            // never deleting legitimate repeated phrases seconds apart (`P1-02`)!
            if nk.count >= 6,
               preservedWithNorms.contains(where: { $0.norm == nk && $0.cue.endMs >= c.startMs - 450 && $0.cue.startMs <= c.endMs + 450 }) {
                return nil
            }
            c.words = c.words.compactMap { word in
                var w = word
                w.startMs = max(c.startMs, word.startMs)
                w.endMs = min(c.endMs, word.endMs)
                return w.endMs > w.startMs ? w : nil
            }
            return c
        }
        guard !inserted.isEmpty else {
            throw NSError(domain: "Biline.ASR", code: 54, userInfo: [
                NSLocalizedDescriptionKey: "此区间没有可用的转写结果，已保留原字幕与译文。"
            ])
        }
        var result = (preserved + inserted).sorted { $0.startMs < $1.startMs }
        for i in result.indices { result[i].index = i + 1 }
        return (result, inserted)
    }

    static func boundedCues(_ cues: [SubtitleCue], durationMs: Int) -> [SubtitleCue] {
        guard durationMs > 0 else { return [] }
        return cues.compactMap { cue in
            guard cue.startMs < durationMs, cue.endMs > 0 else { return nil }
            var copy = cue
            copy.startMs = max(0, cue.startMs)
            copy.endMs = min(durationMs, max(copy.startMs + 1, cue.endMs))
            return copy
        }
    }

    private static func shiftCues(_ cues: [SubtitleCue], byOffsetMs offsetMs: Int) -> [SubtitleCue] {
        cues.map { c in
            var copy = c
            copy.id = UUID()
            copy.startMs += offsetMs
            copy.endMs += offsetMs
            copy.words = shiftWords(c.words, byOffsetMs: offsetMs)
            return copy
        }
    }

    private static func shiftWords(_ words: [WordTiming], byOffsetMs offsetMs: Int) -> [WordTiming] {
        words.map { w in
            WordTiming(word: w.word, startMs: w.startMs + offsetMs, endMs: w.endMs + offsetMs, confidence: w.confidence)
        }
    }

    // MARK: Local Whisper Model Discovery

    /// Discovers downloaded ggml whisper models in standard Mac locations (including Subtitle Edit / MacWhisper / Homebrew).
    /// Excludes small VAD models like silero.bin (< 25 MB or containing "silero" / "vad").
    public static func discoverWhisperModels(extraPath: String? = nil) -> [URL] {
        var dirs: [URL] = []
        if let extraPath, !extraPath.isEmpty {
            let u = URL(fileURLWithPath: extraPath)
            if FileManager.default.fileExists(atPath: u.path) {
                if u.pathExtension.lowercased() == "bin" { return [u] }
                dirs.append(u)
            }
        }
        #if !BILINE_OFFLINE_TESTS
        if let appSup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            dirs.append(appSup.appendingPathComponent("Biline/models", isDirectory: true))
            dirs.append(appSup.appendingPathComponent("Subtitle Edit/SpeechToText/Cpp/Models", isDirectory: true))
            dirs.append(appSup.appendingPathComponent("MacWhisper", isDirectory: true))
        }
        dirs.append(URL(fileURLWithPath: "/opt/homebrew/share/whisper-cpp/models"))
        dirs.append(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/whisper"))

        #endif
        var found: [URL] = []
        var seenPaths = Set<String>()
        for d in dirs {
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: d,
                includingPropertiesForKeys: [.fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for f in items where f.pathExtension.lowercased() == "bin" {
                let lower = f.lastPathComponent.lowercased()
                if lower.contains("silero") || lower.contains("vad") { continue }
                let size = (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if size < 25_000_000 { continue }
                if seenPaths.insert(f.path).inserted {
                    found.append(f)
                }
            }
        }
        return found.sorted { a, b in
            let sa = (try? a.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let sb = (try? b.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if sa != sb { return sa > sb }
            return a.lastPathComponent < b.lastPathComponent
        }
    }

    // MARK: Local Audio Extraction & Offline ASR ($0)

    public static func extractAudio16kWAV(from videoURL: URL, to wavURL: URL, timeRangeMs: (startMs: Int, endMs: Int)? = nil) async throws -> Double {
        let asset = AVURLAsset(url: videoURL)
        let duration = try await asset.load(.duration)
        let mediaDuration = max(0, CMTimeGetSeconds(duration))
        let rangeStart = max(0.0, Double(timeRangeMs?.startMs ?? 0) / 1000.0)
        let rangeDur: Double? = {
            if let r = timeRangeMs, r.endMs > r.startMs {
                return max(0.20, min(mediaDuration - rangeStart, Double(r.endMs - r.startMs) / 1000.0))
            }
            return nil
        }()

        if let ffmpeg = ShellRunner.locateBinary("ffmpeg") {
            var args = ["-y"]
            if rangeStart > 0 { args += ["-ss", String(format: "%.3f", rangeStart)] }
            if let d = rangeDur { args += ["-t", String(format: "%.3f", d)] }
            args += ["-i", videoURL.path, "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", wavURL.path]
            let res = try await ShellRunner.run(
                executable: ffmpeg,
                arguments: args,
                timeoutSeconds: 180
            )
            if res.exitCode == 0 && FileManager.default.fileExists(atPath: wavURL.path) {
                return rangeDur ?? mediaDuration
            }
        }

        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else {
            throw NSError(domain: "Biline.ASR", code: 20, userInfo: [NSLocalizedDescriptionKey: "视频不包含音轨，无法进行语音转写。"])
        }
        let reader = try AVAssetReader(asset: asset)
        if let d = rangeDur {
            reader.timeRange = CMTimeRange(
                start: CMTime(seconds: rangeStart, preferredTimescale: 600),
                duration: CMTime(seconds: d, preferredTimescale: 600)
            )
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = true
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? NSError(domain: "Biline.ASR", code: 21, userInfo: [NSLocalizedDescriptionKey: "音频轨道读取失败"])
        }

        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        let audioFile = try AVAudioFile(forWriting: wavURL, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        while let sampleBuffer = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); throw CancellationError() }
            guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let totalBytes = CMBlockBufferGetDataLength(block)
            let validBytes = totalBytes - (totalBytes % 2)
            guard validBytes >= 2 else { continue }
            let frameCount = AVAudioFrameCount(validBytes / 2)
            guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { continue }
            pcm.frameLength = frameCount
            if let dst = pcm.int16ChannelData?[0],
               CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: validBytes, destination: dst) == kCMBlockBufferNoErr {
                try audioFile.write(from: pcm)
            }
        }
        return rangeDur ?? mediaDuration
    }

    public static func transcribeLocal(
        videoURL: URL,
        language: String = "auto",
        glossary: [GlossaryEntry] = [],
        timeRangeMs: (startMs: Int, endMs: Int)? = nil,
        settings: AppSettings,
        preset: SubtitleStylePreset,
        workingDir: URL,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> TranscriptionResult {
        try FileManager.default.createDirectory(at: workingDir, withIntermediateDirectories: true)
        onProgress?(0.08, timeRangeMs == nil ? "正在提取 16kHz 单声道人声轨…" : "正在提取区间 16kHz 人声轨…")
        let wavName = timeRangeMs.map { "audio_16k_\($0.startMs)_\($0.endMs).wav" } ?? "audio_16k.wav"
        let wavURL = workingDir.appendingPathComponent(wavName)
        let durationSec = try await extractAudio16kWAV(from: videoURL, to: wavURL, timeRangeMs: timeRangeMs)
        let offsetMs = max(0, timeRangeMs?.startMs ?? 0)

        var res: TranscriptionResult
        if settings.localASREngine == .whisperCLI,
           let cli = ShellRunner.locateBinary("whisper-cli", preferred: settings.whisperCLIPath),
           let modelURL = discoverWhisperModels(extraPath: settings.whisperModelPath).first {
            onProgress?(0.20, "Whisper Metal (\(modelURL.lastPathComponent)) 离线转写中（$0）…")
            res = try await runWhisperCLI(
                cliPath: cli,
                modelURL: modelURL,
                wavURL: wavURL,
                videoTitle: videoURL.deletingPathExtension().lastPathComponent,
                language: language,
                glossary: glossary,
                preset: preset,
                durationSec: durationSec,
                workingDir: workingDir,
                onProgress: onProgress
            )
        } else {
            onProgress?(0.15, "Apple 离线语音分段转写中（$0）…")
            res = try await runAppleOnDeviceSpeechChunked(
                wavURL: wavURL,
                language: language,
                preset: preset,
                durationSec: durationSec,
                workingDir: workingDir,
                onProgress: onProgress
            )
        }
        let reviewed = ASRScreening.review(res.cues, words: res.words)
        res.cues = reviewed.cues
        res.words = reviewed.words
        res.rejectedNonSpeechCount += reviewed.rejectedCount
        if settings.autoConvertTraditionalToSimplified && SimplifiedChineseConverter.isPredominantlyChinese(res.cues) {
            let conv = SimplifiedChineseConverter.convertASRCuesToSimplified(res.cues)
            res.cues = conv.cues
            res.words = res.words.map { w in
                var wc = w
                wc.word = SimplifiedChineseConverter.toSimplified(w.word)
                return wc
            }
        }
        if offsetMs > 0 {
            res.cues = shiftCues(res.cues, byOffsetMs: offsetMs)
            res.words = shiftWords(res.words, byOffsetMs: offsetMs)
        }
        return res
    }

    private static func runWhisperCLI(
        cliPath: String,
        modelURL: URL,
        wavURL: URL,
        videoTitle: String = "",
        language: String,
        glossary: [GlossaryEntry],
        preset: SubtitleStylePreset,
        durationSec: Double,
        workingDir: URL,
        onProgress: (@Sendable (Double, String) -> Void)?
    ) async throws -> TranscriptionResult {
        let outBase = workingDir.appendingPathComponent("whisper_out").path
        var args = [
            "-m", modelURL.path,
            "-f", wavURL.path,
            "-ojf",
            "-sow",
            "-of", outBase,
            "-l", language.isEmpty ? "auto" : language,
        ]
        let promptHint = buildWhisperPromptHint(videoTitle: videoTitle, glossary: glossary, language: language, modelId: "whisper-cli", isOpeningChunk: true)
        if !promptHint.isEmpty {
            args.append(contentsOf: ["--prompt", promptHint])
        }
        if let dtwPreset = detectWhisperDTWPreset(modelURL: modelURL) {
            args.append(contentsOf: ["-dtw", dtwPreset])
        }

        let res = try await ShellRunner.run(executable: cliPath, arguments: args, timeoutSeconds: 1800)
        let jsonURL = URL(fileURLWithPath: outBase + ".json")
        guard res.exitCode == 0, FileManager.default.fileExists(atPath: jsonURL.path) else {
            throw NSError(domain: "Biline.ASR", code: 30, userInfo: [
                NSLocalizedDescriptionKey: "whisper-cli 转写失败：\(res.stderr.prefix(240))",
            ])
        }

        onProgress?(0.92, "正在执行词级对齐与单行智能断句…")
        let data = try Data(contentsOf: jsonURL)
        let words = parseWhisperFullJSONWords(data)
        let cues = SegmentationAndQC.segmentWordsIntoCues(
            words: words,
            maxSourceChars: preset.maxSourceCharsPerLine,
            maxChineseChars: preset.maxChineseCharsPerLine
        )
        onProgress?(1.0, "完成 \(cues.count) 句离线转写")
        return TranscriptionResult(
            cues: cues,
            words: words,
            engineUsed: "local_whisper",
            modelUsed: modelURL.lastPathComponent,
            audioDurationSeconds: durationSec
        )
    }

    /// Auto-detects the exact whisper.cpp `-dtw` preset from filename OR 48-byte ggml binary header (e.g. Subtitle Edit's `large.bin` -> `large.v3`).
    public static func detectWhisperDTWPreset(modelURL: URL) -> String? {
        let lower = modelURL.lastPathComponent.lowercased()
        if lower.contains("large-v3-turbo") || lower.contains("large.v3.turbo") { return "large.v3.turbo" }
        if lower.contains("large-v3") || lower.contains("large.v3") { return "large.v3" }
        if lower.contains("large-v2") || lower.contains("large.v2") { return "large.v2" }
        if lower.contains("large-v1") || lower.contains("large.v1") { return "large.v1" }
        if lower.contains("medium.en") { return "medium.en" }
        if lower.contains("medium") { return "medium" }
        if lower.contains("small.en") { return "small.en" }
        if lower.contains("small") { return "small" }
        if lower.contains("base.en") { return "base.en" }
        if lower.contains("base") { return "base" }
        if lower.contains("tiny.en") { return "tiny.en" }
        if lower.contains("tiny") { return "tiny" }

        guard let fh = try? FileHandle(forReadingFrom: modelURL) else { return nil }
        defer { try? fh.close() }
        guard let hdr = try? fh.read(upToCount: 48), hdr.count == 48 else { return nil }
        let ints: [Int32] = hdr.withUnsafeBytes { raw in
            (0..<12).map { idx in
                raw.loadUnaligned(fromByteOffset: idx * 4, as: Int32.self).littleEndian
            }
        }
        // ggml magic = 0x67676d6c ("ggml")
        guard ints[0] == 0x67676d6c else { return nil }
        let nVocab = ints[1]
        let nAudioLayer = ints[5]
        let nTextLayer = ints[9]
        let nMels = ints[10]
        if nAudioLayer == 32 && nMels == 128 {
            return nTextLayer <= 6 ? "large.v3.turbo" : "large.v3"
        }
        if nAudioLayer == 32 && nMels == 80 { return "large.v2" }
        if nAudioLayer == 24 { return nVocab == 51864 ? "medium.en" : "medium" }
        if nAudioLayer == 12 { return nVocab == 51864 ? "small.en" : "small" }
        if nAudioLayer == 6 { return nVocab == 51864 ? "base.en" : "base" }
        if nAudioLayer == 4 { return nVocab == 51864 ? "tiny.en" : "tiny" }
        return nil
    }

    private static let whisperHallucinationSubstrings: [String] = [
        "teksting av",
        "nicolai winther",
        "amara.org",
        "subtitles by",
        "captioned by",
        "字幕由",
        "请不吝点赞",
        "谢谢观看",
        "感謝觀看",
        "明镜与点点",
        "优优独播剧场",
    ]

    private static func filterWhisperHallucinatedSegments(_ rawSegments: [[String: Any]]) -> [[String: Any]] {
        guard !rawSegments.isEmpty else { return [] }
        func effectiveSegText(_ seg: [String: Any]) -> String {
            if let s = seg["text"] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return s.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let toks = seg["tokens"] as? [[String: Any]] {
                let joined = toks.compactMap { t -> String? in
                    guard let s = t["text"] as? String else { return nil }
                    let tr = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if tr.hasPrefix("[_") || (tr.hasPrefix("[") && tr.hasSuffix("]")) { return nil }
                    return s
                }.joined()
                return joined.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return ""
        }

        // Group consecutive runs of identical normalized segment text
        var runs: [(norm: String, items: [[String: Any]])] = []
        for seg in rawSegments {
            let raw = effectiveSegText(seg)
            if raw.isEmpty { continue }
            let low = raw.lowercased()
            if whisperHallucinationSubstrings.contains(where: { low.contains($0) }) {
                continue
            }
            let n = low.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
            if n.isEmpty {
                runs.append((UUID().uuidString, [seg]))
                continue
            }
            if let last = runs.last, last.norm == n {
                runs[runs.count - 1].items.append(seg)
            } else {
                runs.append((n, [seg]))
            }
        }

        var filtered: [[String: Any]] = []
        for run in runs {
            if run.items.count >= 4 {
                // 4+ identical segments looped back-to-back is a pure instrumental BGM hallucination loop (e.g. '我会为你带来最好的消息的' x10) -> drop all!
                continue
            }
            // 2-3 consecutive identical segments (e.g. 'お姉ちゃん' echoed across trailing sword-fight BGM) -> keep only the first authentic utterance!
            filtered.append(run.items[0])
        }
        return filtered
    }

    /// Parses whisper-cli `-ojf` full JSON, filters BGM hallucinations, recovers multi-byte CJK/Japanese UTF-8 characters split across BPE subword tokens,
    /// explodes multi-character CJK tokens into 1-char anchors, and compresses left/right segments stretched across skipped foreign/BGM intervals!
    public static func parseWhisperFullJSONWords(_ data: Data) -> [WordTiming] {
        let jsonObject: Any? = (try? JSONSerialization.jsonObject(with: data)) ?? {
            let repaired = Data(String(decoding: data, as: UTF8.self).utf8)
            return try? JSONSerialization.jsonObject(with: repaired)
        }()
        guard let root = jsonObject as? [String: Any],
              let rawSegments = root["transcription"] as? [[String: Any]] else {
            return []
        }
        let segments = filterWhisperHallucinatedSegments(rawSegments)
        let quotePunct = CharacterSet(charactersIn: "「」『』\"'…— ")
        let sentenceEndChars: Set<Character> = [".", "?", "!", "。", "？", "！"]
        var words: [WordTiming] = []
        var prevSegEndedSentence = true
        var prevSegEndMs = -10_000

        for seg in segments {
            let rawSegText = ((seg["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if let tokens = seg["tokens"] as? [[String: Any]], !tokens.isEmpty {
                var validTokens: [(raw: String, trimmed: String, from: Int, to: Int, prob: Double)] = []
                var hasSplitUTF8Replacement = false
                for tok in tokens {
                    guard let rawText = tok["text"] as? String else { continue }
                    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty { continue }
                    if trimmed.hasPrefix("[_") || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")) { continue }
                    if trimmed.contains("\u{FFFD}") {
                        hasSplitUTF8Replacement = true
                    }
                    let offsets = tok["offsets"] as? [String: Any]
                    let s = max(0, (offsets?["from"] as? Int) ?? 0)
                    let e = max(s + 30, (offsets?["to"] as? Int) ?? (s + 110))
                    let prob = (tok["p"] as? Double) ?? 0.95
                    validTokens.append((rawText, trimmed, s, e, prob))
                }
                guard !validTokens.isEmpty else { continue }

                var segWords: [WordTiming] = []
                if hasSplitUTF8Replacement,
                   !rawSegText.isEmpty,
                   !rawSegText.contains("\u{FFFD}") {
                    let contentSpans = validTokens.filter { item in
                        !item.trimmed.unicodeScalars.allSatisfy { quotePunct.contains($0) }
                    }
                    let spanTokens = contentSpans.isEmpty ? validTokens : contentSpans
                    let segStartMs = spanTokens.first!.from
                    let segEndMs = max(segStartMs + 120, spanTokens.last!.to)
                    let subPieces = ForcedAligner.tokenizeForAlignment(rawSegText)
                    let totalWeight = max(1, subPieces.reduce(0) { $0 + max(1, $1.count) })
                    var acc = 0
                    for (pIdx, piece) in subPieces.enumerated() {
                        let ps = segStartMs + Int((Double(acc) / Double(totalWeight) * Double(segEndMs - segStartMs)).rounded())
                        acc += max(1, piece.count)
                        let pe = pIdx == subPieces.count - 1
                            ? segEndMs
                            : max(ps + 30, segStartMs + Int((Double(acc) / Double(totalWeight) * Double(segEndMs - segStartMs)).rounded()))
                        segWords.append(WordTiming(word: piece, startMs: ps, endMs: max(ps + 30, pe), confidence: 0.92))
                    }
                } else {
                    var segStart = true
                    for item in validTokens {
                        let startsWithSpace = item.raw.first?.isWhitespace == true
                        let isCJKToken = SegmentationAndQC.usesUnspacedScript(item.trimmed)
                        if !segStart, !startsWithSpace, !isCJKToken, let lastIdx = segWords.indices.last {
                            let gapMs = item.from - segWords[lastIdx].endMs
                            if gapMs <= 250 {
                                segWords[lastIdx].word += item.trimmed
                                segWords[lastIdx].endMs = max(segWords[lastIdx].endMs, item.to)
                                segWords[lastIdx].confidence = min(segWords[lastIdx].confidence, item.prob)
                                continue
                            }
                        }
                        segWords.append(WordTiming(word: item.trimmed, startMs: item.from, endMs: max(item.from + 30, item.to), confidence: item.prob))
                        segStart = false
                    }
                }

                // Explode multi-character CJK words into per-character anchors so Needleman-Wunsch matches 1:1 with tokenizeForAlignment!
                var exploded: [WordTiming] = []
                for sw in segWords {
                    if SegmentationAndQC.usesUnspacedScript(sw.word) {
                        let pieces = ForcedAligner.tokenizeForAlignment(sw.word)
                        if pieces.count > 1 {
                            let span = max(pieces.count * 30, sw.endMs - sw.startMs)
                            for (k, piece) in pieces.enumerated() {
                                let ks = sw.startMs + Int((Double(k) / Double(pieces.count) * Double(span)).rounded())
                                let ke = sw.startMs + Int((Double(k + 1) / Double(pieces.count) * Double(span)).rounded())
                                exploded.append(WordTiming(word: piece, startMs: ks, endMs: max(ks + 25, ke), confidence: sw.confidence))
                            }
                            continue
                        }
                    }
                    exploded.append(sw)
                }
                segWords = exploded
                guard !segWords.isEmpty else { continue }

                // Direction-Aware Stretched-Segment & Stretched-Prefix Compression:
                // 1) If `segWords` has a tight tail (normal sub-500ms tokens) preceded by multi-second stretched prefix tokens
                //    (e.g. `'that' 3.3s, 'is' 1.8s, 'the' 2.7s, 'girl' 3.7s` before `'my swordswoman...'`), RIGHT-pack the stretched prefix onto `anchorRightMs`.
                // 2) Else if the entire segment was smeared by `-sow` AND the previous segment ended mid-sentence right at `segFirstMs`
                //    (e.g. `"...and kept everything"` -> `"consistent across 40 seconds of generation."` before a 14s anime clip), LEFT-pack right after `segFirstMs`!
                // 3) Otherwise (new sentence spoken after a skipped clip/pause), RIGHT-pack ending at `segLastMs`.
                let segFirstMs = segWords.first!.startMs
                let segLastMs = segWords.last!.endMs
                let segSpanMs = segLastMs - segFirstMs
                let effectiveText = rawSegText.isEmpty ? segWords.map(\.word).joined(separator: " ") : rawSegText
                let cjkChars = effectiveText.filter { ForcedAligner.isUnspacedCJKOrKana($0) }.count
                let nonSpaceChars = effectiveText.filter { !$0.isWhitespace }.count
                let naturalSegMs = max(1_100, cjkChars * 220 + max(0, nonSpaceChars - cjkChars) * 84)
                let stretchThresholdMs = max(4_400, Int((Double(naturalSegMs) * 2.15).rounded()))
                let slowTokenCount = segWords.filter { ($0.endMs - $0.startMs) >= 1_350 }.count
                let hasStretchedMultiTokenPrefix = (slowTokenCount >= 2 && segSpanMs > naturalSegMs + 2_200)

                if segSpanMs > stretchThresholdMs || hasStretchedMultiTokenPrefix {
                    var tailCutoffIdx = segWords.count - 1
                    var anchorRightMs = segLastMs
                    while tailCutoffIdx >= 0 {
                        let w = segWords[tailCutoffIdx]
                        let isCJK = SegmentationAndQC.usesUnspacedScript(w.word)
                        let maxTightDur = isCJK ? 550 : max(480, w.word.count * 115)
                        let gapNext = (tailCutoffIdx + 1 < segWords.count) ? (segWords[tailCutoffIdx + 1].startMs - w.endMs) : 0
                        if (w.endMs - w.startMs) <= maxTightDur && gapNext <= 380 {
                            anchorRightMs = w.startMs
                            tailCutoffIdx -= 1
                        } else {
                            break
                        }
                    }
                    let tightTailCount = (segWords.count - 1) - tailCutoffIdx
                    let firstAlpha = segWords.first?.word.first(where: { $0.isLetter })
                    let startsLowercase = (firstAlpha?.isASCII == true && firstAlpha?.isLowercase == true)
                    let gapFromPrevSeg = segFirstMs - prevSegEndMs
                    let isMidSentenceContinuation = !prevSegEndedSentence
                        && gapFromPrevSeg >= -60
                        && gapFromPrevSeg <= 350
                        && tightTailCount == 0
                        && startsLowercase

                    if isMidSentenceContinuation {
                        var cursorStart = segFirstMs
                        for p in segWords.indices {
                            let txt = segWords[p].word
                            let isCJK = SegmentationAndQC.usesUnspacedScript(txt)
                            let estDur = isCJK ? 190 : max(140, min(520, txt.count * 78))
                            let ns = min(segLastMs - 40, cursorStart)
                            let ne = min(segLastMs, max(ns + 30, ns + estDur))
                            segWords[p].startMs = ns
                            segWords[p].endMs = ne
                            cursorStart = min(segLastMs - 30, ne + 15)
                        }
                    } else if tailCutoffIdx >= 0 {
                        var cursorEnd = anchorRightMs
                        for p in stride(from: tailCutoffIdx, through: 0, by: -1) {
                            let txt = segWords[p].word
                            let isCJK = SegmentationAndQC.usesUnspacedScript(txt)
                            let estDur = isCJK ? 190 : max(140, min(520, txt.count * 78))
                            let ns = max(segFirstMs, cursorEnd - estDur)
                            let ne = max(ns + 30, cursorEnd)
                            segWords[p].startMs = ns
                            segWords[p].endMs = ne
                            cursorEnd = max(segFirstMs, ns - 15)
                        }
                    }
                } else {
                    for idx in segWords.indices {
                        let dur = segWords[idx].endMs - segWords[idx].startMs
                        let maxTok = max(1_400, min(3_200, segWords[idx].word.count * 260))
                        if dur > maxTok {
                            let nat = min(650, max(220, segWords[idx].word.count * 88))
                            segWords[idx].startMs = max(segWords[idx].startMs, segWords[idx].endMs - nat)
                        }
                    }
                }

                let trimmedEndCheck = effectiveText.trimmingCharacters(in: CharacterSet(charactersIn: "\"'」』）) "))
                prevSegEndedSentence = trimmedEndCheck.last.map { sentenceEndChars.contains($0) } ?? true
                prevSegEndMs = segWords.last?.endMs ?? segLastMs
                words.append(contentsOf: segWords)
            } else if !rawSegText.isEmpty {
                let offsets = seg["offsets"] as? [String: Any]
                let s = (offsets?["from"] as? Int) ?? 0
                let e = (offsets?["to"] as? Int) ?? (s + 1000)
                let trimmedEndCheck = rawSegText.trimmingCharacters(in: CharacterSet(charactersIn: "\"'」』）) "))
                prevSegEndedSentence = trimmedEndCheck.last.map { sentenceEndChars.contains($0) } ?? true
                prevSegEndMs = max(s + 120, e)
                words.append(WordTiming(word: rawSegText, startMs: s, endMs: max(s + 120, e), confidence: 0.9))
            }
        }
        return words
    }

    // MARK: $0 Offline Timeline Recalibration (Re-Aligns Existing Transcript Cues Onto Local Metal Multi-Language Anchors!)

    /// Recalibrates an already-transcribed project's timeline 100% offline ($0.00, zero cloud API calls) using local Metal `whisper-cli`
    /// (with stretched-segment right-anchoring + isolated foreign sub-gap recovery + global Needleman-Wunsch alignment).
    /// Preserves existing `targetText` translations 1-to-1 when translations exist, or heals & re-segments untranslated cues cleanly.
    public static func recalibrateExistingCuesOffline(
        videoURL: URL,
        existingCues: [SubtitleCue],
        language: String = "auto",
        settings: AppSettings,
        preset: SubtitleStylePreset,
        workingDir: URL,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> [SubtitleCue] {
        guard !existingCues.isEmpty else { return [] }
        let sortedCues = existingCues.sorted { $0.startMs < $1.startMs }
        let hasTranslations = sortedCues.contains { !$0.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        let localCLI = settings.whisperCLIPath == "__disabled__" ? nil
            : ShellRunner.locateBinary("whisper-cli", preferred: settings.whisperCLIPath)
        let localModelURL = localCLI == nil ? nil : discoverWhisperModels(extraPath: settings.whisperModelPath).first

        onProgress?(0.05, "正在提取全片人声包络以规划离线校准分块（$0.00）…")
        let energyBinMs = 100
        let (energyBins, totalDurMs) = await ForcedAligner.extractAudioEnergyBins(from: videoURL, timeRangeMs: nil, binMs: energyBinMs)
        guard totalDurMs > 300 else { return existingCues }
        try Task.checkCancellation()

        // Reuse existing chunk files in `asr_openai_chunks` when available so cached anchor JSONs hit in <0.5s!
        let existingOpenAIDir = workingDir.appendingPathComponent("asr_openai_chunks", isDirectory: true)
        let recalibDir = workingDir.appendingPathComponent("recalibrate_offline", isDirectory: true)
        try FileManager.default.createDirectory(at: recalibDir, withIntermediateDirectories: true)

        // Build ~60s windows: prefer exact original OpenAI chunk boundaries + cached anchor directories when present on disk!
        struct RecalibWindow {
            let startMs: Int
            let endMs: Int
            let cues: [SubtitleCue]
            let cachedAudioURL: URL?
            let cachedAnchorDir: URL?
        }

        var windows: [RecalibWindow] = []
        if let existingChunks = discoverExistingOpenAIChunkSlices(in: existingOpenAIDir, totalDurMs: totalDurMs),
           !existingChunks.isEmpty {
            for item in existingChunks {
                let winCues = sortedCues.filter { c in
                    let mid = c.startMs + (c.endMs - c.startMs) / 2
                    return item.isLast ? (mid >= item.startMs) : (mid >= item.startMs && mid < item.endMs)
                }
                // Include even empty windows (!hasTranslations) so dropped cloud chunks (like 25:00->25:55!) get recovered by $0 local Metal!
                if !winCues.isEmpty || (!hasTranslations && localCLI != nil && localModelURL != nil) {
                    windows.append(RecalibWindow(
                        startMs: item.startMs,
                        endMs: item.endMs,
                        cues: winCues,
                        cachedAudioURL: item.audioURL,
                        cachedAnchorDir: item.anchorDir
                    ))
                }
            }
        }

        if windows.isEmpty {
            var bucket: [SubtitleCue] = []
            var winStartMs = 0
            for (idx, cue) in sortedCues.enumerated() {
                bucket.append(cue)
                let approxEnd = max(winStartMs + 1_000, min(totalDurMs, cue.endMs))
                let isLast = (idx == sortedCues.count - 1)
                let nextStart = isLast ? totalDurMs : max(approxEnd, min(totalDurMs, sortedCues[idx + 1].startMs))
                let endsSentence = [".", "?", "!", "。", "？", "！"].contains(where: { cue.sourceText.hasSuffix($0) })
                if isLast || ((nextStart - winStartMs >= 52_000 && endsSentence) || (nextStart - winStartMs >= 72_000)) {
                    let cutMs = isLast ? totalDurMs : min(totalDurMs, max(winStartMs + 2_000, (approxEnd + nextStart) / 2))
                    windows.append(RecalibWindow(startMs: winStartMs, endMs: cutMs, cues: bucket, cachedAudioURL: nil, cachedAnchorDir: nil))
                    bucket.removeAll(keepingCapacity: true)
                    winStartMs = cutMs
                }
            }
            if !bucket.isEmpty {
                windows.append(RecalibWindow(startMs: winStartMs, endMs: totalDurMs, cues: bucket, cachedAudioURL: nil, cachedAnchorDir: nil))
            }
        }

        var outputCues: [SubtitleCue] = []

        for (wIdx, win) in windows.enumerated() {
            try Task.checkCancellation()
            let pct = 0.10 + 0.85 * (Double(wIdx) / Double(max(1, windows.count)))
            let winDurMs = max(500, win.endMs - win.startMs)
            let winBins = sliceEnergyBins(energyBins, binMs: energyBinMs, relativeStartMs: win.startMs, durationMs: winDurMs)
            let joinedTranscript = SegmentationAndQC.joinWordsSmartly(win.cues.map(\.sourceText))
            if joinedTranscript.isEmpty {
                // Dropped cloud chunk recovery ($0 local Metal): check if this empty window actually has sustained speech energy!
                let activeMs = winBins.filter { $0 >= 0.018 }.count * energyBinMs
                guard !hasTranslations, activeMs >= 2_400, let cli = localCLI, let modelURL = localModelURL else {
                    continue
                }
                onProgress?(pct, "检测到 \(PacificTime.formatTimecode(ms: win.startMs))–\(PacificTime.formatTimecode(ms: win.endMs)) 存在漏识片段，正在用本机 Metal 自动补齐（$0.00）…")
                let winDir = win.cachedAnchorDir ?? recalibDir.appendingPathComponent("win_recover_\(win.startMs)_\(win.endMs)", isDirectory: true)
                try FileManager.default.createDirectory(at: winDir, withIntermediateDirectories: true)
                let audioInputURL: URL
                if let cachedAudio = win.cachedAudioURL, FileManager.default.fileExists(atPath: cachedAudio.path) {
                    audioInputURL = cachedAudio
                } else {
                    let wavURL = winDir.appendingPathComponent("anchor_16k.wav")
                    if !FileManager.default.fileExists(atPath: wavURL.path) {
                        _ = try await extractAudio16kWAV(from: videoURL, to: wavURL, timeRangeMs: (win.startMs, win.endMs))
                    }
                    audioInputURL = wavURL
                }
                let recoveredWords = await extractLocalWhisperAnchorWords(
                    cliPath: cli,
                    modelURL: modelURL,
                    audioURL: audioInputURL,
                    language: language,
                    transcriptHint: "",
                    chunkDurationMs: winDurMs,
                    workingDir: winDir
                )
                if !recoveredWords.isEmpty {
                    let bounded = ForcedAligner.boundedWords(recoveredWords, durationMs: winDurMs)
                    let localCues = SegmentationAndQC.segmentWordsIntoCues(words: bounded, maxSourceChars: preset.maxSourceCharsPerLine, maxChineseChars: preset.maxChineseCharsPerLine)
                    outputCues.append(contentsOf: shiftCues(localCues, byOffsetMs: win.startMs))
                }
                continue
            }

            onProgress?(pct, "正在用本机 Metal 校准第 \(wIdx + 1)/\(windows.count) 段（\(PacificTime.formatTimecode(ms: win.startMs))–\(PacificTime.formatTimecode(ms: win.endMs)) · $0.00）…")

            var anchorWords: [WordTiming] = []
            if let cli = localCLI, let modelURL = localModelURL {
                let winDir = win.cachedAnchorDir ?? recalibDir.appendingPathComponent("win_\(win.startMs)_\(win.endMs)", isDirectory: true)
                try FileManager.default.createDirectory(at: winDir, withIntermediateDirectories: true)
                let audioInputURL: URL
                if let cachedAudio = win.cachedAudioURL, FileManager.default.fileExists(atPath: cachedAudio.path) {
                    audioInputURL = cachedAudio
                } else {
                    let wavURL = winDir.appendingPathComponent("anchor_16k.wav")
                    if !FileManager.default.fileExists(atPath: wavURL.path) {
                        _ = try await extractAudio16kWAV(from: videoURL, to: wavURL, timeRangeMs: (win.startMs, win.endMs))
                    }
                    audioInputURL = wavURL
                }
                anchorWords = await extractLocalWhisperAnchorWords(
                    cliPath: cli,
                    modelURL: modelURL,
                    audioURL: audioInputURL,
                    language: language,
                    transcriptHint: joinedTranscript,
                    chunkDurationMs: winDurMs,
                    workingDir: winDir
                )
            }

            if !hasTranslations {
                // Re-align and cleanly re-segment untranslated transcript (heals broken CJK fragments & 0.20s squashed lines!)
                let alignedWords: [WordTiming]
                if !anchorWords.isEmpty {
                    alignedWords = ForcedAligner.alignTokensToAnchors(
                        transcriptText: joinedTranscript,
                        anchorWords: anchorWords,
                        chunkDurationMs: winDurMs,
                        energyBins: winBins,
                        binMs: energyBinMs
                    )
                } else {
                    alignedWords = ForcedAligner.alignTranscriptToSpeechIslands(
                        transcriptText: joinedTranscript,
                        energyBins: winBins,
                        binMs: energyBinMs,
                        chunkDurationMs: winDurMs,
                        maxSourceChars: preset.maxSourceCharsPerLine
                    ).words
                }
                let localCues = SegmentationAndQC.segmentWordsIntoCues(words: alignedWords, maxSourceChars: preset.maxSourceCharsPerLine, maxChineseChars: preset.maxChineseCharsPerLine)
                outputCues.append(contentsOf: shiftCues(localCues, byOffsetMs: win.startMs))
            } else {
                // Preserve 1-to-1 translated cues while updating each cue's startMs/endMs from aligned tokens!
                var allWinTokens: [String] = []
                var cueTokenRanges: [Range<Int>] = []
                for c in win.cues {
                    let cToks = ForcedAligner.tokenizeForAlignment(c.sourceText)
                    let startIdx = allWinTokens.count
                    if cToks.isEmpty {
                        allWinTokens.append("…")
                        cueTokenRanges.append(startIdx..<(startIdx + 1))
                    } else {
                        allWinTokens.append(contentsOf: cToks)
                        cueTokenRanges.append(startIdx..<(startIdx + cToks.count))
                    }
                }
                let synthText = allWinTokens.joined(separator: " ")
                // Align pre-tokenized list by aligning joined text or directly using anchorWords
                let alignedWords: [WordTiming]
                if !anchorWords.isEmpty {
                    alignedWords = ForcedAligner.alignTokensToAnchors(
                        transcriptText: joinedTranscript,
                        anchorWords: anchorWords,
                        chunkDurationMs: winDurMs,
                        energyBins: winBins,
                        binMs: energyBinMs
                    )
                } else {
                    alignedWords = ForcedAligner.alignTranscriptToSpeechIslands(
                        transcriptText: synthText,
                        energyBins: winBins,
                        binMs: energyBinMs,
                        chunkDurationMs: winDurMs,
                        maxSourceChars: preset.maxSourceCharsPerLine
                    ).words
                }
                for (cIdx, origCue) in win.cues.enumerated() {
                    var updated = origCue
                    let r = cueTokenRanges[cIdx]
                    if r.lowerBound < alignedWords.count {
                        let lo = min(alignedWords.count - 1, r.lowerBound)
                        let hi = min(alignedWords.count - 1, max(lo, r.upperBound - 1))
                        updated.startMs = win.startMs + alignedWords[lo].startMs
                        updated.endMs = max(updated.startMs + 280, win.startMs + alignedWords[hi].endMs)
                        updated.words = Array(alignedWords[lo...hi]).map {
                            WordTiming(word: $0.word, startMs: win.startMs + $0.startMs, endMs: win.startMs + $0.endMs, confidence: $0.confidence)
                        }
                    }
                    outputCues.append(updated)
                }
            }
        }

        var cleaned = hasTranslations ? outputCues : SegmentationAndQC.splitAllOverlongCues(outputCues, preset: preset)
        cleaned = SegmentationAndQC.fixOverlaps(cleaned, minGapMs: 40)
        for i in cleaned.indices {
            cleaned[i].index = i + 1
        }
        onProgress?(1.0, "本机离线时间轴校准完成（共 \(cleaned.count) 句 · $0.00）")
        return cleaned
    }

    private struct DiscoveredChunkWindow {
        let startMs: Int
        let endMs: Int
        let audioURL: URL
        let anchorDir: URL
        let isLast: Bool
    }

    private static func discoverExistingOpenAIChunkSlices(in openAIDir: URL, totalDurMs: Int) -> [DiscoveredChunkWindow]? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: openAIDir.path),
              let topItems = try? fm.contentsOfDirectory(at: openAIDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return nil
        }
        func parseChunkOffset(_ url: URL) -> Int? {
            let name = url.deletingPathExtension().lastPathComponent
            guard name.hasPrefix("asr_chunk_") else { return nil }
            let parts = name.split(separator: "_")
            guard parts.count >= 4, let off = Int(parts[2]) else { return nil }
            return off
        }
        let baseAudio = topItems
            .filter { ["mp3", "wav"].contains($0.pathExtension.lowercased()) && parseChunkOffset($0) != nil }
            .sorted { (parseChunkOffset($0) ?? 0) < (parseChunkOffset($1) ?? 0) }
        guard baseAudio.count >= 2 else { return nil }

        var runtimeSlices: [(offsetMs: Int, url: URL)] = []
        let coldOpenDir = openAIDir.appendingPathComponent("cold_open_split", isDirectory: true)
        if let splitItems = try? fm.contentsOfDirectory(at: coldOpenDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            let splitAudio = splitItems
                .filter { ["mp3", "wav"].contains($0.pathExtension.lowercased()) && parseChunkOffset($0) != nil }
                .sorted { (parseChunkOffset($0) ?? 0) < (parseChunkOffset($1) ?? 0) }
            if splitAudio.count == 2,
               let o0 = parseChunkOffset(splitAudio[0]), o0 == 0,
               let o1 = parseChunkOffset(splitAudio[1]), o1 > 0 {
                runtimeSlices.append((0, splitAudio[0]))
                runtimeSlices.append((o1, splitAudio[1]))
                for item in baseAudio.dropFirst() {
                    if let off = parseChunkOffset(item) {
                        runtimeSlices.append((off, item))
                    }
                }
            }
        }
        if runtimeSlices.isEmpty {
            for item in baseAudio {
                if let off = parseChunkOffset(item) {
                    runtimeSlices.append((off, item))
                }
            }
        }
        guard !runtimeSlices.isEmpty else { return nil }

        return runtimeSlices.enumerated().map { idx, item in
            let isLast = (idx == runtimeSlices.count - 1)
            let endMs = isLast ? max(item.offsetMs + 500, totalDurMs) : max(item.offsetMs + 500, runtimeSlices[idx + 1].offsetMs)
            return DiscoveredChunkWindow(
                startMs: item.offsetMs,
                endMs: endMs,
                audioURL: item.url,
                anchorDir: openAIDir.appendingPathComponent("anchor_\(idx)", isDirectory: true),
                isLast: isLast
            )
        }
    }

    // MARK: Chunked Apple On-Device Speech Fallback

    private static func runAppleOnDeviceSpeechChunked(
        wavURL: URL,
        language: String,
        preset: SubtitleStylePreset,
        durationSec: Double,
        workingDir: URL,
        onProgress: (@Sendable (Double, String) -> Void)?
    ) async throws -> TranscriptionResult {
        let localeId: String
        switch language.lowercased() {
        case "zh", "zh-cn", "zh-hans": localeId = "zh-CN"
        case "ja": localeId = "ja-JP"
        case "ko": localeId = "ko-KR"
        default: localeId = "en-US"
        }
        let auth = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
        guard auth == .authorized else {
            throw NSError(domain: "Biline.ASR", code: 40, userInfo: [
                NSLocalizedDescriptionKey: "需要开启系统「语音识别」权限，或在「转写」中切换 Gemini / OpenAI API 转写。",
            ])
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId)),
              recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            throw NSError(domain: "Biline.ASR", code: 41, userInfo: [
                NSLocalizedDescriptionKey: "Apple 暂不支持 \(localeId)，可选其他引擎。",
            ])
        }

        let chunkDir = workingDir.appendingPathComponent("speech_chunks", isDirectory: true)
        try FileManager.default.createDirectory(at: chunkDir, withIntermediateDirectories: true)
        let chunks = try sliceWAVIntoChunks(wavURL: wavURL, chunkSeconds: 45.0, outputDir: chunkDir)

        var allWords: [WordTiming] = []
        for (idx, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            let pct = 0.15 + 0.78 * (Double(idx) / Double(max(1, chunks.count)))
            onProgress?(pct, "Apple 离线语音分段识别 \(idx + 1)/\(chunks.count)…")

            let chunkWords = try await recognizeSingleWAVChunk(recognizer: recognizer, chunkURL: chunk.url, offsetMs: chunk.offsetMs)
            allWords.append(contentsOf: chunkWords)
        }

        onProgress?(0.95, "正在执行单行智能断句…")
        let cues = SegmentationAndQC.segmentWordsIntoCues(words: allWords, maxSourceChars: preset.maxSourceCharsPerLine, maxChineseChars: preset.maxChineseCharsPerLine)
        onProgress?(1.0, "完成 \(cues.count) 句离线转写")
        return TranscriptionResult(
            cues: cues,
            words: allWords,
            engineUsed: "apple_speech",
            modelUsed: "Apple On-Device Speech (\(localeId), \(chunks.count)段)",
            audioDurationSeconds: durationSec
        )
    }

    public static func sliceWAVIntoChunks(wavURL: URL, chunkSeconds: Double, outputDir: URL) throws -> [(url: URL, offsetMs: Int)] {
        let inFile = try AVAudioFile(forReading: wavURL)
        let sr = inFile.processingFormat.sampleRate
        let totalFrames = inFile.length
        let framesPerChunk = AVAudioFramePosition(max(1.0, chunkSeconds) * sr)

        if totalFrames <= framesPerChunk {
            return [(wavURL, 0)]
        }

        var result: [(URL, Int)] = []
        var startFrame: AVAudioFramePosition = 0
        var chunkIdx = 0
        let ioFormat = inFile.processingFormat

        while startFrame < totalFrames {
            let count = AVAudioFrameCount(min(framesPerChunk, totalFrames - startFrame))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: ioFormat, frameCapacity: count) else { break }
            inFile.framePosition = startFrame
            try inFile.read(into: buffer, frameCount: count)

            let outURL = outputDir.appendingPathComponent(String(format: "chunk_%04d.wav", chunkIdx))
            let outFile = try AVAudioFile(forWriting: outURL, settings: inFile.fileFormat.settings)
            try outFile.write(from: buffer)

            let offsetMs = Int((Double(startFrame) / sr * 1000.0).rounded())
            result.append((outURL, offsetMs))
            startFrame += AVAudioFramePosition(count)
            chunkIdx += 1
        }
        return result
    }

    private static func recognizeSingleWAVChunk(recognizer: SFSpeechRecognizer, chunkURL: URL, offsetMs: Int) async throws -> [WordTiming] {
        let request = SFSpeechURLRecognitionRequest(url: chunkURL)
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        request.requiresOnDeviceRecognition = true

        return try await withCheckedThrowingContinuation { cont in
            let lock = NSLock()
            var resumed = false
            recognizer.recognitionTask(with: request) { result, error in
                lock.lock()
                if resumed {
                    lock.unlock()
                    return
                }
                if let error {
                    resumed = true
                    lock.unlock()
                    cont.resume(throwing: error)
                    return
                }
                guard let result, result.isFinal else {
                    lock.unlock()
                    return
                }
                resumed = true
                lock.unlock()
                let list = result.bestTranscription.segments.map { seg in
                    let s = offsetMs + Int((seg.timestamp * 1000.0).rounded())
                    let e = offsetMs + Int(((seg.timestamp + max(0.08, seg.duration)) * 1000.0).rounded())
                    return WordTiming(word: seg.substring, startMs: s, endMs: e, confidence: Double(seg.confidence))
                }
                cont.resume(returning: list)
            }
        }
    }
}
