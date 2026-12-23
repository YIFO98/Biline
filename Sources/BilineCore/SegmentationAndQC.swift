import Foundation
import CoreText
import CoreGraphics
import AppKit

// MARK: - Smart Segmentation, Forced Alignment & Subtitle Edit Level QC

public struct QCSummary: Sendable {
    public var totalCues: Int
    public var zhTooLongCount: Int
    public var srcTooLongCount: Int
    public var overlapCount: Int
    public var tooShortCount: Int
    public var highCPSCount: Int
    public var glossaryAffectedCount: Int

    public init(
        totalCues: Int = 0,
        zhTooLongCount: Int = 0,
        srcTooLongCount: Int = 0,
        overlapCount: Int = 0,
        tooShortCount: Int = 0,
        highCPSCount: Int = 0,
        glossaryAffectedCount: Int = 0
    ) {
        self.totalCues = totalCues
        self.zhTooLongCount = zhTooLongCount
        self.srcTooLongCount = srcTooLongCount
        self.overlapCount = overlapCount
        self.tooShortCount = tooShortCount
        self.highCPSCount = highCPSCount
        self.glossaryAffectedCount = glossaryAffectedCount
    }

    public var totalIssueCues: Int {
        zhTooLongCount + srcTooLongCount + overlapCount + tooShortCount + highCPSCount + glossaryAffectedCount
    }
}

public enum SegmentationAndQC {

    // MARK: CoreText Visual Width Measurement

