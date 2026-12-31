import Foundation
import CoreText
import CoreGraphics
import AppKit
import NaturalLanguage

// MARK: - Smart Segmentation, Forced Alignment & Subtitle Edit Level QC

public struct QCSummary: Sendable {
    public var totalCues: Int
    public var widthOverflowCount: Int
    public var charLengthOnlyCount: Int
    public var zhTooLongCount: Int
    public var srcTooLongCount: Int
    public var overlapCount: Int
    public var tooShortCount: Int
    public var highCPSCount: Int
    public var glossaryAffectedCount: Int
    public var needsPolishReviewCount: Int

    public init(
        totalCues: Int = 0,
        widthOverflowCount: Int = 0,
        charLengthOnlyCount: Int = 0,
        zhTooLongCount: Int = 0,
        srcTooLongCount: Int = 0,
        overlapCount: Int = 0,
        tooShortCount: Int = 0,
        highCPSCount: Int = 0,
        glossaryAffectedCount: Int = 0,
        needsPolishReviewCount: Int = 0
    ) {
        self.totalCues = totalCues
        self.widthOverflowCount = widthOverflowCount
        self.charLengthOnlyCount = charLengthOnlyCount
        self.zhTooLongCount = zhTooLongCount
        self.srcTooLongCount = srcTooLongCount
        self.overlapCount = overlapCount
        self.tooShortCount = tooShortCount
        self.highCPSCount = highCPSCount
        self.glossaryAffectedCount = glossaryAffectedCount
        self.needsPolishReviewCount = needsPolishReviewCount
    }

    public var totalIssueCues: Int {
        widthOverflowCount + charLengthOnlyCount + overlapCount + tooShortCount + highCPSCount + glossaryAffectedCount + needsPolishReviewCount
    }
}

public enum SegmentationAndQC {

    // MARK: CoreText Visual Width Measurement

