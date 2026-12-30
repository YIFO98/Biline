import Foundation

// MARK: - Batch Pipeline Domain Models & Concurrency Limiter

public enum BatchSourceLanguage: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case auto = "auto"
    case zh = "zh"
    case en = "en"
    case ja = "ja"
    case ko = "ko"
    case fr = "fr"
    case de = "de"
    case es = "es"
    case pt = "pt"
    case it = "it"
    case ru = "ru"
    case th = "th"
    case vi = "vi"
    case indonesian = "id"
    case ar = "ar"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .auto: return "自动识别"
        case .zh: return "中文"
        case .en: return "英文"
        case .ja: return "日语"
        case .ko: return "韩语"
        case .fr: return "法语"
        case .de: return "德语"
        case .es: return "西班牙语"
        case .pt: return "葡萄牙语"
        case .it: return "意大利语"
        case .ru: return "俄语"
        case .th: return "泰语"
        case .vi: return "越南语"
        case .indonesian: return "印尼语"
        case .ar: return "阿拉伯语"
        }
    }
}

public enum BatchFlowMode: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case bilingualFull = "bilingual_full"
    case chineseToEnglishBilingual = "chinese_to_en_bilingual"
    case chineseDirect = "chinese_direct"
    case transcribeAndTranslateOnly = "subtitles_prepare_only"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .bilingualFull: return "外语翻中双语（转写 → 译中文 → 交付）"
        case .chineseToEnglishBilingual: return "中文转英双语（中文转写 → 错字轻校 → 译英文）"
        case .chineseDirect: return "中文直出（跳过翻译 → 仅中文字幕）"
        case .transcribeAndTranslateOnly: return "仅转写译审（先抽查，暂不烧录）"
        }
    }

    public var shortLabel: String {
        switch self {
        case .bilingualFull: return "外语翻中双语"
        case .chineseToEnglishBilingual: return "中文转英双语"
        case .chineseDirect: return "中文直出（仅中文）"
        case .transcribeAndTranslateOnly: return "仅转写译审"
        }
    }

    public var isChineseSourceFlow: Bool {
        self == .chineseDirect || self == .chineseToEnglishBilingual
    }
}

public enum BatchDeliveryMode: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case burnVideo = "burn_video"
    case subtitlesOnly = "subtitles_only"
    case subtitlesAndVideo = "subtitles_and_video"
    case plainTextTranscript = "plain_text"
    case studioOnly = "studio_only"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .burnVideo: return "硬字幕成片"
        case .subtitlesOnly: return "仅导出字幕 (.srt)"
        case .subtitlesAndVideo: return "字幕 + 成片一起出"
        case .plainTextTranscript: return "纯文本逐字稿 (.txt)"
        case .studioOnly: return "仅进工作台抽查（暂不导出）"
        }
    }

    public var includesVideoBurn: Bool {
        self == .burnVideo || self == .subtitlesAndVideo
    }
}

public enum BatchOutputDestination: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case alongsideSource = "alongside_source"
    case unifiedFolder = "unified_folder"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .alongsideSource: return "各回原视频目录"
        case .unifiedFolder: return "统一输出目录"
        }
    }
}

public enum BatchSourceVideoAction: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case keepOriginal = "keep_original"
    case trashOriginalAndKeepName = "trash_original_keep_name"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .keepOriginal: return "保留原片"
        case .trashOriginalAndKeepName: return "烧完移原片进废纸篓"
        }
    }
}

public enum BatchStyleRoutingMode: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case autoByAspectRatio = "auto_by_aspect"
    case singleUnified = "single_unified"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .autoByAspectRatio: return "智能分幅（横/竖屏自动套用）"
        case .singleUnified: return "全部强制统一一套预设"
        }
    }
}

public enum VideoOrientationClass: String, Codable, Hashable, Sendable {
    case landscape
    case square
    case portrait

