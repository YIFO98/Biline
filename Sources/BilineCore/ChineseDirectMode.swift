import Foundation

// MARK: - Project Workflow Mode (Bilingual vs Chinese / Monolingual Direct Output)

public enum ProjectWorkflowMode: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case bilingual = "bilingual"
    case monolingualDirect = "monolingual_direct"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .bilingual: return "双语出片"
        case .monolingualDirect: return "中文/原语直出"
        }
    }

    public var shortTag: String {
        switch self {
        case .bilingual: return "双语"
        case .monolingualDirect: return "中文直出"
        }
    }

    public var summary: String {
        switch self {
        case .bilingual:
            return "外语转写 → 翻译审校 → 双语字幕与成片"
        case .monolingualDirect:
            return "跳过翻译 → 可选错别字轻校 → 单轨中文字幕或纯文本"
        }
    }
}

// MARK: - Native macOS Traditional-to-Simplified Chinese Converter & Language Detector

public enum SimplifiedChineseConverter {

    private static let t2sTransform = StringTransform(rawValue: "Traditional-Simplified")

    /// Converts Traditional Chinese characters to Simplified Chinese using macOS ICU transforms,
    /// and tidies common Whisper CJK punctuation/spacing glitches without touching Latin spacing.
    public static func toSimplified(_ input: String) -> String {
        guard !input.isEmpty else { return input }
        var text = input
        if let converted = text.applyingTransform(t2sTransform, reverse: false) {
            text = converted
        }
        return normalizeCJKPunctuation(text)
    }

