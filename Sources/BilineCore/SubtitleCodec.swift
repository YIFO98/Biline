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

public enum SubtitleCodec {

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
        var bilingualCount = 0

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

            let (src, tgt, isBi) = splitBilingualLines(textLines)
            if isBi { bilingualCount += 1 }
            cues.append(SubtitleCue(
                index: cues.count + 1,
                startMs: startMs,
                endMs: endMs,
                sourceText: src,
                targetText: tgt
            ))
        }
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
            // YouTube VTT rolling caption deduplication
            if let last = rawCues.last, last.sourceText == src && last.targetText == tgt {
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
        }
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
            dialogues.append(RawDialogue(startMs: startMs, endMs: endMs, style: style, text: cleaned))
        }

        // Group same-timestamp Chinese/Original dual-track ASS dialogues
        var grouped: [SubtitleCue] = []
        var bilingualCount = 0

        for d in dialogues {
            let subLines = d.text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if subLines.count >= 2 {
                let (src, tgt, isBi) = splitBilingualLines(subLines)
                if isBi { bilingualCount += 1 }
                grouped.append(SubtitleCue(index: grouped.count + 1, startMs: d.startMs, endMs: d.endMs, sourceText: src, targetText: tgt))
                continue
            }
            let text = subLines.first ?? d.text
            let isChineseLine = containsCJK(text) || d.style.lowercased().contains("zh") || d.style.lowercased().contains("cn") || d.style.lowercased().contains("chi")
            if let lastIdx = grouped.lastIndex(where: { abs($0.startMs - d.startMs) <= 80 && abs($0.endMs - d.endMs) <= 80 }) {
                if isChineseLine && grouped[lastIdx].targetText.isEmpty {
                    grouped[lastIdx].targetText = text
                    if !grouped[lastIdx].sourceText.isEmpty { bilingualCount += 1 }
                    continue
                } else if !isChineseLine && grouped[lastIdx].sourceText.isEmpty {
                    grouped[lastIdx].sourceText = text
                    if !grouped[lastIdx].targetText.isEmpty { bilingualCount += 1 }
                    continue
                }
            }
            if isChineseLine {
                grouped.append(SubtitleCue(index: grouped.count + 1, startMs: d.startMs, endMs: d.endMs, sourceText: "", targetText: text))
            } else {
                grouped.append(SubtitleCue(index: grouped.count + 1, startMs: d.startMs, endMs: d.endMs, sourceText: text, targetText: ""))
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

    // MARK: Export SRT

    public static func exportSRT(
        cues: [SubtitleCue],
        mode: SubtitleExportMode = .bilingual,
        punctuation: SubtitlePunctuationStyle = .keepAll,
        swapTrackOrder: Bool = false
    ) -> String {
        var chunks: [String] = []
        for (idx, cue) in cues.enumerated() {
            let lineText: String
            switch mode {
            case .bilingual:
                let top = formatDisplayText(cue.targetText, punctuation: punctuation)
                let bot = formatDisplayText(cue.sourceText, punctuation: punctuation)
                if !top.isEmpty && !bot.isEmpty {
                    lineText = swapTrackOrder ? "\(bot)\n\(top)" : "\(top)\n\(bot)"
                } else {
                    lineText = top.isEmpty ? bot : top
                }
            case .chineseOnly:
                let top = formatDisplayText(cue.targetText, punctuation: punctuation)
                lineText = top.isEmpty ? formatDisplayText(cue.sourceText, punctuation: punctuation) : top
            case .sourceOnly:
                lineText = formatDisplayText(cue.sourceText, punctuation: punctuation)
            }
            guard !lineText.isEmpty else { continue }
            chunks.append("\(idx + 1)\n\(formatSRTTime(cue.startMs)) --> \(formatSRTTime(cue.endMs))\n\(lineText)")
        }
        return chunks.joined(separator: "\n\n") + "\n"
    }

    // MARK: Export VTT (WebVTT)

    public static func exportVTT(
        cues: [SubtitleCue],
        mode: SubtitleExportMode = .bilingual,
        punctuation: SubtitlePunctuationStyle = .keepAll,
        swapTrackOrder: Bool = false
    ) -> String {
        var blocks: [String] = ["WEBVTT"]
        for cue in cues {
            let lineText: String
            switch mode {
            case .bilingual:
                let top = formatDisplayText(cue.targetText, punctuation: punctuation)
                let bot = formatDisplayText(cue.sourceText, punctuation: punctuation)
                if !top.isEmpty && !bot.isEmpty {
                    lineText = swapTrackOrder ? "\(bot)\n\(top)" : "\(top)\n\(bot)"
                } else {
                    lineText = top.isEmpty ? bot : top
                }
            case .chineseOnly:
                let top = formatDisplayText(cue.targetText, punctuation: punctuation)
                lineText = top.isEmpty ? formatDisplayText(cue.sourceText, punctuation: punctuation) : top
            case .sourceOnly:
                lineText = formatDisplayText(cue.sourceText, punctuation: punctuation)
            }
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
        swapTrackOrder: Bool = false
    ) -> String {
        var lines: [String] = []
        for cue in cues {
            let text: String
            switch mode {
            case .bilingual:
                let top = formatDisplayText(cue.targetText, punctuation: punctuation)
                let bot = formatDisplayText(cue.sourceText, punctuation: punctuation)
                if !top.isEmpty && !bot.isEmpty && top != bot {
                    text = swapTrackOrder ? "\(bot)\n\(top)" : "\(top)\n\(bot)"
                } else {
                    text = top.isEmpty ? bot : top
                }
            case .chineseOnly:
                let top = formatDisplayText(cue.targetText, punctuation: punctuation)
                text = top.isEmpty ? formatDisplayText(cue.sourceText, punctuation: punctuation) : top
            case .sourceOnly:
                text = formatDisplayText(cue.sourceText, punctuation: punctuation)
            }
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
        let zhEnabled = (mode == .bilingual || mode == .chineseOnly) && preset.chineseTop.enabled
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
        ]

        let zhAnchor = placement.assOverride(height: videoHeight, bottom: zhMarginV)
        let srcAnchor = placement.assOverride(height: videoHeight, bottom: baseMarginV)
        for cue in cues {
            let start = formatASSTime(cue.startMs)
            let end = formatASSTime(cue.endMs)
            let rawTop = (mode == .bilingual && preset.swapTrackOrder) ? cue.sourceText : cue.targetText
            let rawBot = (mode == .bilingual && preset.swapTrackOrder) ? cue.targetText : cue.sourceText
            let zh = escapeASSText(formatDisplayText(rawTop, punctuation: preset.punctuationStyle))
            let src = escapeASSText(formatDisplayText(rawBot, punctuation: preset.punctuationStyle))

            if zhEnabled && !zh.isEmpty {
                out.append("Dialogue: 1,\(start),\(end),Chinese,,0,0,0,,\(zhAnchor)\(zh)")
            }
            if srcEnabled && !src.isEmpty {
                out.append("Dialogue: 0,\(start),\(end),Original,,0,0,0,,\(srcAnchor)\(src)")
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

    private static func splitBilingualLines(_ lines: [String]) -> (source: String, target: String, isBilingual: Bool) {
        if lines.count == 1 {
            return (lines[0], "", false)
        }
        let first = lines[0]
        let rest = lines.dropFirst().joined(separator: " ")
        let firstCJK = containsCJK(first)
        let restCJK = containsCJK(rest)
        if firstCJK && !restCJK {
            return (rest, first, true)
        } else if !firstCJK && restCJK {
            return (first, rest, true)
        }
        return (lines.joined(separator: " "), "", false)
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