    public static func classify(width: Int, height: Int) -> VideoOrientationClass {
        let w = max(1, width)
        let h = max(1, height)
        if h > w {
            let ratio = Double(w) / Double(h)
            return ratio >= 0.92 ? .square : .portrait
        }
        let ratio = Double(w) / Double(h)
        return ratio <= 1.08 ? .square : .landscape
    }

    public var badgeLabel: String {
        switch self {
        case .landscape: return "横屏 16:9"
        case .square: return "方屏 1:1"
        case .portrait: return "竖屏 9:16"
        }
    }

    public var usesPortraitPreset: Bool {
        self == .portrait
    }
}

public struct BatchWorkflowRecipe: Codable, Hashable, Sendable {
    public var flowMode: BatchFlowMode {
        didSet {
            switch flowMode {
            case .chineseDirect:
                targetLanguage = .none
            case .chineseToEnglishBilingual:
                targetLanguage = .en
            case .bilingualFull:
                if targetLanguage == .none { targetLanguage = .zhHans }
            case .transcribeAndTranslateOnly:
                deliveryMode = .studioOnly
            }
        }
    }
    public var sourceLanguage: BatchSourceLanguage
    public var targetLanguage: TranslationTargetLanguage
    public var customTargetLanguage: String
    public var mergeBilingualSubtitles: Bool
    public var swapTrackOrder: Bool
    public var enableEditorialPolish: Bool
    public var styleRoutingMode: BatchStyleRoutingMode
    public var stylePresetId: String
    public var landscapeStylePresetId: String
    public var portraitStylePresetId: String
    public var punctuationStyle: SubtitlePunctuationStyle
    public var deliveryMode: BatchDeliveryMode
    public var outputDestination: BatchOutputDestination
    public var unifiedOutputDirPath: String
    public var burnPreset: BurnDeliveryPreset
    public var asrEngine: TranscriptionEngine
    public var autoSkipTranslationForChinese: Bool
    public var enableChineseTypoProofread: Bool
    public var sourceVideoAction: BatchSourceVideoAction
    public var autoCleanTempCache: Bool
    public var includeASSFile: Bool

    public init(
        flowMode: BatchFlowMode = .bilingualFull,
        sourceLanguage: BatchSourceLanguage? = nil,
        targetLanguage: TranslationTargetLanguage? = nil,
        customTargetLanguage: String = "",
        mergeBilingualSubtitles: Bool = true,
        swapTrackOrder: Bool = false,
        enableEditorialPolish: Bool = true,
        styleRoutingMode: BatchStyleRoutingMode = .autoByAspectRatio,
        stylePresetId: String = SubtitleStylePreset.warmAmberDefault.id,
        landscapeStylePresetId: String = SubtitleStylePreset.warmAmberDefault.id,
        portraitStylePresetId: String = SubtitleStylePreset.verticalShortsPreset.id,
        punctuationStyle: SubtitlePunctuationStyle = .keepAll,
        deliveryMode: BatchDeliveryMode? = nil,
        outputDestination: BatchOutputDestination = .alongsideSource,
        unifiedOutputDirPath: String = "",
        burnPreset: BurnDeliveryPreset = .universalMP4,
        asrEngine: TranscriptionEngine = .geminiAPI,
        autoSkipTranslationForChinese: Bool = false,
        enableChineseTypoProofread: Bool = false,
        sourceVideoAction: BatchSourceVideoAction = .keepOriginal,
        autoCleanTempCache: Bool = true,
        includeASSFile: Bool = false
    ) {
        self.flowMode = flowMode
        let resolvedSource: BatchSourceLanguage
        let resolvedTarget: TranslationTargetLanguage
        switch flowMode {
        case .chineseDirect:
            resolvedSource = sourceLanguage ?? .zh
            resolvedTarget = targetLanguage ?? .none
        case .chineseToEnglishBilingual:
            resolvedSource = sourceLanguage ?? .zh
            resolvedTarget = targetLanguage ?? .en
        case .bilingualFull, .transcribeAndTranslateOnly:
            resolvedSource = sourceLanguage ?? .auto
            resolvedTarget = targetLanguage ?? .zhHans
        }
        self.sourceLanguage = resolvedSource
        self.targetLanguage = resolvedTarget
        self.customTargetLanguage = customTargetLanguage
        self.mergeBilingualSubtitles = mergeBilingualSubtitles
        self.swapTrackOrder = swapTrackOrder
        self.enableEditorialPolish = enableEditorialPolish
        self.styleRoutingMode = styleRoutingMode
        self.stylePresetId = stylePresetId
        self.landscapeStylePresetId = landscapeStylePresetId
        self.portraitStylePresetId = portraitStylePresetId
        self.punctuationStyle = punctuationStyle
        self.deliveryMode = deliveryMode ?? (flowMode == .transcribeAndTranslateOnly ? .studioOnly : .burnVideo)
        self.outputDestination = outputDestination
        self.unifiedOutputDirPath = unifiedOutputDirPath
        self.burnPreset = burnPreset
        self.asrEngine = asrEngine
        self.autoSkipTranslationForChinese = autoSkipTranslationForChinese
        self.enableChineseTypoProofread = enableChineseTypoProofread
        self.sourceVideoAction = sourceVideoAction
        self.autoCleanTempCache = autoCleanTempCache
        self.includeASSFile = includeASSFile
    }