    /// Tidies Whisper-style stray ASCII punctuation/spaces strictly adjacent to CJK characters.
    public static func normalizeCJKPunctuation(_ input: String) -> String {
        guard !input.isEmpty else { return input }
        let scalars = Array(input.unicodeScalars)
        guard scalars.contains(where: isHanScalar) else { return input }

        var out: [UnicodeScalar] = []
        out.reserveCapacity(scalars.count)

        for i in scalars.indices {
            let s = scalars[i]
            let prev: UnicodeScalar? = i > 0 ? scalars[i - 1] : nil
            let next: UnicodeScalar? = i + 1 < scalars.count ? scalars[i + 1] : nil

            // Drop stray single spaces wedged directly between two CJK characters (e.g., "今 天")
            if s == " ", let p = prev, let n = next, isHanScalar(p), isHanScalar(n) {
                continue
            }
            // Convert ASCII comma/question/exclamation immediately following a Han character
            if let p = prev, isHanScalar(p) {
                switch s {
                case ",":
                    out.append("\u{FF0C}") // ，
                    continue
                case "?":
                    out.append("\u{FF1F}") // ？
                    continue
                case "!":
                    out.append("\u{FF01}") // ！
                    continue
                case ";":
                    out.append("\u{FF1B}") // ；
                    continue
                default:
                    break
                }
            }
            out.append(s)
        }
        return String(String.UnicodeScalarView(out))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Detects whether a subtitle track is predominantly Chinese (and NOT Japanese anime/dialogue).
    /// Requires >= 60% Han ideographs among script scalars AND < 5% Japanese Hiragana/Katakana.
    public static func isPredominantlyChinese(_ cues: [SubtitleCue]) -> Bool {
        var hanCount = 0
        var kanaCount = 0
        var latinCount = 0
        var hangulCount = 0

        for cue in cues {
            let sample = cue.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
            for scalar in sample.unicodeScalars {
                if isHanScalar(scalar) {
                    hanCount += 1
                } else if isJapaneseKanaScalar(scalar) {
                    kanaCount += 1
                } else if isHangulScalar(scalar) {
                    hangulCount += 1
                } else if isLatinLetterScalar(scalar) {
                    latinCount += 1
                }
            }
        }

        let total = hanCount + kanaCount + latinCount + hangulCount
        guard total >= 4 else { return false }
        let kanaRatio = Double(kanaCount) / Double(total)
        let hanRatio = Double(hanCount) / Double(total)
        return kanaRatio < 0.05 && hanRatio >= 0.55
    }

    /// Normalizes transcribed cues for Chinese/Monolingual Direct output:
    /// - Optionally runs Traditional -> Simplified conversion.
    /// - Mirrors the clean Simplified text into `targetText` so single-track `chineseTop` styling,
    ///   CoreText preview/burn, width audit, and SRT/ASS/TXT export work with zero empty bottom gap.
    public static func prepareCuesForChineseDirect(
        _ cues: [SubtitleCue],
        convertTraditionalToSimplified: Bool = true
    ) -> (cues: [SubtitleCue], convertedCount: Int) {
        var convertedCount = 0
        let updated = cues.map { cue -> SubtitleCue in
            if cue.isProtectedFromAutomatedOverwrite {
                var protectedCopy = cue
                if !protectedCopy.isLocked,
                   protectedCopy.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    protectedCopy.targetText = protectedCopy.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                return protectedCopy
            }
            var copy = cue
            let raw = copy.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
            let clean = convertTraditionalToSimplified ? toSimplified(raw) : raw
            if clean != raw {
                convertedCount += 1
            }
            copy.sourceText = clean
            if copy.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || copy.targetText == raw {
                copy.targetText = clean
            } else if convertTraditionalToSimplified {
                copy.targetText = toSimplified(copy.targetText)
            }
            return copy
        }
        return (updated, convertedCount)
    }

    /// Converts only `sourceText` (and `words`) from Traditional to Simplified in place without changing workflow mode.
    public static func convertASRCuesToSimplified(_ cues: [SubtitleCue]) -> (cues: [SubtitleCue], convertedCount: Int) {
        var convertedCount = 0
        let updated = cues.map { cue -> SubtitleCue in
            guard !cue.isProtectedFromAutomatedOverwrite else { return cue }
            var copy = cue
            let converted = toSimplified(copy.sourceText)
            if converted != copy.sourceText {
                convertedCount += 1
                copy.sourceText = converted
            }
            if !copy.words.isEmpty {
                copy.words = copy.words.map { w in
                    var wc = w
                    wc.word = toSimplified(w.word)
                    return wc
                }
            }
            return copy
        }
        return (updated, convertedCount)
    }

    /// Returns true when a cue in a Chinese->English bilingual project still needs an English line
    /// in `sourceText` (fresh Chinese ASR, mirrored Simplified Chinese, or cleared English line).
    public static func cueNeedsChineseToEnglishTranslation(_ cue: SubtitleCue) -> Bool {
        let tgt = cue.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
        let src = cue.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        if tgt.isEmpty || src.isEmpty || src == tgt { return true }
        return isPredominantlyChinese([
            SubtitleCue(index: 1, startMs: 0, endMs: 1000, sourceText: src, targetText: "")
        ])
    }

    /// Applies single-track Chinese style while preserving user font/size/position choices where appropriate.
    public static func singleTrackChineseStyle(from current: SubtitleStylePreset, isVertical: Bool) -> SubtitleStylePreset {
        var style = current
        style.chineseTop.enabled = true
        style.originalBottom.enabled = false
        if isVertical && !style.isVerticalSafeZone {
            style.isVerticalSafeZone = true
            style.bottomMarginAt1080p = max(style.bottomMarginAt1080p, 260)
            style.sideMarginRatio = max(style.sideMarginRatio, 0.09)
            style.maxChineseCharsPerLine = min(style.maxChineseCharsPerLine, 14)
        }
        return style
    }

    /// Ensures both Chinese top track and English bottom track are enabled for Chinese -> English bilingual delivery.
    public static func bilingualChineseEnglishStyle(from current: SubtitleStylePreset) -> SubtitleStylePreset {
        var style = current
        style.chineseTop.enabled = true
        style.originalBottom.enabled = true
        return style
    }

    /// Recommends the best default ASR engine for Chinese / Douyin clips based on user keys & local models.
    /// Per v0.2 design: Gemini API first when key is present (best over heavy BGM/slang), else Local Whisper ($0).
    public static func recommendedChineseASREngine(
        hasGeminiKey: Bool,
        hasLocalWhisperReady: Bool,
        hasOpenAIKey: Bool
    ) -> TranscriptionEngine {
        if hasGeminiKey { return .geminiAPI }
        if hasLocalWhisperReady { return .localWhisper }
        if hasOpenAIKey { return .openAIWhisper }
        return .localWhisper
    }

    private static func isHanScalar(_ s: UnicodeScalar) -> Bool {
        (0x4E00...0x9FFF).contains(s.value) || (0x3400...0x4DBF).contains(s.value)
    }

    private static func isJapaneseKanaScalar(_ s: UnicodeScalar) -> Bool {
        (0x3040...0x309F).contains(s.value) || (0x30A0...0x30FF).contains(s.value)
    }

    private static func isHangulScalar(_ s: UnicodeScalar) -> Bool {
        (0xAC00...0xD7AF).contains(s.value) || (0x1100...0x11FF).contains(s.value)
    }

    private static func isLatinLetterScalar(_ s: UnicodeScalar) -> Bool {
        (0x41...0x5A).contains(s.value) || (0x61...0x7A).contains(s.value)
    }
}