    public static func measureTextWidth(_ text: String, style: TrackStyle, videoWidth: Int, videoHeight: Int) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let scale = Double(min(videoWidth, videoHeight)) / 1080.0
        let fontSize = CGFloat(max(14.0, style.fontSizeAt1080p * scale))
        let font = resolveNSFont(name: style.fontName, size: fontSize, weight: style.fontWeight)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .kern: CGFloat(style.letterSpacing * scale),
        ]
        let attr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attr)
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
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
        var result: [SubtitleCue] = []
        var bucket: [WordTiming] = []

        func flush() {
            guard let first = bucket.first, let last = bucket.last else { return }
            var joined = joinWordsSmartly(bucket.map(\.word))
            if joined.hasPrefix("- ") {
                joined = String(joined.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            if !joined.isEmpty {
                // Avoid tiny 1-word orphan cues (e.g. "month." lasting 0.39s) when it cleanly closes the previous cue
                if bucket.count == 1,
                   joined.count <= 10,
                   let prev = result.last,
                   (first.startMs - prev.endMs) <= 250,
                   (last.endMs - prev.startMs) <= maxDurationMs + 800,
                   (prev.sourceText.count + 1 + joined.count) <= maxSourceChars + 6 {
                    var merged = prev
                    merged.endMs = max(merged.endMs, last.endMs)
                    merged.sourceText = joinWordsSmartly([merged.sourceText, joined])
                    merged.words.append(contentsOf: bucket)
                    result[result.count - 1] = merged
                } else {
                    result.append(SubtitleCue(
                        index: result.count + 1,
                        startMs: first.startMs,
                        endMs: max(first.startMs + 280, last.endMs),
                        sourceText: joined,
                        words: bucket
                    ))
                }
            }
            bucket.removeAll(keepingCapacity: true)
        }

        for word in sorted {
            if let prev = bucket.last {
                let gap = word.startMs - prev.endMs
                let candidateText = joinWordsSmartly(bucket.map(\.word) + [word.word])
                let isCJKCandidate = usesUnspacedScript(candidateText)
                let effectiveMaxChars = isCJKCandidate ? min(maxSourceChars, 26) : maxSourceChars
                let spanMs = word.endMs - bucket[0].startMs
                let prevEndsSentence = prev.word.hasSuffix(".") || prev.word.hasSuffix("?") || prev.word.hasSuffix("!") ||
                    prev.word.hasSuffix("。") || prev.word.hasSuffix("？") || prev.word.hasSuffix("！")
                let prevSoftBreak = prev.word.hasSuffix(",") || prev.word.hasSuffix("，") || prev.word.hasSuffix("、") ||
                    prev.word.hasSuffix(";") || prev.word.hasSuffix("；")
                let minSplitGap: Int = {
                    if isCJKCandidate && !prevEndsSentence && !prevSoftBreak && joinWordsSmartly(bucket.map(\.word)).count <= 4 {
                        return max(pauseGapMs, 750)
                    }
                    return pauseGapMs
                }()

                if prevEndsSentence || gap >= minSplitGap || candidateText.count > effectiveMaxChars || spanMs > maxDurationMs {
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
        let maxAllowedPixelWidth = CGFloat(videoWidth) * CGFloat(1.0 - preset.sideMarginRatio * 2.0)
        var out = cues
        var zhLong = 0, srcLong = 0, overlap = 0, short = 0, highCPS = 0, gloss = 0

        for i in out.indices {
            // Preserve user/glossary flags while recalculating mechanical QC flags
            var flags: Set<CueFlag> = out[i].flags.intersection([.glossaryAffected, .needsReview])

            let zh = out[i].targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            let src = out[i].sourceText.trimmingCharacters(in: .whitespacesAndNewlines)

            if !zh.isEmpty {
                let zhPx = measureTextWidth(zh, style: preset.chineseTop, videoWidth: videoWidth, videoHeight: videoHeight)
                if zh.count > preset.maxChineseCharsPerLine || zhPx > maxAllowedPixelWidth {
                    flags.insert(.zhTooLong)
                    zhLong += 1
                }
            }
            if !src.isEmpty {
                let srcPx = measureTextWidth(src, style: preset.originalBottom, videoWidth: videoWidth, videoHeight: videoHeight)
                if src.count > preset.maxSourceCharsPerLine || srcPx > maxAllowedPixelWidth {
                    flags.insert(.srcTooLong)
                    srcLong += 1
                }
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
            zhTooLongCount: zhLong,
            srcTooLongCount: srcLong,
            overlapCount: overlap,
            tooShortCount: short,
            highCPSCount: highCPS,
            glossaryAffectedCount: gloss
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

    public static func splitCue(_ cue: SubtitleCue, atMs: Int? = nil) -> [SubtitleCue] {
        let midMs: Int
        if let atMs, atMs > cue.startMs + 160 && atMs < cue.endMs - 160 {
            midMs = atMs
        } else if cue.words.count >= 2 {
            let pivot = cue.words.count / 2
            midMs = cue.words[pivot].startMs
        } else {
            midMs = (cue.startMs + cue.endMs) / 2
        }

        let wordsA = cue.words.filter { $0.startMs < midMs }
        let wordsB = cue.words.filter { $0.startMs >= midMs }
        // Never replace manually edited text with the older recognition result.
        let useWordBoundary = !wordsA.isEmpty && !wordsB.isEmpty
            && joinWordsSmartly(cue.words.map(\.word)) == cue.sourceText
        let (srcA, srcB) = useWordBoundary
            ? (joinWordsSmartly(wordsA.map(\.word)), joinWordsSmartly(wordsB.map(\.word)))
            : splitTextBalanced(cue.sourceText)
        let (zhA, zhB) = splitTextBalanced(cue.targetText)

        let first = SubtitleCue(
            index: cue.index,
            startMs: cue.startMs,
            endMs: max(cue.startMs + 160, midMs - 20),
            sourceText: srcA,
            targetText: zhA,
            words: wordsA,
            lastEngineUsed: cue.lastEngineUsed
        )
        let second = SubtitleCue(
            index: cue.index + 1,
            startMs: max(first.endMs + 40, midMs + 20),
            endMs: max(midMs + 200, cue.endMs),
            sourceText: srcB,
            targetText: zhB,
            words: wordsB,
            lastEngineUsed: cue.lastEngineUsed
        )
        return [first, second]
    }

    public static func mergeCues(_ a: SubtitleCue, _ b: SubtitleCue) -> SubtitleCue {
        let src = [a.sourceText, b.sourceText]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: SubtitleCodec.containsCJK(a.sourceText) ? "，" : " ")
        let tgt = [a.targetText, b.targetText]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "，")
        return SubtitleCue(
            index: min(a.index, b.index),
            startMs: min(a.startMs, b.startMs),
            endMs: max(a.endMs, b.endMs),
            sourceText: src,
            targetText: tgt,
            words: (a.words + b.words).sorted { $0.startMs < $1.startMs },
            lastEngineUsed: a.lastEngineUsed ?? b.lastEngineUsed
        )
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
                let srcLimit = SubtitleCodec.containsCJK(cue.sourceText)
                    ? max(16, preset.maxChineseCharsPerLine + 2)
                    : preset.maxSourceCharsPerLine
                let tooWide: Bool
                if let width = videoWidth, let height = videoHeight, width > 0, height > 0 {
                    let allowed = CGFloat(width) * CGFloat(1 - 2 * preset.sideMarginRatio)
                    tooWide = measureTextWidth(cue.sourceText, style: preset.originalBottom, videoWidth: width, videoHeight: height) > allowed ||
                        measureTextWidth(cue.targetText, style: preset.chineseTop, videoWidth: width, videoHeight: height) > allowed
                } else {
                    tooWide = false
                }
                let needSplit = tooWide || cue.targetText.count > preset.maxChineseCharsPerLine ||
                    cue.sourceText.count > srcLimit
                if needSplit && cue.durationMs >= 1400 {
                    let parts = splitCue(cue)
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

    private static func splitTextBalanced(_ text: String) -> (String, String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4 else { return (trimmed, "") }
        let chars = Array(trimmed)
        let mid = chars.count / 2
        // With four characters the old closed search interval was 2...1.
        if chars.count == 4 {
            return (String(chars.prefix(2)).trimmingCharacters(in: .whitespaces),
                    String(chars.suffix(2)).trimmingCharacters(in: .whitespaces))
        }

        // Prefer natural punctuation near the midpoint
        let puncts: Set<Character> = ["，", "。", "、", "；", "：", ",", ".", ";", "—", "-"]
        var bestIdx: Int?
        var bestDist = Int.max
        for i in max(2, mid - 8)...min(chars.count - 3, mid + 8) {
            if puncts.contains(chars[i]) {
                let d = abs(i - mid)
                if d < bestDist {
                    bestDist = d
                    bestIdx = i + 1
                }
            }
        }
        if bestIdx == nil && !SubtitleCodec.containsCJK(trimmed) {
            // Prefer whitespace boundary for non-CJK text
            for i in max(2, mid - 12)...min(chars.count - 3, mid + 12) where chars[i] == " " {
                let d = abs(i - mid)
                if d < bestDist {
                    bestDist = d
                    bestIdx = i + 1
                }
            }
        }
        let splitAt = bestIdx ?? mid
        let left = String(chars[0..<splitAt]).trimmingCharacters(in: .whitespacesAndNewlines)
        let right = String(chars[splitAt...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (left, right)
    }
}
