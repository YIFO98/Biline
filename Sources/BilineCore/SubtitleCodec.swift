import Foundation

// MARK: - SRT / VTT / ASS Parser & Bilingual Exporter

public enum SubtitleExportMode: String, Codable, CaseIterable, Sendable {
    case bilingual = "bilingual"
    case chineseOnly = "chinese_only"
    case sourceOnly = "source_only"

    public var label: String {
        switch self {
        case .bilingual: return "双语字幕（上轨 + 下轨）"
        case .chineseOnly: return "仅译文（单轨）"
        case .sourceOnly: return "仅原文（单轨）"
        }
    }
}

public struct SubtitleParseResult: Sendable {
    public var cues: [SubtitleCue]
    public var detectedBilingual: Bool
    public var format: String
    public var isFullyBilingual: Bool {
        !cues.isEmpty && cues.allSatisfy(\.isBilingualReady)
    }
}

public struct ResolvedCueTracks: Equatable, Sendable {
    public let topText: String
    public let bottomText: String

    public var hasTop: Bool { !topText.isEmpty }
    public var hasBottom: Bool { !bottomText.isEmpty }
    public var isVisible: Bool { hasTop || hasBottom }

    public init(topText: String, bottomText: String) {
        self.topText = topText
        self.bottomText = bottomText
    }
}

public enum SubtitleCodec {

    /// Single authoritative track visibility resolver shared by CoreText burn-in, ASS export, and preflight.
    public static func resolveVisibleTracks(
        for cue: SubtitleCue,
        preset: SubtitleStylePreset,
        mode: SubtitleExportMode
    ) -> ResolvedCueTracks {
        let rawTop = (mode == .bilingual && preset.swapTrackOrder) ? cue.sourceText : cue.targetText
        let rawBot = (mode == .bilingual && preset.swapTrackOrder) ? cue.targetText : cue.sourceText
        let formattedTop = formatDisplayText(rawTop, punctuation: preset.punctuationStyle)
        let formattedBot = formatDisplayText(rawBot, punctuation: preset.punctuationStyle)
        let showTop = (mode == .bilingual || mode == .chineseOnly) && preset.chineseTop.enabled && !formattedTop.isEmpty
        let showBot = (mode == .bilingual || mode == .sourceOnly) && preset.originalBottom.enabled && !formattedBot.isEmpty
        return ResolvedCueTracks(
            topText: showTop ? formattedTop : "",
            bottomText: showBot ? formattedBot : ""
        )
    }

    // MARK: Parse File

    public static func parse(fileURL: URL) throws -> SubtitleParseResult {
        let data = try Data(contentsOf: fileURL)
        let text = decodeText(data)
        let ext = fileURL.pathExtension.lowercased()
        switch ext {
        case "ass", "ssa":
            return parseASS(text)
        case "vtt":
            return parseVTT(text)
        default:
            return parseSRT(text)
        }
    }

