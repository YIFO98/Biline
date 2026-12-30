import Foundation
import CoreGraphics

// MARK: - Optional Higgsfield Bilingual Master Preset & Pre-Export Occlusion / Integrity Inspector (P2)

public enum HiggsfieldExportPreset {
    public static let presetBadge = "Higgsfield 双语成片"

    /// Produces a project-local bilingual style (warm-amber Simplified Chinese on top, near-white original below, no black box)
    /// while preserving the project's existing layout geometry and NEVER mutating global presets or other projects.
    public static func projectScopedStyle(inheriting current: SubtitleStylePreset, isVertical: Bool) -> SubtitleStylePreset {
        var next = current
        let baseTemplate: SubtitleStylePreset = isVertical ? .verticalShortsPreset : .warmAmberDefault
        next.chineseTop.enabled = true
        next.chineseTop.colorHex = "#F6C95E"
        next.chineseTop.fontName = baseTemplate.chineseTop.fontName
        next.chineseTop.fontWeight = 600
        if next.chineseTop.fontSizeAt1080p < 32 || next.chineseTop.fontSizeAt1080p > 76 {
            next.chineseTop.fontSizeAt1080p = baseTemplate.chineseTop.fontSizeAt1080p
        }

        next.originalBottom.enabled = true
        next.originalBottom.colorHex = "#F4F2EC"
        next.originalBottom.fontName = baseTemplate.originalBottom.fontName
        next.originalBottom.fontWeight = 500
        if next.originalBottom.fontSizeAt1080p < 22 || next.originalBottom.fontSizeAt1080p > 56 {
            next.originalBottom.fontSizeAt1080p = baseTemplate.originalBottom.fontSizeAt1080p
        }

        next.swapTrackOrder = false
        next.hasBackgroundBox = false
        next.backgroundOpacity = 0.0
        next.isVerticalSafeZone = isVertical
        return next
    }

    /// Generates an optional `HF【YYMMDD】<Title>` filename stem in America/Los_Angeles time.
    public static func suggestedFileStem(projectTitle: String, date: Date = Date()) -> String {
        let fmt = DateFormatter()
        fmt.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? TimeZone(secondsFromGMT: -28_800)!
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyMMdd"
        let tag = fmt.string(from: date)
        let cleanTitle = projectTitle
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "-")
        let prefix = "HF【\(tag)】"
        if cleanTitle.hasPrefix("HF【") {
            return cleanTitle
        }
        return "\(prefix)\(cleanTitle.isEmpty ? "Biline_Output" : cleanTitle)"
    }

    /// Disambiguates output video filename so exporting into the source video's own folder never overwrites the original file OR pre-existing exported videos.
    public static func safeVideoFileName(
        stem: String,
        fileExtension: String,
        outputDir: URL,
        protectedSourceVideoPath: String?,
        preferredCollisionSuffix: String = "_双语成片"
    ) -> (fileName: String, wasDisambiguated: Bool) {
        let ext = fileExtension.lowercased()
        let cleanStem = stem
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "-")
        let baseStem: String
        if cleanStem.lowercased().hasSuffix(".\(ext)") {
            baseStem = String(cleanStem.dropLast(ext.count + 1))
        } else if cleanStem.lowercased().hasSuffix(".mp4") || cleanStem.lowercased().hasSuffix(".mov") {
            baseStem = String(cleanStem.dropLast(4))
        } else {
            baseStem = cleanStem.isEmpty ? "Biline_Output" : cleanStem
        }
        let protectedURL = protectedSourceVideoPath.map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath() }

        func isTaken(_ candidateName: String) -> Bool {
            let url = outputDir.appendingPathComponent(candidateName).standardizedFileURL
            if let protectedURL, url.resolvingSymlinksInPath().path == protectedURL.path {
                return true
            }
            return FileManager.default.fileExists(atPath: url.path)
        }

        let rawName = "\(baseStem).\(ext)"
        if !isTaken(rawName) {
            return (rawName, false)
        }

        let firstDisambiguated = "\(baseStem)\(preferredCollisionSuffix).\(ext)"
        if !isTaken(firstDisambiguated) {
            return (firstDisambiguated, true)
        }

        for n in 2...999 {
            let numbered = "\(baseStem)\(preferredCollisionSuffix)_\(n).\(ext)"
            if !isTaken(numbered) {
                return (numbered, true)
            }
        }
        return ("\(baseStem)\(preferredCollisionSuffix)_\(Int(Date().timeIntervalSince1970)).\(ext)", true)
    }

    /// Resolves a conflict-free stem across an entire export bundle (e.g. `.srt` + `.mp4`) so existing deliverables are never silently clobbered.
    public static func safeSubtitleBaseName(
        stem: String,
        subtitleExtensions: [String],
        outputDir: URL,
        protectedSources: [URL]
    ) -> (baseName: String, wasDisambiguated: Bool) {
        let cleanStem = stem
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "-")
        let base = cleanStem.isEmpty ? "Biline_Output" : cleanStem
        guard !subtitleExtensions.isEmpty else { return (base, false) }
        let protectedPaths = Set(protectedSources.map { $0.standardizedFileURL.resolvingSymlinksInPath().path })

        func anySubtitleCollides(_ candidateBase: String) -> Bool {
            for suffix in subtitleExtensions {
                let name = suffix.hasPrefix("_") ? "\(candidateBase)\(suffix)" : "\(candidateBase).\(suffix)"
                let url = outputDir.appendingPathComponent(name).standardizedFileURL
                if protectedPaths.contains(url.resolvingSymlinksInPath().path) {
                    return true
                }
                if FileManager.default.fileExists(atPath: url.path) {
                    return true
                }
            }
            return false
        }

        if !anySubtitleCollides(base) {
            return (base, false)
        }
        let first = "\(base)_双语字幕"
        if !anySubtitleCollides(first) {
            return (first, true)
        }
        for n in 2...999 {
            let numbered = "\(base)_双语字幕_\(n)"
            if !anySubtitleCollides(numbered) {
                return (numbered, true)
            }
        }
        return ("\(base)_双语字幕_\(Int(Date().timeIntervalSince1970))", true)
    }
}

