import CryptoKit
import Foundation

// MARK: - Subtitle Domain Models

public struct WordTiming: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var word: String
    public var startMs: Int
    public var endMs: Int
    public var confidence: Double

    public init(id: UUID = UUID(), word: String, startMs: Int, endMs: Int, confidence: Double = 1.0) {
        self.id = id
        self.word = word
        self.startMs = max(0, startMs)
        self.endMs = max(self.startMs, endMs)
        self.confidence = confidence
    }
}

public enum CueFlag: String, Codable, Hashable, Sendable, CaseIterable {
    case widthOverflow = "width_overflow"
    case zhTooLong = "zh_too_long"
    case srcTooLong = "src_too_long"
    case overlap = "overlap"
    case tooShort = "too_short"
    case highCPS = "high_cps"
    case glossaryAffected = "glossary_affected"
    case needsReview = "needs_review"
    case suspectedHallucination = "suspected_hallucination"

    public var label: String {
        switch self {
        case .widthOverflow: return "真实越界"
        case .zhTooLong: return "中文字数偏长"
        case .srcTooLong: return "原文字数偏长"
        case .overlap: return "时间重叠"
        case .tooShort: return "时长过短"
        case .highCPS: return "语速偏快"
        case .glossaryAffected: return "术语变更待重译"
        case .needsReview: return "待复审"
        case .suspectedHallucination: return "疑似幻觉"
        }
    }
}

public enum CueReviewState: String, Codable, Hashable, Sendable, CaseIterable {
    case untranslated = "untranslated"
    case draftTranslated = "draft_translated"
    case needsPolishReview = "needs_polish_review"
    case aiPolished = "ai_polished"
    case humanConfirmed = "human_confirmed"

    public var label: String {
        switch self {
        case .untranslated: return "新增未译"
        case .draftTranslated: return "初译待审"
        case .needsPolishReview: return "已改待复审"
        case .aiPolished: return "已审校"
        case .humanConfirmed: return "人工已确认"
        }
    }
}

public struct CueMergeOrigin: Codable, Hashable, Sendable {
    public var mergedCount: Int
    public var leftStartMs: Int
    public var rightEndMs: Int
    public var leftOriginalTarget: String
    public var rightOriginalTarget: String
    public var leftWasPolished: Bool
    public var rightWasPolished: Bool

    public init(
        mergedCount: Int = 2,
        leftStartMs: Int,
        rightEndMs: Int,
        leftOriginalTarget: String,
        rightOriginalTarget: String,
        leftWasPolished: Bool,
        rightWasPolished: Bool
    ) {
        self.mergedCount = max(2, mergedCount)
        self.leftStartMs = leftStartMs
        self.rightEndMs = rightEndMs
        self.leftOriginalTarget = leftOriginalTarget
        self.rightOriginalTarget = rightOriginalTarget
        self.leftWasPolished = leftWasPolished
        self.rightWasPolished = rightWasPolished
    }
}

public struct SubtitleCue: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var index: Int
    public var startMs: Int
    public var endMs: Int
    public var sourceText: String
    public var targetText: String
    public var words: [WordTiming]
    public var altTranslations: [String: String]
    public var flags: Set<CueFlag>
    public var lastEngineUsed: String?
    public var chunkHash: String?
    /// Identifies a committed correction while the same batch item is awaiting resumption.
    public var batchProofreadStamp: String?
    public var isLocked: Bool
    public var polishNote: String?
    public var prePolishTargetText: String?
    public var prePolishSourceText: String?
    public var reviewStateOverride: CueReviewState?
    public var mergeOrigin: CueMergeOrigin?
    public var verticalOffsetAt1080p: Double?
    public var originCueIds: [UUID]?
    /// Stable source-time keys of the inputs of a split/merge. Persist them with the
    /// cue so that importing the same SRT (new UUIDs) cannot erase receipt ancestry.
    var originContentSpans: [String]?
    public var splitPartIndex: Int?
    public var splitPartOffsetsAt1080p: [Int: Double]?

    public init(
        id: UUID = UUID(),
        index: Int,
        startMs: Int,
        endMs: Int,
        sourceText: String,
        targetText: String = "",
        words: [WordTiming] = [],
        altTranslations: [String: String] = [:],
        flags: Set<CueFlag> = [],
        lastEngineUsed: String? = nil,
        chunkHash: String? = nil,
        isLocked: Bool = false,
        polishNote: String? = nil,
        prePolishTargetText: String? = nil,
        prePolishSourceText: String? = nil,
        reviewStateOverride: CueReviewState? = nil,
        mergeOrigin: CueMergeOrigin? = nil,
        verticalOffsetAt1080p: Double? = nil,
        originCueIds: [UUID]? = nil,
        originContentSpans: [String]? = nil,
        splitPartIndex: Int? = nil,
        splitPartOffsetsAt1080p: [Int: Double]? = nil
    ) {
        self.id = id
        self.index = index
        self.startMs = max(0, startMs)
        self.endMs = max(self.startMs + 40, endMs)
        self.sourceText = sourceText
        self.targetText = targetText
        self.words = words
        self.altTranslations = altTranslations
        self.flags = flags
        self.lastEngineUsed = lastEngineUsed
        self.chunkHash = chunkHash
        self.isLocked = isLocked
        self.polishNote = polishNote
        self.prePolishTargetText = prePolishTargetText
        self.prePolishSourceText = prePolishSourceText
        self.reviewStateOverride = reviewStateOverride
        self.mergeOrigin = mergeOrigin
        self.verticalOffsetAt1080p = verticalOffsetAt1080p
        self.originCueIds = originCueIds
        self.originContentSpans = originContentSpans
        self.splitPartIndex = splitPartIndex
        self.splitPartOffsetsAt1080p = splitPartOffsetsAt1080p
    }

    enum CodingKeys: String, CodingKey {
        case id, index, startMs, endMs, sourceText, targetText, words, altTranslations, flags
        case lastEngineUsed, chunkHash, batchProofreadStamp, isLocked
        case polishNote, prePolishTargetText, prePolishSourceText
        case reviewStateOverride, mergeOrigin, verticalOffsetAt1080p
        case originCueIds, originContentSpans, splitPartIndex, splitPartOffsetsAt1080p
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        index = (try? c.decode(Int.self, forKey: .index)) ?? 1
        let s = max(0, (try? c.decode(Int.self, forKey: .startMs)) ?? 0)
        startMs = s
        endMs = max(s + 40, (try? c.decode(Int.self, forKey: .endMs)) ?? (s + 1000))
        sourceText = (try? c.decode(String.self, forKey: .sourceText)) ?? ""
        targetText = (try? c.decode(String.self, forKey: .targetText)) ?? ""
        words = (try? c.decodeIfPresent([WordTiming].self, forKey: .words)) ?? []
        altTranslations = (try? c.decodeIfPresent([String: String].self, forKey: .altTranslations)) ?? [:]
        flags = (try? c.decodeIfPresent(Set<CueFlag>.self, forKey: .flags)) ?? []
        lastEngineUsed = try? c.decodeIfPresent(String.self, forKey: .lastEngineUsed)
        chunkHash = try? c.decodeIfPresent(String.self, forKey: .chunkHash)
        batchProofreadStamp = try? c.decodeIfPresent(String.self, forKey: .batchProofreadStamp)
        isLocked = (try? c.decodeIfPresent(Bool.self, forKey: .isLocked)) ?? false
        polishNote = try? c.decodeIfPresent(String.self, forKey: .polishNote)
        prePolishTargetText = try? c.decodeIfPresent(String.self, forKey: .prePolishTargetText)
        prePolishSourceText = try? c.decodeIfPresent(String.self, forKey: .prePolishSourceText)
        reviewStateOverride = try? c.decodeIfPresent(CueReviewState.self, forKey: .reviewStateOverride)
        mergeOrigin = try? c.decodeIfPresent(CueMergeOrigin.self, forKey: .mergeOrigin)
        verticalOffsetAt1080p = try? c.decodeIfPresent(Double.self, forKey: .verticalOffsetAt1080p)
        originCueIds = try? c.decodeIfPresent([UUID].self, forKey: .originCueIds)
        originContentSpans = try c.decodeIfPresent([String].self, forKey: .originContentSpans)
        splitPartIndex = try? c.decodeIfPresent(Int.self, forKey: .splitPartIndex)
        splitPartOffsetsAt1080p = try? c.decodeIfPresent([Int: Double].self, forKey: .splitPartOffsetsAt1080p)
    }

    /// All cue IDs linked to this cue (its own ID plus any pre-split/pre-merge ancestor IDs) for pending-receipt lineage protection.
    public var lineageCueIds: [UUID] {
        guard let originCueIds, !originCueIds.isEmpty else { return [id] }
        var seen: Set<UUID> = [id]
        var out: [UUID] = [id]
        for pid in originCueIds where seen.insert(pid).inserted {
            out.append(pid)
        }
        return out
    }

    /// Combines the full lineage IDs of multiple cues (deduplicated, preserving order) across merge/split/undo operations (`F27` / `F33`).
    public static func combinedLineageIds(_ cues: [SubtitleCue]) -> [UUID] {
        var seen: Set<UUID> = []
        var out: [UUID] = []
        for cue in cues {
            for pid in cue.lineageCueIds where seen.insert(pid).inserted {
                out.append(pid)
            }
        }
        return out
    }

    /// Stable `(startMs, endMs, normalizedSourceText)` fingerprint used for same-project pending-receipt continuity
    /// when a byte-identical SRT is re-imported with freshly generated cue UUIDs (`F28` / `F32`), while never colliding
    /// with identical text spoken at a different timestamp.
    public var contentSpanKey: String {
        let normalized = sourceText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        let digest = SHA256.hash(data: Data(normalized.utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
        return "\(startMs)-\(endMs)-\(digest)"
    }

    /// Check both directions: a child must see a hold on its parent, and the
    /// original file imported later must see holds opened on derived rows.
    public var receiptSpanKeys: [String] {
        let current = contentSpanKey
        guard let originContentSpans, !originContentSpans.isEmpty else { return [current] }
        return [current] + originContentSpans.filter { $0 != current }
    }

    /// Shared parent-edit invalidation rule (`F36`): clears per-split-child vertical offsets whenever
    /// parent text or timing changed, so inline editor and inspector behave identically.
    public mutating func clearSplitOffsetsIfChanged(from previous: SubtitleCue) {
        if targetText != previous.targetText
            || sourceText != previous.sourceText
            || startMs != previous.startMs
            || endMs != previous.endMs {
            splitPartOffsetsAt1080p = nil
        }
    }

    public var effectiveReviewState: CueReviewState {
        if targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .untranslated
        }
        if let override = reviewStateOverride {
            return override == .untranslated ? .draftTranslated : override
        }
        if let note = polishNote, !note.isEmpty {
            return .aiPolished
        }
        return .draftTranslated
    }

    /// True ONLY when this cue currently holds a valid AI editorial polish state (never true for human-finalized, untranslated, or dirty merged cues).
    public var isPolished: Bool {
        effectiveReviewState == .aiPolished
    }

    /// True when this cue has been locked or finalized by human review and must never be automatically cleared, overwritten, or re-billed.
    public var isProtectedFromAutomatedOverwrite: Bool {
        isLocked || reviewStateOverride == .humanConfirmed || effectiveReviewState == .humanConfirmed
    }

    public var hasSourceText: Bool { sourceText.contains { !$0.isWhitespace } }

    /// True when local delta re-polish should include this cue (newly untranslated OR merged/modified awaiting review).
    public var needsTargetedAIReview: Bool {
        guard hasSourceText, !isProtectedFromAutomatedOverwrite else { return false }
        let state = effectiveReviewState
        return state == .untranslated || state == .needsPolishReview
    }

    public var durationMs: Int { max(0, endMs - startMs) }
    public var durationSeconds: Double { Double(durationMs) / 1000.0 }
    public var startSeconds: Double { Double(startMs) / 1000.0 }
    public var endSeconds: Double { Double(endMs) / 1000.0 }

    public var isBilingualReady: Bool {
        !sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

// MARK: - Style & Presets (Default: Warm Yellow Semibold Chinese Top, White Original Bottom, No Black Box)

public struct TrackStyle: Codable, Hashable, Sendable {
    public var fontName: String
    public var fontWeight: Int // 400 regular, 500 medium, 600 semibold, 700 bold
    public var fontSizeAt1080p: Double
    public var colorHex: String // #RRGGBB
    public var outlineWidth: Double
    public var outlineColorHex: String
    public var shadowDepth: Double
    public var letterSpacing: Double
    public var enabled: Bool

    public init(
        fontName: String,
        fontWeight: Int,
        fontSizeAt1080p: Double,
        colorHex: String,
        outlineWidth: Double = 1.8,
        outlineColorHex: String = "#161412",
        shadowDepth: Double = 2.5,
        letterSpacing: Double = 0.4,
        enabled: Bool = true
    ) {
        self.fontName = fontName
        self.fontWeight = fontWeight
        self.fontSizeAt1080p = fontSizeAt1080p
        self.colorHex = colorHex
        self.outlineWidth = outlineWidth
        self.outlineColorHex = outlineColorHex
        self.shadowDepth = shadowDepth
        self.letterSpacing = letterSpacing
        self.enabled = enabled
    }
}

public enum SubtitleHorizontalAlignment: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    case leading, center, trailing

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .leading: return "左对齐"
        case .center: return "居中"
        case .trailing: return "右对齐"
        }
    }
}

