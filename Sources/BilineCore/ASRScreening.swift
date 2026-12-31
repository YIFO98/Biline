import Foundation

/// Quality comes from the response, never from the volume of a single audio bin.
/// Missing or malformed values are unknown, not evidence of silence.
public struct ASRSegmentQuality: Codable, Equatable, Sendable {
    public let startMs: Int
    public let endMs: Int
    public let noSpeechProbability: Double?
    public let averageLogProbability: Double?
    public let compressionRatio: Double?

    init(segment: [String: Any], startMs: Int, endMs: Int) {
        self.startMs = startMs
        self.endMs = endMs
        func number(_ key: String) -> Double? {
            guard let value = segment[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  value.doubleValue.isFinite else { return nil }
            return value.doubleValue
        }
        noSpeechProbability = number("no_speech_prob").flatMap { (0...1).contains($0) ? $0 : nil }
        averageLogProbability = number("avg_logprob").flatMap { $0 <= 0 ? $0 : nil }
        compressionRatio = number("compression_ratio").flatMap { $0 >= 0 ? $0 : nil }
    }

    var shouldReject: Bool {
        if let compressionRatio, compressionRatio >= 2.4 { return true }
        guard let p = noSpeechProbability else { return false }
        return p >= 0.85 || (p >= 0.72 && (averageLogProbability ?? 0) <= -0.75)
    }

    var needsAudition: Bool {
        (noSpeechProbability ?? 0) >= 0.60 || (compressionRatio ?? 0) >= 2.1
    }
}

/// Stored inside the existing checkpoint JSON. Older cached chunks remain reusable.
/// No rejected words, prompts or audio are needed to replay the decision.
public struct ASRScreeningReport: Codable, Equatable, Sendable {
    public var rejectedCount: Int = 0
    public var segments: [ASRSegmentQuality] = []
}

/// Scoped to incoming recognition only. Never apply this policy to imports or existing drafts.
enum ASRScreening {
    /// A reused audio chunk can occur more than once. Use the end time (not
    /// stretched on display) so each occurrence owns only its own words.
    private struct WordEnd: Hashable {
        let time: Int
        let text: String
        init(_ word: WordTiming) { time = word.endMs; text = word.word }
    }

    struct Result {
        var cues: [SubtitleCue]
        var words: [WordTiming]
        var rejectedCount: Int
    }

    private static let credits: Set<String> = [
        "subtitles by", "amara org", "視聴ありがとうございました", "ご視聴ありがとうございました",
        "mbc뉴스", "자막 제공", "thanks for watching", "thank you for watching",
        "subscribe", "please subscribe", "subscribe to my channel", "subscribe to our channel",
        "like and subscribe", "share with your friends", "if you enjoyed this video"
    ]
    private static let headlessOutroPrefixes = [
        "you enjoyed this video please", "you enjoyed this video make sure", "you enjoyed this video don t",
        "you liked this video please", "you liked this video make sure", "you liked this video don t",
        "you like this video please", "you like this video make sure", "you like this video don t"
    ]
    private static let prompts = [
        "thanks for watching", "thank you for watching", "thanks so much for watching",
        "thank you so much for watching", "if you enjoyed this video",
        "if you liked this video", "if you like this video", "please subscribe", "subscribe to my channel",
        "subscribe to our channel", "like and subscribe", "share with your friends", "please like and subscribe",
        "don t forget to like", "don t forget to subscribe",
        "like share and subscribe", "like comment and subscribe", "please like comment and subscribe"
    ] + headlessOutroPrefixes
    private static let promptVocabulary: Set<String> = [
        "if", "you", "enjoyed", "liked", "this", "the", "my", "our", "a", "us", "video", "videos", "it", "please",
        "thanks", "thank", "so", "much", "for", "watching", "like", "comment", "comments", "add", "leave",
        "share", "with", "your", "friends", "family", "and", "subscribe", "to", "channel", "don", "t",
        "forget", "hit", "bell", "notification", "button", "below", "see", "in", "next", "time", "no",
        "more", "content", "make", "sure", "give", "thumbs", "up", "turn", "on", "notifications"
    ]
    private static let nonverbal: Set<String> = [
        "ah", "aah", "ahh", "uh", "uhh", "huh", "hm", "hmm", "um", "mm", "ooh", "ugh", "啊", "呃", "唔"
    ]