public enum OcclusionSampleRole: String, CaseIterable, Identifiable, Sendable {
    case head = "head"
    case checkpoint = "checkpoint"
    case mid = "mid"
    case customOffset = "custom_offset"
    case tail = "tail"
    case tailFollowUp = "tail_followup"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .head: return "片头抽检"
        case .checkpoint: return "段落抽检"
        case .mid: return "片中抽检"
        case .customOffset: return "已设避让"
        case .tail: return "片尾大字检查"
        case .tailFollowUp: return "片尾续句"
        }
    }
}

public struct OcclusionCheckpointSample: Identifiable, Equatable, Sendable {
    public var id: String { "\(role.rawValue)-\(cue.id.uuidString)" }
    public let role: OcclusionSampleRole
    public let cue: SubtitleCue
    public let isTailEndScreenWindow: Bool
    public let customLabel: String?

    public init(
        role: OcclusionSampleRole,
        cue: SubtitleCue,
        isTailEndScreenWindow: Bool,
        customLabel: String? = nil
    ) {
        self.role = role
        self.cue = cue
        self.isTailEndScreenWindow = isTailEndScreenWindow
        self.customLabel = customLabel
    }

    public var displayTitle: String {
        customLabel ?? role.title
    }
}

public struct ExportPreflightReport: Equatable, Sendable {
    public let totalCues: Int
    public let nonEmptyCueCount: Int
    public let emptyCueCount: Int
    public let untranslatedCount: Int
    public let pendingReviewCount: Int
    public let overlapCount: Int
    public let invalidTimestampCount: Int
    public let widthOverflowCount: Int
    public let isContinuousNumberingReady: Bool
    public let isChineseTopOriginalBottom: Bool
    public let preservesOriginalSourceFile: Bool
    public let outputWidth: Int
    public let outputHeight: Int
    public let outputFPS: Double
    public let samples: [OcclusionCheckpointSample]
    public let hasDisabledRequestedTrack: Bool
    public let renderedVisibleCueCount: Int

    public var hasBlockingTimelineIssue: Bool {
        overlapCount > 0
            || invalidTimestampCount > 0
            || widthOverflowCount > 0
            || emptyCueCount > 0
            || hasDisabledRequestedTrack
            || (totalCues > 0 && renderedVisibleCueCount == 0)
    }