public enum SubtitlePunctuationStyle: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    case keepAll = "keep_all"
    case minimalClean = "minimal_clean"
    case stripAll = "strip_all"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .keepAll: return "保留原标点"
        case .minimalClean: return "去句号逗号（留？！）"
        case .stripAll: return "彻底去标点"
        }
    }

    public var shortLabel: String {
        switch self {
        case .keepAll: return "保留"
        case .minimalClean: return "去句逗号"
        case .stripAll: return "全去除"
        }
    }
}

public enum TranslationTargetLanguage: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    case none = "none"
    case zhHans = "zh-Hans"
    case en = "en"
    case zhHant = "zh-Hant"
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
    case custom = "custom"

    public var id: String { rawValue }

    /// Clean prefix-free display name for both Batch and Studio pickers.
    public var displayName: String {
        switch self {
        case .none: return "不翻译"
        case .zhHans: return "简体中文"
        case .en: return "英文"
        case .zhHant: return "繁体中文"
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
        case .custom: return "自定义语言…"
        }
    }

    public var batchLabel: String { displayName }
    public var studioLabel: String { displayName }

    public var promptLanguageName: String {
        switch self {
        case .none: return "原语"
        case .zhHans: return "简体中文"
        case .en: return "英文（English）"
        case .zhHant: return "繁体中文"
        case .ja: return "日语（日本語）"
        case .ko: return "韩语（한국어）"
        case .fr: return "法语（Français）"
        case .de: return "德语（Deutsch）"
        case .es: return "西班牙语（Español）"
        case .pt: return "葡萄牙语（Português）"
        case .it: return "意大利语（Italiano）"
        case .ru: return "俄语（Русский）"
        case .th: return "泰语（ไทย）"
        case .vi: return "越南语（Tiếng Việt）"
        case .indonesian: return "印尼语（Bahasa Indonesia）"
        case .ar: return "阿拉伯语（العربية）"
        case .custom: return "指定目标语言"
        }
    }

    public var isTranslationEnabled: Bool { self != .none }
    public var isCJKCompactLimit: Bool { self == .zhHans || self == .zhHant || self == .ja || self == .ko }

    public static var translationTargets: [TranslationTargetLanguage] {
        allCases.filter { $0 != .none }
    }

    public static func from(code: String) -> TranslationTargetLanguage {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let low = trimmed.lowercased()
        if low.isEmpty || low == "zh-hans" || low == "zh-cn" || low == "zh" { return .zhHans }
        if low == "none" { return .none }
        if low == "en" || low.hasPrefix("en-") || low.hasPrefix("en_") { return .en }
        if low == "zh-hant" || low == "zh-tw" || low == "zh-hk" { return .zhHant }
        if low == "ja" || low.hasPrefix("ja-") { return .ja }
        if low == "ko" || low.hasPrefix("ko-") { return .ko }
        if low == "fr" || low.hasPrefix("fr-") { return .fr }
        if low == "de" || low.hasPrefix("de-") { return .de }
        if low == "es" || low.hasPrefix("es-") { return .es }
        if low == "pt" || low.hasPrefix("pt-") { return .pt }
        if low == "it" || low.hasPrefix("it-") { return .it }
        if low == "ru" || low.hasPrefix("ru-") { return .ru }
        if low == "th" || low.hasPrefix("th-") { return .th }
        if low == "vi" || low.hasPrefix("vi-") { return .vi }
        if low == "id" || low.hasPrefix("id-") { return .indonesian }
        if low == "ar" || low.hasPrefix("ar-") { return .ar }
        return .custom
    }

    /// Resolves any built-in code OR free-form custom language name (e.g. "粤语", "荷兰语", "Hindi") into a prompt-ready language label.
    public static func promptName(forCode code: String) -> String {
        let parsed = from(code: code)
        if parsed == .custom {
            let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "英文（English）" : trimmed
        }
        return parsed.promptLanguageName
    }

    public static func isCJKCompact(forCode code: String) -> Bool {
        let parsed = from(code: code)
        if parsed != .custom { return parsed.isCJKCompactLimit }
        let low = code.lowercased()
        return low.contains("中") || low.contains("粤") || low.contains("日") || low.contains("韩") || low.contains("cantonese")
    }
}

public struct SubtitleStylePreset: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var isBuiltIn: Bool
    public var chineseTop: TrackStyle
    public var originalBottom: TrackStyle
    public var hasBackgroundBox: Bool // Default false (无黑底)
    public var backgroundOpacity: Double
    public var lineSpacing: Double
    public var bottomMarginAt1080p: Double
    public var sideMarginRatio: Double
    public var maxChineseCharsPerLine: Int
    public var maxSourceCharsPerLine: Int
    public var isVerticalSafeZone: Bool
    public var horizontalAlignment: SubtitleHorizontalAlignment = .center
    public var horizontalOffsetAt1080p: Double = 0 {
        didSet { horizontalOffsetAt1080p = Self.clampOffset(horizontalOffsetAt1080p) }
    }
    public var punctuationStyle: SubtitlePunctuationStyle = .keepAll
    public var swapTrackOrder: Bool = false

    private static func clampOffset(_ value: Double) -> Double {
        value.isFinite ? min(300, max(-300, value)) : 0
    }

    /// Compares all rendered typography, color, margin and alignment properties while ignoring preset metadata (`id`, `name`, `isBuiltIn`).
    public func hasSameVisualStyle(as other: SubtitleStylePreset) -> Bool {
        chineseTop == other.chineseTop
            && originalBottom == other.originalBottom
            && hasBackgroundBox == other.hasBackgroundBox
            && abs(backgroundOpacity - other.backgroundOpacity) < 0.001
            && abs(lineSpacing - other.lineSpacing) < 0.001
            && abs(bottomMarginAt1080p - other.bottomMarginAt1080p) < 0.001
            && abs(sideMarginRatio - other.sideMarginRatio) < 0.0001
            && maxChineseCharsPerLine == other.maxChineseCharsPerLine
            && maxSourceCharsPerLine == other.maxSourceCharsPerLine
            && isVerticalSafeZone == other.isVerticalSafeZone
            && horizontalAlignment == other.horizontalAlignment
            && abs(horizontalOffsetAt1080p - other.horizontalOffsetAt1080p) < 0.001
            && punctuationStyle == other.punctuationStyle
            && swapTrackOrder == other.swapTrackOrder
    }

    /// Merges saved SQLite overrides onto built-in presets (preserving order and `isBuiltIn = true`)
    /// and appends any user-created custom presets.
    public static func mergingStoredOverrides(_ stored: [SubtitleStylePreset]) -> [SubtitleStylePreset] {
        let overridesById = Dictionary(uniqueKeysWithValues: stored.map { ($0.id, $0) })
        let builtInIds = Set(builtInPresets.map(\.id))
        let mergedBuiltIns = builtInPresets.map { factory -> SubtitleStylePreset in
            if var customized = overridesById[factory.id] {
                customized.id = factory.id
                customized.name = factory.name
                customized.isBuiltIn = true
                return customized
            }
            return factory
        }
        let customs = stored.filter { !builtInIds.contains($0.id) }
        return mergedBuiltIns + customs
    }

    public init(
        id: String = UUID().uuidString,
        name: String,
        isBuiltIn: Bool = false,
        chineseTop: TrackStyle,
        originalBottom: TrackStyle,
        hasBackgroundBox: Bool = false,
        backgroundOpacity: Double = 0.0,
        lineSpacing: Double = 8.0,
        bottomMarginAt1080p: Double = 46.0,
        sideMarginRatio: Double = 0.06,
        maxChineseCharsPerLine: Int = 20,
        maxSourceCharsPerLine: Int = 46,
        isVerticalSafeZone: Bool = false,
        horizontalAlignment: SubtitleHorizontalAlignment = .center,
        horizontalOffsetAt1080p: Double = 0,
        punctuationStyle: SubtitlePunctuationStyle = .keepAll,
        swapTrackOrder: Bool = false
    ) {
        self.id = id
        self.name = name
        self.isBuiltIn = isBuiltIn
        self.chineseTop = chineseTop
        self.originalBottom = originalBottom
        self.hasBackgroundBox = hasBackgroundBox
        self.backgroundOpacity = backgroundOpacity
        self.lineSpacing = lineSpacing
        self.bottomMarginAt1080p = bottomMarginAt1080p
        self.sideMarginRatio = sideMarginRatio
        self.maxChineseCharsPerLine = maxChineseCharsPerLine
        self.maxSourceCharsPerLine = maxSourceCharsPerLine
        self.isVerticalSafeZone = isVerticalSafeZone
        self.horizontalAlignment = horizontalAlignment
        self.horizontalOffsetAt1080p = Self.clampOffset(horizontalOffsetAt1080p)
        self.punctuationStyle = punctuationStyle
        self.swapTrackOrder = swapTrackOrder
    }

    /// Old projects and saved styles predate horizontal & punctuation fields.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            name: try c.decode(String.self, forKey: .name),
            isBuiltIn: try c.decode(Bool.self, forKey: .isBuiltIn),
            chineseTop: try c.decode(TrackStyle.self, forKey: .chineseTop),
            originalBottom: try c.decode(TrackStyle.self, forKey: .originalBottom),
            hasBackgroundBox: try c.decode(Bool.self, forKey: .hasBackgroundBox),
            backgroundOpacity: try c.decode(Double.self, forKey: .backgroundOpacity),
            lineSpacing: try c.decode(Double.self, forKey: .lineSpacing),
            bottomMarginAt1080p: try c.decode(Double.self, forKey: .bottomMarginAt1080p),
            sideMarginRatio: try c.decode(Double.self, forKey: .sideMarginRatio),
            maxChineseCharsPerLine: try c.decode(Int.self, forKey: .maxChineseCharsPerLine),
            maxSourceCharsPerLine: try c.decode(Int.self, forKey: .maxSourceCharsPerLine),
            isVerticalSafeZone: try c.decode(Bool.self, forKey: .isVerticalSafeZone),
            horizontalAlignment: try c.decodeIfPresent(SubtitleHorizontalAlignment.self, forKey: .horizontalAlignment) ?? .center,
            horizontalOffsetAt1080p: try c.decodeIfPresent(Double.self, forKey: .horizontalOffsetAt1080p) ?? 0,
            punctuationStyle: try c.decodeIfPresent(SubtitlePunctuationStyle.self, forKey: .punctuationStyle) ?? .keepAll,
            swapTrackOrder: try c.decodeIfPresent(Bool.self, forKey: .swapTrackOrder) ?? false
        )
    }

    public static let warmAmberDefault = SubtitleStylePreset(
        id: "preset_yt_warm_amber_16x9",
        name: "YouTube 16:9 暖黄标准（默认）",
        isBuiltIn: true,
        chineseTop: TrackStyle(
            fontName: "PingFangSC-Semibold",
            fontWeight: 600,
            fontSizeAt1080p: 54,
            colorHex: "#F6C95E",
            outlineWidth: 1.8,
            outlineColorHex: "#161412",
            shadowDepth: 2.5,
            letterSpacing: 0.5,
            enabled: true
        ),
        originalBottom: TrackStyle(
            fontName: "SFProText-Medium",
            fontWeight: 500,
            fontSizeAt1080p: 36,
            colorHex: "#F4F2EC",
            outlineWidth: 1.6,
            outlineColorHex: "#161412",
            shadowDepth: 2.2,
            letterSpacing: 0.2,
            enabled: true
        ),
        hasBackgroundBox: false,
        backgroundOpacity: 0.0,
        lineSpacing: 8,
        bottomMarginAt1080p: 48,
        sideMarginRatio: 0.06,
        maxChineseCharsPerLine: 20,
        maxSourceCharsPerLine: 46,
        isVerticalSafeZone: false
    )

    public static let verticalShortsPreset = SubtitleStylePreset(
        id: "preset_shorts_warm_amber_9x16",
        name: "Shorts / 小红书 9:16 高位安全区",
        isBuiltIn: true,
        chineseTop: TrackStyle(
            fontName: "PingFangSC-Semibold",
            fontWeight: 600,
            fontSizeAt1080p: 52,
            colorHex: "#F6C95E",
            outlineWidth: 2.0,
            outlineColorHex: "#161412",
            shadowDepth: 2.6,
            letterSpacing: 0.4,
            enabled: true
        ),
        originalBottom: TrackStyle(
            fontName: "SFProText-Medium",
            fontWeight: 500,
            fontSizeAt1080p: 32,
            colorHex: "#F4F2EC",
            outlineWidth: 1.6,
            outlineColorHex: "#161412",
            shadowDepth: 2.2,
            letterSpacing: 0.2,
            enabled: true
        ),
        hasBackgroundBox: false,
        backgroundOpacity: 0.0,
        lineSpacing: 7,
        bottomMarginAt1080p: 290,
        sideMarginRatio: 0.10,
        maxChineseCharsPerLine: 14,
        maxSourceCharsPerLine: 32,
        isVerticalSafeZone: true
    )

    public static let monoChinesePreset = SubtitleStylePreset(
        id: "preset_mono_zh_warm",
        name: "纯中文字幕（暖黄半粗单行）",
        isBuiltIn: true,
        chineseTop: TrackStyle(
            fontName: "PingFangSC-Semibold",
            fontWeight: 600,
            fontSizeAt1080p: 56,
            colorHex: "#F6C95E",
            outlineWidth: 1.8,
            outlineColorHex: "#161412",
            shadowDepth: 2.5,
            letterSpacing: 0.6,
            enabled: true
        ),
        originalBottom: TrackStyle(
            fontName: "SFProText-Medium",
            fontWeight: 500,
            fontSizeAt1080p: 34,
            colorHex: "#F4F2EC",
            outlineWidth: 1.5,
            outlineColorHex: "#161412",
            shadowDepth: 2.0,
            letterSpacing: 0.2,
            enabled: false
        ),
        hasBackgroundBox: false,
        backgroundOpacity: 0.0,
        lineSpacing: 6,
        bottomMarginAt1080p: 52,
        sideMarginRatio: 0.06,
        maxChineseCharsPerLine: 20,
        maxSourceCharsPerLine: 46,
        isVerticalSafeZone: false
    )

    public static let cinemaMinimalWhite = SubtitleStylePreset(
        id: "preset_cinema_white",
        name: "影院极简白双语",
        isBuiltIn: true,
        chineseTop: TrackStyle(
            fontName: "PingFangSC-Medium",
            fontWeight: 500,
            fontSizeAt1080p: 50,
            colorHex: "#F4F2EC",
            outlineWidth: 1.6,
            outlineColorHex: "#161412",
            shadowDepth: 2.2,
            letterSpacing: 0.8,
            enabled: true
        ),
        originalBottom: TrackStyle(
            fontName: "SFProText-Regular",
            fontWeight: 400,
            fontSizeAt1080p: 34,
            colorHex: "#D5D0C6",
            outlineWidth: 1.4,
            outlineColorHex: "#161412",
            shadowDepth: 2.0,
            letterSpacing: 0.3,
            enabled: true
        ),
        hasBackgroundBox: false,
        backgroundOpacity: 0.0,
        lineSpacing: 8,
        bottomMarginAt1080p: 48,
        sideMarginRatio: 0.07,
        maxChineseCharsPerLine: 20,
        maxSourceCharsPerLine: 46,
        isVerticalSafeZone: false
    )

    public static let builtInPresets: [SubtitleStylePreset] = [
        .warmAmberDefault,
        .verticalShortsPreset,
        .monoChinesePreset,
        .cinemaMinimalWhite,
    ]
}

