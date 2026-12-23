import Foundation
import AVFoundation

// MARK: - Forced Alignment, Speech-Energy VAD Chunking & Missed Opening Gap Detector

public struct SpeechEnergyIsland: Sendable, Equatable {
    public let startMs: Int
    public let endMs: Int
    public var durationMs: Int { max(1, endMs - startMs) }

    public init(startMs: Int, endMs: Int) {
        self.startMs = max(0, startMs)
        self.endMs = max(self.startMs + 1, endMs)
    }
}

public enum ForcedAligner {

    // MARK: 1. Fast AVAssetReader 100ms RMS Audio Energy Profile (<0.5s for 30 min video)

    public static func extractAudioEnergyBins(
        from mediaURL: URL,
        timeRangeMs: (startMs: Int, endMs: Int)? = nil,
        binMs: Int = 100
    ) async -> (bins: [Float], durationMs: Int) {
        let safeBinMs = max(20, binMs)
        let asset = AVURLAsset(url: mediaURL)
        guard let durCM = try? await asset.load(.duration),
              let tracks = try? await asset.loadTracks(withMediaType: .audio),
              let track = tracks.first else {
            return ([], 0)
        }
        let mediaSec = max(0.0, CMTimeGetSeconds(durCM))
        guard mediaSec.isFinite, mediaSec > 0.1 else { return ([], 0) }

        let rangeStartSec = max(0.0, min(mediaSec - 0.1, Double(timeRangeMs?.startMs ?? 0) / 1000.0))
        let rangeEndSec: Double = {
            if let r = timeRangeMs, r.endMs > r.startMs {
                return min(mediaSec, Double(r.endMs) / 1000.0)
            }
            return mediaSec
        }()
        let effSec = max(0.1, rangeEndSec - rangeStartSec)
        let effMs = Int((effSec * 1000.0).rounded())

        guard let reader = try? AVAssetReader(asset: asset) else { return ([], effMs) }
        if timeRangeMs != nil {
            reader.timeRange = CMTimeRange(
                start: CMTime(seconds: rangeStartSec, preferredTimescale: 600),
                duration: CMTime(seconds: effSec, preferredTimescale: 600)
            )
        }

        let sampleRate: Double = 8_000.0
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { return ([], effMs) }

        let samplesPerBin = max(1, Int((sampleRate * Double(safeBinMs) / 1000.0).rounded()))
        var bins: [Float] = []
        bins.reserveCapacity(effMs / safeBinMs + 8)

        var sumSq: Double = 0
        var countInBin = 0

        while let sb = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); return ([], 0) }
            guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            var length = 0
            var ptr: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
                  let ptr, length >= 2 else { continue }
            let sampleCount = length / 2
            ptr.withMemoryRebound(to: Int16.self, capacity: sampleCount) { samples in
                for i in 0..<sampleCount {
                    let norm = Double(samples[i]) / 32768.0
                    sumSq += norm * norm
                    countInBin += 1
                    if countInBin >= samplesPerBin {
                        let rms = Float(sqrt(sumSq / Double(countInBin)))
                        bins.append(rms)
                        sumSq = 0
                        countInBin = 0
                    }
                }
            }
        }
        if countInBin > 0 {
            bins.append(Float(sqrt(sumSq / Double(countInBin))))
        }
        return (bins, effMs)
    }

    // MARK: 2. Audible Opening Gap Detector (Catches Missed Japanese/Mixed-Language Intros Automatically!)

    /// Detects if the opening `[0, firstCue.startMs]` has sustained audible audio that ASR missed (e.g., 00:00–00:15.8 anime dialogue).
    public static func detectOpeningSpeechGap(
        cues: [SubtitleCue],
        energyBins: [Float],
        binMs: Int = 100,
        minGapMs: Int = 2_500,
        maxRescueEndMs: Int = 45_000
    ) -> (startMs: Int, endMs: Int)? {
        guard let firstStart = cues.map(\.startMs).min() else {
            // Completely empty transcription on audible clip -> check first 30s
            guard !energyBins.isEmpty else { return nil }
            let scanBins = min(energyBins.count, maxRescueEndMs / max(1, binMs))
            let activeCount = energyBins.prefix(scanBins).filter { $0 >= 0.012 }.count
            if activeCount * binMs >= 1_200 {
                return (0, min(maxRescueEndMs, scanBins * binMs))
            }
            return nil
        }

        guard firstStart >= minGapMs else { return nil }
        let cappedEnd = min(firstStart, maxRescueEndMs)

        // If we have audio energy bins, verify there is genuine audible signal (not dead silence!)
        if !energyBins.isEmpty {
            let endBin = min(energyBins.count, cappedEnd / max(1, binMs))
            guard endBin > 0 else { return nil }
            let openingSlice = Array(energyBins[0..<endBin])
            // Adaptive noise floor: compare against global median or fixed -38 dBFS (~0.0125)
            let sortedGlobal = energyBins.sorted()
            let p75 = sortedGlobal[min(sortedGlobal.count - 1, Int(Double(sortedGlobal.count) * 0.75))]
            let threshold = max(Float(0.012), min(Float(0.045), p75 * 0.22))
            let activeMs = openingSlice.filter { $0 >= threshold }.count * binMs
            // Need at least 900ms of audible content in the opening gap
            guard activeMs >= 900 else { return nil }
        }
        return (0, cappedEnd)
    }

    // MARK: 3. Pause-Valley VAD Chunk Planner (Replaces Giant 10-Min Blind Slices for Non-Timestamp Models)

    /// Splits a timeline into tight speech-friendly chunks (~50–75s) cutting cleanly at quiet pause valleys.
    public static func planVADSpeechChunkRanges(
        totalDurationMs: Int,
        energyBins: [Float],
        binMs: Int = 100,
        targetChunkMs: Int = 60_000,
        minChunkMs: Int = 35_000,
        maxChunkMs: Int = 85_000
    ) -> [(startMs: Int, endMs: Int)] {
        guard totalDurationMs > 0 else { return [] }
        guard minChunkMs > 0, targetChunkMs >= minChunkMs, maxChunkMs >= targetChunkMs else {
            return [(0, totalDurationMs)]
        }
        if totalDurationMs <= maxChunkMs {
            return [(0, totalDurationMs)]
        }

        var ranges: [(Int, Int)] = []
        var cursorMs = 0
        let safeBinMs = max(20, binMs)

        while cursorMs < totalDurationMs {
            let remaining = totalDurationMs - cursorMs
            if remaining <= maxChunkMs {
                ranges.append((cursorMs, totalDurationMs))
                break
            }

            let searchStartMs = cursorMs + minChunkMs
            let searchEndMs = min(totalDurationMs - 500, cursorMs + maxChunkMs)
            var bestCutMs = min(totalDurationMs, cursorMs + targetChunkMs)

            if !energyBins.isEmpty {
                let bLo = max(0, searchStartMs / safeBinMs)
                let bHi = min(energyBins.count - 1, searchEndMs / safeBinMs)
                if bHi > bLo + 2 {
                    // Find quietest 300ms window closest to targetChunkMs
                    let targetBin = (cursorMs + targetChunkMs) / safeBinMs
                    var bestScore = Float.greatestFiniteMagnitude
                    var bestBin = targetBin
                    for b in (bLo + 1)..<bHi {
                        let localAvg = (energyBins[b - 1] + energyBins[b] + energyBins[b + 1]) / 3.0
                        let distPenalty = Float(abs(b - targetBin)) * 0.00015
                        let score = localAvg + distPenalty
                        if score < bestScore {
                            bestScore = score
                            bestBin = b
                        }
                    }
                    bestCutMs = min(totalDurationMs, max(searchStartMs, bestBin * safeBinMs))
                }
            }

            ranges.append((cursorMs, bestCutMs))
            cursorMs = bestCutMs
        }
        return ranges
    }

    // MARK: 4. Speech Island Extraction (Active Vocal Spans Skipping Silence)

    public static func extractSpeechIslands(
        energyBins: [Float],
        binMs: Int = 100,
        chunkDurationMs: Int
    ) -> [SpeechEnergyIsland] {
        guard !energyBins.isEmpty else {
            return [SpeechEnergyIsland(startMs: 0, endMs: max(1, chunkDurationMs))]
        }
        let sorted = energyBins.sorted()
        let p20 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.20))]
        let p80 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.80))]
        let threshold = max(Float(0.010), p20 + (p80 - p20) * 0.20)

        var raw: [SpeechEnergyIsland] = []
        var activeStart: Int? = nil

        for (idx, rms) in energyBins.enumerated() {
            let tMs = idx * max(1, binMs)
            guard tMs < chunkDurationMs else { break }
            if rms >= threshold {
                if activeStart == nil { activeStart = tMs }
            } else if let s = activeStart {
                raw.append(SpeechEnergyIsland(startMs: s, endMs: min(chunkDurationMs, tMs + binMs)))
                activeStart = nil
            }
        }
        if let s = activeStart {
            raw.append(SpeechEnergyIsland(startMs: s, endMs: chunkDurationMs))
        }

        // Merge tiny silence dips <= 350ms inside continuous speech
        var merged: [SpeechEnergyIsland] = []
        for isl in raw {
            if let last = merged.last, isl.startMs - last.endMs <= 350 {
                merged[merged.count - 1] = SpeechEnergyIsland(startMs: last.startMs, endMs: max(last.endMs, isl.endMs))
            } else {
                merged.append(isl)
            }
        }
        let filtered = merged.filter { $0.durationMs >= 180 }
        return filtered.isEmpty ? [SpeechEnergyIsland(startMs: 0, endMs: max(1, chunkDurationMs))] : filtered
    }

    // MARK: 5. Monotonic Word-Anchor Forced Alignment (gpt-transcribe Text -> Local Metal Millisecond Anchors!)

    /// Aligns high-accuracy punctuated transcript text onto millisecond-accurate `anchorWords` (e.g., from $0 local Metal whisper-cli).
    /// Guaranteed monotonic, zero 10-minute drift, millisecond lock on every matched word.
    public static func alignTokensToAnchors(
        transcriptText: String,
        anchorWords: [WordTiming],
        chunkDurationMs: Int,
        energyBins: [Float] = [],
        binMs: Int = 100
    ) -> [WordTiming] {
        let tokens = tokenizeForAlignment(transcriptText)
        guard !tokens.isEmpty, chunkDurationMs > 0 else { return [] }
        let anchorWords = boundedWords(anchorWords, durationMs: chunkDurationMs)

        // If no local anchor words exist, fall back to speech-island energy timing
        guard !anchorWords.isEmpty else {
            return distributeTokensAcrossSpeechIslands(
                tokens: tokens,
                energyBins: energyBins,
                binMs: binMs,
                chunkDurationMs: chunkDurationMs
            )
        }

        let normTokens = tokens.map(normalizeToken)
        let normAnchors = anchorWords.map { normalizeToken($0.word) }

        // Monotonic anchored matching with bounded lookahead window (fast O(N * W))
        // Each entry: tokenIndex -> (anchorStartIndex, anchorEndIndex)
        var matchRanges: [Int: (Int, Int)] = [:]
        var aCursor = 0
        let lookahead = 28

        for ti in 0..<tokens.count {
            let tn = normTokens[ti]
            guard !tn.isEmpty else { continue }

            let searchEnd = min(anchorWords.count, aCursor + lookahead)
            var foundRange: (Int, Int)? = nil

            // Pass 1: exact normalized match (prefer closest to aCursor)
            for ai in aCursor..<searchEnd {
                if normAnchors[ai] == tn {
                    foundRange = (ai, ai)
                    break
                }
            }

            // Pass 2: 2 anchor words combine into 1 transcript token (e.g. "4" + "5" -> "4.5", "chat" + "gpt" -> "chatgpt")
            if foundRange == nil {
                for ai in aCursor..<max(aCursor, searchEnd - 1) {
                    let combined = normAnchors[ai] + normAnchors[ai + 1]
                    if combined == tn {
                        foundRange = (ai, ai + 1)
                        break
                    }
                }
            }

            // Pass 3: prefix / phonetic similarity for longer words (>= 4 chars) within close window
            if foundRange == nil && tn.count >= 4 {
                let tightEnd = min(anchorWords.count, aCursor + 10)
                for ai in aCursor..<tightEnd {
                    let an = normAnchors[ai]
                    if an.count >= 4 && (an.hasPrefix(tn.prefix(4)) || tn.hasPrefix(an.prefix(4))) {
                        if levenshteinDistance(tn, an) <= max(2, tn.count / 3) {
                            foundRange = (ai, ai)
                            break
                        }
                    }
                }
            }

            if let r = foundRange {
                matchRanges[ti] = r
                aCursor = r.1 + 1
            }
        }

        // If fewer than 18% of tokens matched (e.g. different language between anchor & transcript),
        // fall back cleanly to speech-island alignment anchored to the anchor speech span.
        let matchRatio = Double(matchRanges.count) / Double(max(1, tokens.count))
        if matchRatio < 0.18 {
            let anchorStart = anchorWords.first?.startMs ?? 0
            let anchorEnd = max(anchorStart + 400, anchorWords.last?.endMs ?? chunkDurationMs)
            let aligned = distributeTokensAcrossSpan(
                tokens: tokens,
                startMs: anchorStart,
                endMs: min(chunkDurationMs, anchorEnd + 300),
                energyBins: energyBins,
                binMs: binMs
            )
            return boundedWords(aligned, durationMs: chunkDurationMs)
        }

        // Build timed array: matched tokens get exact anchor ms; unmatched gaps interpolate strictly between surrounding matched anchors!
        var timed = Array<WordTiming?>(repeating: nil, count: tokens.count)
        let sortedMatchedIndices = matchRanges.keys.sorted()

        for ti in sortedMatchedIndices {
            let (aLo, aHi) = matchRanges[ti]!
            let s = anchorWords[aLo].startMs
            let e = max(s + 40, anchorWords[aHi].endMs)
            timed[ti] = WordTiming(word: tokens[ti], startMs: s, endMs: e, confidence: 0.97)
        }

        // Fill leading unmatched tokens before first matched anchor
        if let firstMatch = sortedMatchedIndices.first, firstMatch > 0 {
            let endBoundary = timed[firstMatch]!.startMs
            let startBoundary = min(endBoundary - 60, max(0, anchorWords.first?.startMs ?? 0))
            let leadTokens = Array(tokens[0..<firstMatch])
            let filled = distributeTokensLinearly(tokens: leadTokens, startMs: max(0, startBoundary), endMs: max(startBoundary + 120, endBoundary))
            for i in 0..<firstMatch { timed[i] = filled[i] }
        }

        // Fill interior unmatched gaps strictly between neighboring matched anchors
        if sortedMatchedIndices.count >= 2 {
            for idx in 0..<(sortedMatchedIndices.count - 1) {
                let leftIdx = sortedMatchedIndices[idx]
                let rightIdx = sortedMatchedIndices[idx + 1]
                if rightIdx - leftIdx > 1 {
                    let gapTokens = Array(tokens[(leftIdx + 1)..<rightIdx])
                    let gapStart = timed[leftIdx]!.endMs
                    let gapEnd = max(gapStart + 80, timed[rightIdx]!.startMs)
                    let filled = distributeTokensLinearly(tokens: gapTokens, startMs: gapStart, endMs: gapEnd)
                    for offset in 0..<gapTokens.count {
                        timed[leftIdx + 1 + offset] = filled[offset]
                    }
                }
            }
        }

        // Fill trailing unmatched tokens after last matched anchor
        if let lastMatch = sortedMatchedIndices.last, lastMatch < tokens.count - 1 {
            let startBoundary = timed[lastMatch]!.endMs
            let anchorTailEnd = anchorWords.last?.endMs ?? chunkDurationMs
            let endBoundary = max(startBoundary + 200, min(chunkDurationMs, max(anchorTailEnd, startBoundary + (tokens.count - 1 - lastMatch) * 260)))
            let tailTokens = Array(tokens[(lastMatch + 1)..<tokens.count])
            let filled = distributeTokensLinearly(tokens: tailTokens, startMs: startBoundary, endMs: endBoundary)
            for offset in 0..<tailTokens.count {
                timed[lastMatch + 1 + offset] = filled[offset]
            }
        }

        return boundedWords(timed.compactMap { $0 }, durationMs: chunkDurationMs)
    }

    // Keep the original token order and reserve space for any trailing unmatched words.
    // A short clip must never move a word into the next independently billed chunk.
    static func boundedWords(_ words: [WordTiming], durationMs: Int) -> [WordTiming] {
        guard durationMs > 0, !words.isEmpty else { return [] }
        var previousEnd = 0
        let reserve = min(40, durationMs / words.count)
        return words.enumerated().map { index, word in
            let upper = durationMs - (words.count - 1 - index) * reserve
            var result = word
            result.startMs = min(upper - 1, max(previousEnd, word.startMs))
            result.endMs = min(upper, max(result.startMs + 1, word.endMs))
            previousEnd = result.endMs
            return result
        }
    }

    /// Fallback aligner when no local word anchors exist: maps transcript text onto active speech islands (skipping silence gaps).
    public static func alignTranscriptToSpeechIslands(
        transcriptText: String,
        energyBins: [Float],
        binMs: Int = 100,
        chunkDurationMs: Int,
        maxSourceChars: Int = 46
    ) -> (words: [WordTiming], cues: [SubtitleCue]) {
        let tokens = tokenizeForAlignment(transcriptText)
        guard !tokens.isEmpty else { return ([], []) }
        let words = distributeTokensAcrossSpeechIslands(
            tokens: tokens,
            energyBins: energyBins,
            binMs: binMs,
            chunkDurationMs: chunkDurationMs
        )
        let cues = SegmentationAndQC.segmentWordsIntoCues(words: words, maxSourceChars: maxSourceChars)
        return (words, cues)
    }

    // MARK: Internal Tokenization & Energy-Weighted Distribution Helpers

    public static func tokenizeForAlignment(_ text: String) -> [String] {
        let cleaned = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return [] }

        // If primarily CJK/Japanese without spaces, split into short clause/phrase chunks of 2–6 chars or punctuation boundaries
        let spaceCount = cleaned.filter { $0 == " " }.count
        if SegmentationAndQC.usesUnspacedScript(cleaned) && spaceCount < max(1, cleaned.count / 14) {
            var tokens: [String] = []
            var buf = ""
            let breakPunct = CharacterSet(charactersIn: "，。！？、；：,.!?;: ")
            for ch in cleaned {
                let s = String(ch)
                if s.unicodeScalars.allSatisfy({ breakPunct.contains($0) }) {
                    if buf.isEmpty && !tokens.isEmpty && !ch.isWhitespace {
                        tokens[tokens.count - 1].append(ch)
                    } else if !buf.isEmpty {
                        buf.append(ch)
                        tokens.append(buf.trimmingCharacters(in: .whitespaces))
                        buf = ""
                    }
                } else {
                    buf.append(ch)
                    if buf.count >= 4 {
                        tokens.append(buf)
                        buf = ""
                    }
                }
            }
            if !buf.trimmingCharacters(in: .whitespaces).isEmpty {
                tokens.append(buf.trimmingCharacters(in: .whitespaces))
            }
            return tokens
        }

        return cleaned
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    private static func distributeTokensAcrossSpeechIslands(
        tokens: [String],
        energyBins: [Float],
        binMs: Int,
        chunkDurationMs: Int
    ) -> [WordTiming] {
        let islands = extractSpeechIslands(energyBins: energyBins, binMs: binMs, chunkDurationMs: chunkDurationMs)
        let totalSpeechMs = max(1, islands.reduce(0) { $0 + $1.durationMs })
        let weights = tokens.map { max(1, $0.count) }
        let totalWeight = max(1, weights.reduce(0, +))

        func speechPosToTimelineMs(_ speechMs: Double, isStart: Bool = false) -> Int {
            var rem = max(0.0, min(Double(totalSpeechMs), speechMs))
            for isl in islands {
                let d = Double(isl.durationMs)
                if rem < d || (!isStart && rem == d) {
                    return isl.startMs + Int(rem.rounded())
                }
                rem -= d
            }
            return islands.last?.endMs ?? chunkDurationMs
        }

        var out: [WordTiming] = []
        var accWeight = 0
        for (idx, tok) in tokens.enumerated() {
            let sFrac = Double(accWeight) / Double(totalWeight)
            accWeight += weights[idx]
            let eFrac = Double(accWeight) / Double(totalWeight)
            let sMs = speechPosToTimelineMs(sFrac * Double(totalSpeechMs), isStart: true)
            let eMs = max(sMs + 50, speechPosToTimelineMs(eFrac * Double(totalSpeechMs)))
            out.append(WordTiming(word: tok, startMs: sMs, endMs: eMs, confidence: 0.88))
        }
        return boundedWords(out, durationMs: chunkDurationMs)
    }

    private static func distributeTokensAcrossSpan(
        tokens: [String],
        startMs: Int,
        endMs: Int,
        energyBins: [Float],
        binMs: Int
    ) -> [WordTiming] {
        if !energyBins.isEmpty {
            let loBin = max(0, startMs / max(1, binMs))
            let hiBin = min(energyBins.count, max(loBin + 1, endMs / max(1, binMs)))
            if hiBin > loBin {
                let subBins = Array(energyBins[loBin..<hiBin])
                let localWords = distributeTokensAcrossSpeechIslands(
                    tokens: tokens,
                    energyBins: subBins,
                    binMs: binMs,
                    chunkDurationMs: max(300, endMs - startMs)
                )
                return localWords.map {
                    WordTiming(word: $0.word, startMs: startMs + $0.startMs, endMs: startMs + $0.endMs, confidence: $0.confidence)
                }
            }
        }
        return distributeTokensLinearly(tokens: tokens, startMs: startMs, endMs: endMs)
    }

    private static func distributeTokensLinearly(tokens: [String], startMs: Int, endMs: Int) -> [WordTiming] {
        guard !tokens.isEmpty else { return [] }
        let span = max(60, endMs - startMs)
        let weights = tokens.map { max(1, $0.count) }
        let total = max(1, weights.reduce(0, +))
        var out: [WordTiming] = []
        var acc = 0
        for (idx, tok) in tokens.enumerated() {
            let s = startMs + Int((Double(acc) / Double(total) * Double(span)).rounded())
            acc += weights[idx]
            let e = idx == tokens.count - 1
                ? max(s + 40, endMs)
                : max(s + 40, startMs + Int((Double(acc) / Double(total) * Double(span)).rounded()))
            out.append(WordTiming(word: tok, startMs: s, endMs: e, confidence: 0.9))
        }
        return out
    }

    private static func normalizeToken(_ s: String) -> String {
        s.lowercased()
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }

    private static func levenshteinDistance(_ a: String, _ b: String) -> Int {
        let aChars = Array(a)
        let bChars = Array(b)
        if aChars.isEmpty { return bChars.count }
        if bChars.isEmpty { return aChars.count }
        var prev = Array(0...bChars.count)
        var curr = Array(repeating: 0, count: bChars.count + 1)
        for i in 1...aChars.count {
            curr[0] = i
            for j in 1...bChars.count {
                let cost = aChars[i - 1] == bChars[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[bChars.count]
    }
}