    public var statusSummary: String {
        var parts: [String] = []
        parts.append("\(outputWidth)×\(outputHeight) · \(String(format: "%.0f", outputFPS))fps 原画幅保持")
        parts.append(widthOverflowCount == 0 ? "0 宽度越界" : "\(widthOverflowCount) 句宽度越界")
        parts.append(overlapCount == 0 ? "0 时间重叠" : "\(overlapCount) 处重叠")
        if untranslatedCount > 0 {
            parts.append("\(untranslatedCount) 句未译")
        }
        if pendingReviewCount > 0 {
            parts.append("\(pendingReviewCount) 句待复审")
        }
        return parts.joined(separator: " · ")
    }
}

public enum ExportPreflightInspector {

    /// Selects stratified whole-film checkpoints (never merely head/mid/tail 3 points on multi-cue films),
    /// any representative custom-offset cues, and ALL cues inside the final end-screen window (prioritizing
    /// the widest call-to-action cue as `.tail` while also surfacing adjacent sign-off cues like `#403`).
    public static func selectOcclusionSamples(
        cues: [SubtitleCue],
        mediaDurationMs: Int,
        mode: SubtitleExportMode = .bilingual,
        punctuation: SubtitlePunctuationStyle = .keepAll,
        preset: SubtitleStylePreset? = nil
    ) -> [OcclusionCheckpointSample] {
        let nonEmpty = cues.filter { cue in
            if let preset {
                return SubtitleCodec.resolveVisibleTracks(for: cue, preset: preset, mode: mode).isVisible
            }
            return hasExportableText(cue, mode: mode, punctuation: punctuation)
        }
        guard !nonEmpty.isEmpty else { return [] }
        let effectiveDur = max(mediaDurationMs, nonEmpty.last?.endMs ?? 0)

        let headCue = nonEmpty[0]
        let midCue = nonEmpty[nonEmpty.count / 2]
        let lastCue = nonEmpty[nonEmpty.count - 1]
        // Within the final 3.5-second end-card window, pick the widest cue as primary `.tail` checkpoint
        // AND keep sibling end-card cues (e.g. #403 right after #402) so sign-off lines are never overlooked.
        let tailWindowStart = max(0, lastCue.endMs - 3_500)
        let tailPool = nonEmpty.filter { $0.startMs >= tailWindowStart && $0.id != headCue.id && $0.id != midCue.id }
        let tailCue = tailPool.max(by: { visualFootprintScore($0) < visualFootprintScore($1) }) ?? lastCue
        let isEndScreen = effectiveDur > 0 && tailCue.endMs >= max(0, effectiveDur - 15_000)

        if nonEmpty.count < 6 {
            var out: [OcclusionCheckpointSample] = [
                OcclusionCheckpointSample(role: .head, cue: headCue, isTailEndScreenWindow: false)
            ]
            if nonEmpty.count >= 3 && midCue.id != headCue.id && midCue.id != tailCue.id {
                out.append(OcclusionCheckpointSample(role: .mid, cue: midCue, isTailEndScreenWindow: false))
            }
            if tailCue.id != headCue.id {
                out.append(OcclusionCheckpointSample(role: .tail, cue: tailCue, isTailEndScreenWindow: isEndScreen))
            } else if out.count == 1 {
                out[0] = OcclusionCheckpointSample(role: .tail, cue: tailCue, isTailEndScreenWindow: isEndScreen)
            }
            for extraTail in tailPool where extraTail.id != tailCue.id && !out.contains(where: { $0.cue.id == extraTail.id }) {
                out.append(OcclusionCheckpointSample(
                    role: .tailFollowUp,
                    cue: extraTail,
                    isTailEndScreenWindow: isEndScreen,
                    customLabel: "片尾 #\(extraTail.index)"
                ))
            }
            return out.sorted {
                if $0.cue.startMs != $1.cue.startMs { return $0.cue.startMs < $1.cue.startMs }
                return $0.cue.index < $1.cue.index
            }
        }

        var byCueID: [UUID: OcclusionCheckpointSample] = [:]
        func insertSample(_ sample: OcclusionCheckpointSample) {
            if byCueID[sample.cue.id] == nil {
                byCueID[sample.cue.id] = sample
            }
        }

        insertSample(OcclusionCheckpointSample(role: .head, cue: headCue, isTailEndScreenWindow: false, customLabel: "片头 #\(headCue.index)"))
        insertSample(OcclusionCheckpointSample(role: .mid, cue: midCue, isTailEndScreenWindow: false, customLabel: "片中 #\(midCue.index)"))
        insertSample(OcclusionCheckpointSample(role: .tail, cue: tailCue, isTailEndScreenWindow: isEndScreen, customLabel: "片尾大字 #\(tailCue.index)"))

        for extraTail in tailPool where extraTail.id != tailCue.id {
            insertSample(OcclusionCheckpointSample(
                role: .tailFollowUp,
                cue: extraTail,
                isTailEndScreenWindow: isEndScreen,
                customLabel: "片尾续句 #\(extraTail.index)"
            ))
        }

        // Stratified interior timeline checkpoints (15%, 30%, 68%, 84% — picking widest local cue in ±2 neighborhood)
        for pct in [15, 30, 68, 84] {
            let center = min(nonEmpty.count - 1, max(1, (nonEmpty.count * pct) / 100))
            let lo = max(1, center - 2)
            let hi = min(nonEmpty.count - 2, center + 2)
            guard lo <= hi else { continue }
            let candidate = nonEmpty[lo...hi].max(by: { visualFootprintScore($0) < visualFootprintScore($1) }) ?? nonEmpty[center]
            insertSample(OcclusionCheckpointSample(
                role: .checkpoint,
                cue: candidate,
                isTailEndScreenWindow: false,
                customLabel: "\(pct)% #\(candidate.index)"
            ))
        }

        // Surface representative cues that already carry per-cue vertical offset adjustments (e.g. #288, #336)
        let customOffsetCues = nonEmpty.filter { abs($0.verticalOffsetAt1080p ?? 0) >= 0.5 && byCueID[$0.id] == nil }
        if customOffsetCues.count <= 4 {
            for c in customOffsetCues {
                insertSample(OcclusionCheckpointSample(
                    role: .customOffset,
                    cue: c,
                    isTailEndScreenWindow: false,
                    customLabel: "避让 #\(c.index)"
                ))
            }
        } else {
            // Evenly pick 4 across all custom-offset cues including the highest upward offsets
            let sortedByOffset = customOffsetCues.sorted { abs($0.verticalOffsetAt1080p ?? 0) > abs($1.verticalOffsetAt1080p ?? 0) }
            for c in sortedByOffset.prefix(4) {
                insertSample(OcclusionCheckpointSample(
                    role: .customOffset,
                    cue: c,
                    isTailEndScreenWindow: false,
                    customLabel: "避让 #\(c.index)"
                ))
            }
        }

        return byCueID.values.sorted {
            if $0.cue.startMs != $1.cue.startMs { return $0.cue.startMs < $1.cue.startMs }
            return $0.cue.index < $1.cue.index
        }
    }