// MARK: - Glossary

public enum GlossaryPolicy: String, Codable, Hashable, Sendable, CaseIterable {
    case keepOriginal = "keep_original"
    case forceTranslate = "force_translate"
    case prefer = "prefer"

    public var label: String {
        switch self {
        case .keepOriginal: return "保留原词"
        case .forceTranslate: return "强制统一"
        case .prefer: return "参考词典"
        }
    }
}

public enum GlossaryScope: String, Codable, Hashable, Sendable, CaseIterable {
    case global = "global"
    case project = "project"

    public var label: String {
        switch self {
        case .global: return "全局"
        case .project: return "当前项目"
        }
    }
}

public struct GlossaryPack: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var notes: String
    public var isBuiltIn: Bool
    public var createdAt: Date

    public static let allPacksId = "all"
    public static let noPackId = "none"
    public static let multiPrefix = "multi:"

    /// Decodes a stored glossary selection string (`"all"`, `"none"`, single pack ID, or `"multi:id1,id2"`)
    /// into the exact set of active pack IDs.
    public static func selectedPackIds(from raw: String, allPackIds: [String]) -> Set<String> {
        if raw == noPackId { return [] }
        if raw == allPacksId { return Set(allPackIds) }
        if raw.hasPrefix(multiPrefix) {
            let parts = raw.dropFirst(multiPrefix.count)
                .split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return Set(parts).intersection(Set(allPackIds))
        }
        return allPackIds.contains(raw) ? [raw] : Set(allPackIds)
    }

    /// Encodes a set of selected pack IDs back into a canonical compact string.
    public static func encodeSelection(_ selected: Set<String>, allPackIds: [String]) -> String {
        let valid = selected.intersection(Set(allPackIds))
        if valid.isEmpty { return noPackId }
        if !allPackIds.isEmpty && valid.count == Set(allPackIds).count { return allPacksId }
        if valid.count == 1, let only = valid.first { return only }
        return multiPrefix + valid.sorted().joined(separator: ",")
    }

    /// Toggles a single pack ID inside the current selection (supporting multi-pack combination).
    public static func toggling(_ packId: String, in raw: String, allPackIds: [String]) -> String {
        var current = selectedPackIds(from: raw, allPackIds: allPackIds)
        if current.contains(packId) {
            current.remove(packId)
        } else {
            current.insert(packId)
        }
        return encodeSelection(current, allPackIds: allPackIds)
    }
    public static let defaultPack = GlossaryPack(
        id: "pack_default",
        name: "默认创作词库",
        notes: "AI 视频与影视常用术语",
        isBuiltIn: true,
        createdAt: Date(timeIntervalSince1970: 1_700_000_000)
    )

    public init(
        id: String = "pack_" + UUID().uuidString.prefix(8).lowercased(),
        name: String,
        notes: String = "",
        isBuiltIn: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.notes = notes
        self.isBuiltIn = isBuiltIn
        self.createdAt = createdAt
    }
}

public struct GlossaryEntry: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var packId: String
    public var sourceTerm: String
    public var targetTerm: String
    public var policy: GlossaryPolicy
    public var scope: GlossaryScope
    public var projectId: UUID?
    public var caseSensitive: Bool
    public var notes: String

    public init(
        id: UUID = UUID(),
        packId: String = GlossaryPack.defaultPack.id,
        sourceTerm: String,
        targetTerm: String,
        policy: GlossaryPolicy = .forceTranslate,
        scope: GlossaryScope = .global,
        projectId: UUID? = nil,
        caseSensitive: Bool = false,
        notes: String = ""
    ) {
        self.id = id
        self.packId = packId
        self.sourceTerm = sourceTerm
        self.targetTerm = targetTerm
        self.policy = policy
        self.scope = scope
        self.projectId = projectId
        self.caseSensitive = caseSensitive
        self.notes = notes
    }

    enum CodingKeys: String, CodingKey {
        case id, packId, sourceTerm, targetTerm, policy, scope, projectId, caseSensitive, notes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        packId = (try? c.decodeIfPresent(String.self, forKey: .packId)) ?? GlossaryPack.defaultPack.id
        sourceTerm = try c.decode(String.self, forKey: .sourceTerm)
        targetTerm = (try? c.decodeIfPresent(String.self, forKey: .targetTerm)) ?? sourceTerm
        policy = (try? c.decodeIfPresent(GlossaryPolicy.self, forKey: .policy)) ?? .forceTranslate
        scope = (try? c.decodeIfPresent(GlossaryScope.self, forKey: .scope)) ?? .global
        projectId = try? c.decodeIfPresent(UUID.self, forKey: .projectId)
        caseSensitive = (try? c.decodeIfPresent(Bool.self, forKey: .caseSensitive)) ?? false
        notes = (try? c.decodeIfPresent(String.self, forKey: .notes)) ?? ""
    }

    public static let defaultStarterEntries: [GlossaryEntry] = DefaultGlossaries.publicStarterEntries
}

public struct DiscoveredModel: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var displayName: String
    public var provider: TranslationProvider
    public var supportsTranslation: Bool
    public var supportsAudioTranscription: Bool
    public var isRecommended: Bool
    public var tierNote: String

    public init(
        id: String,
        displayName: String,
        provider: TranslationProvider,
        supportsTranslation: Bool = true,
        supportsAudioTranscription: Bool = false,
        isRecommended: Bool = false,
        tierNote: String = ""
    ) {
        self.id = id
        self.displayName = displayName
        self.provider = provider
        self.supportsTranslation = supportsTranslation
        self.supportsAudioTranscription = supportsAudioTranscription
        self.isRecommended = isRecommended
        self.tierNote = tierNote
    }

    enum CodingKeys: String, CodingKey {
        case id, displayName, provider, supportsTranslation, supportsAudioTranscription, isRecommended, tierNote
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        displayName = try c.decode(String.self, forKey: .displayName)
        provider = try c.decode(TranslationProvider.self, forKey: .provider)
        supportsTranslation = (try? c.decodeIfPresent(Bool.self, forKey: .supportsTranslation)) ?? true
        supportsAudioTranscription = (try? c.decodeIfPresent(Bool.self, forKey: .supportsAudioTranscription)) ?? false
        isRecommended = (try? c.decodeIfPresent(Bool.self, forKey: .isRecommended)) ?? false
        tierNote = (try? c.decodeIfPresent(String.self, forKey: .tierNote)) ?? ""
    }
}

// MARK: - Engines & 2026 Official Reference Pricing

public enum TranslationProvider: String, Codable, Hashable, Sendable, CaseIterable {
    case openAI = "openai"
    case gemini = "gemini"

    public var displayName: String {
        switch self {
        case .openAI: return "OpenAI"
        case .gemini: return "Google Gemini"
        }
    }
}

public struct ModelPricing: Codable, Hashable, Sendable, Identifiable {
    public var id: String { "\(provider.rawValue):\(modelId)" }
    public var provider: TranslationProvider
    public var modelId: String
    public var displayName: String
    public var inputPerMillionUSD: Double
    public var cachedInputPerMillionUSD: Double
    public var outputPerMillionUSD: Double
    public var note: String

    public init(
        provider: TranslationProvider,
        modelId: String,
        displayName: String,
        inputPerMillionUSD: Double,
        cachedInputPerMillionUSD: Double,
        outputPerMillionUSD: Double,
        note: String = ""
    ) {
        self.provider = provider
        self.modelId = modelId
        self.displayName = displayName
        self.inputPerMillionUSD = inputPerMillionUSD
        self.cachedInputPerMillionUSD = cachedInputPerMillionUSD
        self.outputPerMillionUSD = outputPerMillionUSD
        self.note = note
    }

    public func costUSD(inputTokens: Int, cachedInputTokens: Int, outputTokens: Int) -> Double {
        let normalIn = max(0, inputTokens - cachedInputTokens)
        let inCost = Double(normalIn) / 1_000_000.0 * inputPerMillionUSD
        let cacheCost = Double(max(0, cachedInputTokens)) / 1_000_000.0 * cachedInputPerMillionUSD
        let outCost = Double(max(0, outputTokens)) / 1_000_000.0 * outputPerMillionUSD
        return inCost + cacheCost + outCost
    }