    /// Typographic advance for callers measuring text runs. Placement and
    /// single-line checks use the optical extents from the same layout.
    public static func measureTextWidth(_ text: String, style: TrackStyle, videoWidth: Int, videoHeight: Int) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let scale = CGFloat(min(videoWidth, videoHeight)) / 1080
        return SubtitleFrameRenderer.lineLayout(text, style: style, scale: scale,
                                                maxWidth: .greatestFiniteMagnitude, fit: false).typographicWidth
    }

    public static func resolveNSFont(name: String, size: CGFloat, weight: Int) -> NSFont {
        // 1. Exact PostScript face name (e.g. "PingFangSC-Semibold", "AvenirNext-DemiBold")
        if let exact = NSFont(name: name, size: size) {
            // If the user selected a family name that also happens to resolve as a Regular face
            // (e.g. "Helvetica Neue" or a custom installed macOS font family), apply the requested weight.
            let isPostScriptFace = name.contains("-")
            if isPostScriptFace || weight <= 450 {
                return exact
            }
            let appKitWeight: Int
            switch weight {
            case ..<450: appKitWeight = 5
            case 450..<550: appKitWeight = 6
            case 550..<650: appKitWeight = 8
            default: appKitWeight = 9
            }
            let traits: NSFontTraitMask = weight >= 600 ? .boldFontMask : []
            if let weighted = NSFontManager.shared.font(withFamily: exact.familyName ?? name, traits: traits, weight: appKitWeight, size: size) {
                return weighted
            }
            return exact
        }

        // 2. Installed macOS font family name (supports every font installed in Font Book!)
        let appKitWeight: Int
        let nsWeight: NSFont.Weight
        switch weight {
        case ..<450:
            appKitWeight = 5; nsWeight = .regular
        case 450..<550:
            appKitWeight = 6; nsWeight = .medium
        case 550..<650:
            appKitWeight = 8; nsWeight = .semibold
        default:
            appKitWeight = 9; nsWeight = .bold
        }
        let traits: NSFontTraitMask = weight >= 600 ? .boldFontMask : []
        if let familyFont = NSFontManager.shared.font(withFamily: name, traits: traits, weight: appKitWeight, size: size)
            ?? NSFontManager.shared.font(withFamily: name, traits: [], weight: 5, size: size) {
            return familyFont
        }

        if name.lowercased().contains("pingfang") {
            if let pf = NSFont(name: weight >= 600 ? "PingFangSC-Semibold" : (weight >= 500 ? "PingFangSC-Medium" : "PingFangSC-Regular"), size: size) {
                return pf
            }
        }
        return NSFont.systemFont(ofSize: size, weight: nsWeight)
    }

    // MARK: Smart Single-Line Segmentation from Word Timings

    public static func segmentWordsIntoCues(
        words: [WordTiming],
        maxSourceChars: Int = 46,
        maxChineseChars: Int? = nil,
        maxDurationMs: Int = 5200,
        pauseGapMs: Int = 450
    ) -> [SubtitleCue] {
        guard !words.isEmpty else { return [] }
        // Sanitize abnormally stretched single words (e.g. Whisper stretching 16s of intro music onto the first word "What")
        let sorted: [WordTiming] = words.sorted { $0.startMs < $1.startMs }.map { w in
            var copy = w
            let maxReasonableMs = max(1400, min(4200, w.word.count * 220))
            if copy.endMs - copy.startMs > maxReasonableMs {
                copy.startMs = max(0, copy.endMs - maxReasonableMs)
            }
            return copy
        }
        let cjkMaxChars = max(10, min(maxSourceChars, maxChineseChars ?? 20))
        var result: [SubtitleCue] = []
        var bucket: [WordTiming] = []

        func appendCueOrSplit(_ cue: SubtitleCue, isCJK: Bool) {
            if isCJK && cue.sourceText.count > cjkMaxChars && cue.durationMs >= 900 {
                var pending = [cue]
                for _ in 0..<3 {
                    var next: [SubtitleCue] = []
                    var didSplit = false
                    for item in pending {
                        if item.sourceText.count > cjkMaxChars && item.durationMs >= 900 {
                            let parts = splitCue(item, targetMaxChars: cjkMaxChars)
                            if parts.count == 2 && !parts[0].sourceText.isEmpty && !parts[1].sourceText.isEmpty {
                                next.append(contentsOf: parts)
                                didSplit = true
                                continue
                            }
                        }
                        next.append(item)
                    }
                    pending = next
                    if !didSplit { break }
                }
                for item in pending {
                    var indexed = item
                    indexed.index = result.count + 1
                    result.append(indexed)
                }
                return
            }
            var indexed = cue
            indexed.index = result.count + 1
            result.append(indexed)
        }

        func flush() {
            guard let first = bucket.first, let last = bucket.last else { return }
            var joined = joinWordsSmartly(bucket.map(\.word))
            if joined.hasPrefix("- ") {
                joined = String(joined.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            if !joined.isEmpty {
                let isCJK = usesUnspacedScript(joined)
                let limit = isCJK ? cjkMaxChars : maxSourceChars
                let isShortOrphan = isCJK
                    ? (joined.count <= 4 || (last.endMs - first.startMs) < 360)
                    : (bucket.count == 1 && joined.count <= 10)
                let prevEndsHardPunct: Bool = {
                    guard let pLast = result.last?.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).last else { return false }
                    return ".?!。？！".contains(pLast)
                }()
                let crossScriptFromPrev: Bool = {
                    guard let pText = result.last?.sourceText else { return false }
                    return isDistinctScriptBoundary(pText, joined)
                }()
                let maxOrphanGapMs = (isCJK && !crossScriptFromPrev && !prevEndsHardPunct && (result.last?.sourceText.count ?? 99) <= 8) ? 650 : 280
                // Avoid tiny orphan cues (e.g. "month.", "来的。", or 0.30s Japanese question predicate "見える?") when they cleanly close the previous cue,
                // while NEVER gluing distinct language scripts across an audible pause (e.g. English "OK" + 600ms pause + Japanese "本当").
                if isShortOrphan,
                   let prev = result.last,
                   !(crossScriptFromPrev && (first.startMs - prev.endMs) >= 220),
                   !prevEndsHardPunct || (first.startMs - prev.endMs) <= 180,
                   (first.startMs - prev.endMs) <= maxOrphanGapMs,
                   (last.endMs - prev.startMs) <= maxDurationMs + 800,
                   (prev.sourceText.count + (isCJK ? 0 : 1) + joined.count) <= limit + (isCJK ? 2 : 6) {
                    var merged = prev
                    merged.endMs = max(merged.endMs, last.endMs)
                    merged.sourceText = joinWordsSmartly([merged.sourceText, joined])
                    merged.words.append(contentsOf: bucket)
                    result[result.count - 1] = merged
                } else {
                    let cue = SubtitleCue(
                        index: result.count + 1,
                        startMs: first.startMs,
                        endMs: max(first.startMs + 280, last.endMs),
                        sourceText: joined,
                        words: bucket
                    )
                    appendCueOrSplit(cue, isCJK: isCJK)
                }
            }
            bucket.removeAll(keepingCapacity: true)
        }

        for word in sorted {
            if let prev = bucket.last {
                let gap = word.startMs - prev.endMs
                let currentText = joinWordsSmartly(bucket.map(\.word))
                let candidateText = joinWordsSmartly(bucket.map(\.word) + [word.word])
                let isCJKCandidate = usesUnspacedScript(candidateText)
                let effectiveMaxChars = isCJKCandidate ? cjkMaxChars : maxSourceChars
                let spanMs = word.endMs - bucket[0].startMs
                let prevEndsSentence = prev.word.hasSuffix(".") || prev.word.hasSuffix("?") || prev.word.hasSuffix("!") ||
                    prev.word.hasSuffix("。") || prev.word.hasSuffix("？") || prev.word.hasSuffix("！") ||
                    prev.word.hasSuffix(";") || prev.word.hasSuffix("；")
                let prevSoftBreak = prev.word.hasSuffix(",") || prev.word.hasSuffix("，") || prev.word.hasSuffix("、") ||
                    prev.word.hasSuffix(":") || prev.word.hasSuffix("：")
                let crossScript = isDistinctScriptBoundary(currentText, word.word)
                let minSplitGap: Int = {
                    if crossScript {
                        return min(pauseGapMs, 260)
                    }
                    if isCJKCandidate && !prevEndsSentence && currentText.count <= 4 && candidateText.count <= effectiveMaxChars {
                        return max(pauseGapMs, 750)
                    }
                    return pauseGapMs
                }()

                if prevEndsSentence || gap >= minSplitGap || spanMs > maxDurationMs {
                    flush()
                } else if isCJKCandidate {
                    // For CJK: break cleanly at commas/clauses once the left clause is meaningful (>= 42% of line limit or >= 5 chars),
                    // and avoid blind mid-word truncation by buffering up to ~2.2x line limit until a clause/breath boundary,
                    // then letting word-boundary NLTokenizer split it symmetrically inside `flush()`.
                    let softFlushFloor = max(5, Int(Double(effectiveMaxChars) * 0.42))
                    let softBufferCeiling = max(effectiveMaxChars + 10, min(34, effectiveMaxChars * 2 + 4))
                    if prevSoftBreak && (currentText.count >= softFlushFloor || candidateText.count > effectiveMaxChars) {
                        flush()
                    } else if candidateText.count > softBufferCeiling {
                        flush()
                    }
                } else if candidateText.count > effectiveMaxChars {
                    flush()
                } else if prevSoftBreak && candidateText.count > Int(Double(effectiveMaxChars) * 0.72) {
                    flush()
                }
            }
            bucket.append(word)
        }
        flush()
        return fixOverlaps(result, minGapMs: 40)
    }

    // Keep kana attached when assembling Japanese ASR. Subtitle language
    // detection must still distinguish Japanese originals from Chinese targets.
    static func usesUnspacedScript(_ text: String) -> Bool {
        SubtitleCodec.containsCJK(text) || text.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) }
    }

    public static func joinWordsSmartly(_ tokens: [String]) -> String {
        var out = ""
        for raw in tokens {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { continue }
            if out.isEmpty {
                out = t
                continue
            }
            let prevIsCJK = out.last.map { usesUnspacedScript(String($0)) } ?? false
            let curIsCJK = t.first.map { usesUnspacedScript(String($0)) } ?? false
            let curIsPunct = [",", ".", "!", "?", ";", ":", "，", "。", "！", "？", "；", "：", "'", "’"].contains(where: { t.hasPrefix($0) })
            if prevIsCJK || curIsCJK || curIsPunct {
                out += t
            } else {
                out += " " + t
            }
        }
        return out
    }

    // MARK: Forced Alignment Snap to VAD Speech Boundaries

    public static func snapCuesToWaveformVAD(
        cues: [SubtitleCue],
        waveform: WaveformData,
        maxSnapWindowMs: Int = 260
    ) -> [SubtitleCue] {
        guard !waveform.speechRegionsMs.isEmpty else { return cues }
        var updated = cues
        for i in updated.indices {
            let s = updated[i].startMs
            let e = updated[i].endMs
            if let nearestStart = waveform.speechRegionsMs.map(\.0).min(by: { abs($0 - s) < abs($1 - s) }),
               abs(nearestStart - s) <= maxSnapWindowMs {
                let candidate = max(0, nearestStart - 30)
                if candidate < e - 240 {
                    updated[i].startMs = candidate
                }
            }
            if let nearestEnd = waveform.speechRegionsMs.map(\.1).min(by: { abs($0 - e) < abs($1 - e) }),
               abs(nearestEnd - e) <= maxSnapWindowMs {
                let candidate = nearestEnd + 40
                if candidate > updated[i].startMs + 240 {
                    updated[i].endMs = candidate
                }
            }
        }
        return fixOverlaps(updated, minGapMs: 40)
    }

    // MARK: Quality Control Inspection

    public static func evaluateQC(
        cues: [SubtitleCue],
        preset: SubtitleStylePreset,
        videoWidth: Int = 1920,
        videoHeight: Int = 1080
    ) -> (cues: [SubtitleCue], summary: QCSummary) {
        let safeW = max(2, videoWidth & ~1)
        let safeH = max(2, videoHeight & ~1)
        let canvas = CGSize(width: safeW, height: safeH)
        let placement = SubtitlePlacement(canvas: canvas, preset: preset)
        let scale = CGFloat(min(safeW, safeH)) / 1080.0

        var out = cues
        var widthOverflow = 0, charOnly = 0, zhLong = 0, srcLong = 0, overlap = 0, short = 0, highCPS = 0, gloss = 0, needsRev = 0

        func trackWidths(_ raw: String, style: TrackStyle) -> (naturalOverflows: Bool, renderedOverflows: Bool) {
            let text = SubtitleCodec.formatDisplayText(raw, punctuation: preset.punctuationStyle)
            guard style.enabled, !text.isEmpty else { return (false, false) }
            let layout = SubtitleFrameRenderer.lineLayout(
                text,
                style: style,
                scale: scale,
                maxWidth: placement.layoutWidth(fit: false),
                fit: false
            )
            let natOv = placement.overflow(for: layout.naturalWidthWithOutline)
            let renOv = placement.overflow(for: layout.widthWithOutline)
            return (natOv.left > 0 || natOv.right > 0, renOv.left > 0 || renOv.right > 0)
        }

        for i in out.indices {
            // Preserve user/glossary flags while recalculating mechanical QC flags
            var flags: Set<CueFlag> = out[i].flags.intersection([.glossaryAffected, .suspectedHallucination])
            if out[i].effectiveReviewState == .needsPolishReview {
                flags.insert(.needsReview)
                needsRev += 1
            } else if out[i].flags.contains(.needsReview) && out[i].effectiveReviewState != .aiPolished && out[i].effectiveReviewState != .humanConfirmed {
                flags.insert(.needsReview)
                needsRev += 1
            }

            let zh = out[i].targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            let src = out[i].sourceText.trimmingCharacters(in: .whitespacesAndNewlines)

            let topText = preset.swapTrackOrder ? src : zh
            let bottomText = preset.swapTrackOrder ? zh : src
            let topWidth = trackWidths(topText, style: preset.chineseTop)
            let botWidth = trackWidths(bottomText, style: preset.originalBottom)
            let anyPxOver = topWidth.renderedOverflows || botWidth.renderedOverflows
            let zhNaturalOver = preset.swapTrackOrder ? botWidth.naturalOverflows : topWidth.naturalOverflows
            let srcNaturalOver = preset.swapTrackOrder ? topWidth.naturalOverflows : botWidth.naturalOverflows

            if anyPxOver {
                flags.insert(.widthOverflow)
                widthOverflow += 1
            }

            var hasCharWarn = false
            if !zh.isEmpty && (zh.count > preset.maxChineseCharsPerLine || zhNaturalOver) {
                flags.insert(.zhTooLong)
                zhLong += 1
                hasCharWarn = true
            }
            if !src.isEmpty && (src.count > preset.maxSourceCharsPerLine || srcNaturalOver) {
                flags.insert(.srcTooLong)
                srcLong += 1
                hasCharWarn = true
            }
            if hasCharWarn && !anyPxOver {
                charOnly += 1
            }

            if out[i].durationMs < 750 {
                flags.insert(.tooShort)
                short += 1
            }
            let cps = Double(max(zh.count, src.count / 2)) / max(0.3, out[i].durationSeconds)
            if cps > 11.5 {
                flags.insert(.highCPS)
                highCPS += 1
            }
            if i + 1 < out.count && out[i].endMs > out[i + 1].startMs {
                flags.insert(.overlap)
                overlap += 1
            }
            if flags.contains(.glossaryAffected) {
                gloss += 1
            }

            out[i].flags = flags
            out[i].index = i + 1
        }

        let summary = QCSummary(
            totalCues: out.count,
            widthOverflowCount: widthOverflow,
            charLengthOnlyCount: charOnly,
            zhTooLongCount: zhLong,
            srcTooLongCount: srcLong,
            overlapCount: overlap,
            tooShortCount: short,
            highCPSCount: highCPS,
            glossaryAffectedCount: gloss,
            needsPolishReviewCount: needsRev
        )
        return (out, summary)
    }

    // MARK: Overlap Fix, Smart Split & Merge

    public static func fixOverlaps(_ cues: [SubtitleCue], minGapMs: Int = 40) -> [SubtitleCue] {
        guard !cues.isEmpty else { return [] }
        var sorted = cues.sorted { $0.startMs < $1.startMs }
        for i in 0..<(sorted.count - 1) {
            let nextStart = sorted[i + 1].startMs
            if sorted[i].endMs > nextStart - minGapMs {
                let clamped = max(sorted[i].startMs + 200, nextStart - minGapMs)
                sorted[i].endMs = clamped
                if sorted[i + 1].startMs < sorted[i].endMs + minGapMs {
                    sorted[i + 1].startMs = sorted[i].endMs + minGapMs
                    sorted[i + 1].endMs = max(sorted[i + 1].startMs + 200, sorted[i + 1].endMs)
                }
            }
        }
        for i in sorted.indices { sorted[i].index = i + 1 }
        return sorted
    }

    public static func splitCue(_ cue: SubtitleCue, atMs: Int? = nil, targetMaxChars: Int? = nil) -> [SubtitleCue] {
        let wordsMatchSource = cue.words.count >= 2 && joinWordsSmartly(cue.words.map(\.word)) == cue.sourceText
        let minSplitMs = cue.startMs + 160
        let maxSplitMs = max(minSplitMs, cue.endMs - 160)

        var wordsA: [WordTiming] = []
        var wordsB: [WordTiming] = []
        let srcA: String
        let srcB: String
        let midMs: Int

        if let atMs, atMs > cue.startMs + 160 && atMs < cue.endMs - 160 {
            midMs = atMs
            wordsA = cue.words.filter { $0.startMs < midMs }
            wordsB = cue.words.filter { $0.startMs >= midMs }
            let useWordBoundary = wordsMatchSource && !wordsA.isEmpty && !wordsB.isEmpty
            let pair = useWordBoundary
                ? (joinWordsSmartly(wordsA.map(\.word)), joinWordsSmartly(wordsB.map(\.word)))
                : splitTextBalanced(cue.sourceText, targetMaxChars: targetMaxChars)
            srcA = pair.0
            srcB = pair.1
        } else if wordsMatchSource {
            let desiredCharOffset = bestSplitCharOffset(in: cue.sourceText, targetMaxChars: targetMaxChars)
            let pivot = bestWordPivot(words: cue.words, targetCharOffset: desiredCharOffset)
            wordsA = Array(cue.words[0..<pivot])
            wordsB = Array(cue.words[pivot...])
            srcA = joinWordsSmartly(wordsA.map(\.word))
            srcB = joinWordsSmartly(wordsB.map(\.word))
            let wordStartMs = cue.words[pivot].startMs
            let prevEndMs = cue.words[pivot - 1].endMs
            let naturalMid = max(prevEndMs, wordStartMs)
            if naturalMid > cue.startMs + 160 && naturalMid < cue.endMs - 160 {
                midMs = naturalMid
            } else {
                let totalLen = max(1, srcA.count + srcB.count)
                let prop = cue.startMs + Int((Double(cue.endMs - cue.startMs) * Double(srcA.count) / Double(totalLen)).rounded())
                midMs = max(minSplitMs, min(maxSplitMs, prop))
            }
        } else {
            let pair = splitTextBalanced(cue.sourceText, targetMaxChars: targetMaxChars)
            srcA = pair.0
            srcB = pair.1
            let totalLen = max(1, srcA.count + srcB.count)
            let prop = cue.startMs + Int((Double(cue.endMs - cue.startMs) * Double(srcA.count) / Double(totalLen)).rounded())
            midMs = max(minSplitMs, min(maxSplitMs, prop))
            wordsA = cue.words.filter { $0.startMs < midMs }
            wordsB = cue.words.filter { $0.startMs >= midMs }
        }

        let zhA: String
        let zhB: String
        if !cue.targetText.isEmpty && cue.targetText == cue.sourceText {
            zhA = srcA
            zhB = srcB
        } else {
            let pair = splitTextBalanced(cue.targetText, targetMaxChars: targetMaxChars)
            zhA = pair.0
            zhB = pair.1
        }

        let lineageOrigins = cue.lineageCueIds
        let parentSpans = cue.receiptSpanKeys
        let first = SubtitleCue(
            index: cue.index,
            startMs: cue.startMs,
            endMs: max(cue.startMs + 160, midMs - 20),
            sourceText: srcA,
            targetText: zhA,
            words: wordsA,
            flags: cue.flags.intersection([.suspectedHallucination]),
            lastEngineUsed: cue.lastEngineUsed,
            verticalOffsetAt1080p: cue.verticalOffsetAt1080p,
            originCueIds: lineageOrigins,
            originContentSpans: parentSpans,
            splitPartIndex: 0
        )
        let second = SubtitleCue(
            index: cue.index + 1,
            startMs: max(first.endMs + 40, midMs + 20),
            endMs: max(midMs + 200, cue.endMs),
            sourceText: srcB,
            targetText: zhB,
            words: wordsB,
            flags: cue.flags.intersection([.suspectedHallucination]),
            lastEngineUsed: cue.lastEngineUsed,
            verticalOffsetAt1080p: cue.verticalOffsetAt1080p,
            originCueIds: lineageOrigins,
            originContentSpans: parentSpans,
            splitPartIndex: 1
        )
        return [first, second]
    }

    private enum ScriptFamily {
        case latin
        case cjkOrKana
        case hangul
        case neutral
    }

    private static func dominantScriptFamily(of text: String) -> ScriptFamily {
        var hasCJKOrKana = false
        var hasHangul = false
        var hasLatin = false
        for s in text.unicodeScalars {
            let v = s.value
            if (0x3040...0x30FF).contains(v) || (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
                hasCJKOrKana = true
            } else if (0xAC00...0xD7AF).contains(v) || (0x1100...0x11FF).contains(v) {
                hasHangul = true
            } else if (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) || (0xC0...0x24F).contains(v) {
                hasLatin = true
            }
        }
        if hasCJKOrKana && !hasHangul { return .cjkOrKana }
        if hasHangul && !hasCJKOrKana { return .hangul }
        if hasCJKOrKana { return .cjkOrKana }
        if hasLatin { return .latin }
        return .neutral
    }

    private static func isDistinctScriptBoundary(_ left: String, _ right: String) -> Bool {
        let lf = dominantScriptFamily(of: left)
        let rf = dominantScriptFamily(of: right)
        return lf != .neutral && rf != .neutral && lf != rf
    }

    public static func mergeCues(_ a: SubtitleCue, _ b: SubtitleCue) -> SubtitleCue {
        SmartCueMerger.mergePair(a, b)
    }

    /// Collapses any stray line breaks into a clean single line (no extra spaces inserted between CJK characters).
    public static func sanitizeSingleLine(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let parts = trimmed
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard parts.count > 1 else {
            return parts.first?.replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression) ?? ""
        }
        var merged = parts[0]
        for next in parts.dropFirst() {
            let prevCJK = merged.last.map { usesUnspacedScript(String($0)) } ?? false
            let nextCJK = next.first.map { usesUnspacedScript(String($0)) } ?? false
            if prevCJK && nextCJK {
                merged += next
            } else {
                merged += " " + next
            }
        }
        return merged.replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
    }

    public static func splitAllOverlongCues(
        _ cues: [SubtitleCue], preset: SubtitleStylePreset, videoWidth: Int? = nil, videoHeight: Int? = nil
    ) -> [SubtitleCue] {
        var current = cues.map { cue -> SubtitleCue in
            var copy = cue
            copy.sourceText = sanitizeSingleLine(copy.sourceText)
            copy.targetText = sanitizeSingleLine(copy.targetText)
            return copy
        }
        // Up to 3 passes so very long blocks (e.g. 120+ chars) split cleanly into single-line cues
        for _ in 0..<3 {
            var nextPass: [SubtitleCue] = []
            var didSplit = false
            for cue in current {
                let isCJKSrc = SubtitleCodec.containsCJK(cue.sourceText)
                let srcLimit = isCJKSrc
                    ? max(12, preset.maxChineseCharsPerLine)
                    : preset.maxSourceCharsPerLine
                let tooWide: Bool
                if let width = videoWidth, let height = videoHeight, width > 0, height > 0 {
                    let canvas = CGSize(width: max(2, width & ~1), height: max(2, height & ~1))
                    let placement = SubtitlePlacement(canvas: canvas, preset: preset)
                    let scale = min(canvas.width, canvas.height) / 1080
                    let lines = SubtitleCodec.resolveVisibleTracks(for: cue, preset: preset, mode: .bilingual)
                    func tooLong(_ text: String, _ style: TrackStyle) -> Bool {
                        guard !text.isEmpty else { return false }
                        let layout = SubtitleFrameRenderer.lineLayout(text, style: style, scale: scale,
                            maxWidth: .greatestFiniteMagnitude, fit: false)
                        return layout.naturalWidthWithOutline > placement.safeWidth
                    }
                    tooWide = tooLong(lines.topText, preset.chineseTop) || tooLong(lines.bottomText, preset.originalBottom)
                } else {
                    tooWide = false
                }
                let needSplit = tooWide || cue.targetText.count > preset.maxChineseCharsPerLine ||
                    cue.sourceText.count > srcLimit
                let minDurForSplit = (isCJKSrc && cue.sourceText.count >= srcLimit + 3) ? 950 : 1400
                if needSplit && cue.durationMs >= minDurForSplit {
                    let targetMax = isCJKSrc ? preset.maxChineseCharsPerLine : preset.maxSourceCharsPerLine
                    let parts = splitCue(cue, targetMaxChars: targetMax)
                    if parts.count == 2 && !parts[0].sourceText.isEmpty && !parts[1].sourceText.isEmpty {
                        nextPass.append(contentsOf: parts)
                        didSplit = true
                        continue
                    }
                }
                nextPass.append(cue)
            }
            current = nextPass
            if !didSplit { break }
        }
        return fixOverlaps(current, minGapMs: 40)
    }

    public static func findCuesAffectedByGlossary(cues: [SubtitleCue], term: String, caseSensitive: Bool = false) -> [UUID] {
        let clean = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return [] }
        return cues.compactMap { cue in
            matchesGlossaryTerm(clean, in: cue.sourceText, caseSensitive: caseSensitive) ? cue.id : nil
        }
    }

    /// Respect Latin term boundaries without requiring spaces around Chinese text.
    public static func matchesGlossaryTerm(_ term: String, in text: String, caseSensitive: Bool = false) -> Bool {
        let clean = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = clean.first, let last = clean.last else { return false }
        func isWord(_ c: Character) -> Bool {
            c.isASCII && (c.isLetter || c.isNumber || c == "_")
        }
        let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        var cursor = text.startIndex
        while cursor < text.endIndex,
              let r = text.range(of: clean, options: options, range: cursor..<text.endIndex) {
            let left = isWord(first) && r.lowerBound != text.startIndex && isWord(text[text.index(before: r.lowerBound)])
            let right = isWord(last) && r.upperBound != text.endIndex && isWord(text[r.upperBound])
            if !left && !right { return true }
            cursor = text.index(after: r.lowerBound)
        }
        return false
    }

    private static let majorBreakPuncts: Set<Character> = ["。", "！", "？", "；", ".", "!", "?", ";"]
    private static let clauseBreakPuncts: Set<Character> = ["，", "、", "：", ",", ":", "—"]
    private static let closingPuncts: Set<Character> = [
        "，", "。", "！", "？", "、", "；", "：", ",", ".", "!", "?", ";", ":", "…", "”", "’", "」", "』", "）", ")", "]", "%", "％",
    ]
    private static let openingPuncts: Set<Character> = ["“", "‘", "「", "『", "（", "(", "["]
    private static let danglingCJKStarts: Set<Character> = [
        "了", "的", "地", "得", "着", "过", "啊", "吗", "呢", "吧", "呀", "嘛", "哦", "啦", "么", "们",
        "来", "去", "上", "下", "条", "个", "块", "元", "次", "天", "年", "人", "时", "分", "秒",
        "万", "千", "百", "亿", "倍",
    ]
    private static let danglingCJKEnds: Set<Character> = [
        "不", "很", "太", "最", "更", "就", "都", "也", "还", "再", "在", "把", "被", "给", "让", "对",
        "向", "从", "和", "与", "跟", "或", "的", "地", "得", "一", "二", "两", "三", "四", "五", "六",
        "七", "八", "九", "十", "几", "半", "每", "这", "那",
    ]

    private static func isASCIIWordChar(_ c: Character) -> Bool {
        c.isASCII && (c.isLetter || c.isNumber || c == "+" || c == "_" || c == "%" || c == ".")
    }

    private static func chineseWordBoundaries(in text: String) -> Set<Int> {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        tokenizer.setLanguage(.simplifiedChinese)
        var offsets: Set<Int> = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let startOff = text.distance(from: text.startIndex, to: range.lowerBound)
            let endOff = text.distance(from: text.startIndex, to: range.upperBound)
            offsets.insert(startOff)
            offsets.insert(endOff)
            return true
        }
        return offsets
    }

    private static func bestWordPivot(words: [WordTiming], targetCharOffset: Int) -> Int {
        guard words.count >= 2 else { return 1 }
        var bestIdx = max(1, words.count / 2)
        var bestDist = Int.max
        var prefix: [String] = []
        prefix.reserveCapacity(words.count)
        for i in 0..<(words.count - 1) {
            prefix.append(words[i].word)
            let len = joinWordsSmartly(prefix).count
            let dist = abs(len - targetCharOffset)
            if dist < bestDist {
                bestDist = dist
                bestIdx = i + 1
            }
        }
        return bestIdx
    }

    /// Selects a natural character split index respecting sentence/clause punctuation first,
    /// then Apple `NLTokenizer` Chinese word boundaries (or Latin whitespace), never slicing mid-word.
    public static func bestSplitCharOffset(in text: String, targetMaxChars: Int? = nil) -> Int {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let chars = Array(trimmed)
        let n = chars.count
        guard n >= 4 else { return max(1, n / 2) }
        if n == 4 { return 2 }

        let mid = n / 2
        let isCJK = usesUnspacedScript(trimmed)
        let wordBounds: Set<Int> = isCJK ? chineseWordBoundaries(in: trimmed) : []

        var bestIdx: Int? = nil
        var bestScore = -1_000_000.0

        for i in 2...(n - 2) {
            let prev = chars[i - 1]
            let next = chars[i]

            // Never break right before closing punctuation or after opening quotes/brackets
            if closingPuncts.contains(next) || openingPuncts.contains(prev) { continue }
            // Never split inside ASCII/number/brand tokens like "DOU+", "24", "15%", "4.5"
            if isASCIIWordChar(prev) && isASCIIWordChar(next) { continue }

            let distFromMid = abs(i - mid)
            let leftLen = i
            let rightLen = n - i
            let minSide = min(leftLen, rightLen)
            var score = 0.0

            if majorBreakPuncts.contains(prev) {
                score = 1000.0 - Double(distFromMid) * 8.0
            } else if clauseBreakPuncts.contains(prev) {
                score = 720.0 - Double(distFromMid) * 10.0
            } else if isCJK {
                if wordBounds.contains(i) {
                    score = 320.0 - Double(distFromMid) * 12.0
                } else {
                    // Splitting mid-word is heavily penalized so intact words like 老板/半小时/耐心/抖加 stay together
                    score = -260.0 - Double(distFromMid) * 16.0
                }
                if danglingCJKStarts.contains(next) {
                    score -= 220.0
                }
                if danglingCJKEnds.contains(prev) {
                    score -= 170.0
                }
            } else {
                if prev == " " {
                    score = 320.0 - Double(distFromMid) * 10.0
                } else {
                    score = -300.0 - Double(distFromMid) * 16.0
                }
            }

            if let limit = targetMaxChars, limit >= 6 {
                if leftLen <= limit && rightLen <= limit {
                    score += 95.0
                } else if leftLen <= limit || rightLen <= limit {
                    score += 25.0
                }
            }

            if n >= 8 && minSide <= 2 {
                score -= 210.0
            } else if n >= 12 && minSide <= 3 && !majorBreakPuncts.contains(prev) && !clauseBreakPuncts.contains(prev) {
                score -= 80.0
            }

            if score > bestScore {
                bestScore = score
                bestIdx = i
            }
        }

        return bestIdx ?? mid
    }

    public static func splitTextBalanced(_ text: String, targetMaxChars: Int? = nil) -> (String, String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4 else { return (trimmed, "") }
        let chars = Array(trimmed)
        if chars.count == 4 {
            return (String(chars.prefix(2)).trimmingCharacters(in: .whitespaces),
                    String(chars.suffix(2)).trimmingCharacters(in: .whitespaces))
        }
        let splitAt = bestSplitCharOffset(in: trimmed, targetMaxChars: targetMaxChars)
        let left = String(chars[0..<splitAt]).trimmingCharacters(in: .whitespacesAndNewlines)
        let right = String(chars[splitAt...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (left, right)
    }
}
