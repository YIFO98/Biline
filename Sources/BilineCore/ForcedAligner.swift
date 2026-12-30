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
        output.alwaysCopiesSampleData = true
        reader.add(output)
        guard reader.startReading() else { return ([], effMs) }

        let samplesPerBin = max(1, Int((sampleRate * Double(safeBinMs) / 1000.0).rounded()))
        var bins: [Float] = []
        bins.reserveCapacity(effMs / safeBinMs + 8)

        var sumSq: Double = 0
        var countInBin = 0
        var scratchInt16: [Int16] = []

        while let sb = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); return ([], 0) }
            guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            let totalBytes = CMBlockBufferGetDataLength(block)
            let validBytes = totalBytes - (totalBytes % 2)
            guard validBytes >= 2 else { continue }
            let sampleCount = validBytes / 2
            if scratchInt16.count < sampleCount {
                scratchInt16 = [Int16](repeating: 0, count: max(sampleCount, 8_192))
            }
            let copyStatus = scratchInt16.withUnsafeMutableBytes { rawBuf -> OSStatus in
                guard let dst = rawBuf.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: validBytes, destination: dst)
            }
            guard copyStatus == kCMBlockBufferNoErr else { continue }
            for i in 0..<sampleCount {
                let norm = Double(scratchInt16[i]) / 32768.0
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
        maxChunkMs: Int = 85_000,
        isolateOpeningHook: Bool = false
    ) -> [(startMs: Int, endMs: Int)] {
        guard totalDurationMs > 0 else { return [] }
        guard minChunkMs > 0, targetChunkMs >= minChunkMs, maxChunkMs >= targetChunkMs else {
            return [(0, totalDurationMs)]
        }
        let safeBinMs = max(20, binMs)
        let medianRMS: Float = {
            guard !energyBins.isEmpty else { return 0 }
            let sorted = energyBins.sorted()
            return sorted[sorted.count / 2]
        }()

        // Optional opening cold-open isolation when there is a deep pause valley around 12s–25s
        var cursorMs = 0
        var ranges: [(Int, Int)] = []
        if isolateOpeningHook && totalDurationMs >= 32_000 && !energyBins.isEmpty {
            let hookLo = max(1, 12_000 / safeBinMs)
            let hookHi = min(energyBins.count - 2, min(totalDurationMs - 8_000, 25_000) / safeBinMs)
            if hookHi > hookLo + 2 {
                let targetBin = 16_500 / safeBinMs
                var bestBin = targetBin
                var bestAvg = Float.greatestFiniteMagnitude
                var bestScore = Float.greatestFiniteMagnitude
                for b in hookLo...hookHi {
                    let localAvg = (energyBins[b - 1] + energyBins[b] + energyBins[b + 1]) / 3.0
                    let score = localAvg + Float(abs(b - targetBin)) * 0.00018
                    if score < bestScore {
                        bestScore = score
                        bestAvg = localAvg
                        bestBin = b
                    }
                }
                if bestAvg <= max(Float(0.016), medianRMS * 0.30) {
                    let earlyCutMs = min(totalDurationMs - 5_000, max(12_000, bestBin * safeBinMs))
                    ranges.append((0, earlyCutMs))
                    cursorMs = earlyCutMs
                }
            }
        }

        if totalDurationMs - cursorMs <= maxChunkMs {
            if cursorMs < totalDurationMs {
                ranges.append((cursorMs, totalDurationMs))
            }
            return ranges.isEmpty ? [(0, totalDurationMs)] : ranges
        }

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

    // MARK: 5. Global Optimal Needleman-Wunsch Word-Anchor Forced Alignment (gpt-transcribe -> Local Metal Millisecond Anchors!)

    /// Aligns high-accuracy punctuated transcript text onto millisecond-accurate `anchorWords` (e.g., from $0 local Metal whisper-cli)
    /// using global dynamic programming (Needleman-Wunsch with 1:1, 1:2, 2:1 compound & contraction matching + stopword drift guard).
    /// Eliminates greedy stopword jumps ("I"/"this"/"for" jumping 20s ahead) and prevents multi-sentence 0.20s squashing.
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

        guard !anchorWords.isEmpty else {
            return distributeTokensAcrossSpeechIslands(
                tokens: tokens,
                energyBins: energyBins,
                binMs: binMs,
                chunkDurationMs: chunkDurationMs
            )
        }

        let normTokens = tokens.map(canonicalAlignmentToken)
        let normAnchors = anchorWords.map { canonicalAlignmentToken($0.word) }
        let n = tokens.count
        let m = anchorWords.count
        let cols = m + 1

        // Backtrack op codes:
        // 1 = gap in anchor (advance transcript i-1 -> i)
        // 2 = gap in transcript (advance anchor j-1 -> j)
        // 3 = unmatched 1:1 step (advance both i-1, j-1 without locking false anchor)
        // 4 = matched 1:1 (token i-1 <-> anchor j-1)
        // 5 = matched 1:2 (token i-1 <-> anchors j-2...j-1, e.g. "four-minute" <-> "4"+"minute", "4.5" <-> "4"+"5", "ChatGPT" <-> "Chaji"+"PT")
        // 6 = matched 2:1 (tokens i-2...i-1 <-> anchor j-1, e.g. "All"+"right" <-> "Alright", "Soul"+"2" <-> "Soul2")
        let negInf = -1_000_000_000.0
        let gapCost = -1.60
        let unmatchedSubCost = -1.25
        let contiguityBonus = 3.20

        var dp = Array(repeating: negInf, count: (n + 1) * cols)
        var bt = Array(repeating: UInt8(0), count: (n + 1) * cols)
        dp[0] = 0.0
        if n > 0 {
            for i in 1...n {
                dp[i * cols] = Double(i) * gapCost
                bt[i * cols] = 1
            }
        }
        if m > 0 {
            for j in 1...m {
                dp[j] = Double(j) * gapCost
                bt[j] = 2
            }
        }

        let useBand = max(n, m) > 700
        for i in 1...n {
            let ti = normTokens[i - 1]
            let fi = Double(i) / Double(max(1, n))
            let rowOff = i * cols
            let prevOff = (i - 1) * cols
            let prev2Off = i >= 2 ? (i - 2) * cols : 0

            let jLo: Int
            let jHi: Int
            if useBand {
                let center = Int((fi * Double(m)).rounded())
                let radius = max(140, m / 3)
                jLo = max(1, center - radius)
                jHi = min(m, center + radius)
            } else {
                jLo = 1
                jHi = m
            }

            for j in jLo...jHi {
                let aj = normAnchors[j - 1]
                let drift = abs(fi - Double(j) / Double(max(1, m)))

                var best = dp[prevOff + j] + gapCost
                var code: UInt8 = 1

                let gapA = dp[rowOff + j - 1] + gapCost
                if gapA > best {
                    best = gapA
                    code = 2
                }

                if let matchScore = tokenPairMatchScore(ti, aj, drift: drift) {
                    var cand = dp[prevOff + j - 1] + matchScore
                    if i >= 2 && j >= 2 && bt[prevOff + j - 1] >= 4 {
                        let anchorGap = anchorWords[j - 1].startMs - anchorWords[j - 2].endMs
                        if anchorGap <= 850 {
                            cand += contiguityBonus
                        }
                    }
                    if cand > best {
                        best = cand
                        code = 4
                    }
                } else {
                    let cand = dp[prevOff + j - 1] + unmatchedSubCost - drift * 0.45
                    if cand > best {
                        best = cand
                        code = 3
                    }
                }

                // 1 transcript token <-> 2 consecutive anchor tokens
                if j >= 2 && !ti.isEmpty {
                    let aPrev = normAnchors[j - 2]
                    if !aPrev.isEmpty && !aj.isEmpty {
                        let combA = canonicalSpokenCompound(aPrev + aj)
                        if combA == ti {
                            let cand = dp[prevOff + j - 2] + 11.5 - drift * 4.0
                            if cand > best {
                                best = cand
                                code = 5
                            }
                        } else if min(combA.count, ti.count) >= 5 && abs(combA.count - ti.count) <= 3 {
                            let dist = levenshteinDistance(combA, ti)
                            let sim = 1.0 - Double(dist) / Double(max(combA.count, ti.count))
                            if sim >= 0.66 {
                                let cand = dp[prevOff + j - 2] + (6.5 + 4.0 * sim) - drift * 4.0
                                if cand > best {
                                    best = cand
                                    code = 5
                                }
                            }
                        }
                    }
                }

                // 2 consecutive transcript tokens <-> 1 anchor token
                if i >= 2 && !aj.isEmpty {
                    let tPrev = normTokens[i - 2]
                    if !tPrev.isEmpty && !ti.isEmpty {
                        let combT = canonicalSpokenCompound(tPrev + ti)
                        if combT == aj {
                            let cand = dp[prev2Off + j - 1] + 11.0 - drift * 4.0
                            if cand > best {
                                best = cand
                                code = 6
                            }
                        } else if min(combT.count, aj.count) >= 5 && abs(combT.count - aj.count) <= 3 {
                            let dist = levenshteinDistance(combT, aj)
                            let sim = 1.0 - Double(dist) / Double(max(combT.count, aj.count))
                            if sim >= 0.66 {
                                let cand = dp[prev2Off + j - 1] + (6.2 + 4.0 * sim) - drift * 4.0
                                if cand > best {
                                    best = cand
                                    code = 6
                                }
                            }
                        }
                    }
                }

                dp[rowOff + j] = best
                bt[rowOff + j] = code
            }
        }

        // Backtrack optimal global alignment path -> exact millisecond spans for matched tokens
        var matchedSpans: [Int: (startMs: Int, endMs: Int)] = [:]
        var ci = n
        var cj = m
        while ci > 0 || cj > 0 {
            if ci == 0 {
                cj -= 1
                continue
            }
            if cj == 0 {
                ci -= 1
                continue
            }
            let op = bt[ci * cols + cj]
            switch op {
            case 4:
                let aw = anchorWords[cj - 1]
                matchedSpans[ci - 1] = (aw.startMs, max(aw.startMs + 40, aw.endMs))
                ci -= 1
                cj -= 1
            case 5:
                let awLo = anchorWords[cj - 2]
                let awHi = anchorWords[cj - 1]
                matchedSpans[ci - 1] = (awLo.startMs, max(awLo.startMs + 40, awHi.endMs))
                ci -= 1
                cj -= 2
            case 6:
                let aw = anchorWords[cj - 1]
                let s = aw.startMs
                let e = max(s + 60, aw.endMs)
                let w1 = max(1, tokens[ci - 2].count)
                let w2 = max(1, tokens[ci - 1].count)
                let mid = s + max(25, min(e - 25, Int((Double(e - s) * Double(w1) / Double(w1 + w2)).rounded())))
                matchedSpans[ci - 2] = (s, mid)
                matchedSpans[ci - 1] = (mid, max(mid + 25, e))
                ci -= 2
                cj -= 1
            case 3:
                ci -= 1
                cj -= 1
            case 1:
                ci -= 1
            case 2:
                cj -= 1
            default:
                if ci > 0 && cj > 0 && dp[(ci - 1) * cols + cj] >= dp[ci * cols + (cj - 1)] {
                    ci -= 1
                } else if cj > 0 {
                    cj -= 1
                } else {
                    ci -= 1
                }
            }
        }

        // If fewer than 18% of tokens matched (e.g. different language between anchor & transcript),
        // fall back cleanly to speech-island alignment anchored to the speech span.
        let matchRatio = Double(matchedSpans.count) / Double(max(1, tokens.count))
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

        var timed = Array<WordTiming?>(repeating: nil, count: tokens.count)
        let sortedMatchedIndices = matchedSpans.keys.sorted()

        for ti in sortedMatchedIndices {
            let span = matchedSpans[ti]!
            timed[ti] = WordTiming(word: tokens[ti], startMs: span.startMs, endMs: span.endMs, confidence: 0.97)
        }

        // Fill leading unmatched tokens before first matched anchor (speech-energy aware)
        if let firstMatch = sortedMatchedIndices.first, firstMatch > 0 {
            let endBoundary = timed[firstMatch]!.startMs
            let anchorFirst = anchorWords.first?.startMs ?? 0
            let estimatedLeadSpan = max(350, firstMatch * 280)
            let startBoundary = min(max(0, endBoundary - 80), max(0, min(anchorFirst, endBoundary - estimatedLeadSpan)))
            let leadTokens = Array(tokens[0..<firstMatch])
            let filled = distributeTokensAcrossSpan(
                tokens: leadTokens,
                startMs: max(0, startBoundary),
                endMs: max(startBoundary + 120, endBoundary),
                energyBins: energyBins,
                binMs: binMs
            )
            for i in 0..<firstMatch { timed[i] = filled[i] }
        }

        // Fill interior unmatched gaps strictly between neighboring matched anchors (speech-energy aware)
        if sortedMatchedIndices.count >= 2 {
            for idx in 0..<(sortedMatchedIndices.count - 1) {
                let leftIdx = sortedMatchedIndices[idx]
                let rightIdx = sortedMatchedIndices[idx + 1]
                if rightIdx - leftIdx > 1 {
                    let gapTokens = Array(tokens[(leftIdx + 1)..<rightIdx])
                    let gapStart = timed[leftIdx]!.endMs
                    let gapEnd = max(gapStart + 80, timed[rightIdx]!.startMs)
                    let filled = (gapEnd - gapStart >= 600)
                        ? distributeTokensAcrossSpan(tokens: gapTokens, startMs: gapStart, endMs: gapEnd, energyBins: energyBins, binMs: binMs)
                        : distributeTokensLinearly(tokens: gapTokens, startMs: gapStart, endMs: gapEnd)
                    for offset in 0..<gapTokens.count {
                        timed[leftIdx + 1 + offset] = filled[offset]
                    }
                }
            }
        }

        // Fill trailing unmatched tokens after last matched anchor (speech-energy aware)
        if let lastMatch = sortedMatchedIndices.last, lastMatch < tokens.count - 1 {
            let startBoundary = timed[lastMatch]!.endMs
            let anchorTailEnd = anchorWords.last?.endMs ?? chunkDurationMs
            let endBoundary = max(startBoundary + 200, min(chunkDurationMs, max(anchorTailEnd, startBoundary + (tokens.count - 1 - lastMatch) * 260)))
            let tailTokens = Array(tokens[(lastMatch + 1)..<tokens.count])
            let filled = distributeTokensAcrossSpan(
                tokens: tailTokens,
                startMs: startBoundary,
                endMs: endBoundary,
                energyBins: energyBins,
                binMs: binMs
            )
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
        maxSourceChars: Int = 46,
        maxChineseChars: Int? = nil
    ) -> (words: [WordTiming], cues: [SubtitleCue]) {
        let tokens = tokenizeForAlignment(transcriptText)
        guard !tokens.isEmpty else { return ([], []) }
        let words = distributeTokensAcrossSpeechIslands(
            tokens: tokens,
            energyBins: energyBins,
            binMs: binMs,
            chunkDurationMs: chunkDurationMs
        )
        let cues = SegmentationAndQC.segmentWordsIntoCues(
            words: words,
            maxSourceChars: maxSourceChars,
            maxChineseChars: maxChineseChars
        )
        return (words, cues)
    }

    // MARK: Internal Tokenization & Energy-Weighted Distribution Helpers

    public static func tokenizeForAlignment(_ text: String) -> [String] {
        let cleaned = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return [] }

        // Universal mixed-script tokenizer:
        // - Keeps Latin/number words whole ("What", "Kling", "4.5", "four-minute")
        // - Splits unspaced CJK / Japanese / Korean characters into individual 1-char tokens (with attached quote/sentence punctuation)
        //   even inside mixed English+Japanese chunks so CJK aligns 1-to-1 with Whisper character anchors and never forms giant 30-char 0.20s blobs!
        let leadPunct: Set<Character> = ["「", "『", "“", "‘", "(", "（", "["]
        let trailPunct: Set<Character> = ["，", "。", "！", "？", "、", "；", "：", ",", ".", "!", "?", ";", ":", "」", "』", "”", "’", ")", "）", "]", "…"]
        var tokens: [String] = []

        for rawPiece in cleaned.split(whereSeparator: { $0.isWhitespace }) {
            let piece = String(rawPiece)
            guard SegmentationAndQC.usesUnspacedScript(piece) else {
                tokens.append(piece)
                continue
            }
            let chars = Array(piece)
            var idx = 0
            var pendingPrefix = ""
            while idx < chars.count {
                let ch = chars[idx]
                if leadPunct.contains(ch) {
                    pendingPrefix.append(ch)
                    idx += 1
                } else if isUnspacedCJKOrKana(ch) {
                    var tok = pendingPrefix + String(ch)
                    pendingPrefix = ""
                    idx += 1
                    while idx < chars.count && trailPunct.contains(chars[idx]) {
                        tok.append(chars[idx])
                        idx += 1
                    }
                    tokens.append(tok)
                } else {
                    var end = idx
                    while end < chars.count && !isUnspacedCJKOrKana(chars[end]) && !leadPunct.contains(chars[end]) {
                        end += 1
                    }
                    let slice = String(chars[idx..<end])
                    if slice.allSatisfy({ trailPunct.contains($0) }), !tokens.isEmpty, pendingPrefix.isEmpty {
                        tokens[tokens.count - 1].append(contentsOf: slice)
                    } else {
                        let combined = pendingPrefix + slice
                        pendingPrefix = ""
                        if !combined.isEmpty {
                            tokens.append(combined)
                        }
                    }
                    idx = end
                }
            }
            if !pendingPrefix.isEmpty {
                if !tokens.isEmpty {
                    tokens[tokens.count - 1].append(contentsOf: pendingPrefix)
                } else {
                    tokens.append(pendingPrefix)
                }
            }
        }
        return tokens.filter { !$0.isEmpty }
    }

    public static func isUnspacedCJKOrKana(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { sc in
            let v = sc.value
            return (0x3040...0x30FF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0x4E00...0x9FFF).contains(v)
                || (0xF900...0xFAFF).contains(v)
                || (0xAC00...0xD7AF).contains(v)
        }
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

    private static let alignmentNumberWords: [(word: String, digit: String)] = [
        ("thirty", "30"), ("twenty", "20"), ("twelve", "12"), ("eleven", "11"),
        ("ten", "10"), ("nine", "9"), ("eight", "8"), ("seven", "7"), ("six", "6"),
        ("five", "5"), ("four", "4"), ("three", "3"), ("two", "2"), ("one", "1"), ("zero", "0"),
    ]

    private static let alignmentStopwords: Set<String> = [
        "a", "an", "the", "i", "to", "in", "on", "of", "for", "and", "or", "but", "so",
        "is", "am", "are", "was", "were", "be", "it", "its", "my", "me", "we", "us",
        "you", "he", "she", "her", "his", "at", "by", "as", "do", "if", "no", "up", "go",
        "that", "this", "with", "from", "have", "has", "had",
    ]

    private static let alignmentContractions: [String: Set<String>] = [
        "i": ["im", "ill", "ive", "id"],
        "that": ["thats", "thatll"],
        "here": ["heres"],
        "there": ["theres"],
        "what": ["whats"],
        "it": ["its", "itll"],
        "we": ["were", "weve", "well"],
        "you": ["youre", "youll", "youve"],
        "they": ["theyre", "theyll", "theyve"],
        "he": ["hes", "hell"],
        "she": ["shes", "shell"],
        "let": ["lets"],
    ]

    private static func canonicalSpokenCompound(_ raw: String) -> String {
        switch raw {
        case "gonna": return "goingto"
        case "wanna": return "wantto"
        case "gotta": return "gotto"
        case "alright": return "allright"
        default: return raw
        }
    }

    private static func canonicalAlignmentToken(_ s: String) -> String {
        let normalized = normalizeToken(s)
        guard !normalized.isEmpty else { return "" }
        if SegmentationAndQC.usesUnspacedScript(normalized) {
            return SimplifiedChineseConverter.toSimplified(normalized)
        }
        let raw = canonicalSpokenCompound(normalized)
        for (word, digit) in alignmentNumberWords {
            if raw == word { return digit }
            if raw.hasPrefix(word) && raw.count > word.count + 2 {
                return digit + String(raw.dropFirst(word.count))
            }
        }
        return raw
    }

    private static func tokenPairMatchScore(_ t: String, _ a: String, drift: Double) -> Double? {
        guard !t.isEmpty, !a.isEmpty else { return nil }
        // Gentle tie-breaker only: never let unequal N vs M pull the tail of a sentence across a 12-18s pause!
        let driftPenalty = drift * 0.55
        if t == a {
            let isCJK = SegmentationAndQC.usesUnspacedScript(t)
            if !isCJK && (alignmentStopwords.contains(t) || t.count <= 2) {
                return 3.6 - driftPenalty
            }
            if !isCJK && t.count <= 4 {
                return 7.2 - driftPenalty
            }
            return 10.5 - driftPenalty
        }
        if (alignmentContractions[t]?.contains(a) == true) || (alignmentContractions[a]?.contains(t) == true) {
            return 4.2 - driftPenalty
        }
        let minLen = min(t.count, a.count)
        let maxLen = max(t.count, a.count)
        if minLen >= 4 && abs(t.count - a.count) <= 3 {
            let dist = levenshteinDistance(t, a)
            let sim = 1.0 - Double(dist) / Double(maxLen)
            if sim >= 0.60 {
                return (4.5 + 4.0 * sim) - driftPenalty
            }
        }
        return nil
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