    public static let catalog2026: [ModelPricing] = [
        ModelPricing(
            provider: .openAI,
            modelId: "gpt-6.1-terra",
            displayName: "GPT-6.1 Terra（推荐 · 最新主力）",
            inputPerMillionUSD: 0.75,
            cachedInputPerMillionUSD: 0.075,
            outputPerMillionUSD: 4.50,
            note: "最新均衡主力，速度与口语自然度最佳"
        ),
        ModelPricing(
            provider: .openAI,
            modelId: "gpt-6.2-sol",
            displayName: "GPT-6.2 Sol（最新旗舰精译）",
            inputPerMillionUSD: 2.00,
            cachedInputPerMillionUSD: 0.10,
            outputPerMillionUSD: 10.00,
            note: "深度访谈/文学影视精译"
        ),
        ModelPricing(
            provider: .openAI,
            modelId: "gpt-6-luna",
            displayName: "GPT-6 Luna（最新极省快翻）",
            inputPerMillionUSD: 0.10,
            cachedInputPerMillionUSD: 0.01,
            outputPerMillionUSD: 0.50,
            note: "批量长片超省预算"
        ),
        ModelPricing(
            provider: .openAI,
            modelId: "gpt-5.6-terra",
            displayName: "GPT-5.6 Terra（推荐 · 均衡主力）",
            inputPerMillionUSD: 0.75,
            cachedInputPerMillionUSD: 0.075,
            outputPerMillionUSD: 4.50,
            note: "5.6 系列均衡主力，性价比极高"
        ),
        ModelPricing(
            provider: .openAI,
            modelId: "gpt-5.6-sol",
            displayName: "GPT-5.6 Sol（5.6 旗舰精译）",
            inputPerMillionUSD: 2.00,
            cachedInputPerMillionUSD: 0.20,
            outputPerMillionUSD: 10.00,
            note: "复杂语境与影视精译"
        ),
        ModelPricing(
            provider: .openAI,
            modelId: "gpt-5.6-luna",
            displayName: "GPT-5.6 Luna（5.6 极省快翻）",
            inputPerMillionUSD: 0.15,
            cachedInputPerMillionUSD: 0.02,
            outputPerMillionUSD: 0.60,
            note: "超快低价批量初翻"
        ),
        ModelPricing(
            provider: .openAI,
            modelId: "gpt-5.4-mini",
            displayName: "GPT-5.4 mini（经典主力）",
            inputPerMillionUSD: 0.75,
            cachedInputPerMillionUSD: 0.075,
            outputPerMillionUSD: 4.50,
            note: "严格 json_schema，稳定可靠"
        ),
        ModelPricing(
            provider: .openAI,
            modelId: "gpt-5.4",
            displayName: "GPT-5.4（影视精译）",
            inputPerMillionUSD: 2.50,
            cachedInputPerMillionUSD: 0.25,
            outputPerMillionUSD: 15.00,
            note: "深度访谈/文学对白"
        ),
        ModelPricing(
            provider: .gemini,
            modelId: "gemini-4-helium",
            displayName: "Gemini 4 Helium（推荐 · 最新主力）",
            inputPerMillionUSD: 1.50,
            cachedInputPerMillionUSD: 0.15,
            outputPerMillionUSD: 7.50,
            note: "2026-12 最新日常主力，自然度与速度均衡"
        ),
        ModelPricing(
            provider: .gemini,
            modelId: "gemini-3.8-flash",
            displayName: "Gemini 3.8 Flash（极速省钱 · 转写主力）",
            inputPerMillionUSD: 0.75,
            cachedInputPerMillionUSD: 0.075,
            outputPerMillionUSD: 3.75,
            note: "高并发响应快，音频时间轴最稳"
        ),
        ModelPricing(
            provider: .gemini,
            modelId: "gemini-4-neon",
            displayName: "Gemini 4 Neon（最新均衡精译）",
            inputPerMillionUSD: 3.00,
            cachedInputPerMillionUSD: 0.30,
            outputPerMillionUSD: 15.00,
            note: "深度语境理解与影视长台词精译"
        ),
        ModelPricing(
            provider: .gemini,
            modelId: "gemini-4-carbon",
            displayName: "Gemini 4 Carbon（最新旗舰精译）",
            inputPerMillionUSD: 4.00,
            cachedInputPerMillionUSD: 0.40,
            outputPerMillionUSD: 20.00,
            note: "最高理解力旗舰模型"
        ),
        ModelPricing(
            provider: .gemini,
            modelId: "gemini-2.5-flash-lite",
            displayName: "Gemini 2.5 Flash-Lite（旧版极省）",
            inputPerMillionUSD: 0.10,
            cachedInputPerMillionUSD: 0.025,
            outputPerMillionUSD: 0.40,
            note: "旧版批量初稿超省预算"
        ),
    ]

    public static func find(provider: TranslationProvider, modelId: String) -> ModelPricing {
        if let exact = catalog2026.first(where: { $0.provider == provider && $0.modelId == modelId }) {
            return exact
        }
        let lower = modelId.lowercased()
        switch provider {
        case .openAI:
            if lower.contains("luna") || lower.contains("nano") {
                return ModelPricing(provider: .openAI, modelId: modelId, displayName: modelId, inputPerMillionUSD: 0.15, cachedInputPerMillionUSD: 0.02, outputPerMillionUSD: 0.60, note: "自动识别模型（极省估算口径）")
            } else if lower.contains("terra") || lower.contains("mini") {
                return ModelPricing(provider: .openAI, modelId: modelId, displayName: modelId, inputPerMillionUSD: 0.75, cachedInputPerMillionUSD: 0.075, outputPerMillionUSD: 4.50, note: "自动识别模型（主力估算口径）")
            } else if lower.contains("astra") {
                return ModelPricing(provider: .openAI, modelId: modelId, displayName: modelId, inputPerMillionUSD: 8.00, cachedInputPerMillionUSD: 0.40, outputPerMillionUSD: 40.00, note: "自动识别模型（顶级旗舰估算）")
            } else if lower.contains("sol") {
                return ModelPricing(provider: .openAI, modelId: modelId, displayName: modelId, inputPerMillionUSD: 2.00, cachedInputPerMillionUSD: 0.10, outputPerMillionUSD: 10.00, note: "自动识别模型（精译估算口径）")
            } else {
                return ModelPricing(provider: .openAI, modelId: modelId, displayName: modelId, inputPerMillionUSD: 2.50, cachedInputPerMillionUSD: 0.25, outputPerMillionUSD: 15.00, note: "自动识别模型（旗舰估算口径）")
            }
        case .gemini:
            if lower.contains("lite") {
                return ModelPricing(provider: .gemini, modelId: modelId, displayName: modelId, inputPerMillionUSD: 0.10, cachedInputPerMillionUSD: 0.025, outputPerMillionUSD: 0.40, note: "自动识别模型（极省估算口径）")
            } else if lower.contains("helium") || lower.contains("hydrogen") {
                return ModelPricing(provider: .gemini, modelId: modelId, displayName: modelId, inputPerMillionUSD: 1.50, cachedInputPerMillionUSD: 0.15, outputPerMillionUSD: 7.50, note: "自动识别模型（Gemini 4 主力估算）")
            } else if lower.contains("neon") || lower.contains("argon") {
                return ModelPricing(provider: .gemini, modelId: modelId, displayName: modelId, inputPerMillionUSD: 3.00, cachedInputPerMillionUSD: 0.30, outputPerMillionUSD: 15.00, note: "自动识别模型（Gemini 4 精译估算）")
            } else if lower.contains("carbon") {
                return ModelPricing(provider: .gemini, modelId: modelId, displayName: modelId, inputPerMillionUSD: 4.00, cachedInputPerMillionUSD: 0.40, outputPerMillionUSD: 20.00, note: "自动识别模型（Gemini 4 旗舰估算）")
            } else if lower.contains("flash") || lower.contains("transcribe") {
                return ModelPricing(provider: .gemini, modelId: modelId, displayName: modelId, inputPerMillionUSD: 0.75, cachedInputPerMillionUSD: 0.075, outputPerMillionUSD: 3.75, note: "自动识别模型（Flash 估算口径）")
            } else {
                return ModelPricing(provider: .gemini, modelId: modelId, displayName: modelId, inputPerMillionUSD: 2.00, cachedInputPerMillionUSD: 0.20, outputPerMillionUSD: 12.00, note: "自动识别模型（Pro 估算口径）")
            }
        }
    }
}

public enum LocalASREngine: String, Codable, Hashable, Sendable, CaseIterable {
    case whisperCLI = "whisper_cli"
    case appleSpeech = "apple_speech"
    case whisperKitCLI = "whisperkit_cli"

    public var displayName: String {
        switch self {
        case .whisperCLI: return "Whisper Metal (whisper-cli)"
        case .appleSpeech: return "Apple 原生离线语音 (Speech)"
        case .whisperKitCLI: return "WhisperKit (CoreML ANE)"
        }
    }
}

public enum TranscriptionEngine: String, Codable, Hashable, Sendable, CaseIterable {
    case geminiAPI = "gemini_api"
    case openAIWhisper = "openai_whisper"
    case localWhisper = "local_whisper"
    case localAppleSpeech = "local_apple"

    public var displayName: String {
        switch self {
        case .geminiAPI: return "Gemini API 语音转写（推荐 · 懂术语）"
        case .openAIWhisper: return "OpenAI API 语音转写（Whisper / GPT 自动对轴）"
        case .localWhisper: return "本地 Whisper Metal（$0 离线）"
        case .localAppleSpeech: return "本地 Apple Speech（$0 离线兜底）"
        }
    }

    public var shortLabel: String {
        switch self {
        case .geminiAPI: return "Gemini API"
        case .openAIWhisper: return "OpenAI API"
        case .localWhisper: return "本地 Whisper"
        case .localAppleSpeech: return "Apple 离线"
        }
    }

    public var isCloudAPI: Bool {
        self == .geminiAPI || self == .openAIWhisper
    }

    public var requiredProvider: TranslationProvider? {
        switch self {
        case .geminiAPI: return .gemini
        case .openAIWhisper: return .openAI
        case .localWhisper, .localAppleSpeech: return nil
        }
    }

    public var defaultChunkSeconds: Int {
        switch self {
        case .geminiAPI: return 180 // 3-min chunks keep LLM timestamps tight & resumable
        case .openAIWhisper: return 600 // 10-min 48kbps MP3 chunks (~3.6 MB << 25 MB limit)
        case .localWhisper, .localAppleSpeech: return 0
        }
    }

    public var pricingNote: String {
        switch self {
        case .geminiAPI: return "约 $0.005/分钟，2.5 Lite 约 $0.0004/分钟"
        case .openAIWhisper: return "whisper-1 约 $0.006/分钟，片头补转另确认"
        case .localWhisper: return "$0.00 · 本机离线，可用词库"
        case .localAppleSpeech: return "$0.00 · Apple 离线转写"
        }
    }
}

public struct ASRCostEstimate: Codable, Hashable, Sendable {
    public var engine: TranscriptionEngine
    public var modelId: String
    public var durationSeconds: Double
    public var totalChunks: Int
    public var cachedChunks: Int
    public var estimatedCostUSD: Double
    public var savedByCacheUSD: Double

    public init(
        engine: TranscriptionEngine,
        modelId: String,
        durationSeconds: Double,
        totalChunks: Int,
        cachedChunks: Int = 0,
        estimatedCostUSD: Double,
        savedByCacheUSD: Double = 0
    ) {
        self.engine = engine
        self.modelId = modelId
        self.durationSeconds = durationSeconds
        self.totalChunks = totalChunks
        self.cachedChunks = cachedChunks
        self.estimatedCostUSD = estimatedCostUSD
        self.savedByCacheUSD = savedByCacheUSD
    }
}

// MARK: - Pipeline Steps, Smart Skip & Cost Gate

public enum PipelineStage: String, Codable, Hashable, Sendable, CaseIterable {
    case importMedia = "import"
    case transcribe = "transcribe"
    case alignSegment = "align"
    case translate = "translate"
    case exportBurn = "export"

    public var stepNumber: Int {
        switch self {
        case .importMedia: return 1
        case .transcribe: return 2
        case .alignSegment: return 3
        case .translate: return 4
        case .exportBurn: return 5
        }
    }

    public var title: String {
        switch self {
        case .importMedia: return "导入提取"
        case .transcribe: return "语音转写"
        case .alignSegment: return "对齐断句"
        case .translate: return "双语翻译"
        case .exportBurn: return "校对烧录"
        }
    }

    public var compactLabel: String {
        switch self {
        case .importMedia: return "导入"
        case .transcribe: return "转写"
        case .alignSegment: return "对轴"
        case .translate: return "翻译"
        case .exportBurn: return "烧录"
        }
    }
}

public enum StageAction: Codable, Hashable, Sendable {
    case pending
    case running(progress: Double, detail: String)
    case skipped(reason: String)
    case completed(summary: String)
    case failed(message: String, resumeFromChunk: Int?)

    public var isSkipped: Bool {
        if case .skipped = self { return true }
        return false
    }

    public var isCompleted: Bool {
        if case .completed = self { return true }
        return false
    }

    public var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

public struct PipelinePlan: Codable, Hashable, Sendable {
    public var steps: [PipelineStage: StageAction]

    public init(steps: [PipelineStage: StageAction] = [:]) {
        var filled = steps
        for stage in PipelineStage.allCases where filled[stage] == nil {
            filled[stage] = .pending
        }
        self.steps = filled
    }

    public subscript(stage: PipelineStage) -> StageAction {
        get { steps[stage] ?? .pending }
        set { steps[stage] = newValue }
    }
}

public struct MediaProbeResult: Codable, Hashable, Sendable {
    public var inspection: MediaInspection? = nil
    public var sourceKind: String // "youtube" | "local"
    public var title: String
    public var videoPath: String?
    public var sourceURL: String?
    public var width: Int
    public var height: Int
    public var fps: Double
    public var durationSeconds: Double
    public var hasEmbeddedSubtitles: Bool
    public var embeddedSubtitleStreams: [String]
    public var externalSubtitlePath: String?
    public var detectedSubtitleIsBilingual: Bool
    public var youtubeManualSubs: [String]
    public var youtubeAutoSubs: [String]

    public init(
        sourceKind: String,
        title: String,
        videoPath: String? = nil,
        sourceURL: String? = nil,
        width: Int = 1920,
        height: Int = 1080,
        fps: Double = 24.0,
        durationSeconds: Double = 0,
        hasEmbeddedSubtitles: Bool = false,
        embeddedSubtitleStreams: [String] = [],
        externalSubtitlePath: String? = nil,
        detectedSubtitleIsBilingual: Bool = false,
        youtubeManualSubs: [String] = [],
        youtubeAutoSubs: [String] = []
    ) {
        self.sourceKind = sourceKind
        self.title = title
        self.videoPath = videoPath
        self.sourceURL = sourceURL
        self.width = width
        self.height = height
        self.fps = fps
        self.durationSeconds = durationSeconds
        self.hasEmbeddedSubtitles = hasEmbeddedSubtitles
        self.embeddedSubtitleStreams = embeddedSubtitleStreams
        self.externalSubtitlePath = externalSubtitlePath
        self.detectedSubtitleIsBilingual = detectedSubtitleIsBilingual
        self.youtubeManualSubs = youtubeManualSubs
        self.youtubeAutoSubs = youtubeAutoSubs
    }