    public static func unsyncedTailSiblings(
        for cue: SubtitleCue,
        in cues: [SubtitleCue],
        mode: SubtitleExportMode,
        punctuation: SubtitlePunctuationStyle,
        targetOffset1080: Double,
        preset: SubtitleStylePreset? = nil
    ) -> [SubtitleCue] {
        let navigable = cues.filter { item in
            if let preset {
                return SubtitleCodec.resolveVisibleTracks(for: item, preset: preset, mode: mode).isVisible
            }
            return hasExportableText(item, mode: mode, punctuation: punctuation)
        }
        guard let lastNavigable = navigable.last else { return [] }
        let tailWindowStart = max(0, lastNavigable.endMs - 3_500)
        return navigable.filter {
            $0.id != cue.id && $0.startMs >= tailWindowStart && abs(($0.verticalOffsetAt1080p ?? 0) - targetOffset1080) >= 1.0
        }
    }

    public static func hasExportableText(
        _ cue: SubtitleCue,
        mode: SubtitleExportMode,
        punctuation: SubtitlePunctuationStyle
    ) -> Bool {
        let top = SubtitleCodec.formatDisplayText(cue.targetText, punctuation: punctuation)
        let bot = SubtitleCodec.formatDisplayText(cue.sourceText, punctuation: punctuation)
        switch mode {
        case .bilingual:
            return !top.isEmpty || !bot.isEmpty
        case .chineseOnly:
            return !top.isEmpty
        case .sourceOnly:
            return !bot.isEmpty
        }
    }