    public static func decodeText(_ data: Data) -> String {
        var bytes = data
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            bytes = bytes.dropFirst(3)
        }
        if let utf8 = String(data: bytes, encoding: .utf8) {
            return utf8
        }
        let gbk = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let cn = String(data: bytes, encoding: gbk) {
            return cn
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    // MARK: SRT

    public static func parseSRT(_ raw: String) -> SubtitleParseResult {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        var cues: [SubtitleCue] = []
        var rawTwoLineBlocks: [Int: (String, String)] = [:]
        var bilingualCount = 0
        var topIsTargetCount = 0
        var bottomIsTargetCount = 0

        for block in blocks {
            let lines = block
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !lines.isEmpty else { continue }
            guard let tcLineIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            guard let (startMs, endMs) = parseArrowTimecode(lines[tcLineIdx]) else { continue }
            let textLines = Array(lines[(tcLineIdx + 1)...]).map { stripHTMLTags($0) }.filter { !$0.isEmpty }
            guard !textLines.isEmpty else { continue }

            let split = splitBilingualLinesDetailed(textLines)
            if split.isBilingual {
                bilingualCount += 1
                if split.topIsTarget == true { topIsTargetCount += 1 }
                if split.topIsTarget == false { bottomIsTargetCount += 1 }
            } else if textLines.count == 2 {
                rawTwoLineBlocks[cues.count] = (textLines[0], textLines[1])
            }
            cues.append(SubtitleCue(
                index: cues.count + 1,
                startMs: startMs,
                endMs: endMs,
                sourceText: split.source,
                targetText: split.target
            ))
        }
        applyDominantBilingualOrientationFallback(
            cues: &cues,
            unresolvedTwoLineBlocks: rawTwoLineBlocks,
            bilingualCount: &bilingualCount,
            topIsTargetCount: topIsTargetCount,
            bottomIsTargetCount: bottomIsTargetCount
        )
        let detectedBi = !cues.isEmpty && Double(bilingualCount) / Double(cues.count) >= 0.4
        return SubtitleParseResult(cues: cues, detectedBilingual: detectedBi, format: "srt")
    }

    // MARK: VTT (including YouTube rolling CC dedupe)

    public static func parseVTT(_ raw: String) -> SubtitleParseResult {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        var rawCues: [SubtitleCue] = []
        var bilingualCount = 0

        for block in blocks {
            let lines = block
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard let tcIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            guard let (startMs, endMs) = parseArrowTimecode(lines[tcIdx]) else { continue }
            let body = Array(lines[(tcIdx + 1)...])
                .map { stripVTTInlineTimestamps(stripHTMLTags($0)).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !body.isEmpty else { continue }

            let (src, tgt, isBi) = splitBilingualLines(body)
            if isBi { bilingualCount += 1 }
            // YouTube VTT rolling caption deduplication (strictly adjacent or overlapping rolling lines only)
            if let last = rawCues.last,
               startMs <= last.endMs + 120,
               last.sourceText == src && last.targetText == tgt {
                rawCues[rawCues.count - 1].endMs = max(last.endMs, endMs)
                continue
            }
            rawCues.append(SubtitleCue(
                index: rawCues.count + 1,
                startMs: startMs,
                endMs: endMs,
                sourceText: src,
                targetText: tgt
            ))
        }
        let detectedBi = !rawCues.isEmpty && Double(bilingualCount) / Double(rawCues.count) >= 0.4
        return SubtitleParseResult(cues: rawCues, detectedBilingual: detectedBi, format: "vtt")
    }

    // MARK: ASS / SSA

    public static func parseASS(_ raw: String) -> SubtitleParseResult {
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        struct RawDialogue {
            let startMs: Int
            let endMs: Int
            let style: String
            let text: String
            let rawMarginV: Int?
        }

        var playResX: Int?
        var playResY: Int?
        var bilineSwappedTrackOrder = false
        var bilineBaseMargin1080: Double?
        var styleNameIdx = 0
        var styleMarginVIdx = 21
        var eventMarginVIdx = 7
        var currentSection = ""
        var styleBaseMarginV: [String: Int] = [:]

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix(";") else { continue }
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                currentSection = trimmed.lowercased()
                continue
            }
            let lower = trimmed.lowercased()
            if lower.hasPrefix("playresx:") {
                let val = trimmed.dropFirst("playresx:".count).trimmingCharacters(in: .whitespaces)
                playResX = Int(val)
            } else if lower.hasPrefix("playresy:") {
                let val = trimmed.dropFirst("playresy:".count).trimmingCharacters(in: .whitespaces)
                playResY = Int(val)
            } else if lower.hasPrefix("bilinetrackorder:") {
                let val = trimmed.dropFirst("bilinetrackorder:".count).trimmingCharacters(in: .whitespaces).lowercased()
                bilineSwappedTrackOrder = (val == "swapped")
            } else if lower.hasPrefix("bilinebasemargin1080:") {
                let val = trimmed.dropFirst("bilinebasemargin1080:".count).trimmingCharacters(in: .whitespaces)
                if let parsedBase = Double(val), parsedBase.isFinite, parsedBase > 0 {
                    bilineBaseMargin1080 = parsedBase
                }
            } else if lower.hasPrefix("format:") {
                let cols = trimmed.dropFirst("format:".count)
                    .components(separatedBy: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if currentSection.contains("styles") {
                    if let nIdx = cols.firstIndex(of: "name") { styleNameIdx = nIdx }
                    if let mIdx = cols.firstIndex(of: "marginv") { styleMarginVIdx = mIdx }
                } else if currentSection.contains("events") {
                    if let mIdx = cols.firstIndex(of: "marginv") { eventMarginVIdx = mIdx }
                }
            } else if lower.hasPrefix("style:") {
                let cols = trimmed.dropFirst("style:".count)
                    .components(separatedBy: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                if cols.indices.contains(styleNameIdx),
                   cols.indices.contains(styleMarginVIdx),
                   let baseMV = Int(cols[styleMarginVIdx]) {
                    styleBaseMarginV[cols[styleNameIdx].lowercased()] = baseMV
                }
            }
        }

        let scale: Double = {
            if let rx = playResX, let ry = playResY, rx > 0, ry > 0 {
                return max(0.05, Double(min(rx, ry)) / 1080.0)
            }
            if let ry = playResY, ry > 0 {
                return max(0.05, Double(ry) / 1080.0)
            }
            return 1.0
        }()

        let exactBaseMV: Int? = bilineBaseMargin1080.map { Int(($0 * scale).rounded()) }

        var dialogues: [RawDialogue] = []
        for line in lines {
            guard line.hasPrefix("Dialogue:") else { continue }
            let payload = String(line.dropFirst("Dialogue:".count)).trimmingCharacters(in: .whitespaces)
            // Standard ASS has 10 fields: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text
            let parts = splitFirst(payload, separator: ",", maxSplits: 9)
            guard parts.count == 10 else { continue }
            guard let startMs = parseASSTime(parts[1]), let endMs = parseASSTime(parts[2]) else { continue }
            let style = parts[3].trimmingCharacters(in: .whitespaces)
            let cleaned = stripASSOverrides(parts[9])
            guard !cleaned.isEmpty else { continue }
            let rawMarginV: Int? = {
                guard parts.indices.contains(eventMarginVIdx),
                      let mv = Int(parts[eventMarginVIdx].trimmingCharacters(in: .whitespaces)),
                      mv > 0 else {
                    return nil
                }
                return mv
            }()
            dialogues.append(RawDialogue(
                startMs: startMs,
                endMs: endMs,
                style: style,
                text: cleaned,
                rawMarginV: rawMarginV
            ))
        }

        func classifyStyle(_ style: String) -> (isUpper: Bool, isLower: Bool) {
            let styleLow = style.lowercased()
            let isSemanticSourceStyle = styleLow.contains("orig")
                || styleLow.contains("src")
                || styleLow.contains("source")
                || styleLow.contains("eng")
            let isSemanticTargetStyle = styleLow.contains("zh")
                || styleLow.contains("cn")
                || styleLow.contains("chi")
                || styleLow.contains("target")
            let isPositionalSourceStyle = styleLow.contains("bottom")
            let isPositionalTargetStyle = styleLow.contains("top")
            let isUpperStyle = (isSemanticTargetStyle && !isSemanticSourceStyle)
                || (!isSemanticSourceStyle && !isSemanticTargetStyle && isPositionalTargetStyle && !isPositionalSourceStyle)
            let isLowerStyle = (isSemanticSourceStyle && !isSemanticTargetStyle)
                || (!isSemanticSourceStyle && !isSemanticTargetStyle && isPositionalSourceStyle && !isPositionalTargetStyle)
            return (isUpperStyle, isLowerStyle)
        }

        let lowerTrackStyleBaseMV: Int? = {
            if let exactBaseMV { return exactBaseMV }
            for (styleKey, mv) in styleBaseMarginV {
                if classifyStyle(styleKey).isLower { return mv }
            }
            return styleBaseMarginV.values.min()
        }()

        func resolveOffset1080(for dialogue: RawDialogue, hasLowerSibling: Bool) -> Double? {
            guard let dialogueMV = dialogue.rawMarginV,
                  let baseMV = styleBaseMarginV[dialogue.style.lowercased()] else {
                return nil
            }
            let styleClass = classifyStyle(dialogue.style)
            let isIsolatedUpper = styleClass.isUpper && !hasLowerSibling
            if let exactBase1080 = bilineBaseMargin1080, let exactBaseMV {
                // Only subtract the dual-track upper shift when a lower-track sibling was actually emitted at this timestamp (`R5 #29`).
                let upperShiftPx = isIsolatedUpper ? 0 : max(0, baseMV - exactBaseMV)
                let recoveredBaseMV = max(1, dialogueMV - upperShiftPx)
                guard recoveredBaseMV != exactBaseMV else { return nil }
                let target1080 = Double(recoveredBaseMV) / scale
                let rawDelta = target1080 - exactBase1080
                let snapped = rawDelta.rounded()
                if abs(rawDelta - snapped) < 0.05,
                   Int((max(12.0, min(720.0, exactBase1080 + snapped)) * scale).rounded()) == recoveredBaseMV {
                    return abs(snapped) >= 0.5 ? snapped : nil
                }
                let exactDelta = (rawDelta * 10_000.0).rounded() / 10_000.0
                return abs(exactDelta) >= 0.05 ? exactDelta : nil
            }
            let referenceBaseMV = isIsolatedUpper ? (lowerTrackStyleBaseMV ?? baseMV) : baseMV
            let rawDelta = Double(dialogueMV - referenceBaseMV) / scale
            let rounded = abs(rawDelta - rawDelta.rounded()) < 0.05
                ? rawDelta.rounded()
                : ((rawDelta * 10.0).rounded() / 10.0)
            return abs(rounded) >= 0.5 ? rounded : nil
        }

        // Group same-timestamp Chinese/Original dual-track ASS dialogues
        var grouped: [SubtitleCue] = []
        var bilingualCount = 0

        for (dIdx, d) in dialogues.enumerated() {
            let subLines = d.text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let (isUpperStyle, isLowerStyle) = classifyStyle(d.style)
            let sameTimeSiblings = dialogues.indices.filter { otherIdx in
                otherIdx != dIdx
                    && abs(dialogues[otherIdx].startMs - d.startMs) <= 80
                    && abs(dialogues[otherIdx].endMs - d.endMs) <= 80
            }
            let hasSameTimestampSibling = !sameTimeSiblings.isEmpty
            let hasLowerSibling = sameTimeSiblings.contains { otherIdx in
                let otherClass = classifyStyle(dialogues[otherIdx].style)
                return otherClass.isLower || !otherClass.isUpper
            }
            let resolvedOffset = resolveOffset1080(for: d, hasLowerSibling: hasLowerSibling)
            let isDedicatedSingleTrack = isUpperStyle || isLowerStyle || hasSameTimestampSibling

            if subLines.count >= 2 && !isDedicatedSingleTrack {
                let (src, tgt, isBi) = splitBilingualLines(subLines)
                if isBi { bilingualCount += 1 }
                grouped.append(SubtitleCue(
                    index: grouped.count + 1,
                    startMs: d.startMs,
                    endMs: d.endMs,
                    sourceText: src,
                    targetText: tgt,
                    verticalOffsetAt1080p: resolvedOffset
                ))
                continue
            }
            let text = subLines.count >= 2 ? subLines.joined(separator: "\n") : (subLines.first ?? d.text)
            let looksLikeChineseScript = containsCJK(text) && !containsJapaneseKana(text)
            let isChineseLine: Bool = {
                if bilineSwappedTrackOrder {
                    if isUpperStyle { return false }
                    if isLowerStyle { return true }
                } else {
                    if isLowerStyle { return false }
                    if isUpperStyle { return true }
                }
                return looksLikeChineseScript
            }()
            if let lastIdx = grouped.lastIndex(where: { abs($0.startMs - d.startMs) <= 80 && abs($0.endMs - d.endMs) <= 80 }) {
                if isChineseLine && grouped[lastIdx].targetText.isEmpty {
                    grouped[lastIdx].targetText = text
                    if let offset = resolvedOffset,
                       grouped[lastIdx].verticalOffsetAt1080p == nil || isLowerStyle {
                        grouped[lastIdx].verticalOffsetAt1080p = offset
                    }
                    if !grouped[lastIdx].sourceText.isEmpty { bilingualCount += 1 }
                    continue
                } else if !isChineseLine && grouped[lastIdx].sourceText.isEmpty {
                    grouped[lastIdx].sourceText = text
                    if let srcOffset = resolvedOffset,
                       grouped[lastIdx].verticalOffsetAt1080p == nil || isLowerStyle {
                        grouped[lastIdx].verticalOffsetAt1080p = srcOffset
                    }
                    if !grouped[lastIdx].targetText.isEmpty { bilingualCount += 1 }
                    continue
                }
            }
            if isChineseLine {
                grouped.append(SubtitleCue(
                    index: grouped.count + 1,
                    startMs: d.startMs,
                    endMs: d.endMs,
                    sourceText: "",
                    targetText: text,
                    verticalOffsetAt1080p: resolvedOffset
                ))
            } else {
                grouped.append(SubtitleCue(
                    index: grouped.count + 1,
                    startMs: d.startMs,
                    endMs: d.endMs,
                    sourceText: text,
                    targetText: "",
                    verticalOffsetAt1080p: resolvedOffset
                ))
            }
        }

        // Normalize single-language Chinese-only ASS so sourceText isn't left empty when not bilingual
        let detectedBi = !grouped.isEmpty && Double(bilingualCount) / Double(grouped.count) >= 0.4
        if !detectedBi {
            for i in grouped.indices where grouped[i].sourceText.isEmpty && !grouped[i].targetText.isEmpty {
                grouped[i].sourceText = grouped[i].targetText
                grouped[i].targetText = ""
            }
        }
        grouped.sort { $0.startMs < $1.startMs }
        for i in grouped.indices { grouped[i].index = i + 1 }
        return SubtitleParseResult(cues: grouped, detectedBilingual: detectedBi, format: "ass")
    }

    // MARK: Non-Destructive Broadcast Subtitle Punctuation Formatting

    private static let preservedTrailingAbbreviations: [String] = [
        "u.s.", "u.k.", "dr.", "mr.", "mrs.", "ms.", "st.", "jr.", "sr.",
        "e.g.", "i.e.", "vs.", "etc.", "a.m.", "p.m.", "no.", "inc.", "co.",
    ]

    /// Applies broadcast-grade non-destructive punctuation cleanup for rendering & export.
    /// Protects decimals (`4.5`), thousand separators (`1,000`), aspect ratios (`16:9`),
    /// contractions (`don't`), brand tokens (`DOU+`, `8%`), ellipses (`...`), and common abbreviations (`U.S.`, `Dr.`).
    public static func formatDisplayText(_ raw: String, punctuation: SubtitlePunctuationStyle) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, punctuation != .keepAll else { return trimmed }

        let chars = Array(trimmed)
        let n = chars.count
        var out: [Character] = []
        out.reserveCapacity(n)

        func isDigit(_ c: Character?) -> Bool {
            guard let c else { return false }
            return c.isASCII && c.isNumber
        }

        let midSpaceMinimal: Set<Character> = ["，", "；", ",", ";"]
        let midSpaceAll: Set<Character> = ["，", "；", "、", "。", "：", "！", "？", ",", ";", ":", "!", "?"]

        for i in 0..<n {
            let ch = chars[i]
            let prev: Character? = i > 0 ? chars[i - 1] : nil
            let next: Character? = i + 1 < n ? chars[i + 1] : nil

            // Always protect numbers/ratios: "4.5", "1,000", "16:9"
            if (ch == "." || ch == "," || ch == ":") && isDigit(prev) && isDigit(next) {
                out.append(ch)
                continue
            }

            if punctuation == .minimalClean {
                if midSpaceMinimal.contains(ch) {
                    // Replace internal commas/semicolons with a clean breath space (trailing ones trimmed below)
                    if out.last != " " { out.append(" ") }
                    continue
                }
                if ch == "。" {
                    if i < n - 1 {
                        if out.last != " " { out.append(" ") }
                    }
                    continue
                }
                out.append(ch)
            } else {
                // `.stripAll`: strip all sentence punctuation while preserving protected numbers, apostrophes, hyphens, `%`, `+`
                if midSpaceAll.contains(ch) {
                    if out.last != " " { out.append(" ") }
                    continue
                }
                if ch == "." {
                    // Preserve ellipsis "..." or acronym periods like "U.S."
                    let partOfEllipsis = (prev == "." || next == ".")
                    let partOfAcronym = (prev?.isASCII == true && prev?.isUppercase == true && next?.isASCII == true && next?.isUppercase == true)
                    if partOfEllipsis || partOfAcronym {
                        out.append(ch)
                    } else if i < n - 1 && next == " " {
                        // Drop internal sentence period between two sentences
                        continue
                    } else if i < n - 1 {
                        out.append(ch)
                    }
                    continue
                }
                out.append(ch)
            }
        }

        var result = String(out)
            .replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip trailing period / comma / semicolon / colon (preserving "..." and known abbreviations)
        let trailingStripSet: Set<Character> = (punctuation == .minimalClean)
            ? ["。", "，", "、", "；", "：", ",", ";", ":"]
            : ["。", "，", "、", "；", "：", "？", "！", ",", ";", ":", "?", "!"]

        while let last = result.last {
            if trailingStripSet.contains(last) {
                result.removeLast()
                result = result.trimmingCharacters(in: .whitespaces)
                continue
            }
            if last == "." {
                if result.hasSuffix("...") { break }
                let low = result.lowercased()
                let isProtectedAbbrev = preservedTrailingAbbreviations.contains { abbr in
                    guard low.hasSuffix(abbr) else { return false }
                    if low.count == abbr.count { return true }
                    let beforeIdx = low.index(low.endIndex, offsetBy: -abbr.count - 1)
                    return !low[beforeIdx].isLetter
                }
                if isProtectedAbbrev { break }
                result.removeLast()
                result = result.trimmingCharacters(in: .whitespaces)
                continue
            }
            break
        }

        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Every attachment in a group is serialized from the same final selection.
    public enum OutputFormat: String, Sendable {
        case ass, srt, vtt, txt

        public static func selected(ass: Bool, srt: Bool, vtt: Bool, txt: Bool) -> [Self] {
            var formats: [Self] = []
            if ass { formats.append(.ass) }
            if srt { formats.append(.srt) }
            if vtt { formats.append(.vtt) }
            if txt { formats.append(.txt) }
            return formats
        }

        public func fileName(base: String) -> String {
            (self == .txt ? base + "_逐字稿" : base) + "." + rawValue
        }
    }

    public static func serialize(
        _ format: OutputFormat, delivery: TaskLifecycleGuards.SubtitleDelivery,
        project: BilineProject, media: MediaInspection? = nil
    ) -> String {
        let style = delivery.renderingPreset
        let visualStyle = delivery.followsVisibleTracks ? style : nil
        switch format {
        case .ass:
            let size = WidthInputs(project: project, cues: [], mode: delivery.mode, media: media)
            return exportASS(cues: delivery.cues, preset: style, videoWidth: size.width, videoHeight: size.height,
                             mode: delivery.mode, title: project.title)
        case .srt:
            return exportSRT(cues: delivery.cues, mode: delivery.mode, punctuation: style.punctuationStyle,
                             swapTrackOrder: style.swapTrackOrder, visibleTracksPreset: visualStyle)
        case .vtt:
            return exportVTT(cues: delivery.cues, mode: delivery.mode, punctuation: style.punctuationStyle,
                             swapTrackOrder: style.swapTrackOrder, visibleTracksPreset: visualStyle)
        case .txt:
            return exportPlainTextTranscript(cues: delivery.cues, mode: delivery.mode, includeTimestamps: false,
                                             punctuation: style.punctuationStyle, swapTrackOrder: style.swapTrackOrder,
                                             visibleTracksPreset: visualStyle)
        }
    }

    // MARK: Export SRT

    private static func formattedCompanionLines(
        for cue: SubtitleCue,
        mode: SubtitleExportMode,
        punctuation: SubtitlePunctuationStyle,
        swapTrackOrder: Bool,
        visibleTracksPreset: SubtitleStylePreset?,
        deduplicateIdenticalLines: Bool = false
    ) -> String {
        if let preset = visibleTracksPreset {
            var effectivePreset = preset
            effectivePreset.punctuationStyle = punctuation
            effectivePreset.swapTrackOrder = swapTrackOrder
            let resolved = resolveVisibleTracks(for: cue, preset: effectivePreset, mode: mode)
            if resolved.hasTop && resolved.hasBottom {
                if deduplicateIdenticalLines && resolved.topText == resolved.bottomText {
                    return resolved.topText
                }
                return "\(resolved.topText)\n\(resolved.bottomText)"
            }
            return resolved.hasTop ? resolved.topText : resolved.bottomText
        }
        switch mode {
        case .bilingual:
            let top = formatDisplayText(cue.targetText, punctuation: punctuation)
            let bot = formatDisplayText(cue.sourceText, punctuation: punctuation)
            if !top.isEmpty && !bot.isEmpty {
                if deduplicateIdenticalLines && top == bot {
                    return top
                }
                return swapTrackOrder ? "\(bot)\n\(top)" : "\(top)\n\(bot)"
            }
            return top.isEmpty ? bot : top
        case .chineseOnly:
            return formatDisplayText(cue.targetText, punctuation: punctuation)
        case .sourceOnly:
            return formatDisplayText(cue.sourceText, punctuation: punctuation)
        }
    }

    public static func exportSRT(
        cues: [SubtitleCue],
        mode: SubtitleExportMode = .bilingual,
        punctuation: SubtitlePunctuationStyle = .keepAll,
        swapTrackOrder: Bool = false,
        visibleTracksPreset: SubtitleStylePreset? = nil
    ) -> String {
        var chunks: [String] = []
        for cue in cues {
            let lineText = formattedCompanionLines(
                for: cue,
                mode: mode,
                punctuation: punctuation,
                swapTrackOrder: swapTrackOrder,
                visibleTracksPreset: visibleTracksPreset
            )
            guard !lineText.isEmpty else { continue }
            chunks.append("\(chunks.count + 1)\n\(formatSRTTime(cue.startMs)) --> \(formatSRTTime(cue.endMs))\n\(lineText)")
        }
        return chunks.joined(separator: "\n\n") + "\n"
    }

    // MARK: Export VTT (WebVTT)

    public static func exportVTT(
        cues: [SubtitleCue],
        mode: SubtitleExportMode = .bilingual,
        punctuation: SubtitlePunctuationStyle = .keepAll,
        swapTrackOrder: Bool = false,
        visibleTracksPreset: SubtitleStylePreset? = nil
    ) -> String {
        var blocks: [String] = ["WEBVTT"]
        for cue in cues {
            let lineText = formattedCompanionLines(
                for: cue,
                mode: mode,
                punctuation: punctuation,
                swapTrackOrder: swapTrackOrder,
                visibleTracksPreset: visibleTracksPreset
            )
            guard !lineText.isEmpty else { continue }
            blocks.append("\(formatVTTTime(cue.startMs)) --> \(formatVTTTime(cue.endMs))\n\(lineText)")
        }
        return blocks.joined(separator: "\n\n") + "\n"
    }

    // MARK: Export Clean Plain-Text Transcript (.txt for Study Notes / Douyin Breakdown)

    public static func exportPlainTextTranscript(
        cues: [SubtitleCue],
        mode: SubtitleExportMode = .chineseOnly,
        includeTimestamps: Bool = false,
        punctuation: SubtitlePunctuationStyle = .keepAll,
        swapTrackOrder: Bool = false,
        visibleTracksPreset: SubtitleStylePreset? = nil
    ) -> String {
        var lines: [String] = []
        for cue in cues {
            let text = formattedCompanionLines(
                for: cue,
                mode: mode,
                punctuation: punctuation,
                swapTrackOrder: swapTrackOrder,
                visibleTracksPreset: visibleTracksPreset,
                deduplicateIdenticalLines: true
            )
            guard !text.isEmpty else { continue }
            if includeTimestamps {
                let sec = max(0, cue.startMs / 1000)
                let mm = sec / 60
                let ss = sec % 60
                lines.append(String(format: "[%02d:%02d] %@", mm, ss, text))
            } else {
                lines.append(text)
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Export ASS (Default Warm Yellow Top + White Bottom + No Black Box BorderStyle=1)

    public static func exportASS(
        cues: [SubtitleCue],
        preset: SubtitleStylePreset,
        videoWidth: Int = 1920,
        videoHeight: Int = 1080,
        mode: SubtitleExportMode = .bilingual,
        title: String = "Biline Export"
    ) -> String {
        let scale = Double(min(videoWidth, videoHeight)) / 1080.0
        let zhSize = max(18, Int((preset.chineseTop.fontSizeAt1080p * scale).rounded()))
        let srcSize = max(14, Int((preset.originalBottom.fontSizeAt1080p * scale).rounded()))
        let placement = SubtitlePlacement(canvas: CGSize(width: videoWidth, height: videoHeight), preset: preset)
        let margins = placement.assMargins
        let baseMarginV = Int((preset.bottomMarginAt1080p * scale).rounded())
        let srcEnabled = (mode == .bilingual || mode == .sourceOnly) && preset.originalBottom.enabled
        let zhMarginV = (mode == .bilingual && srcEnabled)
            ? baseMarginV + srcSize + Int((preset.lineSpacing * scale).rounded()) + 4
            : baseMarginV

        let borderStyle = preset.hasBackgroundBox ? 3 : 1
        let zhBackAlpha = preset.hasBackgroundBox ? alphaByte(opacity: preset.backgroundOpacity) : "B0"
        let srcBackAlpha = preset.hasBackgroundBox ? alphaByte(opacity: preset.backgroundOpacity) : "B0"

        let zhPrimary = assColor(hex: preset.chineseTop.colorHex, alphaHex: "00")
        let zhOutline = assColor(hex: preset.chineseTop.outlineColorHex, alphaHex: "00")
        let zhBack = assColor(hex: "#161412", alphaHex: zhBackAlpha)

        let srcPrimary = assColor(hex: preset.originalBottom.colorHex, alphaHex: "00")
        let srcOutline = assColor(hex: preset.originalBottom.outlineColorHex, alphaHex: "00")
        let srcBack = assColor(hex: "#161412", alphaHex: srcBackAlpha)

        let zhBold = preset.chineseTop.fontWeight >= 600 ? -1 : 0
        let srcBold = preset.originalBottom.fontWeight >= 600 ? -1 : 0

        var out: [String] = [
            "[Script Info]",
            "; Generated by Biline (字轨) for Apple Silicon",
            "Title: \(title)",
            "ScriptType: v4.00+",
            "WrapStyle: 2",
            "ScaledBorderAndShadow: yes",
            "PlayResX: \(videoWidth)",
            "PlayResY: \(videoHeight)",
            String(format: "BilineBaseMargin1080: %.4f", preset.bottomMarginAt1080p),
        ]
        if mode == .bilingual && preset.swapTrackOrder {
            out.append("BilineTrackOrder: swapped")
        }
        out.append(contentsOf: [
            "",
            "[V4+ Styles]",
            "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding",
            String(
                format: "Style: Chinese,%@,%d,%@,&H000000FF,%@,%@,%d,0,0,0,100,100,%.1f,0,%d,%.1f,%.1f,%d,%d,%d,%d,1",
                assFontFamilyName(preset.chineseTop.fontName), zhSize, zhPrimary, zhOutline, zhBack, zhBold,
                preset.chineseTop.letterSpacing, borderStyle, preset.chineseTop.outlineWidth, preset.chineseTop.shadowDepth,
                placement.assAlignment, margins.left, margins.right, zhMarginV
            ),
            String(
                format: "Style: Original,%@,%d,%@,&H000000FF,%@,%@,%d,0,0,0,100,100,%.1f,0,%d,%.1f,%.1f,%d,%d,%d,%d,1",
                assFontFamilyName(preset.originalBottom.fontName), srcSize, srcPrimary, srcOutline, srcBack, srcBold,
                preset.originalBottom.letterSpacing, borderStyle, preset.originalBottom.outlineWidth, preset.originalBottom.shadowDepth,
                placement.assAlignment, margins.left, margins.right, baseMarginV
            ),
            "",
            "[Events]",
            "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text",
        ])

        let zhAnchor = placement.assOverride(height: videoHeight, bottom: zhMarginV)
        let srcAnchor = placement.assOverride(height: videoHeight, bottom: baseMarginV)
        for cue in cues {
            let start = formatASSTime(cue.startMs)
            let end = formatASSTime(cue.endMs)
            let resolved = resolveVisibleTracks(for: cue, preset: preset, mode: mode)
            let zh = escapeASSText(resolved.topText)
            let src = escapeASSText(resolved.bottomText)

            let cueOffset1080 = cue.verticalOffsetAt1080p ?? 0.0
            let hasCustomOffset = abs(cueOffset1080) >= 0.05
            let cueBaseMarginV = hasCustomOffset
                ? Int((max(12.0, min(720.0, preset.bottomMarginAt1080p + cueOffset1080)) * scale).rounded())
                : baseMarginV
            let hasBottomForCue = resolved.hasBottom
            let cueZhMarginV = hasBottomForCue
                ? cueBaseMarginV + srcSize + Int((preset.lineSpacing * scale).rounded()) + 4
                : cueBaseMarginV
            let zhNeedsExplicitMargin = hasCustomOffset || (cueZhMarginV != zhMarginV)
            let cueZhAnchor = zhNeedsExplicitMargin ? placement.assOverride(height: videoHeight, bottom: cueZhMarginV) : zhAnchor
            let cueSrcAnchor = hasCustomOffset ? placement.assOverride(height: videoHeight, bottom: cueBaseMarginV) : srcAnchor
            let zhMarginCol = zhNeedsExplicitMargin ? cueZhMarginV : 0
            let srcMarginCol = hasCustomOffset ? cueBaseMarginV : 0

            if resolved.hasTop {
                out.append("Dialogue: 1,\(start),\(end),Chinese,,0,0,\(zhMarginCol),,\(cueZhAnchor)\(zh)")
            }
            if resolved.hasBottom {
                out.append("Dialogue: 0,\(start),\(end),Original,,0,0,\(srcMarginCol),,\(cueSrcAnchor)\(src)")
            }
        }
        return out.joined(separator: "\n") + "\n"
    }

    // MARK: Helpers

    public static func containsCJK(_ s: String) -> Bool {
        for scalar in s.unicodeScalars {
            if (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value) {
                return true
            }
        }
        return false
    }

    public static func containsJapaneseKana(_ s: String) -> Bool {
        for scalar in s.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x309F).contains(v)
                || (0x30A0...0x30FF).contains(v)
                || (0x31F0...0x31FF).contains(v)
                || (0xFF65...0xFF9F).contains(v) {
                return true
            }
        }
        return false
    }

    private static let japaneseBoundContinuationPrefixes: [String] = [
        "に", "を", "が", "は", "で", "へ", "と", "も", "の", "や",
        "から", "まで", "より", "って", "です", "ます", "した", "して", "だ。", "である",
    ]

    /// Kanji & Kokuji forms exclusive to Japanese Shinjitai orthography (not used in Simplified or Traditional Chinese).
    private static let japaneseExclusiveScalars: Set<Unicode.Scalar> = Set(
        "駅発関図団辺込畑辻働匂枠栃畠笹雫峠榊樫凪凧匁匂喰噺噂岨".unicodeScalars
    )

    /// Mandarin grammar particles, pronouns, and Simplified-Chinese-exclusive characters (excluding Sino-Japanese Jōyō Kanji like 会/社/時/間/車/見/話/語).
    private static let mandarinIndicatorScalars: Set<Unicode.Scalar> = Set(
        "这那吗呢吧了的得地们着过给让把被没很太真就都还说做你我她它咱啥谁哪怎为什么谢请再欢爱觉认识听问买卖钱关样对错难进远东发长业产专两严个丰临为丽举么义书买乱争于云亚亲亿仅从众优伙伟传伤伦体侠侣侧侨俭债倾储儿兑党兰兴兹养冈册写军农冲决况冻净准凉凌减凑几凤凭凯击划刘则刚创删别刮制刹剂剑剥剧劝办务势劲劳勋勒勘募勤华协单卫却厂厅历厉压厌厕厢厦厨县参双变叙叠叶叹吁吃吓吕吞妈吵吹吻吼呀呃呕呗呛呜".unicodeScalars
    )

    private static let englishProseStopwords: Set<String> = [
        "a", "an", "the", "this", "that", "these", "those", "is", "are", "was", "were", "be", "been",
        "am", "do", "does", "did", "have", "has", "had", "will", "would", "can", "could", "should",
        "i", "you", "he", "she", "it", "we", "they", "me", "my", "your", "our", "their",
        "and", "or", "but", "so", "if", "when", "where", "what", "how", "why", "who",
        "in", "on", "at", "to", "for", "from", "with", "of", "by", "as", "into", "about",
        "here", "there", "now", "then", "sentence", "continues", "line", "just", "only", "not",
        "please", "thank", "thanks", "hello", "hi", "hey", "yes", "no", "ok", "okay", "watch", "look",
        "let", "lets", "make", "try", "again", "see", "go", "come", "stop", "wait", "keep", "take",
    ]

    private static func looksLikeWrappedMonolingualJapanese(kanjiLine: String, kanaLine: String) -> Bool {
        let kTrim = kanjiLine.trimmingCharacters(in: .whitespacesAndNewlines)
        let rTrim = kanaLine.trimmingCharacters(in: .whitespacesAndNewlines)
        // Wrapped monolingual Japanese occurs ONLY when the kana line starts with a bound Japanese case particle
        // or verb/copula inflection (e.g. "東京駅" + "に着きました") and the kanji line carries no Mandarin markers
        // or terminal punctuation. Standalone Japanese utterances ("ありがとう") paired with Chinese ("谢谢") stay bilingual!
        let hasMandarinMarker = kTrim.unicodeScalars.contains { mandarinIndicatorScalars.contains($0) }
        let hasJapaneseExclusiveKanji = kTrim.unicodeScalars.contains { japaneseExclusiveScalars.contains($0) }
        let endsTerminalPunct = kTrim.last.map { "。！？!?….".contains($0) } ?? false
        if !hasMandarinMarker && !endsTerminalPunct {
            if japaneseBoundContinuationPrefixes.contains(where: { rTrim.hasPrefix($0) }) || hasJapaneseExclusiveKanji {
                return true
            }
        }
        return false
    }

    private static func hasFullwidthCJKPunctuation(_ text: String) -> Bool {
        text.unicodeScalars.contains { s in
            (0x3001...0x303F).contains(s.value) || (0xFF01...0xFF60).contains(s.value)
        }
    }

    private static let brandStripPunctSet: CharacterSet = {
        var cs = CharacterSet.punctuationCharacters
        cs.formUnion(CharacterSet(charactersIn: "。，、！？；：“”‘’（）【】《》"))
        return cs
    }()

    private static func looksLikePreservedBrandTargetToken(_ line: String, pairedWith sourceLine: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let srcTrimmed = sourceLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !srcTrimmed.isEmpty, trimmed.count <= 32,
              !containsCJK(trimmed), !containsJapaneseKana(trimmed) else {
            return false
        }
        let hasCJKFullwidthPunct = hasFullwidthCJKPunctuation(trimmed)
        // Reject lines ending in ASCII prose sentence punctuation unless carrying CJK fullwidth punctuation (e.g. "Multiplier。")
        if !hasCJKFullwidthPunct, let last = trimmed.last, ".!?,;:".contains(last) {
            return false
        }
        let rawTokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard (1...4).contains(rawTokens.count) else { return false }

        let srcComparableWords = Set(
            srcTrimmed
                .split(whereSeparator: { $0.isWhitespace })
                .map { String($0).trimmingCharacters(in: brandStripPunctSet).lowercased() }
                .filter { !$0.isEmpty }
        )
        guard !srcComparableWords.isEmpty else { return false }

        let hasDigitOrSymbol = trimmed.unicodeScalars.contains {
            CharacterSet.decimalDigits.contains($0) || "+-/#".unicodeScalars.contains($0)
        }
        var hasAcronymOrCamelCase = false
        var targetComparableWords: [String] = []

        for tok in rawTokens {
            let clean = tok.trimmingCharacters(in: brandStripPunctSet)
            let cleanLow = clean.lowercased()
            guard !cleanLow.isEmpty else { return false }
            if englishProseStopwords.contains(cleanLow) {
                return false
            }
            if let first = clean.first, first.isLetter && first.isLowercase {
                return false
            }
            targetComparableWords.append(cleanLow)
            let lettersOnly = clean.filter(\.isLetter)
            if lettersOnly.count >= 2 && lettersOnly.allSatisfy(\.isUppercase) {
                hasAcronymOrCamelCase = true
            } else if lettersOnly.count >= 3 && lettersOnly.dropFirst().contains(where: \.isUppercase) {
                hasAcronymOrCamelCase = true
            }
        }

        // Every preserved brand token on the target track MUST also appear in the paired source line!
        // This prevents wrapped monolingual English like "COVID-19\nhas changed everything." from ever being misread as bilingual.
        guard targetComparableWords.allSatisfy({ srcComparableWords.contains($0) }) else {
            return false
        }

        if hasCJKFullwidthPunct || hasDigitOrSymbol || hasAcronymOrCamelCase {
            return true
        }
        let cleanTargetJoined = targetComparableWords.joined(separator: " ")
        let cleanSourceJoined = srcTrimmed
            .split(whereSeparator: { $0.isWhitespace })
            .map { String($0).trimmingCharacters(in: brandStripPunctSet).lowercased() }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if cleanTargetJoined == cleanSourceJoined && rawTokens.allSatisfy({ $0.first?.isUppercase == true }) {
            return true
        }
        guard rawTokens.count >= 2, rawTokens.allSatisfy({ $0.first?.isUppercase == true }) else {
            return false
        }
        return true
    }

    private static func splitBilingualLines(_ lines: [String]) -> (source: String, target: String, isBilingual: Bool) {
        let res = splitBilingualLinesDetailed(lines)
        return (res.source, res.target, res.isBilingual)
    }

    private static func splitBilingualLinesDetailed(_ lines: [String]) -> (source: String, target: String, isBilingual: Bool, topIsTarget: Bool?) {
        if lines.count == 1 {
            return (lines[0], "", false, nil)
        }
        let first = lines[0]
        let rest = lines.dropFirst().joined(separator: " ")
        let firstCJK = containsCJK(first)
        let restCJK = containsCJK(rest)
        let firstKana = containsJapaneseKana(first)
        let restKana = containsJapaneseKana(rest)

        // Do not split wrapped monolingual Japanese where one line happens to be pure Kana and the other has Kanji+Kana!
        if (firstKana && restKana) || (firstKana && !firstCJK && restCJK && restKana) || (restKana && !restCJK && firstCJK && firstKana) {
            return (lines.joined(separator: ""), "", false, nil)
        }

        if firstCJK && !restCJK {
            // Guard against 2-line wrapped Japanese where line 1 has Kanji ("東京駅") and line 2 is pure Hiragana ("です" / "へ行く")
            if !firstKana && restKana && looksLikeWrappedMonolingualJapanese(kanjiLine: first, kanaLine: rest) {
                return (lines.joined(separator: ""), "", false, nil)
            }
            return (rest, first, true, true)
        } else if !firstCJK && restCJK {
            if firstKana && !restKana && looksLikeWrappedMonolingualJapanese(kanjiLine: rest, kanaLine: first) {
                return (lines.joined(separator: ""), "", false, nil)
            }
            return (first, rest, true, false)
        } else if firstCJK && restCJK {
            // Distinguish Chinese translation from Japanese original containing Kanji + Kana (e.g. "看见这光泽了吗？" / "この艶、見える？"),
            // while refusing wrapped monolingual Japanese ("東京駅" / "に着きました")!
            if !firstKana && restKana {
                if looksLikeWrappedMonolingualJapanese(kanjiLine: first, kanaLine: rest) {
                    return (lines.joined(separator: ""), "", false, nil)
                }
                return (rest, first, true, true)
            } else if firstKana && !restKana {
                if looksLikeWrappedMonolingualJapanese(kanjiLine: rest, kanaLine: first) {
                    return (lines.joined(separator: ""), "", false, nil)
                }
                return (first, rest, true, false)
            }
        }
        // Preserved Latin brand token carrying fullwidth CJK punctuation paired with its ASCII source counterpart (e.g. "Multiplier。\nMultiplier.")
        if !firstCJK && !restCJK && !firstKana && !restKana {
            let firstFullwidth = hasFullwidthCJKPunctuation(first)
            let restFullwidth = hasFullwidthCJKPunctuation(rest)
            if firstFullwidth && !restFullwidth && looksLikePreservedBrandTargetToken(first, pairedWith: rest) {
                return (rest, first, true, true)
            } else if restFullwidth && !firstFullwidth && looksLikePreservedBrandTargetToken(rest, pairedWith: first) {
                return (first, rest, true, false)
            }
        }
        return (lines.joined(separator: " "), "", false, nil)
    }

    /// In an overwhelmingly bilingual SRT (>= 80% unambiguous bilingual blocks with >= 90% consistent top/bottom track order),
    /// preserve 2-line blocks ONLY when the target-side line is an unambiguous preserved brand/model token (e.g. "Opus 5.6")
    /// or pure-Kanji CJK paired with Chinese — NEVER splitting wrapped monolingual English prose ("This sentence\ncontinues here.")!
    private static func applyDominantBilingualOrientationFallback(
        cues: inout [SubtitleCue],
        unresolvedTwoLineBlocks: [Int: (String, String)],
        bilingualCount: inout Int,
        topIsTargetCount: Int,
        bottomIsTargetCount: Int
    ) {
        guard !unresolvedTwoLineBlocks.isEmpty,
              cues.count >= 5,
              Double(bilingualCount) / Double(cues.count) >= 0.80 else {
            return
        }
        let orientedTotal = topIsTargetCount + bottomIsTargetCount
        guard orientedTotal > 0 else { return }
        let dominantTopRatio = Double(max(topIsTargetCount, bottomIsTargetCount)) / Double(orientedTotal)
        guard dominantTopRatio >= 0.90 else { return }
        let topIsTarget = topIsTargetCount >= bottomIsTargetCount

        for (idx, pair) in unresolvedTwoLineBlocks where cues.indices.contains(idx) {
            let candidateTarget = topIsTarget ? pair.0 : pair.1
            let candidateSource = topIsTarget ? pair.1 : pair.0
            let bothHanOnly = containsCJK(candidateTarget) && containsCJK(candidateSource)
                && !containsJapaneseKana(candidateTarget) && !containsJapaneseKana(candidateSource)
                && candidateTarget != candidateSource
            let brandTarget = looksLikePreservedBrandTargetToken(candidateTarget, pairedWith: candidateSource)
            guard bothHanOnly || brandTarget else { continue }
            cues[idx].targetText = candidateTarget
            cues[idx].sourceText = candidateSource
            bilingualCount += 1
        }
    }

    public static func parseArrowTimecode(_ line: String) -> (Int, Int)? {
        let parts = line.components(separatedBy: "-->")
        guard parts.count == 2 else { return nil }
        let left = parts[0].trimmingCharacters(in: .whitespaces)
        let rightToken = parts[1].trimmingCharacters(in: .whitespaces).components(separatedBy: .whitespaces).first ?? ""
        guard let s = parseFlexibleTime(left), let e = parseFlexibleTime(rightToken) else { return nil }
        return (s, max(s + 40, e))
    }

    private static func parseFlexibleTime(_ raw: String) -> Int? {
        let cleaned = raw.replacingOccurrences(of: ",", with: ".")
        let segs = cleaned.split(separator: ":", omittingEmptySubsequences: false)
        guard segs.count == 2 || segs.count == 3,
              segs.dropLast().allSatisfy({ Int($0) != nil }) else { return nil }
        return PacificTime.parseTimecodeMs(cleaned)
    }

    private static func parseASSTime(_ raw: String) -> Int? {
        parseFlexibleTime(raw.trimmingCharacters(in: .whitespaces))
    }

    public static func formatSRTTime(_ ms: Int) -> String {
        let c = max(0, ms)
        let h = c / 3_600_000
        let m = (c % 3_600_000) / 60_000
        let s = (c % 60_000) / 1000
        let r = c % 1000
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, r)
    }

    public static func formatVTTTime(_ ms: Int) -> String {
        let c = max(0, ms)
        let h = c / 3_600_000
        let m = (c % 3_600_000) / 60_000
        let s = (c % 60_000) / 1000
        let r = c % 1000
        return String(format: "%02d:%02d:%02d.%03d", h, m, s, r)
    }

    public static func formatASSTime(_ ms: Int) -> String {
        let c = max(0, ms)
        let h = c / 3_600_000
        let m = (c % 3_600_000) / 60_000
        let s = (c % 60_000) / 1000
        let cs = (c % 1000) / 10
        return String(format: "%d:%02d:%02d.%02d", h, m, s, cs)
    }

    private static func stripHTMLTags(_ s: String) -> String {
        s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
    }

    private static func stripVTTInlineTimestamps(_ s: String) -> String {
        s.replacingOccurrences(of: #"<\d{2}:\d{2}:\d{2}\.\d{3}>"#, with: "", options: .regularExpression)
    }

    private static func stripASSOverrides(_ s: String) -> String {
        s.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func splitFirst(_ s: String, separator: Character, maxSplits: Int) -> [String] {
        var result: [String] = []
        var current = ""
        var splits = 0
        for ch in s {
            if ch == separator && splits < maxSplits {
                result.append(current)
                current = ""
                splits += 1
            } else {
                current.append(ch)
            }
        }
        result.append(current)
        return result
    }

    private static func escapeASSText(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r\n", with: "\\N")
            .replacingOccurrences(of: "\n", with: "\\N")
    }

    public static func assColor(hex: String, alphaHex: String = "00") -> String {
        let clean = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard clean.count == 6 else { return "&H\(alphaHex)FFFFFF" }
        let r = clean.prefix(2)
        let g = clean.dropFirst(2).prefix(2)
        let b = clean.suffix(2)
        return "&H\(alphaHex)\(b)\(g)\(r)".uppercased()
    }

    private static func alphaByte(opacity: Double) -> String {
        let clamped = min(1.0, max(0.0, opacity))
        let inverted = Int(((1.0 - clamped) * 255.0).rounded())
        return String(format: "%02X", inverted)
    }

    private static func assFontFamilyName(_ fontName: String) -> String {
        if fontName.hasPrefix("PingFangSC") { return "PingFang SC" }
        if fontName.hasPrefix("SFPro") { return "SF Pro Text" }
        return fontName
    }
}

// MARK: - Glossary Pack Import / Export Codec (CSV, TSV, TXT, JSON)

public enum GlossaryPackCodec {

    public static func importEntries(fromText text: String, filename: String = "", packId: String) -> [GlossaryEntry] {
        let clean = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return [] }

        let ext = (filename as NSString).pathExtension.lowercased()
        if ext == "json" || clean.hasPrefix("[") || clean.hasPrefix("{") {
            let jsonEntries = parseJSONEntries(clean, packId: packId)
            if !jsonEntries.isEmpty { return jsonEntries }
        }

        return parseDelimitedEntries(clean, packId: packId)
    }

    private static func parseJSONEntries(_ text: String, packId: String) -> [GlossaryEntry] {
        guard let data = text.data(using: .utf8) else { return [] }
        let decoder = JSONDecoder()

        if let decoded = try? decoder.decode([GlossaryEntry].self, from: data), !decoded.isEmpty {
            return decoded.map { e in
                var copy = e
                copy.id = UUID()
                copy.packId = packId
                return copy
            }
        }

        if let root = try? JSONSerialization.jsonObject(with: data) {
            let rawList: [[String: Any]]
            if let arr = root as? [[String: Any]] {
                rawList = arr
            } else if let dict = root as? [String: Any], let arr = dict["entries"] as? [[String: Any]] {
                rawList = arr
            } else if let dict = root as? [String: String] {
                return dict.keys.sorted().compactMap { key in
                    let src = key.trimmingCharacters(in: .whitespacesAndNewlines)
                    let dst = (dict[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !src.isEmpty else { return nil }
                    let pol: GlossaryPolicy = (dst.isEmpty || dst == src) ? .keepOriginal : .forceTranslate
                    return GlossaryEntry(packId: packId, sourceTerm: src, targetTerm: dst.isEmpty ? src : dst, policy: pol)
                }
            } else {
                return []
            }

            return rawList.compactMap { item in
                let src = ((item["sourceTerm"] as? String)
                    ?? (item["source"] as? String)
                    ?? (item["term"] as? String)
                    ?? (item["en"] as? String)
                    ?? (item["原文"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !src.isEmpty else { return nil }
                let dst = ((item["targetTerm"] as? String)
                    ?? (item["target"] as? String)
                    ?? (item["translation"] as? String)
                    ?? (item["zh"] as? String)
                    ?? (item["译文"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let policyStr = (item["policy"] as? String) ?? (item["策略"] as? String) ?? ""
                let notes = (item["notes"] as? String) ?? (item["note"] as? String) ?? (item["备注"] as? String) ?? ""
                let finalTarget = dst.isEmpty ? src : dst
                let policy = parsePolicy(policyStr, source: src, target: finalTarget)
                return GlossaryEntry(packId: packId, sourceTerm: src, targetTerm: finalTarget, policy: policy, notes: notes)
            }
        }
        return []
    }

    private static func parseDelimitedEntries(_ text: String, packId: String) -> [GlossaryEntry] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        var out: [GlossaryEntry] = []
        var seen: Set<String> = []

        for (idx, rawLine) in lines.enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix("//") else { continue }

            let fields: [String]
            if line.contains("\t") {
                fields = line.components(separatedBy: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
            } else if line.contains("=>") {
                fields = line.components(separatedBy: "=>").map { $0.trimmingCharacters(in: .whitespaces) }
            } else if line.contains("->") {
                fields = line.components(separatedBy: "->").map { $0.trimmingCharacters(in: .whitespaces) }
            } else if line.contains("=") && !line.contains(",") {
                fields = line.components(separatedBy: "=").map { $0.trimmingCharacters(in: .whitespaces) }
            } else if line.contains(",") || line.contains("，") {
                let normalized = line.contains(",") ? line : line.replacingOccurrences(of: "，", with: ",")
                fields = parseCSVRow(normalized)
            } else {
                fields = [line]
            }

            let src = (fields.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !src.isEmpty else { continue }

            // Skip header row
            if idx == 0 {
                let low = src.lowercased()
                if ["source", "sourceterm", "term", "english", "en", "original", "原文", "术语", "英文"].contains(low) {
                    continue
                }
            }

            let rawTarget = fields.count >= 2 ? fields[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let rawPolicy = fields.count >= 3 ? fields[2].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let rawNotes = fields.count >= 4 ? fields[3].trimmingCharacters(in: .whitespacesAndNewlines) : ""

            let target = rawTarget.isEmpty ? src : rawTarget
            let policy = parsePolicy(rawPolicy, source: src, target: target)
            let dedupeKey = src.lowercased()
            if seen.contains(dedupeKey) { continue }
            seen.insert(dedupeKey)

            out.append(GlossaryEntry(
                packId: packId,
                sourceTerm: src,
                targetTerm: target,
                policy: policy,
                scope: .global,
                notes: rawNotes
            ))
        }
        return out
    }

    private static func parsePolicy(_ raw: String, source: String, target: String) -> GlossaryPolicy {
        let low = raw.lowercased()
        if low.contains("keep") || low.contains("保留") || low.contains("原词") {
            return .keepOriginal
        }
        if low.contains("prefer") || low.contains("参考") {
            return .prefer
        }
        if low.contains("force") || low.contains("强制") || low.contains("统一") {
            return .forceTranslate
        }
        return source.caseInsensitiveCompare(target) == .orderedSame ? .keepOriginal : .forceTranslate
    }

    private static func parseCSVRow(_ row: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        let chars = Array(row)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "\"" {
                if inQuotes && i + 1 < chars.count && chars[i + 1] == "\"" {
                    current.append("\"")
                    i += 1
                } else {
                    inQuotes.toggle()
                }
            } else if ch == "," && !inQuotes {
                result.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
            i += 1
        }
        result.append(current.trimmingCharacters(in: .whitespaces))
        return result
    }

    public static func exportCSV(entries: [GlossaryEntry]) -> String {
        func csvEscape(_ s: String) -> String {
            if s.contains(",") || s.contains("\"") || s.contains("\n") {
                return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            return s
        }
        var lines = ["source,target,policy,notes"]
        for e in entries {
            lines.append([
                csvEscape(e.sourceTerm),
                csvEscape(e.targetTerm),
                csvEscape(e.policy.rawValue),
                csvEscape(e.notes),
            ].joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func exportJSON(pack: GlossaryPack, entries: [GlossaryEntry]) -> String {
        struct BundlePayload: Encodable {
            let packName: String
            let packNotes: String
            let entries: [GlossaryEntry]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(BundlePayload(packName: pack.name, packNotes: pack.notes, entries: entries)) {
            return String(decoding: data, as: UTF8.self) + "\n"
        }
        return "[]\n"
    }
}