    public var isVertical: Bool { height > width }
}

public struct CostEstimate: Codable, Hashable, Sendable {
    public var provider: TranslationProvider
    public var modelId: String
    public var totalCues: Int
    public var cachedCues: Int
    public var cuesToTranslate: Int
    public var totalChunks: Int
    public var cachedChunks: Int
    public var estimatedInputTokens: Int
    public var estimatedOutputTokens: Int
    public var estimatedCostUSD: Double
    public var savedByCacheUSD: Double
    public var targetCueIds: [UUID]
    public var approvedProjectId: UUID?
    public var approvedCueRevision: Double?
    public var approvedSourceCueIds: [UUID]?
    public var approvedChunkSize: Int?
    public var quotedPaidCueIds: [UUID]
    public var quotedCachedCueIds: [UUID]
    /// Digest of the exact ordered request inputs, independent of ephemeral preview IDs.
    public var requestFingerprint: String?
    public var storedGlossaryFingerprint: String?

    public init(
        provider: TranslationProvider,
        modelId: String,
        totalCues: Int,
        cachedCues: Int,
        cuesToTranslate: Int,
        totalChunks: Int,
        cachedChunks: Int,
        estimatedInputTokens: Int,
        estimatedOutputTokens: Int,
        estimatedCostUSD: Double,
        savedByCacheUSD: Double,
        targetCueIds: [UUID] = [],
        approvedProjectId: UUID? = nil,
        approvedCueRevision: Double? = nil,
        approvedSourceCueIds: [UUID]? = nil,
        approvedChunkSize: Int? = nil,
        quotedPaidCueIds: [UUID] = [],
        quotedCachedCueIds: [UUID] = [],
        requestFingerprint: String? = nil
    ) {
        self.provider = provider
        self.modelId = modelId
        self.totalCues = totalCues
        self.cachedCues = cachedCues
        self.cuesToTranslate = cuesToTranslate
        self.totalChunks = totalChunks
        self.cachedChunks = cachedChunks
        self.estimatedInputTokens = estimatedInputTokens
        self.estimatedOutputTokens = estimatedOutputTokens
        self.estimatedCostUSD = estimatedCostUSD
        self.savedByCacheUSD = savedByCacheUSD
        self.targetCueIds = targetCueIds
        self.approvedProjectId = approvedProjectId
        self.approvedCueRevision = approvedCueRevision
        self.approvedSourceCueIds = approvedSourceCueIds
        self.approvedChunkSize = approvedChunkSize
        self.quotedPaidCueIds = quotedPaidCueIds
        self.quotedCachedCueIds = quotedCachedCueIds
        self.requestFingerprint = requestFingerprint
    }

    enum CodingKeys: String, CodingKey {
        case provider, modelId, totalCues, cachedCues, cuesToTranslate
        case totalChunks, cachedChunks, estimatedInputTokens, estimatedOutputTokens
        case estimatedCostUSD, savedByCacheUSD
        case targetCueIds, approvedProjectId, approvedCueRevision, approvedSourceCueIds
        case approvedChunkSize, quotedPaidCueIds, quotedCachedCueIds, requestFingerprint, storedGlossaryFingerprint
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decode(TranslationProvider.self, forKey: .provider)
        modelId = try c.decode(String.self, forKey: .modelId)
        totalCues = try c.decode(Int.self, forKey: .totalCues)
        cachedCues = try c.decode(Int.self, forKey: .cachedCues)
        cuesToTranslate = try c.decode(Int.self, forKey: .cuesToTranslate)
        totalChunks = try c.decode(Int.self, forKey: .totalChunks)
        cachedChunks = try c.decode(Int.self, forKey: .cachedChunks)
        estimatedInputTokens = try c.decode(Int.self, forKey: .estimatedInputTokens)
        estimatedOutputTokens = try c.decode(Int.self, forKey: .estimatedOutputTokens)
        estimatedCostUSD = try c.decode(Double.self, forKey: .estimatedCostUSD)
        savedByCacheUSD = try c.decode(Double.self, forKey: .savedByCacheUSD)
        targetCueIds = (try? c.decodeIfPresent([UUID].self, forKey: .targetCueIds)) ?? []
        approvedProjectId = try? c.decodeIfPresent(UUID.self, forKey: .approvedProjectId)
        approvedCueRevision = try? c.decodeIfPresent(Double.self, forKey: .approvedCueRevision)
        approvedSourceCueIds = try? c.decodeIfPresent([UUID].self, forKey: .approvedSourceCueIds)
        approvedChunkSize = try? c.decodeIfPresent(Int.self, forKey: .approvedChunkSize)
        quotedPaidCueIds = (try? c.decodeIfPresent([UUID].self, forKey: .quotedPaidCueIds)) ?? []
        quotedCachedCueIds = (try? c.decodeIfPresent([UUID].self, forKey: .quotedCachedCueIds)) ?? []
        requestFingerprint = try c.decodeIfPresent(String.self, forKey: .requestFingerprint)
        storedGlossaryFingerprint = try c.decodeIfPresent(String.self, forKey: .storedGlossaryFingerprint)
    }

    public func withApprovalContext(
        projectId: UUID,
        cueRevision: Double?,
        sourceCueIds: [UUID]? = nil,
        chunkSize: Int? = nil,
        storedGlossaryFingerprint: String? = nil
    ) -> CostEstimate {
        var copy = self
        copy.approvedProjectId = projectId
        copy.approvedCueRevision = cueRevision
        copy.approvedSourceCueIds = sourceCueIds
        copy.storedGlossaryFingerprint = storedGlossaryFingerprint ?? self.storedGlossaryFingerprint
        if let chunkSize {
            copy.approvedChunkSize = chunkSize
        }
        return copy
    }

    public func updatingCueRevision(_ cueRevision: Double?) -> CostEstimate {
        var copy = self
        copy.approvedCueRevision = cueRevision
        return copy
    }
}

// MARK: - Project, Queue, Usage Ledger & Logs

public enum GapRescueCoverageState: String, Codable, Hashable, Sendable {
    case responseReceived = "response_received"
    case emptyOrFiltered = "empty_or_filtered"
    case partialUncovered = "partial_uncovered"
    case appliedCovered = "applied_covered"
    case contentVerified = "content_verified"

    public var isAppliedWithSpeech: Bool {
        switch self {
        case .partialUncovered, .appliedCovered, .contentVerified:
            return true
        case .responseReceived, .emptyOrFiltered:
            return false
        }
    }

    public var isFullyCovered: Bool {
        self == .appliedCovered || self == .contentVerified
    }

    public var badgeLabel: String {
        switch self {
        case .responseReceived: return "待应用"
        case .emptyOrFiltered: return "未找到对白"
        case .partialUncovered: return "部分完成"
        case .appliedCovered: return "待核对"
        case .contentVerified: return "内容已核"
        }
    }
}

public enum ResidualSubWindowKind: String, Codable, Hashable, Sendable {
    case uncoveredVoicedIsland = "uncovered_voiced_island"
    case crossShotRunOn = "cross_shot_run_on"
    case singleShotSubWindow = "single_shot_sub_window"

    public var label: String {
        switch self {
        case .uncoveredVoicedIsland: return "疑似漏句"
        case .crossShotRunOn: return "可能串句"
        case .singleShotSubWindow: return "分段试听"
        }
    }
}

public struct ResidualSubWindowProposal: Identifiable, Codable, Hashable, Sendable {
    public var id: String { "\(parentStartMs)-\(parentEndMs):\(startMs)-\(endMs)" }
    public var parentStartMs: Int
    public var parentEndMs: Int
    public var startMs: Int
    public var endMs: Int
    public var recognitionPreRollMs: Int
    public var voicedDurationMs: Int
    public var kind: ResidualSubWindowKind
    public var suggestedLanguage: String
    public var diagnosticNote: String

    public var recognitionStartMs: Int { max(0, startMs - max(0, recognitionPreRollMs)) }

    public init(
        parentStartMs: Int,
        parentEndMs: Int,
        startMs: Int,
        endMs: Int,
        recognitionPreRollMs: Int = 0,
        voicedDurationMs: Int,
        kind: ResidualSubWindowKind,
        suggestedLanguage: String = "auto",
        diagnosticNote: String
    ) {
        self.parentStartMs = max(0, parentStartMs)
        self.parentEndMs = max(self.parentStartMs + 200, parentEndMs)
        self.startMs = max(0, startMs)
        self.endMs = max(self.startMs + 200, endMs)
        self.recognitionPreRollMs = max(0, min(self.startMs, recognitionPreRollMs))
        self.voicedDurationMs = max(0, voicedDurationMs)
        self.kind = kind
        self.suggestedLanguage = suggestedLanguage
        self.diagnosticNote = diagnosticNote
    }

    enum CodingKeys: String, CodingKey {
        case parentStartMs, parentEndMs, startMs, endMs, recognitionPreRollMs, voicedDurationMs, kind, suggestedLanguage, diagnosticNote
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let pStart = max(0, (try? c.decode(Int.self, forKey: .parentStartMs)) ?? 0)
        parentStartMs = pStart
        parentEndMs = max(pStart + 200, (try? c.decode(Int.self, forKey: .parentEndMs)) ?? (pStart + 1000))
        let s = max(0, (try? c.decode(Int.self, forKey: .startMs)) ?? pStart)
        startMs = s
        endMs = max(s + 200, (try? c.decode(Int.self, forKey: .endMs)) ?? (s + 1000))
        recognitionPreRollMs = max(0, min(s, (try? c.decodeIfPresent(Int.self, forKey: .recognitionPreRollMs)) ?? 0))
        voicedDurationMs = max(0, (try? c.decode(Int.self, forKey: .voicedDurationMs)) ?? 0)
        kind = (try? c.decode(ResidualSubWindowKind.self, forKey: .kind)) ?? .singleShotSubWindow
        suggestedLanguage = (try? c.decode(String.self, forKey: .suggestedLanguage)) ?? "auto"
        diagnosticNote = (try? c.decode(String.self, forKey: .diagnosticNote)) ?? ""
    }
}

public struct CompletedGapRescueRecord: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var engineRawValue: String
    public var modelId: String
    public var language: String
    public var startMs: Int
    public var endMs: Int
    public var insertedCount: Int
    public var coverageState: GapRescueCoverageState
    public var voicedCoverageRatio: Double
    public var residualSubWindows: [ResidualSubWindowProposal]
    public var producedCueIds: [UUID]
    public var completedAt: Date

    public init(
        id: UUID = UUID(),
        engineRawValue: String,
        modelId: String,
        language: String,
        startMs: Int,
        endMs: Int,
        insertedCount: Int,
        coverageState: GapRescueCoverageState? = nil,
        voicedCoverageRatio: Double = 1.0,
        residualSubWindows: [ResidualSubWindowProposal] = [],
        producedCueIds: [UUID] = [],
        completedAt: Date = Date()
    ) {
        self.id = id
        self.engineRawValue = engineRawValue
        self.modelId = modelId
        self.language = language
        self.startMs = startMs
        self.endMs = endMs
        self.insertedCount = insertedCount
        self.coverageState = coverageState ?? (insertedCount > 0 ? .appliedCovered : .emptyOrFiltered)
        self.voicedCoverageRatio = voicedCoverageRatio
        self.residualSubWindows = residualSubWindows
        self.producedCueIds = producedCueIds
        self.completedAt = completedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, engineRawValue, modelId, language, startMs, endMs, insertedCount
        case coverageState, voicedCoverageRatio, residualSubWindows, producedCueIds, completedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        engineRawValue = (try? c.decode(String.self, forKey: .engineRawValue)) ?? ""
        modelId = (try? c.decode(String.self, forKey: .modelId)) ?? ""
        language = (try? c.decode(String.self, forKey: .language)) ?? "auto"
        startMs = (try? c.decode(Int.self, forKey: .startMs)) ?? 0
        endMs = (try? c.decode(Int.self, forKey: .endMs)) ?? 0
        let ins = (try? c.decode(Int.self, forKey: .insertedCount)) ?? 0
        insertedCount = ins
        coverageState = (try? c.decodeIfPresent(GapRescueCoverageState.self, forKey: .coverageState))
            ?? (ins > 0 ? .appliedCovered : .emptyOrFiltered)
        voicedCoverageRatio = (try? c.decodeIfPresent(Double.self, forKey: .voicedCoverageRatio)) ?? (ins > 0 ? 1.0 : 0.0)
        residualSubWindows = (try? c.decodeIfPresent([ResidualSubWindowProposal].self, forKey: .residualSubWindows)) ?? []
        producedCueIds = (try? c.decodeIfPresent([UUID].self, forKey: .producedCueIds)) ?? []
        completedAt = (try? c.decode(Date.self, forKey: .completedAt)) ?? Date()
    }