    private static func visualFootprintScore(_ cue: SubtitleCue) -> Int {
        let zhUnits = cue.targetText.unicodeScalars.reduce(0) { $0 + ($1.value > 0x2E80 ? 2 : 1) }
        let srcUnits = cue.sourceText.unicodeScalars.reduce(0) { $0 + ($1.value > 0x2E80 ? 2 : 1) }
        return zhUnits + srcUnits
    }

    public static func evaluate(
        project: BilineProject,
        cues: [SubtitleCue],
        mode: SubtitleExportMode,
        media: MediaInspection?,
        widthOverflowCount: Int,
        trashOriginalAfterBurn: Bool,
        delivery: TaskLifecycleGuards.SubtitleDelivery? = nil
    ) -> ExportPreflightReport {
        let outW = max(2, (media?.width ?? project.width) & ~1)
        let outH = max(2, (media?.height ?? project.height) & ~1)
        let rawFPS = media?.fps ?? project.fps
        let outFPS = (rawFPS.isFinite && rawFPS > 0) ? rawFPS : 24.0
        let selection = delivery ?? TaskLifecycleGuards.resolveDelivery(
            cues: cues, preset: project.customStyle, mode: mode, includesVideo: media != nil,
            includeASS: true, mediaDurationSeconds: project.durationSeconds, mediaFPS: project.fps, media: media
        )
        let style = selection.renderingPreset
        let punctuation = style.punctuationStyle

        var overlaps = 0
        var invalidTimes = 0
        let emptyCues = max(0, cues.count - selection.cues.count)
        var isSorted = true
        for i in cues.indices {
            if cues[i].endMs <= cues[i].startMs {
                invalidTimes += 1
            }
            if i > 0 {
                if cues[i].startMs < cues[i - 1].startMs {
                    isSorted = false
                }
                if cues[i - 1].endMs > cues[i].startMs {
                    overlaps += 1
                }
            }
        }

        let untranslated = mode == .sourceOnly
            ? 0
            : cues.filter {
                !SubtitleCodec.formatDisplayText($0.sourceText, punctuation: punctuation).isEmpty
                    && SubtitleCodec.formatDisplayText($0.targetText, punctuation: punctuation).isEmpty
            }.count
        let pendingRev = mode == .sourceOnly
            ? 0
            : cues.filter { $0.effectiveReviewState == .needsPolishReview }.count

        let zhTopOrigBottom = !style.swapTrackOrder && style.chineseTop.enabled && (mode != .bilingual || style.originalBottom.enabled)
        let hasDisabledRequestedTrack: Bool = {
            switch mode {
            case .bilingual: return !style.chineseTop.enabled && !style.originalBottom.enabled
            case .chineseOnly: return !style.chineseTop.enabled
            case .sourceOnly: return !style.originalBottom.enabled
            }
        }()
        let renderedVisibleCueCount = selection.cues.count
        let trackDuration = media?.videoDurationSeconds ?? project.durationSeconds
        let durMs = max(Int((trackDuration * 1000.0).rounded()), selection.cues.last?.endMs ?? 0)
        let samples = selectOcclusionSamples(cues: selection.cues, mediaDurationMs: durMs,
                                             mode: mode, punctuation: punctuation, preset: style)

        return ExportPreflightReport(
            totalCues: cues.count,
            nonEmptyCueCount: max(0, cues.count - emptyCues),
            emptyCueCount: emptyCues,
            untranslatedCount: untranslated,
            pendingReviewCount: pendingRev,
            overlapCount: overlaps,
            invalidTimestampCount: invalidTimes,
            widthOverflowCount: widthOverflowCount,
            isContinuousNumberingReady: isSorted && invalidTimes == 0 && emptyCues == 0,
            isChineseTopOriginalBottom: zhTopOrigBottom,
            preservesOriginalSourceFile: !trashOriginalAfterBurn,
            outputWidth: outW,
            outputHeight: outH,
            outputFPS: outFPS,
            samples: samples,
            hasDisabledRequestedTrack: hasDisabledRequestedTrack,
            renderedVisibleCueCount: renderedVisibleCueCount
        )
    }
}
