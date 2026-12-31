import Foundation
import CoreGraphics

// MARK: - Multi-Factor Smart Fragment Cue Merger & Reference Baseline Evaluator (P0-2)

public enum SmartMergeTier: String, Codable, Hashable, Sendable {
    case recommended = "recommended"
    case manualOptional = "manual_optional"
    case competingAlternative = "competing_alternative"

    public var label: String {
        switch self {
        case .recommended: return "推荐合并"
        case .manualOptional: return "长停顿 · 可手选"
        case .competingAlternative: return "相邻备选（互斥）"
        }
    }
}

public struct SmartMergeProposal: Identifiable, Hashable, Sendable {
    public var id: String { "\(leftCueId.uuidString)-\(rightCueId.uuidString)" }
    public let leftCueId: UUID
    public let rightCueId: UUID
    public let leftIndex: Int
    public let rightIndex: Int
    public let startMs: Int
    public let endMs: Int
    public let leftDurationMs: Int
    public let rightDurationMs: Int
    public let gapMs: Int
    public let leftSource: String
    public let rightSource: String
    public let leftTarget: String
    public let rightTarget: String
    public let mergedSource: String
    public let mergedTarget: String
    public let score: Double
    public let tier: SmartMergeTier
    public let reasons: [String]
    public let mergedCPS: Double
    public let maxTrackWidthRatio: Double
    public let overflowsSafeWidth: Bool
    public let recommendsLocalPolish: Bool

    public var isPreselectedByDefault: Bool {
        tier == .recommended && !overflowsSafeWidth
    }
}

public struct ReferenceBaselinePair: Hashable, Sendable {
    public let leftIndex: Int
    public let rightIndex: Int
    public let startMs: Int
    public let endMs: Int
    public let gapMs: Int
}

public enum SmartCueMerger {

    private static let sentenceEndChars: Set<Character> = [".", "!", "?", "。", "！", "？", "…"]
    private static let trailingClosers: Set<Character> = ["\"", "'", "”", "’", "）", ")", "]", "}", "」", "』"]
    private static let softBreakChars: Set<Character> = [",", ":", ";", "，", "、", "：", "；"]
    private static let allTrailingPuncts: Set<Character> = [
        "，", "。", "！", "？", "、", "；", "：", ",", ".", "!", "?", ";", ":", "…", "—", "-"
    ]
    private static let tightTargetEndings: Set<Character> = [
        "的", "地", "得", "在", "把", "被", "给", "让", "对", "向", "从", "和", "与", "跟", "或",
        "做", "用", "有", "是", "看", "买", "提", "说", "拍", "选", "办", "成", "进", "入", "到",
        "一", "两", "这", "那", "最", "更", "很", "太", "不", "没", "都", "也", "还", "再"
    ]

    private static let danglingEnglishWords: Set<String> = [
        "a", "an", "the", "to", "of", "in", "on", "for", "with", "at", "by", "from", "into", "onto", "about", "as",
        "and", "or", "but", "so", "because", "if", "when", "where", "while", "that", "which", "who", "whose", "what",
        "how", "my", "your", "his", "her", "its", "our", "their", "this", "these", "those", "some", "any", "no", "every",
        "own", "whole", "same", "one", "two", "10", "15", "40", "is", "are", "was", "were", "be", "been", "have", "has",
        "had", "do", "does", "did", "can", "could", "will", "would", "should", "can't", "won't", "don't", "didn't",
        "i've", "we've", "you've", "i'm", "you're", "it's", "that's", "there's", "got", "figure", "keep", "keeps",
        "looking", "going", "running", "selling", "deep", "fit", "you", "it", "ad"
    ]

    // MARK: 1. Reference Baseline Rule (`<750ms`, `gap <= 120ms`, `!endsSentenceInSource`)

    public static func endsSentenceInSource(_ source: String) -> Bool {
        var trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = trimmed.last, trailingClosers.contains(last) {
            trimmed.removeLast()
            trimmed = trimmed.trimmingCharacters(in: .whitespaces)
        }
        guard let last = trimmed.last else { return false }
        return sentenceEndChars.contains(last) || trimmed.hasSuffix("...")
    }