    public var willBurnVideo: Bool {
        deliveryMode.includesVideoBurn && flowMode != .transcribeAndTranslateOnly
    }

    public var willExportFiles: Bool {
        deliveryMode != .studioOnly && flowMode != .transcribeAndTranslateOnly
    }

    public var effectiveTargetLanguageCode: String {
        if targetLanguage == .custom {
            let trimmed = customTargetLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? TranslationTargetLanguage.en.rawValue : trimmed
        }
        return targetLanguage.rawValue
    }

    public var effectiveTargetLanguageDisplayName: String {
        if targetLanguage == .custom {
            let trimmed = customTargetLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "自定义语言" : trimmed
        }
        return targetLanguage.displayName
    }

    /// Resolves the exact style preset for a video based on its pixel dimensions when `autoByAspectRatio` is active,
    /// and applies the batch's chosen `punctuationStyle` and `swapTrackOrder`.
    public func resolvedStylePreset(
        forWidth width: Int,
        height: Int,
        availablePresets: [SubtitleStylePreset]
    ) -> SubtitleStylePreset {
        let orientation = VideoOrientationClass.classify(width: width, height: height)
        let targetId: String
        switch styleRoutingMode {
        case .autoByAspectRatio:
            targetId = orientation.usesPortraitPreset ? portraitStylePresetId : landscapeStylePresetId
        case .singleUnified:
            targetId = stylePresetId
        }
        let fallback: SubtitleStylePreset = orientation.usesPortraitPreset ? .verticalShortsPreset : .warmAmberDefault
        var resolved = availablePresets.first(where: { $0.id == targetId })
            ?? SubtitleStylePreset.builtInPresets.first(where: { $0.id == targetId })
            ?? fallback
        resolved.punctuationStyle = punctuationStyle
        resolved.swapTrackOrder = swapTrackOrder
        return resolved
    }

    public func activeASRModelLabel(settings: AppSettings) -> String {
        switch asrEngine {
        case .geminiAPI:
            let m = settings.geminiASRModel.isEmpty ? "gemini-3.8-flash" : settings.geminiASRModel
            return "Gemini API · \(m)"
        case .openAIWhisper:
            let m = settings.openAIASRModel.isEmpty ? "whisper-1" : settings.openAIASRModel
            return "OpenAI API · \(m)"
        case .localWhisper:
            return "本机 Whisper Metal"
        case .localAppleSpeech:
            return "Apple 离线语音"
        }
    }

    public func activeTranslationModelLabel(settings: AppSettings) -> String {
        let prov = settings.defaultProvider
        let name = prov == .openAI ? "OpenAI" : "Gemini"
        let model = prov == .openAI ? settings.defaultOpenAIModel : settings.defaultGeminiModel
        return "\(name) · \(model)"
    }