    public func matchesRequest(engineRawValue: String, modelId: String, language: String, startMs: Int, endMs: Int) -> Bool {
        self.engineRawValue == engineRawValue
            && self.modelId == modelId
            && self.language.lowercased() == language.lowercased()
            && self.startMs == startMs
            && self.endMs == endMs
    }
}

public struct CueUndoReplacementGroup: Codable, Hashable, Sendable {
    public var producedCueIds: [UUID]
    public var expectedProducedTexts: [String]
    public var expectedProducedCues: [SubtitleCue]?
    public var restoredCues: [SubtitleCue]
    public var timingOnly: Bool

    public init(
        producedCueIds: [UUID],
        expectedProducedTexts: [String],
        expectedProducedCues: [SubtitleCue]? = nil,
        restoredCues: [SubtitleCue],
        timingOnly: Bool = false
    ) {
        self.producedCueIds = producedCueIds
        self.expectedProducedTexts = expectedProducedTexts
        self.expectedProducedCues = expectedProducedCues
        self.restoredCues = restoredCues
        self.timingOnly = timingOnly
    }

    enum CodingKeys: String, CodingKey {
        case producedCueIds, expectedProducedTexts, expectedProducedCues, restoredCues, timingOnly
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        producedCueIds = try c.decode([UUID].self, forKey: .producedCueIds)
        expectedProducedTexts = try c.decode([String].self, forKey: .expectedProducedTexts)
        expectedProducedCues = try? c.decodeIfPresent([SubtitleCue].self, forKey: .expectedProducedCues)
        restoredCues = try c.decode([SubtitleCue].self, forKey: .restoredCues)
        timingOnly = (try? c.decodeIfPresent(Bool.self, forKey: .timingOnly)) ?? false
    }

    public func matchesUnmodifiedProducedCue(_ current: SubtitleCue, at position: Int = 0) -> Bool {
        if let snaps = expectedProducedCues, position < snaps.count {
            let exp = snaps[position]
            let placementMatches = current.verticalOffsetAt1080p == exp.verticalOffsetAt1080p
            return current.id == exp.id
                && current.sourceText == exp.sourceText
                && current.targetText == exp.targetText
                && current.startMs == exp.startMs
                && current.endMs == exp.endMs
                && current.effectiveReviewState == exp.effectiveReviewState
                && current.isLocked == exp.isLocked
                && (timingOnly || placementMatches)
        }
        if current.effectiveReviewState == .humanConfirmed || current.isLocked {
            return false
        }
        if position < expectedProducedTexts.count {
            return "\(current.sourceText)\n\(current.targetText)" == expectedProducedTexts[position]
        }
        return true
    }

    /// Applies field-scoped undo onto `current` when safe, returning restored cue(s), or `nil` if a post-op
    /// conflicting manual edit (lock, confirmation, text/time change, or structural placement override) protects `current`.
    public func safeRestoredCues(for current: SubtitleCue) -> [SubtitleCue]? {
        guard matchesUnmodifiedProducedCue(current, at: 0) else { return nil }
        if timingOnly, restoredCues.count == 1, let base = restoredCues.first, base.id == current.id {
            // Timing-only undo (e.g. extending short cues): restore ONLY startMs/endMs while preserving
            // orthogonal subsequent edits such as manual vertical placement (`P0-A`).
            var merged = current
            merged.startMs = base.startMs
            merged.endMs = base.endMs
            return [merged]
        }
        return restoredCues
    }
}

public struct ResumableTaskCheckpoint: Codable, Hashable, Sendable {
    public var kind: String // "translate" | "editorial"
    public var remainingCueIds: [UUID]
    public var provider: TranslationProvider
    public var modelId: String
    public var glossaryPackId: String
    public var alternateOnly: Bool
    public var forceBypassCache: Bool
    public var editorialStyle: EditorialPolishStyle?
    public var fixObviousASRTypos: Bool
    public var onlyExisting: Bool
    public var allowSourceResplit: Bool
    public var isDeltaReviewScope: Bool
    public var updatedAt: Date

    public init(
        kind: String,
        remainingCueIds: [UUID],
        provider: TranslationProvider,
        modelId: String,
        glossaryPackId: String,
        alternateOnly: Bool = false,
        forceBypassCache: Bool = false,
        editorialStyle: EditorialPolishStyle? = nil,
        fixObviousASRTypos: Bool = true,
        onlyExisting: Bool = false,
        allowSourceResplit: Bool = true,
        isDeltaReviewScope: Bool = false,
        updatedAt: Date = Date()
    ) {
        self.kind = kind
        self.remainingCueIds = remainingCueIds
        self.provider = provider
        self.modelId = modelId
        self.glossaryPackId = glossaryPackId
        self.alternateOnly = alternateOnly
        self.forceBypassCache = forceBypassCache
        self.editorialStyle = editorialStyle
        self.fixObviousASRTypos = fixObviousASRTypos
        self.onlyExisting = onlyExisting
        self.allowSourceResplit = allowSourceResplit
        self.isDeltaReviewScope = isDeltaReviewScope
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case kind, remainingCueIds, provider, modelId, glossaryPackId
        case alternateOnly, forceBypassCache, editorialStyle, fixObviousASRTypos
        case onlyExisting, allowSourceResplit, isDeltaReviewScope, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = (try? c.decode(String.self, forKey: .kind)) ?? "translate"
        remainingCueIds = (try? c.decode([UUID].self, forKey: .remainingCueIds)) ?? []
        provider = (try? c.decode(TranslationProvider.self, forKey: .provider)) ?? .openAI
        modelId = (try? c.decode(String.self, forKey: .modelId)) ?? "gpt-5.4-mini"
        glossaryPackId = (try? c.decode(String.self, forKey: .glossaryPackId)) ?? GlossaryPack.allPacksId
        alternateOnly = (try? c.decodeIfPresent(Bool.self, forKey: .alternateOnly)) ?? false
        forceBypassCache = (try? c.decodeIfPresent(Bool.self, forKey: .forceBypassCache)) ?? false
        editorialStyle = try? c.decodeIfPresent(EditorialPolishStyle.self, forKey: .editorialStyle)
        fixObviousASRTypos = (try? c.decodeIfPresent(Bool.self, forKey: .fixObviousASRTypos)) ?? true
        onlyExisting = (try? c.decodeIfPresent(Bool.self, forKey: .onlyExisting)) ?? false
        allowSourceResplit = (try? c.decodeIfPresent(Bool.self, forKey: .allowSourceResplit)) ?? true
        isDeltaReviewScope = (try? c.decodeIfPresent(Bool.self, forKey: .isDeltaReviewScope)) ?? false
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? Date()
    }
}

public struct PendingBudgetReceipt: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var projectId: UUID?
    public var provider: String
    public var modelId: String
    public var scopeKey: String
    public var reservedUSD: Double
    public var status: String
    public var detail: String
    public var createdAt: Date

    public init(
        id: UUID,
        projectId: UUID?,
        provider: String,
        modelId: String,
        scopeKey: String,
        reservedUSD: Double,
        status: String,
        detail: String,
        createdAt: Date
    ) {
        self.id = id
        self.projectId = projectId
        self.provider = provider
        self.modelId = modelId
        self.scopeKey = scopeKey
        self.reservedUSD = reservedUSD
        self.status = status
        self.detail = detail
        self.createdAt = createdAt
    }
}

public struct CueBatchUndoSnapshot: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var label: String
    public var createdAt: Date
    public var replacementGroups: [CueUndoReplacementGroup]
    public var previousCues: [SubtitleCue]
    public var deletion: CueDeletion?

    public init(
        id: UUID = UUID(),
        label: String,
        createdAt: Date = Date(),
        replacementGroups: [CueUndoReplacementGroup] = [],
        previousCues: [SubtitleCue] = [],
        deletion: CueDeletion? = nil
    ) {
        self.id = id
        self.label = label
        self.createdAt = createdAt
        self.replacementGroups = replacementGroups
        self.previousCues = previousCues
        self.deletion = deletion
    }

    enum CodingKeys: String, CodingKey {
        case id, label, createdAt, replacementGroups, previousCues, deletion
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        label = (try? c.decode(String.self, forKey: .label)) ?? "批量操作"
        createdAt = (try? c.decode(Date.self, forKey: .createdAt)) ?? Date()
        replacementGroups = (try? c.decodeIfPresent([CueUndoReplacementGroup].self, forKey: .replacementGroups)) ?? []
        previousCues = (try? c.decodeIfPresent([SubtitleCue].self, forKey: .previousCues)) ?? []
        deletion = try c.decodeIfPresent(CueDeletion.self, forKey: .deletion)
    }
}

public struct BilineProject: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var title: String
    public var sourceKind: String // "local" | "youtube"
    public var sourceURL: String?
    public var videoPath: String?
    public var sourceSubtitlePath: String?
    public var sourceLanguage: String
    public var targetLanguage: String
    public var width: Int
    public var height: Int
    public var fps: Double
    public var durationSeconds: Double
    public var stylePresetId: String
    public var customStyle: SubtitleStylePreset
    public var activeProvider: TranslationProvider
    public var activeModelId: String
    public var selectedGlossaryPackId: String
    public var workflowMode: ProjectWorkflowMode
    public var plan: PipelinePlan
    public var videoSummary: String
    public var batchGroupId: UUID?
    public var batchGroupName: String?
    public var completedGapRescues: [CompletedGapRescueRecord]
    public var batchUndoHistory: [CueBatchUndoSnapshot]

    /// A successful replacement starts a new manuscript. A failed or empty
    /// recognition must not discard the previous track's undo history.
    public mutating func resetTrackHistory() {
        batchUndoHistory.removeAll()
        completedGapRescues.removeAll()
        pendingResumeCheckpoint = nil
    }
    public var pendingResumeCheckpoint: ResumableTaskCheckpoint?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        title: String,
        sourceKind: String = "local",
        sourceURL: String? = nil,
        videoPath: String? = nil,
        sourceSubtitlePath: String? = nil,
        sourceLanguage: String = "auto",
        targetLanguage: String = "zh-Hans",
        width: Int = 1920,
        height: Int = 1080,
        fps: Double = 24.0,
        durationSeconds: Double = 0,
        stylePresetId: String = SubtitleStylePreset.warmAmberDefault.id,
        customStyle: SubtitleStylePreset = .warmAmberDefault,
        activeProvider: TranslationProvider = .openAI,
        activeModelId: String = "gpt-5.4-mini",
        selectedGlossaryPackId: String = GlossaryPack.allPacksId,
        workflowMode: ProjectWorkflowMode = .bilingual,
        plan: PipelinePlan = PipelinePlan(),
        videoSummary: String = "",
        batchGroupId: UUID? = nil,
        batchGroupName: String? = nil,
        completedGapRescues: [CompletedGapRescueRecord] = [],
        batchUndoHistory: [CueBatchUndoSnapshot] = [],
        pendingResumeCheckpoint: ResumableTaskCheckpoint? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.sourceKind = sourceKind
        self.sourceURL = sourceURL
        self.videoPath = videoPath
        self.sourceSubtitlePath = sourceSubtitlePath
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.width = width
        self.height = height
        self.fps = fps
        self.durationSeconds = durationSeconds
        self.stylePresetId = stylePresetId
        self.customStyle = customStyle
        self.activeProvider = activeProvider
        self.activeModelId = activeModelId
        self.selectedGlossaryPackId = selectedGlossaryPackId
        self.workflowMode = workflowMode
        self.plan = plan
        self.videoSummary = videoSummary
        self.batchGroupId = batchGroupId
        self.batchGroupName = batchGroupName
        self.completedGapRescues = completedGapRescues
        self.batchUndoHistory = batchUndoHistory
        self.pendingResumeCheckpoint = pendingResumeCheckpoint
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, title, sourceKind, sourceURL, videoPath, sourceSubtitlePath
        case sourceLanguage, targetLanguage, width, height, fps, durationSeconds
        case stylePresetId, customStyle, activeProvider, activeModelId
        case selectedGlossaryPackId, workflowMode, plan, videoSummary, batchGroupId, batchGroupName
        case completedGapRescues, batchUndoHistory, pendingResumeCheckpoint
        case createdAt, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        sourceKind = (try? c.decodeIfPresent(String.self, forKey: .sourceKind)) ?? "local"
        sourceURL = try? c.decodeIfPresent(String.self, forKey: .sourceURL)
        videoPath = try? c.decodeIfPresent(String.self, forKey: .videoPath)
        sourceSubtitlePath = try? c.decodeIfPresent(String.self, forKey: .sourceSubtitlePath)
        sourceLanguage = (try? c.decodeIfPresent(String.self, forKey: .sourceLanguage)) ?? "auto"
        targetLanguage = (try? c.decodeIfPresent(String.self, forKey: .targetLanguage)) ?? "zh-Hans"
        width = (try? c.decodeIfPresent(Int.self, forKey: .width)) ?? 1920
        height = (try? c.decodeIfPresent(Int.self, forKey: .height)) ?? 1080
        fps = (try? c.decodeIfPresent(Double.self, forKey: .fps)) ?? 24.0
        durationSeconds = (try? c.decodeIfPresent(Double.self, forKey: .durationSeconds)) ?? 0
        stylePresetId = (try? c.decodeIfPresent(String.self, forKey: .stylePresetId)) ?? SubtitleStylePreset.warmAmberDefault.id
        customStyle = (try? c.decodeIfPresent(SubtitleStylePreset.self, forKey: .customStyle)) ?? .warmAmberDefault
        activeProvider = (try? c.decodeIfPresent(TranslationProvider.self, forKey: .activeProvider)) ?? .openAI
        activeModelId = (try? c.decodeIfPresent(String.self, forKey: .activeModelId)) ?? "gpt-5.4-mini"
        selectedGlossaryPackId = (try? c.decodeIfPresent(String.self, forKey: .selectedGlossaryPackId)) ?? GlossaryPack.allPacksId
        workflowMode = (try? c.decodeIfPresent(ProjectWorkflowMode.self, forKey: .workflowMode)) ?? .bilingual
        plan = (try? c.decodeIfPresent(PipelinePlan.self, forKey: .plan)) ?? PipelinePlan()
        videoSummary = (try? c.decodeIfPresent(String.self, forKey: .videoSummary)) ?? ""
        batchGroupId = try? c.decodeIfPresent(UUID.self, forKey: .batchGroupId)
        batchGroupName = try? c.decodeIfPresent(String.self, forKey: .batchGroupName)
        completedGapRescues = (try? c.decodeIfPresent([CompletedGapRescueRecord].self, forKey: .completedGapRescues)) ?? []
        batchUndoHistory = (try? c.decodeIfPresent([CueBatchUndoSnapshot].self, forKey: .batchUndoHistory)) ?? []
        pendingResumeCheckpoint = try? c.decodeIfPresent(ResumableTaskCheckpoint.self, forKey: .pendingResumeCheckpoint)
        createdAt = (try? c.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date()
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? Date()
    }

    public static func deriveBatchGroupName(from urls: [URL], date: Date = Date()) -> String {
        let parents = Set(urls.map { $0.deletingLastPathComponent().lastPathComponent }.filter { !$0.isEmpty })
        let genericNames: Set<String> = ["/", "Desktop", "Downloads", "Documents", "Movies", "tmp", "private"]
        if parents.count == 1, let folder = parents.first, !genericNames.contains(folder) {
            return folder
        }
        return "批量任务 · \(PacificTime.shortTimestamp(date))"
    }
}