    public static func evaluateReferenceBaseline(cues: [SubtitleCue]) -> [ReferenceBaselinePair] {
        guard cues.count >= 2 else { return [] }
        var out: [ReferenceBaselinePair] = []
        for i in 0..<(cues.count - 1) {
            let a = cues[i]
            let b = cues[i + 1]
            let d1 = a.durationMs
            let d2 = b.durationMs
            let gap = b.startMs - a.endMs
            if (d1 < 750 || d2 < 750) && gap <= 120 && !endsSentenceInSource(a.sourceText) {
                out.append(ReferenceBaselinePair(
                    leftIndex: i,
                    rightIndex: i + 1,
                    startMs: a.startMs,
                    endMs: b.endMs,
                    gapMs: gap
                ))
            }
        }
        return out
    }

    // MARK: 2. Smart Bilingual Seam Joining (No Double Commas `"约会，，周五"`, Clean CJK/ASCII Spacing)

    public static func smartJoinSource(_ left: String, _ right: String) -> String {
        let a = SegmentationAndQC.sanitizeSingleLine(left)
        let b = SegmentationAndQC.sanitizeSingleLine(right)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        let leftCJK = a.last.map { SegmentationAndQC.usesUnspacedScript(String($0)) } ?? false
        let rightCJK = b.first.map { SegmentationAndQC.usesUnspacedScript(String($0)) } ?? false
        if leftCJK && rightCJK {
            if let last = a.last, allTrailingPuncts.contains(last) {
                return a + b
            }
            return a + "，" + b
        }
        return a + " " + b
    }

    public static func smartJoinTarget(
        _ left: String,
        _ right: String,
        sourceLeft: String = "",
        sourceRight: String = ""
    ) -> String {
        var a = SegmentationAndQC.sanitizeSingleLine(left)
        var b = SegmentationAndQC.sanitizeSingleLine(right)
        if a.isEmpty { return b }
        if b.isEmpty { return a }

        // Strip accidental leading comma/period on right half (`，周五` -> `周五`)
        while let first = b.first, (first == "，" || first == "," || first == "、") {
            b.removeFirst()
            b = b.trimmingCharacters(in: .whitespaces)
        }
        guard !b.isEmpty else { return a }

        let srcEndsHard = endsSentenceInSource(sourceLeft)
        let srcEndsSoft = sourceLeft.trimmingCharacters(in: .whitespacesAndNewlines).last.map { softBreakChars.contains($0) } ?? false

        if let last = a.last, allTrailingPuncts.contains(last) {
            // If fragment A ended with a premature Chinese period `。` even though sourceLeft wasn't sentence-final, soften it!
            if (last == "。" || last == ".") && !srcEndsHard {
                a.removeLast()
                if srcEndsSoft {
                    return normalizeCJKASCIISpacing(a + "，" + b)
                }
                return normalizeCJKASCIISpacing(joinTargetWithoutTrailingPunct(a, b, srcEndsHard: false, srcEndsSoft: false))
            }
            // If fragment A ended with a colon `：` before a short number/score (e.g. `总评：` + `8.5 分。` -> `总评 8.5 分。`), keep clean!
            if (last == "：" || last == ":") && b.count <= 8 {
                var stem = a
                stem.removeLast()
                return normalizeCJKASCIISpacing(stem + " " + b)
            }
            // Already has punctuation (e.g. `约会，` + `周五。` or `看见光泽没？` + `就一滴。` or `教育、` + `咨询。`) -> join directly without adding a second comma!
            return normalizeCJKASCIISpacing(a + b)
        }

        return normalizeCJKASCIISpacing(joinTargetWithoutTrailingPunct(a, b, srcEndsHard: srcEndsHard, srcEndsSoft: srcEndsSoft))
    }