    public func activeEditorialModelLabel(settings: AppSettings) -> String {
        let prov = settings.editorialProvider
        let name = prov == .openAI ? "OpenAI" : "Gemini"
        let model = prov == .openAI ? settings.editorialOpenAIModel : settings.editorialGeminiModel
        return "\(name) · \(model)"
    }
}

public struct BatchCostLineItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let stepNumber: String
    public let title: String
    public let roleDescription: String
    public let engineAndModel: String
    public let isPaid: Bool
    public let isSkipped: Bool
    public let estimatedCostUSD: Double
    public let detailNote: String

    public init(
        id: String,
        stepNumber: String,
        title: String,
        roleDescription: String,
        engineAndModel: String,
        isPaid: Bool,
        isSkipped: Bool = false,
        estimatedCostUSD: Double,
        detailNote: String = ""
    ) {
        self.id = id
        self.stepNumber = stepNumber
        self.title = title
        self.roleDescription = roleDescription
        self.engineAndModel = engineAndModel
        self.isPaid = isPaid
        self.isSkipped = isSkipped
        self.estimatedCostUSD = estimatedCostUSD
        self.detailNote = detailNote
    }
}

public enum BatchItemPhase: Equatable, Hashable, Sendable {
    case queued
    case transcribing
    case translating
    case waitingForBurn
    case burning
    case exporting
    case completed
    case failed(String)
    case skipped(String)

    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .skipped: return true
        default: return false
        }
    }

    public var isRunning: Bool {
        switch self {
        case .transcribing, .translating, .waitingForBurn, .burning, .exporting: return true
        default: return false
        }
    }

    public var stageStepIndex: Int {
        switch self {
        case .queued: return 0
        case .transcribing: return 1
        case .translating: return 2
        case .waitingForBurn, .burning, .exporting: return 3
        case .completed: return 4
        case .failed, .skipped: return -1
        }
    }

    public var compactStepLabel: String {
        switch self {
        case .queued: return "排队中"
        case .transcribing: return "语音转写"
        case .translating: return "翻译审校"
        case .waitingForBurn: return "排队烧录"
        case .burning: return "硬件烧录"
        case .exporting: return "导出字幕"
        case .completed: return "已完成"
        case .failed: return "处理失败"
        case .skipped: return "已跳过"
        }
    }

    public var label: String {
        switch self {
        case .queued: return "待排队"
        case .transcribing: return "语音转写中"
        case .translating: return "译审中"
        case .waitingForBurn: return "等硬件烧录"
        case .burning: return "硬件烧录中"
        case .exporting: return "导出字幕中"
        case .completed: return "已完成"
        case .failed: return "失败（可重试）"
        case .skipped: return "已跳过"
        }
    }
}

public struct BatchQueueItem: Identifiable, Hashable, Sendable {
    public let id: UUID
    public var projectId: UUID
    public var title: String
    public var videoPath: String?
    public var width: Int
    public var height: Int
    public var fps: Double
    public var durationSeconds: Double
    public var isIncluded: Bool
    public var detectedChinese: Bool
    public var hasCustomStyleOverride: Bool
    public var customStyleOverride: SubtitleStylePreset?
    public var phase: BatchItemPhase
    public var progress: Double
    public var statusDetail: String
    public var actualCostUSD: Double
    public var outputPaths: [String]

    public init(
        id: UUID = UUID(),
        projectId: UUID,
        title: String,
        videoPath: String?,
        width: Int = 1920,
        height: Int = 1080,
        fps: Double = 24.0,
        durationSeconds: Double = 0,
        isIncluded: Bool = true,
        detectedChinese: Bool = false,
        hasCustomStyleOverride: Bool = false,
        customStyleOverride: SubtitleStylePreset? = nil,
        phase: BatchItemPhase = .queued,
        progress: Double = 0,
        statusDetail: String = "待排队",
        actualCostUSD: Double = 0,
        outputPaths: [String] = []
    ) {
        self.id = id
        self.projectId = projectId
        self.title = title
        self.videoPath = videoPath
        self.width = width
        self.height = height
        self.fps = fps
        self.durationSeconds = durationSeconds
        self.isIncluded = isIncluded
        self.detectedChinese = detectedChinese
        self.hasCustomStyleOverride = hasCustomStyleOverride
        self.customStyleOverride = customStyleOverride
        self.phase = phase
        self.progress = progress
        self.statusDetail = statusDetail
        self.actualCostUSD = actualCostUSD
        self.outputPaths = outputPaths
    }