// MARK: - Two-Step Safe Trash Bin (User-Configurable Directory + Instant Lossless Restore)

public enum TrashStorageMode: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case appDefault = "app_default"
    case customFolder = "custom_folder"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .appDefault: return "软件默认回收站"
        case .customFolder: return "自定义回收站文件夹"
        }
    }

    public var detail: String {
        switch self {
        case .appDefault: return "存于 Application Support/Biline/Trash"
        case .customFolder: return "自由指定桌面、外置盘或任意文件夹"
        }
    }
}

public enum TrashItemKind: String, Codable, Hashable, Sendable {
    case project = "project"
    case batchGroup = "batch_group"
    case sourceVideo = "source_video"

    public var label: String {
        switch self {
        case .project: return "历史工程"
        case .batchGroup: return "批量组合"
        case .sourceVideo: return "已替换原视频"
        }
    }
}

public struct TrashedFileEntry: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var originalPath: String
    public var trashedPath: String
    public var byteSize: Int64

    public init(id: UUID = UUID(), originalPath: String, trashedPath: String, byteSize: Int64 = 0) {
        self.id = id
        self.originalPath = originalPath
        self.trashedPath = trashedPath
        self.byteSize = byteSize
    }
}

public struct BilineTrashItem: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var kind: TrashItemKind
    public var title: String
    public var detail: String
    public var deletedAt: Date
    public var projects: [BilineProject]
    public var cuesByProjectId: [String: [SubtitleCue]]
    public var movedFiles: [TrashedFileEntry]

    public init(
        id: UUID = UUID(),
        kind: TrashItemKind,
        title: String,
        detail: String = "",
        deletedAt: Date = Date(),
        projects: [BilineProject] = [],
        cuesByProjectId: [String: [SubtitleCue]] = [:],
        movedFiles: [TrashedFileEntry] = []
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.deletedAt = deletedAt
        self.projects = projects
        self.cuesByProjectId = cuesByProjectId
        self.movedFiles = movedFiles
    }

    public var totalCueCount: Int {
        cuesByProjectId.values.reduce(0) { $0 + $1.count }
    }

    public var totalFileBytes: Int64 {
        movedFiles.reduce(0) { $0 + max(0, $1.byteSize) }
    }
}

public enum JobStatus: String, Codable, Hashable, Sendable {
    case queued = "queued"
    case running = "running"
    case pausedResumable = "paused_resumable"
    case completed = "completed"
    case cancelled = "cancelled"

    public var label: String {
        switch self {
        case .queued: return "排队中"
        case .running: return "运行中"
        case .pausedResumable: return "异常可断点续作"
        case .completed: return "已完成"
        case .cancelled: return "已取消"
        }
    }
}

public struct TaskJob: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var projectId: UUID
    public var projectTitle: String
    public var kind: String // "full_pipeline" | "transcribe" | "translate" | "burn"
    public var status: JobStatus
    public var progress: Double
    public var currentStage: PipelineStage
    public var completedChunks: Int
    public var totalChunks: Int
    public var estimatedCostUSD: Double
    public var actualCostUSD: Double
    public var detailMessage: String
    public var errorMessage: String?
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        projectId: UUID,
        projectTitle: String,
        kind: String,
        status: JobStatus = .queued,
        progress: Double = 0,
        currentStage: PipelineStage = .importMedia,
        completedChunks: Int = 0,
        totalChunks: Int = 0,
        estimatedCostUSD: Double = 0,
        actualCostUSD: Double = 0,
        detailMessage: String = "",
        errorMessage: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.projectId = projectId
        self.projectTitle = projectTitle
        self.kind = kind
        self.status = status
        self.progress = progress
        self.currentStage = currentStage
        self.completedChunks = completedChunks
        self.totalChunks = totalChunks
        self.estimatedCostUSD = estimatedCostUSD
        self.actualCostUSD = actualCostUSD
        self.detailMessage = detailMessage
        self.errorMessage = errorMessage
        self.updatedAt = updatedAt
    }
}

public struct UsageRecord: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var projectId: UUID?
    public var projectTitle: String
    public var provider: String // "openai" | "gemini" | "local_whisper" | "apple_speech"
    public var modelId: String
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var outputTokens: Int
    public var costUSD: Double
    public var savedUSD: Double
    public var localAudioSeconds: Double
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        projectId: UUID? = nil,
        projectTitle: String,
        provider: String,
        modelId: String,
        inputTokens: Int = 0,
        cachedInputTokens: Int = 0,
        outputTokens: Int = 0,
        costUSD: Double = 0,
        savedUSD: Double = 0,
        localAudioSeconds: Double = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.projectId = projectId
        self.projectTitle = projectTitle
        self.provider = provider
        self.modelId = modelId
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.outputTokens = outputTokens
        self.costUSD = costUSD
        self.savedUSD = savedUSD
        self.localAudioSeconds = localAudioSeconds
        self.createdAt = createdAt
    }
}

public enum LogLevel: String, Codable, Hashable, Sendable {
    case info = "INFO"
    case success = "OK"
    case warning = "WARN"
    case error = "ERR"
}

public struct RunLogEntry: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var projectId: UUID?
    public var level: LogLevel
    public var tag: String
    public var message: String
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        projectId: UUID? = nil,
        level: LogLevel,
        tag: String,
        message: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.projectId = projectId
        self.level = level
        self.tag = tag
        self.message = LogRedactor.redact(message)
        self.createdAt = createdAt
    }
}

public enum AppAppearanceMode: String, Codable, Hashable, Sendable, CaseIterable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    public var label: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    public var systemImage: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        }
    }
}

public enum EditorialPolishStyle: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case cinemaFlow = "cinema_flow"
    case vlogPunchy = "vlog_punchy"
    case faithfulSmooth = "faithful_smooth"
    case chineseTypoFix = "chinese_typo_fix"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .cinemaFlow: return "影视字幕组"
        case .vlogPunchy: return "口语精炼"
        case .faithfulSmooth: return "忠实微调"
        case .chineseTypoFix: return "中文错别字轻校"
        }
    }

    public var shortTag: String? {
        switch self {
        case .cinemaFlow: return "推荐"
        case .vlogPunchy: return "Vlog"
        case .faithfulSmooth: return nil
        case .chineseTypoFix: return "中文原片"
        }
    }

    public var detail: String {
        switch self {
        case .cinemaFlow:
            return "调整语序，让对白更自然。"
        case .vlogPunchy:
            return "精简口头语，优先保证单行好读。"
        case .faithfulSmooth:
            return "保留原译，只改病句和衔接。"
        case .chineseTypoFix:
            return "只改错字、断句和标点，保留原意。"
        }
    }
}

public enum StudioTranslationMode: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case translateAndPolish = "translate_and_polish"
    case pendingDeltaReview = "pending_delta_review"
    case fastTranslate = "fast_translate"
    case polishExisting = "polish_existing"

    public func eligibleIndices(_ requested: [Int], in cues: [SubtitleCue]) -> [Int] {
        SubtitleBatch.checkedIndices(requested, cues: cues).filter { index in
            guard !cues[index].isProtectedFromAutomatedOverwrite else { return false }
            switch self {
            case .translateAndPolish, .fastTranslate:
                return true
            case .pendingDeltaReview:
                return cues[index].needsTargetedAIReview
            case .polishExisting:
                return !cues[index].targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
    }

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .translateAndPolish: return "边译边审"
        case .pendingDeltaReview: return "局部补译复审"
        case .fastTranslate: return "快速直译"
        case .polishExisting: return "仅审校已译"
        }
    }

    public var badge: String? {
        switch self {
        case .translateAndPolish: return "一步推荐"
        case .pendingDeltaReview: return "仅异常项"
        case .fastTranslate: return "极速省钱"
        case .polishExisting: return "精修原译"
        }
    }

    public var detail: String {
        switch self {
        case .translateAndPolish:
            return "同时翻译和审校，异常重试可能另收费。"
        case .pendingDeltaReview:
            return "只译未译、复审改句，已审和已确认句不重付。"
        case .fastTranslate:
            return "先出翻译初稿，适合长片。"
        case .polishExisting:
            return "只校对已有译文，可还原。"
        }
    }
}

public enum WorkspaceStorageMode: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case alongsideSourceVideo = "alongside_source"
    case customFolder = "custom_folder"
    case systemDefault = "system_default"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .alongsideSourceVideo: return "与原视频同目录"
        case .customFolder: return "自定义文件夹"
        case .systemDefault: return "系统缓存目录"
        }
    }

    public var isRecommended: Bool {
        self == .alongsideSourceVideo
    }

    public var detail: String {
        switch self {
        case .alongsideSourceVideo:
            return "原片旁建 Biline_Work"
        case .customFolder:
            return "统一存至指定文件夹"
        case .systemDefault:
            return "原素材目录保持零额外文件"
        }
    }
}

public struct AppSettings: Codable, Hashable, Sendable {
    public var appearanceMode: AppAppearanceMode
    public var transcriptionEngine: TranscriptionEngine
    public var geminiASRModel: String
    public var openAIASRModel: String
    public var autoRescueIntroGap: Bool
    public var strictSingleLineGuard: Bool
    public var autoConvertTraditionalToSimplified: Bool
    public var autoDetectChineseDirectMode: Bool
    public var defaultStudioTranslationMode: StudioTranslationMode
    public var defaultProvider: TranslationProvider
    public var defaultOpenAIModel: String
    public var defaultGeminiModel: String
    public var editorialProvider: TranslationProvider
    public var editorialOpenAIModel: String
    public var editorialGeminiModel: String
    public var editorialPolishStyle: EditorialPolishStyle
    public var openAIBaseURL: String
    public var customGeminiBillingURL: String
    public var localASREngine: LocalASREngine
    public var whisperModelPath: String
    public var whisperCLIPath: String
    public var workspaceStorageMode: WorkspaceStorageMode
    public var workspaceRootPath: String
    public var previousWorkspaceRoots: [String]
    public var trashStorageMode: TrashStorageMode
    public var customTrashDirPath: String
    public var defaultExportDirMode: String // "source" | "desktop" | "custom"
    public var customExportDirPath: String
    public var askExportLocationOnSave: Bool
    public var ytdlpPath: String
    public var ffmpegPath: String
    public var autoConfirmThresholdUSD: Double
    public var monthlyBudgetLimitUSD: Double
    public var chunkSizeCues: Int
    public var defaultBurnCodec: String // "hevc" | "h264"
    public var discoveredOpenAIModels: [DiscoveredModel]
    public var discoveredGeminiModels: [DiscoveredModel]
    public var modelsLastSyncedAt: Date?