    private static func normalized(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "&", with: " and ").split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    private static func isPrompt(_ text: String) -> Bool {
        if credits.contains(text) { return true }
        if text.hasSuffix(" thank you") { return false }
        let words = text.split(separator: " ")
        if let index = words.firstIndex(of: "watching"), index + 2 < words.count,
           ["my", "our", "your", "the"].contains(words[index + 1]),
           !["video", "videos", "channel"].contains(words[index + 2]) { return false }
        guard prompts.contains(where: { text == $0 || text.hasPrefix($0 + " ") }) else { return false }
        // "Thanks for watching my dog" and references to subscriptions inside a real
        // sentence are dialogue. Require a self-contained outro, not a substring.
        return words.allSatisfy { promptVocabulary.contains(String($0)) }
    }

    private static func rejection(_ cue: SubtitleCue, normalized text: String) -> Bool {
        let raw = cue.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            return raw.isEmpty || raw.allSatisfy { $0.isPunctuation || $0.isWhitespace || "♪♫♬♩".contains($0) }
        }
        if TimelineGapDetector.isPureBracketedSoundEffect(raw) || isPrompt(text) { return true }
        let tokens = text.split(separator: " ")
        guard let first = tokens.first else { return false }
        if first == "theme" && tokens.allSatisfy({ $0 == first }) { return true }
        if first == "a", tokens.allSatisfy({ $0 == first }) { return true }
        if first.count == 1, first.first?.isLetter == true, tokens.count >= 3,
           tokens.allSatisfy({ $0 == first }), first.first?.isASCII == true { return true }
        if text.count >= 4, text.first == "a" {
            let trailing = text.drop(while: { $0 == "a" })
            if trailing.allSatisfy({ $0 == "h" }), (text.count - trailing.count >= 2 || trailing.count >= 3) {
                return true
            }
        }
        if nonverbal.contains(text), cue.durationMs < 180 { return true }
        // Don't blacklist "No!" or a spoken "Oh no!". Only reject the implausibly
        // compressed two-word exclamation (including rapid N-repeat loops).
        if tokens.count >= 2, tokens.count.isMultiple(of: 2),
           tokens.indices.allSatisfy({ tokens[$0] == ($0.isMultiple(of: 2) ? "oh" : "no") }) {
            return cue.durationMs < tokens.count * 150
        }
        return false
    }

    private static func needsAudition(_ cue: SubtitleCue, normalized text: String, isolated: Bool) -> Bool {
        let parts = text.split(separator: " ")
        if let first = parts.first, parts.count > 1, first.count == 1, parts.allSatisfy({ $0 == first }) {
            return true
        }
        if text.count >= 3, let first = text.first, first.isLetter, text.allSatisfy({ $0 == first }) { return true }
        guard isolated, cue.durationMs < 350 else { return false }
        return nonverbal.contains(text) || text == "oh" || text == "oh no"
            || (parts.count <= 2 && (cue.sourceText.hasSuffix("!") || cue.sourceText.hasSuffix("！")))
    }

    /// A provider or a line-width split may wrap one boilerplate phrase over several
    /// rows. Join only adjacent fragments with an incomplete prefix or continuation.
    private static func promptRows(_ cues: [SubtitleCue], texts: [String]) -> Set<Int> {
        var rejected: Set<Int> = []
        for i in texts.indices {
            let start = texts[i]
            guard !start.isEmpty, !rejected.contains(i),
                  prompts.contains(where: { $0 == start || $0.hasPrefix(start + " ") || start.hasPrefix($0 + " ") }) else { continue }
            var phrase = start
            var last = i
            for j in (i + 1)..<min(cues.count, i + 6) {
                guard cues[j].startMs - cues[j - 1].endMs <= 450,
                      !texts[j].isEmpty, texts[j] != "no", texts[j] != "thank you",
                      !SmartCueMerger.endsSentenceInSource(cues[j - 1].sourceText) else { break }
                phrase += " " + texts[j]
                if isPrompt(phrase) { last = j }
                if phrase.count > 240 { break }
            }
            if last > i {
                rejected.formUnion(i...last)
            }
            let matchedPhrase = last > i ? texts[i...last].joined(separator: " ") : start
            if (last > i || isPrompt(start)),
               headlessOutroPrefixes.contains(where: { matchedPhrase == $0 || matchedPhrase.hasPrefix($0 + " ") }),
               i > 0, texts[i - 1] == "if", !SmartCueMerger.endsSentenceInSource(cues[i - 1].sourceText) {
                rejected.insert(i - 1)
                if last == i { rejected.insert(i) }
            }
        }
        return rejected
    }