    private static func joinTargetWithoutTrailingPunct(
        _ a: String,
        _ b: String,
        srcEndsHard: Bool,
        srcEndsSoft: Bool
    ) -> String {
        // Pure Latin target language (e.g. Chinese -> English translation)
        if !SubtitleCodec.containsCJK(a) && !SubtitleCodec.containsCJK(b) {
            return a + " " + b
        }
        if srcEndsHard {
            return a + "，" + b
        }
        // Short introductory lead-in like `所以` + `我做了个...` or `最后说说` + `竞争` or `在Upwork`
        if a.count <= 4 || b.count <= 3 {
            return a + b
        }
        if let lastA = a.last, tightTargetEndings.contains(lastA) {
            return a + b
        }
        if let firstB = b.first, (firstB == "的" || firstB == "了" || firstB == "着" || firstB == "过") {
            return a + b
        }
        // Both halves are independent clauses (or separated by comma/conjunction in source) -> join with single Chinese comma
        if srcEndsSoft || (a.count >= 6 && b.count >= 5) {
            return a + "，" + b
        }
        return a + b
    }

    private static func normalizeCJKASCIISpacing(_ text: String) -> String {
        let chars = Array(text)
        guard chars.count >= 2 else { return text }
        var out = ""
        out.reserveCapacity(chars.count + 4)
        func isCJK(_ c: Character) -> Bool {
            c.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }
        }
        func isASCIIAlnum(_ c: Character) -> Bool {
            c.isASCII && (c.isLetter || c.isNumber)
        }
        for i in 0..<chars.count {
            let cur = chars[i]
            if i > 0 {
                let prev = chars[i - 1]
                if (isCJK(prev) && isASCIIAlnum(cur)) || (isASCIIAlnum(prev) && isCJK(cur)) {
                    out.append(" ")
                }
            }
            out.append(cur)
        }
        return out.replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
    }

    /// Merges two adjacent cues while preserving provenance and setting accurate post-merge `CueReviewState` (P1-1).
    public static func mergePair(
        _ a: SubtitleCue,
        _ b: SubtitleCue,
        customTargetText: String? = nil,
        customSourceText: String? = nil
    ) -> SubtitleCue {
        let mergedSrc = customSourceText.map(SegmentationAndQC.sanitizeSingleLine) ?? smartJoinSource(a.sourceText, b.sourceText)
        let autoTarget = smartJoinTarget(a.targetText, b.targetText, sourceLeft: a.sourceText, sourceRight: b.sourceText)
        let mergedTgt = customTargetText.map(SegmentationAndQC.sanitizeSingleLine) ?? autoTarget

        let bothUntranslated = a.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && b.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let sanitizedCustom = customTargetText.map(SegmentationAndQC.sanitizeSingleLine)
        let userCustomizedTarget = sanitizedCustom != nil
            && !sanitizedCustom!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && sanitizedCustom! != autoTarget

        let nextReviewState: CueReviewState
        if mergedTgt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            nextReviewState = .untranslated
        } else if userCustomizedTarget {
            nextReviewState = .humanConfirmed
        } else if bothUntranslated {
            nextReviewState = .untranslated
        } else {
            nextReviewState = .needsPolishReview
        }

        let totalMergedCount = (a.mergeOrigin?.mergedCount ?? 1) + (b.mergeOrigin?.mergedCount ?? 1)
        let origin = CueMergeOrigin(
            mergedCount: totalMergedCount,
            leftStartMs: a.startMs,
            rightEndMs: b.endMs,
            leftOriginalTarget: a.targetText,
            rightOriginalTarget: b.targetText,
            leftWasPolished: a.isPolished,
            rightWasPolished: b.isPolished
        )

        var preservedFlags = a.flags.union(b.flags).intersection([.glossaryAffected, .suspectedHallucination])
        if nextReviewState == .needsPolishReview {
            preservedFlags.insert(.needsReview)
        }

        let mergedLineage = SubtitleCue.combinedLineageIds([a, b])

        return SubtitleCue(
            id: a.id,
            index: min(a.index, b.index),
            startMs: min(a.startMs, b.startMs),
            endMs: max(a.endMs, b.endMs),
            sourceText: mergedSrc,
            targetText: mergedTgt,
            words: (a.words + b.words).sorted { $0.startMs < $1.startMs },
            altTranslations: [:],
            flags: preservedFlags,
            lastEngineUsed: a.lastEngineUsed ?? b.lastEngineUsed,
            chunkHash: nil,
            isLocked: a.isLocked || b.isLocked,
            polishNote: nil,
            prePolishTargetText: nil,
            prePolishSourceText: nil,
            reviewStateOverride: nextReviewState,
            mergeOrigin: origin,
            originCueIds: mergedLineage,
            originContentSpans: Set(a.receiptSpanKeys + b.receiptSpanKeys).sorted()
        )
    }

    // MARK: 3. Multi-Factor Smart Merge Recommender with Weighted Non-Overlapping DP

    public static func recommendMerges(
        cues: [SubtitleCue],
        preset: SubtitleStylePreset = .warmAmberDefault,
        videoWidth: Int = 1920,
        videoHeight: Int = 1080
    ) -> [SmartMergeProposal] {
        guard cues.count >= 2 else { return [] }
        let safeW = max(1, Int(videoWidth) & ~1)
        let safeH = max(1, Int(videoHeight) & ~1)
        let canvas = CGSize(width: safeW, height: safeH)
        let placement = SubtitlePlacement(canvas: canvas, preset: preset)
        let scale = CGFloat(min(safeW, safeH)) / 1080.0

        struct ScoredCandidate {
            let leftIdx: Int
            let proposal: SmartMergeProposal
        }

        var rawCandidates: [ScoredCandidate] = []

        for i in 0..<(cues.count - 1) {
            if Task.isCancelled { return [] }
            let a = cues[i]
            let b = cues[i + 1]
            if a.isLocked || b.isLocked { continue }

            let srcA = a.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
            let srcB = b.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
            if srcA.isEmpty || srcB.isEmpty { continue }

            // Speaker turn / dialogue dash / language switch protection
            if hasSpeakerChangeMarker(srcA) || hasSpeakerChangeMarker(srcB) { continue }
            if hasDistinctNonLatinScriptSwitch(srcA, srcB) { continue }

            let d1 = a.durationMs
            let d2 = b.durationMs
            let gap = b.startMs - a.endMs
            if gap > 1_200 || gap < -250 { continue }

            let mergedSrc = smartJoinSource(srcA, srcB)
            let mergedTgt = smartJoinTarget(a.targetText, b.targetText, sourceLeft: srcA, sourceRight: srcB)

            let combZhUnits = visualCJKUnits(mergedTgt)
            if mergedSrc.count > 66 || combZhUnits > 28.0 { continue }

            let wordsA = latinWords(in: srcA)
            let wordsB = latinWords(in: srcB)
            let minDur = min(d1, d2)
            let minWords = min(max(1, wordsA.count), max(1, wordsB.count))
            let lastWordA = wordsA.last?.lowercased() ?? ""
            let endsHard = endsSentenceInSource(srcA)
            let endsSoft = srcA.last.map { softBreakChars.contains($0) } ?? false
            let splitProperNoun = !wordsA.isEmpty && !wordsB.isEmpty
                && (wordsA.last?.first?.isUppercase == true)
                && (wordsB.first?.first?.isUppercase == true)
                && !endsHard && !endsSoft

            var score = 0.0
            var reasons: [String] = []

            if !endsHard {
                if gap <= 120 && (d1 <= 780 || d2 <= 780) {
                    score += 55.0
                    reasons.append(d1 < d2 ? "前句仅 \(formatSec(d1)) 碎句" : "后句仅 \(formatSec(d2)) 碎尾")
                } else if gap <= 650 && endsSoft && (d1 <= 800 || d2 <= 760) && minWords <= 3 {
                    score += 52.0
                    reasons.append("短导语/列举并合（停顿 \(gap)ms）")
                }

                if danglingEnglishWords.contains(lastWordA) && gap <= 150 {
                    score += 22.0
                    reasons.append("句尾「\(wordsA.last ?? lastWordA)」语法未完结")
                }
                if splitProperNoun && gap <= 150 {
                    score += 26.0
                    reasons.append("专名「\(wordsA.last!) \(wordsB.first!)」被拆断")
                }
                if minWords <= 2 && minDur <= 620 && gap <= 620 {
                    score += 20.0
                    reasons.append("孤词碎片回归上下文")
                }

                // Do not force-merge an already comfortable full line with a medium 3+ word clause
                if mergedSrc.count >= 59 && minDur >= 600 && minWords >= 3 && !splitProperNoun {
                    score -= 40.0
                }
                // Short comma-terminated tail of cue i-1 (e.g. `content,`) belongs with i-1, not i+1!
                if endsSoft && gap <= 120 && d1 <= 600 && d2 >= 1_500 && i > 0 && !endsSentenceInSource(cues[i - 1].sourceText) {
                    score -= 40.0
                }
            } else {
                // Both sides are compact micro-sentences (e.g. `Learning curve.` + `About a day.`, or `See that shine?` + `Just one drop.`)
                if d1 <= 700 && d2 <= 820 && gap <= 1_100 && mergedSrc.count <= 36 && combZhUnits <= 15.0 {
                    if gap <= 800 {
                        score += 38.0
                        reasons.append("紧凑微短句并排（\(formatSec(d1))+\(formatSec(d2))）")
                    } else {
                        score += 28.0
                        reasons.append("停顿 \(formatSec(gap)) 微短句（可手选，默认不强并）")
                    }
                }
            }

            guard score >= 25.0 else { continue }
            // Only shape text that could qualify for a merge.
            let widthCheck = measurePairWidth(
                mergedSource: mergedSrc,
                mergedTarget: mergedTgt,
                preset: preset,
                placement: placement,
                scale: scale
            )
            if widthCheck.overflows { continue }
            let totalSec = max(0.3, Double(b.endMs - a.startMs) / 1000.0)
            let cps = Double(max(mergedTgt.count, mergedSrc.count / 2)) / totalSec
            let needsOrderPolish = detectsPotentialWordOrderInversion(sourceB: srcB, gapMs: gap, endsHard: endsHard)
            let baseTier: SmartMergeTier = score >= 35.0 ? .recommended : .manualOptional

            let prop = SmartMergeProposal(
                leftCueId: a.id,
                rightCueId: b.id,
                leftIndex: i,
                rightIndex: i + 1,
                startMs: a.startMs,
                endMs: b.endMs,
                leftDurationMs: d1,
                rightDurationMs: d2,
                gapMs: gap,
                leftSource: srcA,
                rightSource: srcB,
                leftTarget: a.targetText,
                rightTarget: b.targetText,
                mergedSource: mergedSrc,
                mergedTarget: mergedTgt,
                score: score,
                tier: baseTier,
                reasons: reasons.isEmpty ? ["短碎句上下文合并"] : reasons,
                mergedCPS: cps,
                maxTrackWidthRatio: widthCheck.maxRatio,
                overflowsSafeWidth: widthCheck.overflows,
                recommendsLocalPolish: needsOrderPolish
            )
            rawCandidates.append(ScoredCandidate(leftIdx: i, proposal: prop))
        }

        guard !rawCandidates.isEmpty else { return [] }

        // Weighted non-overlapping DP so competing neighbors (i-1, i) vs (i, i+1) NEVER auto-chain!
        let n = rawCandidates.count
        var dp = Array(repeating: 0.0, count: n + 1)
        var picked = Array(repeating: false, count: n)

        for k in 0..<n {
            let curLeft = rawCandidates[k].leftIdx
            var prev = k - 1
            while prev >= 0 && rawCandidates[prev].leftIdx >= curLeft - 1 {
                prev -= 1
            }
            let takeScore = rawCandidates[k].proposal.score + (prev >= 0 ? dp[prev + 1] : 0.0)
            if takeScore > dp[k] {
                dp[k + 1] = takeScore
                picked[k] = true
            } else {
                dp[k + 1] = dp[k]
            }
        }

        var winningIndices = Set<Int>()
        var cursor = n - 1
        while cursor >= 0 {
            if picked[cursor] {
                winningIndices.insert(cursor)
                let curLeft = rawCandidates[cursor].leftIdx
                cursor -= 1
                while cursor >= 0 && rawCandidates[cursor].leftIdx >= curLeft - 1 {
                    cursor -= 1
                }
            } else {
                cursor -= 1
            }
        }

        return rawCandidates.enumerated().map { offset, item in
            if winningIndices.contains(offset) {
                return item.proposal
            } else {
                let alt = item.proposal
                return SmartMergeProposal(
                    leftCueId: alt.leftCueId,
                    rightCueId: alt.rightCueId,
                    leftIndex: alt.leftIndex,
                    rightIndex: alt.rightIndex,
                    startMs: alt.startMs,
                    endMs: alt.endMs,
                    leftDurationMs: alt.leftDurationMs,
                    rightDurationMs: alt.rightDurationMs,
                    gapMs: alt.gapMs,
                    leftSource: alt.leftSource,
                    rightSource: alt.rightSource,
                    leftTarget: alt.leftTarget,
                    rightTarget: alt.rightTarget,
                    mergedSource: alt.mergedSource,
                    mergedTarget: alt.mergedTarget,
                    score: alt.score,
                    tier: .competingAlternative,
                    reasons: alt.reasons + ["与相邻合并组共用同一句，默认让位"],
                    mergedCPS: alt.mergedCPS,
                    maxTrackWidthRatio: alt.maxTrackWidthRatio,
                    overflowsSafeWidth: alt.overflowsSafeWidth,
                    recommendsLocalPolish: alt.recommendsLocalPolish
                )
            }
        }
    }

    /// Applies a set of non-overlapping selected `(leftCueId, rightCueId)` pairs in a single atomic pass,
    /// leaving all unselected cues 100% untouched (same UUID, text, timestamps, and `.aiPolished` markers).
    public static func applySelectedMerges(
        cues: [SubtitleCue],
        acceptedPairIds: Set<String>,
        customTargetsByPairId: [String: String] = [:]
    ) -> (cues: [SubtitleCue], mergedCount: Int) {
        let detailed = applySelectedMergesWithUndoGroups(
            cues: cues,
            acceptedPairIds: acceptedPairIds,
            customTargetsByPairId: customTargetsByPairId
        )
        return (detailed.cues, detailed.mergedCount)
    }

    public static func applySelectedMergesWithUndoGroups(
        cues: [SubtitleCue],
        acceptedPairIds: Set<String>,
        customTargetsByPairId: [String: String] = [:]
    ) -> (cues: [SubtitleCue], mergedCount: Int, undoGroups: [CueUndoReplacementGroup]) {
        guard cues.count >= 2, !acceptedPairIds.isEmpty else { return (cues, 0, []) }
        var output: [SubtitleCue] = []
        output.reserveCapacity(cues.count)
        var undoGroups: [CueUndoReplacementGroup] = []
        var mergedCount = 0
        var i = 0
        while i < cues.count {
            if i + 1 < cues.count {
                let left = cues[i]
                let right = cues[i + 1]
                let pairId = "\(left.id.uuidString)-\(right.id.uuidString)"
                if acceptedPairIds.contains(pairId) {
                    let customTgt = customTargetsByPairId[pairId]
                    let merged = mergePair(left, right, customTargetText: customTgt)
                    output.append(merged)
                    undoGroups.append(CueUndoReplacementGroup(
                        producedCueIds: [merged.id],
                        expectedProducedTexts: ["\(merged.sourceText)\n\(merged.targetText)"],
                        expectedProducedCues: [merged],
                        restoredCues: [left, right]
                    ))
                    mergedCount += 1
                    i += 2
                    continue
                }
            }
            output.append(cues[i])
            i += 1
        }
        for idx in output.indices {
            output[idx].index = idx + 1
        }
        return (output, mergedCount, undoGroups)
    }

    // MARK: Internal Helpers

    private static func measurePairWidth(
        mergedSource: String,
        mergedTarget: String,
        preset: SubtitleStylePreset,
        placement: SubtitlePlacement,
        scale: CGFloat
    ) -> (overflows: Bool, maxRatio: Double) {
        let safeAvail = max(1.0, placement.safeWidth)
        var overflows = false
        var maxRatio = 0.0

        func checkTrack(_ raw: String, style: TrackStyle) {
            let text = SubtitleCodec.formatDisplayText(raw, punctuation: preset.punctuationStyle)
            guard style.enabled, !text.isEmpty else { return }
            let layout = SubtitleFrameRenderer.lineLayout(
                text,
                style: style,
                scale: scale,
                maxWidth: .greatestFiniteMagnitude,
                fit: false
            )
            let totalW = layout.naturalWidthWithOutline
            let ov = placement.overflow(for: totalW)
            if ov.left > 0 || ov.right > 0 {
                overflows = true
            }
            maxRatio = max(maxRatio, Double(totalW / safeAvail))
        }

        checkTrack(preset.swapTrackOrder ? mergedSource : mergedTarget, style: preset.chineseTop)
        checkTrack(preset.swapTrackOrder ? mergedTarget : mergedSource, style: preset.originalBottom)
        return (overflows, maxRatio)
    }

    private static func visualCJKUnits(_ text: String) -> Double {
        var total = 0.0
        for scalar in text.unicodeScalars {
            total += scalar.value < 128 ? 0.52 : 1.0
        }
        return total
    }

    private static func latinWords(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: "[A-Za-z0-9']+") else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
            ns.substring(with: $0.range)
        }
    }

    private static func hasSpeakerChangeMarker(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        if t.hasPrefix("- ") || t.hasPrefix("—") || t.hasPrefix("―") || t.hasPrefix("– ")
            || t.hasPrefix(">>") || (t.hasPrefix("[") && (t.contains("]:") || t.contains("]："))) {
            return true
        }
        if t.hasPrefix("-"), t.count > 1 {
            let second = t[t.index(after: t.startIndex)]
            if !second.isNumber {
                return true
            }
        }
        // Detect explicit speaker labels with or without space after colon: "ALICE: Hi!", "ALICE:Hi!", "甲：你好！"
        if let regex = try? NSRegularExpression(pattern: #"^(?:[A-Z][A-Za-z0-9_ .-]{0,18}|[\p{Han}]{1,8})\s*[：:]\s*\S"#) {
            let ns = t as NSString
            if regex.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)) != nil {
                return true
            }
        }
        return false
    }

    private static func hasDistinctNonLatinScriptSwitch(_ a: String, _ b: String) -> Bool {
        let hangulA = a.unicodeScalars.contains { (0xAC00...0xD7AF).contains($0.value) }
        let hangulB = b.unicodeScalars.contains { (0xAC00...0xD7AF).contains($0.value) }
        if hangulA != hangulB { return true }
        let kanaA = a.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) }
        let kanaB = b.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) }
        if kanaA != kanaB { return true }
        let hanA = SubtitleCodec.containsCJK(a)
        let hanB = SubtitleCodec.containsCJK(b)
        return hanA != hanB
    }

    private static func detectsPotentialWordOrderInversion(sourceB: String, gapMs: Int, endsHard: Bool) -> Bool {
        guard !endsHard, gapMs <= 200 else { return false }
        let low = sourceB.lowercased()
        let timeOrPlacePrefixes = ["friday", "monday", "tuesday", "wednesday", "thursday", "saturday", "sunday",
                                   "today", "tomorrow", "yesterday", "in ", "on ", "at ", "for ", "from ", "with ", "because "]
        return timeOrPlacePrefixes.contains { low.hasPrefix($0) } || low.count <= 14
    }

    private static func formatSec(_ ms: Int) -> String {
        String(format: "%.2fs", Double(ms) / 1000.0)
    }
}