    public init(
        appearanceMode: AppAppearanceMode = .system,
        transcriptionEngine: TranscriptionEngine = .geminiAPI,
        geminiASRModel: String = "gemini-3.8-flash",
        openAIASRModel: String = "whisper-1",
        autoRescueIntroGap: Bool = true,
        strictSingleLineGuard: Bool = true,
        autoConvertTraditionalToSimplified: Bool = true,
        autoDetectChineseDirectMode: Bool = true,
        defaultStudioTranslationMode: StudioTranslationMode = .translateAndPolish,
        defaultProvider: TranslationProvider = .openAI,
        defaultOpenAIModel: String = "gpt-6.1-terra",
        defaultGeminiModel: String = "gemini-4-helium",
        editorialProvider: TranslationProvider = .gemini,
        editorialOpenAIModel: String = "gpt-6.2-sol",
        editorialGeminiModel: String = "gemini-4-neon",
        editorialPolishStyle: EditorialPolishStyle = .cinemaFlow,
        openAIBaseURL: String = "https://api.openai.com/v1",
        customGeminiBillingURL: String = "",
        localASREngine: LocalASREngine = .whisperCLI,
        whisperModelPath: String = "",
        whisperCLIPath: String = "/opt/homebrew/bin/whisper-cli",
        workspaceStorageMode: WorkspaceStorageMode = .systemDefault,
        workspaceRootPath: String = "",
        previousWorkspaceRoots: [String] = [],
        trashStorageMode: TrashStorageMode = .appDefault,
        customTrashDirPath: String = "",
        defaultExportDirMode: String = "source",
        customExportDirPath: String = "",
        askExportLocationOnSave: Bool = false,
        ytdlpPath: String = "",
        ffmpegPath: String = "/opt/homebrew/bin/ffmpeg",
        autoConfirmThresholdUSD: Double = 0.05,
        monthlyBudgetLimitUSD: Double = 10.0,
        chunkSizeCues: Int = 25,
        defaultBurnCodec: String = "h264",
        discoveredOpenAIModels: [DiscoveredModel] = [],
        discoveredGeminiModels: [DiscoveredModel] = [],
        modelsLastSyncedAt: Date? = nil
    ) {
        self.appearanceMode = appearanceMode
        self.transcriptionEngine = transcriptionEngine
        self.geminiASRModel = geminiASRModel
        self.openAIASRModel = openAIASRModel
        self.autoRescueIntroGap = autoRescueIntroGap
        self.strictSingleLineGuard = strictSingleLineGuard
        self.autoConvertTraditionalToSimplified = autoConvertTraditionalToSimplified
        self.autoDetectChineseDirectMode = autoDetectChineseDirectMode
        self.defaultStudioTranslationMode = defaultStudioTranslationMode
        self.defaultProvider = defaultProvider
        self.defaultOpenAIModel = defaultOpenAIModel
        self.defaultGeminiModel = defaultGeminiModel
        self.editorialProvider = editorialProvider
        self.editorialOpenAIModel = editorialOpenAIModel
        self.editorialGeminiModel = editorialGeminiModel
        self.editorialPolishStyle = editorialPolishStyle
        self.openAIBaseURL = openAIBaseURL
        self.customGeminiBillingURL = customGeminiBillingURL
        self.localASREngine = localASREngine
        self.whisperModelPath = whisperModelPath
        self.whisperCLIPath = whisperCLIPath
        self.workspaceStorageMode = workspaceStorageMode
        self.workspaceRootPath = workspaceRootPath
        self.previousWorkspaceRoots = previousWorkspaceRoots
        self.trashStorageMode = trashStorageMode
        self.customTrashDirPath = customTrashDirPath
        self.defaultExportDirMode = defaultExportDirMode
        self.customExportDirPath = customExportDirPath
        self.askExportLocationOnSave = askExportLocationOnSave
        self.ytdlpPath = ytdlpPath
        self.ffmpegPath = ffmpegPath
        self.autoConfirmThresholdUSD = autoConfirmThresholdUSD
        self.monthlyBudgetLimitUSD = monthlyBudgetLimitUSD
        self.chunkSizeCues = chunkSizeCues
        self.defaultBurnCodec = defaultBurnCodec
        self.discoveredOpenAIModels = discoveredOpenAIModels
        self.discoveredGeminiModels = discoveredGeminiModels
        self.modelsLastSyncedAt = modelsLastSyncedAt
    }

    enum CodingKeys: String, CodingKey {
        case appearanceMode, transcriptionEngine, geminiASRModel, openAIASRModel
        case autoRescueIntroGap, strictSingleLineGuard, autoConvertTraditionalToSimplified, autoDetectChineseDirectMode, defaultStudioTranslationMode
        case defaultProvider, defaultOpenAIModel, defaultGeminiModel
        case editorialProvider, editorialOpenAIModel, editorialGeminiModel, editorialPolishStyle
        case openAIBaseURL, customGeminiBillingURL, localASREngine, whisperModelPath, whisperCLIPath
        case workspaceStorageMode, workspaceRootPath, previousWorkspaceRoots, trashStorageMode, customTrashDirPath, defaultExportDirMode, customExportDirPath, askExportLocationOnSave
        case ytdlpPath, ffmpegPath, autoConfirmThresholdUSD, monthlyBudgetLimitUSD
        case chunkSizeCues, defaultBurnCodec
        case discoveredOpenAIModels, discoveredGeminiModels, modelsLastSyncedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        appearanceMode = (try? c.decodeIfPresent(AppAppearanceMode.self, forKey: .appearanceMode)) ?? d.appearanceMode
        transcriptionEngine = (try? c.decodeIfPresent(TranscriptionEngine.self, forKey: .transcriptionEngine)) ?? d.transcriptionEngine
        geminiASRModel = (try? c.decodeIfPresent(String.self, forKey: .geminiASRModel)) ?? d.geminiASRModel
        openAIASRModel = (try? c.decodeIfPresent(String.self, forKey: .openAIASRModel)) ?? d.openAIASRModel
        autoRescueIntroGap = (try? c.decodeIfPresent(Bool.self, forKey: .autoRescueIntroGap)) ?? d.autoRescueIntroGap
        strictSingleLineGuard = (try? c.decodeIfPresent(Bool.self, forKey: .strictSingleLineGuard)) ?? d.strictSingleLineGuard
        autoConvertTraditionalToSimplified = (try? c.decodeIfPresent(Bool.self, forKey: .autoConvertTraditionalToSimplified)) ?? d.autoConvertTraditionalToSimplified
        autoDetectChineseDirectMode = (try? c.decodeIfPresent(Bool.self, forKey: .autoDetectChineseDirectMode)) ?? d.autoDetectChineseDirectMode
        defaultStudioTranslationMode = (try? c.decodeIfPresent(StudioTranslationMode.self, forKey: .defaultStudioTranslationMode)) ?? d.defaultStudioTranslationMode
        defaultProvider = (try? c.decodeIfPresent(TranslationProvider.self, forKey: .defaultProvider)) ?? d.defaultProvider
        defaultOpenAIModel = (try? c.decodeIfPresent(String.self, forKey: .defaultOpenAIModel)) ?? d.defaultOpenAIModel
        defaultGeminiModel = (try? c.decodeIfPresent(String.self, forKey: .defaultGeminiModel)) ?? d.defaultGeminiModel
        editorialProvider = (try? c.decodeIfPresent(TranslationProvider.self, forKey: .editorialProvider)) ?? d.editorialProvider
        editorialOpenAIModel = (try? c.decodeIfPresent(String.self, forKey: .editorialOpenAIModel)) ?? d.editorialOpenAIModel
        editorialGeminiModel = (try? c.decodeIfPresent(String.self, forKey: .editorialGeminiModel)) ?? d.editorialGeminiModel
        editorialPolishStyle = (try? c.decodeIfPresent(EditorialPolishStyle.self, forKey: .editorialPolishStyle)) ?? d.editorialPolishStyle
        openAIBaseURL = (try? c.decodeIfPresent(String.self, forKey: .openAIBaseURL)) ?? d.openAIBaseURL
        customGeminiBillingURL = (try? c.decodeIfPresent(String.self, forKey: .customGeminiBillingURL)) ?? d.customGeminiBillingURL
        localASREngine = (try? c.decodeIfPresent(LocalASREngine.self, forKey: .localASREngine)) ?? d.localASREngine
        whisperModelPath = (try? c.decodeIfPresent(String.self, forKey: .whisperModelPath)) ?? d.whisperModelPath
        whisperCLIPath = (try? c.decodeIfPresent(String.self, forKey: .whisperCLIPath)) ?? d.whisperCLIPath
        workspaceRootPath = (try? c.decodeIfPresent(String.self, forKey: .workspaceRootPath)) ?? d.workspaceRootPath
        previousWorkspaceRoots = (try? c.decodeIfPresent([String].self, forKey: .previousWorkspaceRoots)) ?? []
        if let explicitMode = try? c.decodeIfPresent(WorkspaceStorageMode.self, forKey: .workspaceStorageMode) {
            workspaceStorageMode = explicitMode
        } else {
            workspaceStorageMode = workspaceRootPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .systemDefault : .customFolder
        }
        trashStorageMode = (try? c.decodeIfPresent(TrashStorageMode.self, forKey: .trashStorageMode)) ?? d.trashStorageMode
        customTrashDirPath = (try? c.decodeIfPresent(String.self, forKey: .customTrashDirPath)) ?? d.customTrashDirPath
        defaultExportDirMode = (try? c.decodeIfPresent(String.self, forKey: .defaultExportDirMode)) ?? d.defaultExportDirMode
        customExportDirPath = (try? c.decodeIfPresent(String.self, forKey: .customExportDirPath)) ?? d.customExportDirPath
        askExportLocationOnSave = (try? c.decodeIfPresent(Bool.self, forKey: .askExportLocationOnSave)) ?? d.askExportLocationOnSave
        ytdlpPath = (try? c.decodeIfPresent(String.self, forKey: .ytdlpPath)) ?? d.ytdlpPath
        ffmpegPath = (try? c.decodeIfPresent(String.self, forKey: .ffmpegPath)) ?? d.ffmpegPath
        autoConfirmThresholdUSD = (try? c.decodeIfPresent(Double.self, forKey: .autoConfirmThresholdUSD)) ?? d.autoConfirmThresholdUSD
        monthlyBudgetLimitUSD = (try? c.decodeIfPresent(Double.self, forKey: .monthlyBudgetLimitUSD)) ?? d.monthlyBudgetLimitUSD
        chunkSizeCues = (try? c.decodeIfPresent(Int.self, forKey: .chunkSizeCues)) ?? d.chunkSizeCues
        defaultBurnCodec = (try? c.decodeIfPresent(String.self, forKey: .defaultBurnCodec)) ?? d.defaultBurnCodec
        discoveredOpenAIModels = (try? c.decodeIfPresent([DiscoveredModel].self, forKey: .discoveredOpenAIModels)) ?? []
        discoveredGeminiModels = (try? c.decodeIfPresent([DiscoveredModel].self, forKey: .discoveredGeminiModels)) ?? []
        modelsLastSyncedAt = try? c.decodeIfPresent(Date.self, forKey: .modelsLastSyncedAt)
    }
}

public struct WaveformData: Codable, Hashable, Sendable {
    public var durationSeconds: Double
    public var samplesPerSecond: Double
    public var peaks: [Float] // normalized 0.0 ... 1.0
    public var speechRegionsMs: [(Int, Int)]

    public init(durationSeconds: Double, samplesPerSecond: Double, peaks: [Float], speechRegionsMs: [(Int, Int)] = []) {
        self.durationSeconds = durationSeconds
        self.samplesPerSecond = samplesPerSecond
        self.peaks = peaks
        self.speechRegionsMs = speechRegionsMs
    }

    enum CodingKeys: String, CodingKey {
        case durationSeconds, samplesPerSecond, peaks, speechStarts, speechEnds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        durationSeconds = try c.decode(Double.self, forKey: .durationSeconds)
        samplesPerSecond = try c.decode(Double.self, forKey: .samplesPerSecond)
        peaks = try c.decode([Float].self, forKey: .peaks)
        let starts = try c.decodeIfPresent([Int].self, forKey: .speechStarts) ?? []
        let ends = try c.decodeIfPresent([Int].self, forKey: .speechEnds) ?? []
        speechRegionsMs = Array(zip(starts, ends))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(durationSeconds, forKey: .durationSeconds)
        try c.encode(samplesPerSecond, forKey: .samplesPerSecond)
        try c.encode(peaks, forKey: .peaks)
        try c.encode(speechRegionsMs.map(\.0), forKey: .speechStarts)
        try c.encode(speechRegionsMs.map(\.1), forKey: .speechEnds)
    }

    public static func == (lhs: WaveformData, rhs: WaveformData) -> Bool {
        lhs.durationSeconds == rhs.durationSeconds &&
        lhs.samplesPerSecond == rhs.samplesPerSecond &&
        lhs.peaks == rhs.peaks &&
        lhs.speechRegionsMs.count == rhs.speechRegionsMs.count
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(durationSeconds)
        hasher.combine(samplesPerSecond)
        hasher.combine(peaks.count)
    }
}