    /// Half-open word ownership prevents one noisy segment from swallowing the first
    /// word of the next one. Use the raw provider times, before display stretching.
    static func review(_ cues: [SubtitleCue], words: [WordTiming] = [],
                       quality: [ASRSegmentQuality] = []) -> Result {
        let texts = cues.map { normalized($0.sourceText) }
        var rejected = promptRows(cues, texts: texts)
        var kept: [SubtitleCue] = []
        var windows: [Range<Int>] = []
        var rejectedWords: Set<WordEnd> = []
        for i in cues.indices {
            var cue = cues[i]
            let metrics = quality.indices.contains(i) ? quality[i] : nil
            let nearLeft = i > 0 && cue.startMs - cues[i - 1].endMs < 300
            let nearRight = i + 1 < cues.count && cues[i + 1].startMs - cue.endMs < 300
            // "a" or "theme" can be real words when the provider breaks in mid-sentence.
            let connectedWord = (texts[i] == "a" || texts[i] == "theme") && nearLeft && nearRight
                && texts[i - 1] != texts[i] && texts[i + 1] != texts[i]
                && !SmartCueMerger.endsSentenceInSource(cues[i - 1].sourceText)
                && !SmartCueMerger.endsSentenceInSource(cue.sourceText)
                && cues[i + 1].sourceText.first?.isLowercase == true
            if rejected.contains(i) || metrics?.shouldReject == true || (!connectedWord && rejection(cue, normalized: texts[i])) {
                rejected.insert(i)
                // An overlong word may already have been shortened for display and
                // its original midpoint may fall outside the visible cue.
                if !cue.words.isEmpty {
                    rejectedWords.formUnion(cue.words.map(WordEnd.init))
                } else {
                    windows.append((metrics?.startMs ?? cue.startMs)..<(metrics?.endMs ?? cue.endMs))
                }
                continue
            }
            if metrics?.needsAudition == true || needsAudition(cue, normalized: texts[i], isolated: !nearLeft && !nearRight) {
                cue.flags.insert(.suspectedHallucination)
            }
            kept.append(cue)
        }
        let survivingWords = rejected.isEmpty ? words : words.filter { word in
            if rejectedWords.contains(WordEnd(word)) { return false }
            let midpoint = word.startMs + (word.endMs - word.startMs) / 2
            return !windows.contains { $0.contains(midpoint) }
        }
        return Result(cues: kept, words: survivingWords, rejectedCount: rejected.count)
    }

    /// Some providers return complete segments but only partial word timings. Split
    /// the word stream at each uncovered segment BEFORE stretching or joining words.
    /// Never synthesize word timings for a segment-only response.
    static func regroup(_ words: [WordTiming], segments: [SubtitleCue], preset: SubtitleStylePreset) -> [SubtitleCue] {
        guard !words.isEmpty else { return segments }
        var cursor = 0
        var complete: [SubtitleCue] = []
        func flush(until limit: Int) {
            guard limit > cursor else { return }
            complete += SegmentationAndQC.segmentWordsIntoCues(
                words: Array(words[cursor..<limit]), maxSourceChars: preset.maxSourceCharsPerLine,
                maxChineseChars: preset.maxChineseCharsPerLine)
            cursor = limit
        }
        var first = 0
        for segment in segments.sorted(by: { $0.startMs < $1.startMs }) where segment.words.isEmpty {
            while first < words.count && words[first].endMs <= segment.startMs { first += 1 }
            if first == words.count || words[first].startMs >= segment.endMs {
                flush(until: first)
                complete.append(segment)
            }
        }
        flush(until: words.count)

        // Regrouping can change UUIDs and line breaks. Match warnings by time.
        let warnings = segments.filter { $0.flags.contains(.suspectedHallucination) }
        guard !warnings.isEmpty else { return complete }
        return complete.map { cue in
            var copy = cue
            if warnings.contains(where: { window in
                if cue.words.isEmpty { return cue.startMs < window.endMs && window.startMs < cue.endMs }
                return cue.words.contains { word in
                    let middle = word.startMs + (word.endMs - word.startMs) / 2
                    return middle >= window.startMs && middle < window.endMs
                }
            }) {
                copy.flags.insert(.suspectedHallucination)
            }
            return copy
        }
    }
}