    public var isVertical: Bool { height > width }
    public var orientationClass: VideoOrientationClass {
        VideoOrientationClass.classify(width: width, height: height)
    }

    /// Always prefers highlighting the delivered video file (.mp4/.mov/...) in Finder over subtitle sidecars (.srt/.ass/.vtt).
    public var preferredRevealPath: String? {
        let videoExts: Set<String> = ["mp4", "mov", "m4v", "mkv", "webm"]
        if let existingVideo = outputPaths.first(where: { path in
            videoExts.contains(URL(fileURLWithPath: path).pathExtension.lowercased())
                && FileManager.default.fileExists(atPath: path)
        }) {
            return existingVideo
        }
        if let anyVideo = outputPaths.first(where: { path in
            videoExts.contains(URL(fileURLWithPath: path).pathExtension.lowercased())
        }) {
            return anyVideo
        }
        if let existingOutput = outputPaths.first(where: { FileManager.default.fileExists(atPath: $0) }) {
            return existingOutput
        }
        return outputPaths.first ?? videoPath
    }
}

public struct BatchCostSummary: Equatable, Sendable {
    public let itemCount: Int
    public let totalDurationSeconds: Double
    public let estimatedASRCostUSD: Double
    public let estimatedTranslationCostUSD: Double
    public let estimatedProofreadCostUSD: Double
    public let estimatedTotalSeconds: Double
    public let cloudConcurrency: Int
    public let burnConcurrency: Int
    public let lineItems: [BatchCostLineItem]

    public static func formattedEstimate(_ amount: Double) -> String {
        guard amount > 0 else { return "$0.0000" }
        return amount < 0.0001 ? "<$0.0001" : String(format: "~$%.4f", amount)
    }

    public var totalEstimatedCostUSD: Double {
        estimatedASRCostUSD + estimatedTranslationCostUSD + estimatedProofreadCostUSD
    }

    public var formattedETA: String {
        let secs = max(5, Int(estimatedTotalSeconds.rounded()))
        if secs < 60 { return "约 \(secs) 秒" }
        let mins = max(1, Int((Double(secs) / 60.0).rounded()))
        return "约 \(mins) 分钟"
    }

    /// Only used before ASR has produced a manuscript. The same provisional limit is
    /// displayed on the receipt and bounds the subsequent text stage of this run.
    public static func provisionalTextCost(duration: Double, stage: TaskLifecycleGuards.BatchTextPaidStage,
                                           provider: TranslationProvider, model: String) -> Double {
        guard stage != .none else { return 0 }
        let count = max(4, Int((max(1, duration) / 3.0).rounded()))
        let typo = stage == .chineseTypo
        return ModelPricing.find(provider: provider, modelId: model).costUSD(
            inputTokens: count * (typo ? 35 : 48), cachedInputTokens: 0, outputTokens: count * (typo ? 20 : 28))
    }

    public static func estimate(
        items: [BatchQueueItem],
        recipe: BatchWorkflowRecipe,
        settings: AppSettings,
        cloudConcurrency: Int = 2,
        burnConcurrency: Int = 1,
        confirmedScopes: [UUID: TaskLifecycleGuards.BatchPaidScopeSnapshot] = [:],
        recoveryItemIds: Set<UUID> = []
    ) -> BatchCostSummary {
        let active = items.filter { $0.isIncluded && $0.phase != .completed }
        let totalDur = active.reduce(0.0) { $0 + max(1.0, $1.durationSeconds) }
        var asrCost = 0.0
        var transCost = 0.0
        var proofCost = 0.0
        var cloudWorkSec = 0.0
        var burnWorkSec = 0.0
        var translateItemCount = 0
        var asrItemCount = 0
        var proofreadItemCount = 0
        var burnItemCount = 0

        let transProvider = settings.defaultProvider
        let transModel = transProvider == .openAI ? settings.defaultOpenAIModel : settings.defaultGeminiModel

        let editProvider = settings.editorialProvider
        let editModel = editProvider == .openAI ? settings.editorialOpenAIModel : settings.editorialGeminiModel

        for item in active {
            guard !recoveryItemIds.contains(item.id) else { continue }
            let dur = max(1.0, item.durationSeconds)
            let asrEst = TranscriptionService.estimateCost(durationSeconds: dur, engine: recipe.asrEngine, settings: settings)
            if let scope = confirmedScopes[item.id], scope.hadInitialCues {
                // Existing tracks have a cache-aware text quote and never need another ASR pass.
                let paidCount = scope.confirmedPaidCueFingerprints.count
                switch scope.stage {
                case .direct, .editorial:
                    translateItemCount += 1
                    transCost += scope.confirmedCostCeilingUSD
                case .chineseTypo:
                    proofreadItemCount += 1
                    proofCost += scope.confirmedCostCeilingUSD
                case .none: break
                }
                cloudWorkSec += Double(paidCount) * 0.12
            } else {
                asrItemCount += 1
                asrCost += asrEst.estimatedCostUSD
                cloudWorkSec += max(4.0, dur * (recipe.asrEngine.isCloudAPI ? 0.12 : 0.10))
                let skip = !recipe.targetLanguage.isTranslationEnabled ||
                    (recipe.targetLanguage == .zhHans && recipe.autoSkipTranslationForChinese && item.detectedChinese)
                let estCues = max(4, Int((dur / 3.0).rounded()))
                if skip {
                    if recipe.enableChineseTypoProofread {
                        proofreadItemCount += 1
                        proofCost += provisionalTextCost(duration: dur, stage: .chineseTypo, provider: editProvider, model: editModel)
                        cloudWorkSec += max(2.0, Double(estCues) * 0.08)
                    }
                } else {
                    translateItemCount += 1
                    let edit = recipe.enableEditorialPolish
                    transCost += provisionalTextCost(duration: dur, stage: edit ? .editorial : .direct,
                                                     provider: edit ? editProvider : transProvider, model: edit ? editModel : transModel)
                    cloudWorkSec += max(3.0, Double(estCues) * 0.12)
                }
            }

            if recipe.willBurnVideo && item.videoPath != nil {
                burnItemCount += 1
                let estBurn = SubtitleBurner.estimateBurn(
                    width: item.width,
                    height: item.height,
                    fps: item.fps,
                    durationSeconds: dur,
                    preset: recipe.burnPreset
                )
                burnWorkSec += (estBurn.estimatedSecondsLow + estBurn.estimatedSecondsHigh) / 2.0
            }
        }

        var receipt: [BatchCostLineItem] = []
        let asrIsPaid = asrItemCount > 0 && recipe.asrEngine.isCloudAPI
        receipt.append(BatchCostLineItem(
            id: "asr",
            stepNumber: "①",
            title: "语音转文字（\(recipe.sourceLanguage.label)）",
            roleDescription: "将视频口播人声转为带时间轴原文字幕",
            engineAndModel: recipe.activeASRModelLabel(settings: settings),
            isPaid: asrIsPaid,
            isSkipped: asrItemCount == 0,
            estimatedCostUSD: asrCost,
            detailNote: asrItemCount == 0 ? "无需重新转写" : "\(asrItemCount) 条音频"
        ))

        if translateItemCount > 0 {
            let targetName = recipe.effectiveTargetLanguageDisplayName
            let isCombined = recipe.enableEditorialPolish
            let modeTag = recipe.mergeBilingualSubtitles ? "合并双语" : "仅译文单字幕"
            receipt.append(BatchCostLineItem(
                id: "translate",
                stepNumber: "②",
                title: isCombined ? "边译边审 → \(targetName)（同步修错字）" : "快速直译 → \(targetName)",
                roleDescription: isCombined
                    ? "一次 AI 调用同步修正听写错字并译成单行\(targetName)（\(modeTag)）"
                    : "对照术语词库译成自然单行\(targetName)（\(modeTag)）",
                engineAndModel: isCombined ? recipe.activeEditorialModelLabel(settings: settings) : recipe.activeTranslationModelLabel(settings: settings),
                isPaid: transCost > 0,
                estimatedCostUSD: transCost,
                detailNote: "\(translateItemCount) 条 · \(modeTag)"
            ))
        }

        if proofreadItemCount > 0 {
            receipt.append(BatchCostLineItem(
                id: "proofread",
                stepNumber: translateItemCount > 0 ? "③" : "②",
                title: "AI 错别字轻校",
                roleDescription: "对照标题与词库修正同音错字，不改时间轴",
                engineAndModel: recipe.activeEditorialModelLabel(settings: settings),
                isPaid: proofCost > 0,
                estimatedCostUSD: proofCost,
                detailNote: "\(proofreadItemCount) 条单语"
            ))
        } else if translateItemCount == 0 {
            receipt.append(BatchCostLineItem(
                id: "translate_skipped",
                stepNumber: "②",
                title: "翻译与审校",
                roleDescription: "当前设为不翻译且未勾选错字轻校，本步直接跳过",
                engineAndModel: "已跳过",
                isPaid: false,
                isSkipped: true,
                estimatedCostUSD: 0,
                detailNote: "不调用翻译模型"
            ))
        }

        let deliverNum = (translateItemCount > 0 && proofreadItemCount > 0) ? "④" : "③"
        if recipe.willExportFiles {
            receipt.append(BatchCostLineItem(
                id: "deliver",
                stepNumber: deliverNum,
                title: recipe.willBurnVideo ? "字幕排版与硬件烧录" : "字幕 / 逐字稿导出",
                roleDescription: recipe.willBurnVideo
                    ? "本机 Apple Silicon 硬件渲染硬字幕（\(recipe.burnPreset.title)）"
                    : "导出 \(recipe.deliveryMode.label) 到目标目录",
                engineAndModel: "本机免费运行",
                isPaid: false,
                estimatedCostUSD: 0,
                detailNote: recipe.willBurnVideo ? "\(burnItemCount) 条成片" : "\(active.count) 份文件"
            ))
        }

        let parallelCloud = cloudWorkSec / Double(max(1, min(cloudConcurrency, max(1, active.count))))
        let serialBurn = burnWorkSec / Double(max(1, burnConcurrency))
        return BatchCostSummary(
            itemCount: active.count,
            totalDurationSeconds: totalDur,
            estimatedASRCostUSD: asrCost,
            estimatedTranslationCostUSD: transCost,
            estimatedProofreadCostUSD: proofCost,
            estimatedTotalSeconds: parallelCloud + serialBurn,
            cloudConcurrency: cloudConcurrency,
            burnConcurrency: burnConcurrency,
            lineItems: receipt
        )
    }
}

/// Swift 6 strict-concurrency slot limiter used to enforce 2-way Cloud API concurrency
/// and 1-way serial Apple Silicon VideoToolbox hardware burn cleanly with zero threads blocked.
public actor AsyncConcurrencyLimiter {
    private let limit: Int
    private var running: Int = 0
    private var waiters: [(id: UUID, cont: CheckedContinuation<Void, Error>)] = []

    public init(limit: Int) {
        self.limit = max(1, limit)
    }

    public func withPermit<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await operation()
    }

    public func acquire() async throws {
        try Task.checkCancellation()
        if running < limit {
            running += 1
            return
        }
        let waiterId = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                waiters.append((waiterId, cont))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterId) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let removed = waiters.remove(at: idx)
            removed.cont.resume(throwing: CancellationError())
        }
    }

    public func release() {
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.cont.resume()
            return
        }
        running = max(0, running - 1)
    }
}
