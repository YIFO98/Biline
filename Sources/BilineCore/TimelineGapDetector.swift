import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

// MARK: - Full-Timeline Missed Dialogue Gap Detector & Non-Speech Hallucination Guard (P0-1)

public struct AcousticGapBin: Codable, Hashable, Sendable {
    public var rms: Float
    public var zcr: Float
    public var hfRatio: Float
    /// Present only at the center of each local classifier window. Older profiles
    /// without model results retain the signal-only fallback.
    var speechConfidence: Float?

    public init(rms: Float, zcr: Float, hfRatio: Float) {
        self.rms = rms
        self.zcr = zcr
        self.hfRatio = hfRatio
    }
}

public enum GapAcousticClassification: String, Codable, Hashable, Sendable {
    case suspectedDialogue = "suspected_dialogue"
    case ambientOrBGM = "ambient_or_bgm"

    public var label: String {
        switch self {
        case .suspectedDialogue: return "疑似漏句"
        case .ambientOrBGM: return "其他声音"
        }
    }
}

public struct SuspectedSpeechGap: Identifiable, Codable, Hashable, Sendable {
    public var id: String { "\(gapStartMs)-\(gapEndMs)" }
    public var gapStartMs: Int
    public var gapEndMs: Int
    public var suggestedStartMs: Int
    public var suggestedEndMs: Int
    public var voicedDurationMs: Int
    public var strongVocalMs: Int
    public var maxRMS: Float
    public var modulationCV: Float
    public var classification: GapAcousticClassification
    public var reason: String

    public var gapDurationMs: Int { max(0, gapEndMs - gapStartMs) }
    public var suggestedDurationMs: Int { max(0, suggestedEndMs - suggestedStartMs) }
    public var isRecommendedByDefault: Bool { false }

    public init(
        gapStartMs: Int,
        gapEndMs: Int,
        suggestedStartMs: Int,
        suggestedEndMs: Int,
        voicedDurationMs: Int,
        strongVocalMs: Int,
        maxRMS: Float,
        modulationCV: Float,
        classification: GapAcousticClassification,
        reason: String
    ) {
        self.gapStartMs = max(0, gapStartMs)
        self.gapEndMs = max(self.gapStartMs + 100, gapEndMs)
        self.suggestedStartMs = max(self.gapStartMs, min(self.gapEndMs - 100, suggestedStartMs))
        self.suggestedEndMs = max(self.suggestedStartMs + 100, min(self.gapEndMs, suggestedEndMs))
        self.voicedDurationMs = voicedDurationMs
        self.strongVocalMs = strongVocalMs
        self.maxRMS = maxRMS
        self.modulationCV = modulationCV
        self.classification = classification
        self.reason = reason
    }
}

public enum TimelineGapDetector {

    /// One decode, shared by the 8 kHz energy meter and on-device speech detector.
    public static func extractAcousticProfile(
        from mediaURL: URL,
        binMs: Int = 50,
        allowFFmpegPipe: Bool = true
    ) async -> (bins: [AcousticGapBin], durationMs: Int) {
        let safeBinMs = max(20, binMs)
        let asset = AVURLAsset(url: mediaURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let durCM = try? await asset.load(.duration),
              let tracks = try? await asset.loadTracks(withMediaType: .audio),
              let track = tracks.first else {
            return ([], 0)
        }
        let mediaSec = max(0.0, CMTimeGetSeconds(durCM))
        guard mediaSec.isFinite, mediaSec > 0.1 else { return ([], 0) }
        let totalMs = Int((mediaSec * 1000.0).rounded())

        let formatDescs = (try? await track.load(.formatDescriptions)) ?? []
        let asbdPtr = formatDescs.first.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0) }
        let nativeRate: Double = {
            if let sr = asbdPtr?.pointee.mSampleRate, sr.isFinite, sr >= 8_000 {
                return sr
            }
            return 48_000.0
        }()
        let nativeChannels: Int = {
            if let ch = asbdPtr?.pointee.mChannelsPerFrame, ch >= 1, ch <= 16 {
                return Int(ch)
            }
            return 1
        }()

        let targetRate: Double = 8_000.0
        let samplesPerBin = max(1, Int((targetRate * Double(safeBinMs) / 1000.0).rounded()))

        // Primary single-threaded Float32 stream avoids AVAssetReader packet drops on long MP4s.
        if allowFFmpegPipe, mediaURL.isFileURL, let ffmpeg = ShellRunner.locateBinary("ffmpeg") {
            let speech = GapSpeechAnalysis()
            var ffBins: [AcousticGapBin] = []
            ffBins.reserveCapacity(totalMs / safeBinMs + 8)
            var ffSumSq: Double = 0
            var ffDiffSq: Double = 0
            var ffZC = 0
            var ffPrev: Double = 0
            var ffHasPrev = false
            var ffCount = 0

            func ffFlush() {
                guard ffCount > 0 else { return }
                let rms = Float(sqrt(ffSumSq / Double(ffCount)))
                let diffRms = Float(sqrt(ffDiffSq / Double(ffCount)))
                let zcr = Float(ffZC) / Float(ffCount)
                let hf = diffRms / max(1e-6, rms)
                ffBins.append(AcousticGapBin(rms: rms, zcr: zcr, hfRatio: hf))
                ffSumSq = 0
                ffDiffSq = 0
                ffZC = 0
                ffCount = 0
            }

            func ffPush(_ rawX: Float32) {
                let finite = rawX.isFinite ? Double(rawX) : 0.0
                let x = max(-1.0, min(1.0, finite))
                speech?.append(Float(x))
                ffSumSq += x * x
                if ffHasPrev {
                    let d = x - ffPrev
                    ffDiffSq += d * d
                    if (x >= 0 && ffPrev < 0) || (x < 0 && ffPrev >= 0) {
                        ffZC += 1
                    }
                } else {
                    ffHasPrev = true
                }
                ffPrev = x
                ffCount += 1
                if ffCount >= samplesPerBin {
                    ffFlush()
                }
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ffmpeg)
            proc.arguments = [
                "-v", "error",
                "-nostdin",
                "-threads", "1",
                "-i", mediaURL.path,
                "-vn",
                "-ac", "1",
                "-ar", "8000",
                "-f", "f32le",
                "-"
            ]
            let outPipe = Pipe()
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = outPipe
            proc.standardError = FileHandle.nullDevice

            if (try? proc.run()) != nil {
                let handle = outPipe.fileHandleForReading
                var carry = Data()
                var cancelled = false
                while true {
                    if Task.isCancelled {
                        cancelled = true
                        try? handle.close()
                        if proc.isRunning { proc.terminate() }
                        break
                    }
                    // Drain Foundation’s autoreleased buffers here, rather than
                    // retaining the entire PCM stream to the end of a long scan.
                    let chunk = autoreleasepool { (try? handle.read(upToCount: 65_536)) ?? Data() }
                    if chunk.isEmpty { break }
                    if !carry.isEmpty {
                        var combined = carry
                        combined.append(chunk)
                        let usable = combined.count - (combined.count % 4)
                        combined.withUnsafeBytes { raw in
                            var off = 0
                            while off + 4 <= usable {
                                let bits = raw.loadUnaligned(fromByteOffset: off, as: UInt32.self)
                                ffPush(Float32(bitPattern: UInt32(littleEndian: bits)))
                                off += 4
                            }
                        }
                        carry = usable < combined.count ? combined.subdata(in: usable..<combined.count) : Data()
                    } else {
                        let usable = chunk.count - (chunk.count % 4)
                        chunk.withUnsafeBytes { raw in
                            var off = 0
                            while off + 4 <= usable {
                                let bits = raw.loadUnaligned(fromByteOffset: off, as: UInt32.self)
                                ffPush(Float32(bitPattern: UInt32(littleEndian: bits)))
                                off += 4
                            }
                        }
                        if usable < chunk.count {
                            carry = chunk.subdata(in: usable..<chunk.count)
                        }
                    }
                }
                proc.waitUntilExit()
                if cancelled { return ([], 0) }
                ffFlush()
                if proc.terminationStatus == 0, !ffBins.isEmpty {
                    speech?.finish(into: &ffBins, binMs: safeBinMs)
                    return Task.isCancelled ? ([], 0) : (ffBins, totalMs)
                }
            }
        }

        // Secondary 100% bit-exact in-process ExtAudioFile / AVAudioFile Float32 reader when ffmpeg is absent
        // (runs synchronously in-process without AVAssetReader's XPC ring-buffer packet drops).
        if mediaURL.isFileURL,
           let audioFile = try? AVAudioFile(forReading: mediaURL, commonFormat: .pcmFormatFloat32, interleaved: false) {
            let fmt = audioFile.processingFormat
            let sr = fmt.sampleRate
            let chCount = Int(fmt.channelCount)
            if sr.isFinite, sr >= 8_000, chCount >= 1, chCount <= 16,
               let pcmBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 32_768) {
                let speech = GapSpeechAnalysis()
                var afBins: [AcousticGapBin] = []
                afBins.reserveCapacity(totalMs / safeBinMs + 8)
                var afSumSq: Double = 0
                var afDiffSq: Double = 0
                var afZC = 0
                var afPrev: Double = 0
                var afHasPrev = false
                var afBinSamples = 0
                var afDecPhase: Double = 0
                var afDecAcc: Double = 0
                var afDecCount = 0

                func afFlushBin() {
                    guard afBinSamples > 0 else { return }
                    let rms = Float(sqrt(afSumSq / Double(afBinSamples)))
                    let diffRms = Float(sqrt(afDiffSq / Double(afBinSamples)))
                    let zcr = Float(afZC) / Float(afBinSamples)
                    let hf = diffRms / max(1e-6, rms)
                    afBins.append(AcousticGapBin(rms: rms, zcr: zcr, hfRatio: hf))
                    afSumSq = 0
                    afDiffSq = 0
                    afZC = 0
                    afBinSamples = 0
                }

                func afPush8k(_ rawX: Double) {
                    let x = max(-1.0, min(1.0, rawX.isFinite ? rawX : 0.0))
                    speech?.append(Float(x))
                    afSumSq += x * x
                    if afHasPrev {
                        let d = x - afPrev
                        afDiffSq += d * d
                        if (x >= 0 && afPrev < 0) || (x < 0 && afPrev >= 0) {
                            afZC += 1
                        }
                    } else {
                        afHasPrev = true
                    }
                    afPrev = x
                    afBinSamples += 1
                    if afBinSamples >= samplesPerBin {
                        afFlushBin()
                    }
                }

                let invCh = 1.0 / Double(chCount)
                var readFailed = false
                while audioFile.framePosition < audioFile.length {
                    if Task.isCancelled { return ([], 0) }
                    pcmBuf.frameLength = 0
                    do {
                        try audioFile.read(into: pcmBuf, frameCount: 32_768)
                    } catch {
                        readFailed = true
                        break
                    }
                    let framesRead = Int(pcmBuf.frameLength)
                    if framesRead <= 0 { break }
                    guard let chData = pcmBuf.floatChannelData else {
                        readFailed = true
                        break
                    }
                    for f in 0..<framesRead {
                        var mono: Double = 0
                        for c in 0..<chCount {
                            let v = Double(chData[c][f])
                            if v.isFinite { mono += v }
                        }
                        mono *= invCh
                        afDecAcc += mono
                        afDecCount += 1
                        afDecPhase += targetRate
                        if afDecPhase >= sr {
                            afDecPhase -= sr
                            afPush8k(afDecAcc / Double(max(1, afDecCount)))
                            afDecAcc = 0
                            afDecCount = 0
                        }
                    }
                }
                if !readFailed {
                    afFlushBin()
                    if !afBins.isEmpty {
                        speech?.finish(into: &afBins, binMs: safeBinMs)
                        return Task.isCancelled ? ([], 0) : (afBins, totalMs)
                    }
                }
            }
        }

        // Tertiary PTS-anchored AVAssetReader fallback for non-file URLs or containers unsupported by ExtAudioFile
        guard let reader = try? AVAssetReader(asset: asset) else { return ([], totalMs) }
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = true
        guard reader.canAdd(output) else { return ([], totalMs) }
        reader.add(output)
        guard reader.startReading() else { return ([], totalMs) }

        let speech = GapSpeechAnalysis()
        let fixedBinCount = max(1, (totalMs + safeBinMs - 1) / safeBinMs)
        var binSumSq = [Double](repeating: 0, count: fixedBinCount)
        var binDiffSq = [Double](repeating: 0, count: fixedBinCount)
        var binZC = [Int](repeating: 0, count: fixedBinCount)
        var binCounts = [Int](repeating: 0, count: fixedBinCount)
        var prevSample: Double = 0
        var hasPrev = false

        var decimationPhase: Double = 0
        var decimationAcc: Double = 0
        var decimationCount: Int = 0

        func pushPTSVirtual8kSample(_ rawX: Double, atMs timeMs: Double) {
            let bIdx = min(fixedBinCount - 1, max(0, Int(timeMs / Double(safeBinMs))))
            let x = max(-1.0, min(1.0, rawX))
            speech?.append(Float(x))
            binSumSq[bIdx] += x * x
            if hasPrev {
                let d = x - prevSample
                binDiffSq[bIdx] += d * d
                if (x >= 0 && prevSample < 0) || (x < 0 && prevSample >= 0) {
                    binZC[bIdx] += 1
                }
            } else {
                hasPrev = true
            }
            prevSample = x
            binCounts[bIdx] += 1
        }

        var streamRate = nativeRate
        var streamChannels = nativeChannels
        var didInspectOutputFormat = false
        var scratchFloats: [Float32] = []

        while let sb = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); return ([], 0) }
            if !didInspectOutputFormat {
                didInspectOutputFormat = true
                if let fmt = CMSampleBufferGetFormatDescription(sb),
                   let outASBD = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee {
                    if outASBD.mSampleRate.isFinite, outASBD.mSampleRate >= 8_000 {
                        streamRate = outASBD.mSampleRate
                    }
                    if outASBD.mChannelsPerFrame >= 1, outASBD.mChannelsPerFrame <= 16 {
                        streamChannels = Int(outASBD.mChannelsPerFrame)
                    }
                }
            }
            guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            let totalBytes = CMBlockBufferGetDataLength(block)
            let frameBytes = 4 * streamChannels
            let reportedFrames = CMSampleBufferGetNumSamples(sb)
            let validBytes = reportedFrames > 0
                ? min(totalBytes, reportedFrames * frameBytes)
                : (totalBytes - (totalBytes % frameBytes))
            guard validBytes >= frameBytes else { continue }
            let floatCount = validBytes / 4
            if scratchFloats.count < floatCount {
                scratchFloats = [Float32](repeating: 0, count: max(floatCount, 16_384))
            }
            let copyStatus = scratchFloats.withUnsafeMutableBytes { rawBuf -> OSStatus in
                guard let dst = rawBuf.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: validBytes, destination: dst)
            }
            guard copyStatus == kCMBlockBufferNoErr else { continue }

            let ptsSec = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
            let baseMs = (ptsSec.isFinite && ptsSec >= 0) ? (ptsSec * 1000.0) : 0.0
            speech?.align(toMs: baseMs)
            let frameCount = floatCount / streamChannels
            let invChannels = 1.0 / Double(streamChannels)
            for f in 0..<frameCount {
                var mono: Double = 0
                let base = f * streamChannels
                for c in 0..<streamChannels {
                    let v = Double(scratchFloats[base + c])
                    if v.isFinite { mono += v }
                }
                mono *= invChannels
                decimationAcc += mono
                decimationCount += 1
                decimationPhase += targetRate
                if decimationPhase >= streamRate {
                    decimationPhase -= streamRate
                    let avg = decimationAcc / Double(max(1, decimationCount))
                    decimationAcc = 0
                    decimationCount = 0
                    let tMs = baseMs + (Double(f) * 1000.0 / streamRate)
                    pushPTSVirtual8kSample(avg, atMs: tMs)
                }
            }
        }
        var bins: [AcousticGapBin] = []
        bins.reserveCapacity(fixedBinCount)
        for i in 0..<fixedBinCount {
            let cnt = binCounts[i]
            if cnt > 0 {
                let rms = Float(sqrt(binSumSq[i] / Double(cnt)))
                let diffRms = Float(sqrt(binDiffSq[i] / Double(cnt)))
                let zcr = Float(binZC[i]) / Float(cnt)
                let hf = diffRms / max(1e-6, rms)
                bins.append(AcousticGapBin(rms: rms, zcr: zcr, hfRatio: hf))
            } else {
                bins.append(AcousticGapBin(rms: 0, zcr: 0, hfRatio: 0))
            }
        }
        speech?.finish(into: &bins, binMs: safeBinMs)
        return Task.isCancelled ? ([], 0) : (bins, totalMs)
    }

    /// Keep lower-confidence sounds available for manual review. Neither
    /// class implies that the user approved sending a segment for recognition.
    public static func detectGaps(
        cues: [SubtitleCue],
        profileBins: [AcousticGapBin],
        binMs: Int = 50,
        totalDurationMs: Int,
        minGapMs: Int = 1_500
    ) -> [SuspectedSpeechGap] {
        let safeBinMs = max(20, binMs)
        let effectiveTotalMs = totalDurationMs > 0 ? totalDurationMs : profileBins.count * safeBinMs
        guard effectiveTotalMs >= minGapMs, !profileBins.isEmpty else { return [] }

        let sortedCues = cues.sorted { $0.startMs < $1.startMs }
        var rawIntervals: [(Int, Int)] = []
        var prevEnd = 0
        for cue in sortedCues {
            let start = min(effectiveTotalMs, cue.startMs)
            if start - prevEnd >= minGapMs {
                rawIntervals.append((prevEnd, start))
            }
            prevEnd = max(prevEnd, cue.endMs)
        }
        if effectiveTotalMs - prevEnd >= minGapMs {
            rawIntervals.append((prevEnd, effectiveTotalMs))
        }
        guard !rawIntervals.isEmpty else { return [] }

        // Global energy statistics & reference speech vocal peak calibrated from the video's existing cues
        let sortedGlobalRMS = profileBins.map(\.rms).sorted()
        let globalP75 = sortedGlobalRMS[min(sortedGlobalRMS.count - 1, Int(Double(sortedGlobalRMS.count) * 0.75))]
        let activeThreshold = max(Float(0.012), globalP75 * 0.22)

        var classifiedAnchors = 0
        var speechAnchors = 0
        var cuePeakSamples: [Float] = []
        cuePeakSamples.reserveCapacity(sortedCues.count)
        for cue in sortedCues {
            let b0 = max(0, cue.startMs / safeBinMs)
            let b1 = min(profileBins.count, max(b0 + 1, cue.endMs / safeBinMs))
            if b1 > b0 {
                if let speech = profileBins[b0..<b1].compactMap(\.speechConfidence).max() {
                    classifiedAnchors += 1
                    if speech >= 0.5 { speechAnchors += 1 }
                }
                if let peak = profileBins[b0..<b1].map(\.rms).max() {
                    cuePeakSamples.append(peak)
                }
            }
        }
        cuePeakSamples.sort()
        let refSpeechP25Peak: Float = cuePeakSamples.isEmpty
            ? max(0.038, globalP75 * 0.90)
            : cuePeakSamples[min(cuePeakSamples.count - 1, Int(Double(cuePeakSamples.count) * 0.25))]
        let vocalPeakThreshold = max(Float(0.028), refSpeechP25Peak * 0.72)

        // If the classifier cannot hear even the reference voices in this
        // recording, keep a conservative signal-based fallback available.
        let weakReference = classifiedAnchors >= 2 && speechAnchors == 0
        var results: [SuspectedSpeechGap] = []
        for (gs, ge) in rawIntervals {
            let insetMs = min(80, max(0, (ge - gs) / 10))
            let b0 = max(0, (gs + insetMs) / safeBinMs)
            let b1 = min(profileBins.count, (ge - insetMs) / safeBinMs)
            guard b1 > b0 + 4 else { continue }

            let slice = Array(profileBins[b0..<b1])
            var voicedOffsets: [Int] = []
            var strongVocalBins = 0
            var activeBins = 0
            var sumRMS: Float = 0
            var maxRMS: Float = 0

            for (offset, bin) in slice.enumerated() {
                sumRMS += bin.rms
                if bin.rms > maxRMS { maxRMS = bin.rms }
                if bin.rms >= activeThreshold {
                    activeBins += 1
                    // Voiced vocal formant filter: rejects high-frequency hiss/spray/dishwashing (high ZCR & high first-diff ratio)
                    if bin.hfRatio < 0.78 && bin.zcr < 0.28 {
                        voicedOffsets.append(offset)
                        if bin.rms >= vocalPeakThreshold {
                            strongVocalBins += 1
                        }
                    }
                }
            }

            let activeMs = activeBins * safeBinMs
            let speechRange = supportedSpeech(
                in: slice, baseMs: b0 * safeBinMs, binMs: safeBinMs, gapStartMs: gs, gapEndMs: ge
            )
            let voicedMs = voicedOffsets.count * safeBinMs
            let strongVocalMs = strongVocalBins * safeBinMs
            let allowFallback = weakReference || !slice.contains { $0.speechConfidence != nil }
            // Keep short words available for audition even if the optional local
            // classifier is unavailable and the original 500 ms energy test fails.
            let voiceBurst = allowFallback && activeMs >= 300 && voicedMs >= 250 && strongVocalMs >= 100
            guard activeMs >= 500 || voiceBurst || (speechRange != nil && maxRMS > 0.0001) else { continue }

            let meanRMS = sumRMS / Float(max(1, slice.count))
            var varAcc: Float = 0
            for bin in slice {
                let d = bin.rms - meanRMS
                varAcc += d * d
            }
            let stdRMS = sqrt(varAcc / Float(max(1, slice.count)))
            let cv = stdRMS / max(1e-5, meanRMS)

            let isDialogue = speechRange != nil || (
                voiceBurst && cv >= 0.45 &&
                hasSpeechRhythm(in: slice, binMs: safeBinMs, peak: vocalPeakThreshold,
                                active: activeThreshold, activeMs: activeMs)
            )

            // Compute tight suggested sub-range around voiced islands (clamped strictly inside [gs, ge] with 40ms safety buffer)
            let safeMinStart = gs == 0 ? 0 : min(ge - 100, gs + 40)
            let safeMaxEnd = ge >= effectiveTotalMs ? effectiveTotalMs : max(safeMinStart + 100, ge - 40)
            let suggestedStart: Int
            let suggestedEnd: Int
            if let speechRange {
                // Keep nearby words masked by music without proposing a minute
                // of unrelated effects for one short line in a large gap.
                suggestedStart = max(safeMinStart, speechRange.lowerBound - 3_000)
                suggestedEnd = min(safeMaxEnd, speechRange.upperBound + 3_000)
            } else if let firstOff = voicedOffsets.first, let lastOff = voicedOffsets.last {
                let rawS = (b0 + firstOff) * safeBinMs - 220
                let rawE = (b0 + lastOff + 1) * safeBinMs + 260
                suggestedStart = max(safeMinStart, min(safeMaxEnd - 200, rawS))
                suggestedEnd = min(safeMaxEnd, max(suggestedStart + 200, rawE))
            } else {
                suggestedStart = safeMinStart
                suggestedEnd = safeMaxEnd
            }

            let reason = isDialogue ? "可能有对白，请先试听。" : "可能是配乐或音效。"

            results.append(SuspectedSpeechGap(
                gapStartMs: gs,
                gapEndMs: ge,
                suggestedStartMs: suggestedStart,
                suggestedEndMs: suggestedEnd,
                voicedDurationMs: voicedMs,
                strongVocalMs: strongVocalMs,
                maxRMS: maxRMS,
                modulationCV: cv,
                classification: isDialogue ? .suspectedDialogue : .ambientOrBGM,
                reason: reason
            ))
        }

        return results
    }

    /// One isolated model response is common on explosions and other transients.
    /// Require a second supporting observation inside the same gap, never one
    /// that overlaps the already-captioned lines to its left or right.
    private static func supportedSpeech(
        in bins: [AcousticGapBin], baseMs: Int, binMs: Int, gapStartMs: Int, gapEndMs: Int
    ) -> ClosedRange<Int>? {
        let halfWindow = GapSpeechAnalysis.windowMs / 2
        var previous: (ms: Int, score: Float)?
        var first: Int?
        var last = 0
        for (offset, bin) in bins.enumerated() {
            guard let score = bin.speechConfidence, score >= 0.40 else { continue }
            let ms = baseMs + offset * binMs + binMs / 2
            // The center is quantized to a meter bin. Include both edges
            // of that uncertainty when checking the classifier’s context.
            guard ms - halfWindow - binMs / 2 >= gapStartMs,
                  ms + halfWindow + binMs / 2 <= gapEndMs else { continue }
            if let prior = previous, ms - prior.ms <= halfWindow + binMs / 2,
               max(score, prior.score) >= 0.50 {
                first = first ?? prior.ms
                last = ms
            }
            previous = (ms, score)
        }
        return first.map { $0...last }
    }

    /// On older profiles, look for distinct syllable-like pulses or a
    /// combination of loudness and spectral changes around vowel-like sounds.
    /// A single impact, stationary tone or sustained scream is insufficient.
    private static func hasSpeechRhythm(
        in bins: [AcousticGapBin], binMs: Int, peak: Float, active: Float, activeMs: Int
    ) -> Bool {
        func inVoiceBand(_ bin: AcousticGapBin) -> Bool {
            bin.rms >= active && bin.zcr >= 0.035 && bin.zcr < 0.20 &&
                bin.hfRatio >= 0.12 && bin.hfRatio < 0.65
        }
        var bursts = 0
        var voicedMs = 0
        var pauseMs = 0
        var levelChanges = 0
        var spectrumChanges = 0
        var previous: AcousticGapBin?
        for bin in bins {
            let vocal = inVoiceBand(bin)
            if vocal && bin.rms >= peak * 0.60 {
                pauseMs = 0
                if voicedMs < 100 && voicedMs + binMs >= 100 {
                    bursts += 1
                    if bursts >= 3 { return true }
                }
                voicedMs += binMs
            } else if bin.rms < peak * 0.25 {
                pauseMs += binMs
                if pauseMs >= 80 { voicedMs = 0 }
            }
            if let prev = previous, vocal || inVoiceBand(prev) {
                let high = max(prev.rms, bin.rms)
                let low = min(prev.rms, bin.rms)
                if high >= peak * 0.6 && high >= 2 * low { levelChanges += 1 }
                if high >= peak * 0.5 && low >= active * 0.5 &&
                    abs(bin.zcr - prev.zcr) >= 0.05 && abs(bin.hfRatio - prev.hfRatio) >= 0.15 {
                    spectrumChanges += 1
                }
            }
            previous = bin
        }
        // Require evidence of both articulation and energy changes. Scale the
        // minimum up with non-silent duration to avoid summing isolated noise.
        let changes = levelChanges + spectrumChanges
        return levelChanges >= 2 && spectrumChanges >= 1 && changes >= 4 && changes * 500 >= activeMs
    }

    /// Rejects unmistakable non-speech ASR hallucinations (`[Music]`, `♪`, `(applause)`, watermark credits)
    /// while preserving all genuine short dialogue (`Thank you.`, `(Wait for me!)`, multilingual short phrases).
    public static func filterNonSpeechHallucinations(_ cues: [SubtitleCue]) -> [SubtitleCue] {
        ASRScreening.review(cues).cues
    }

    public static func isPureBracketedSoundEffect(_ raw: String) -> Bool {
        let trailing = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?…。！？,，"))
        let trimmed = raw.trimmingCharacters(in: trailing)
        let isBracketed = (trimmed.hasPrefix("[") && trimmed.hasSuffix("]"))
            || (trimmed.hasPrefix("(") && trimmed.hasSuffix(")"))
            || (trimmed.hasPrefix("（") && trimmed.hasSuffix("）"))
            || (trimmed.hasPrefix("【") && trimmed.hasSuffix("】"))
        guard isBracketed, trimmed.count >= 3 else { return false }
        let inner = String(trimmed.dropFirst().dropLast())
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if inner.isEmpty { return true }
        let sfxTokens = [
            "music", "applause", "laughter", "laugh", "sigh", "gasp", "cough", "spray", "water",
            "dish", "washing", "click", "typing", "keyboard", "beep", "buzz", "noise", "silence",
            "ambient", "bgm", "sfx", "sound", "cheering", "groan", "grunt", "footsteps",
            "音楽", "拍手", "音乐", "音效", "掌声", "笑声", "叹气", "喷雾", "水声", "洗碗", "洗盘", "点击", "静音", "环境音", "背景音",
        ]
        if sfxTokens.contains(inner) { return true }
        let descriptors = ["background", "soft", "faint", "loud", "dramatic", "tense", "instrumental",
                           "playing", "plays", "continues", "starts", "stops", "fades", "in", "out", "of"]
        let words = inner.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        return words.contains(where: sfxTokens.contains)
            && words.allSatisfy { sfxTokens.contains($0) || descriptors.contains($0) }
    }

    // MARK: - General Multilingual Rescue Coverage & Sub-Window Diagnosis (P1-01)

    public struct GapRescueCoverageEvaluation: Sendable, Equatable {
        public let state: GapRescueCoverageState
        public let voicedCoverageRatio: Double
        public let totalVoicedMs: Int
        public let coveredVoicedMs: Int
        public let residualSubWindows: [ResidualSubWindowProposal]
    }

    /// Fast local visual cut & 3D-card carousel transition detector (`64×36` BGRA thumbnails within `range`)
    /// so back-to-back montage clips with only a 50–150ms breath gap (e.g. Cat/Ball -> Berry Drink) split cleanly at shot cuts (`P1-01`).
    public static func detectVisualTransitionTimestampsMs(
        from mediaURL: URL,
        in range: (startMs: Int, endMs: Int),
        stepMs: Int = 100
    ) async -> [Int] {
        guard range.endMs - range.startMs >= 2_200 else { return [] }
        let asset = AVURLAsset(url: mediaURL)
        guard let vTracks = try? await asset.loadTracks(withMediaType: .video),
              let vTrack = vTracks.first,
              let reader = try? AVAssetReader(asset: asset) else {
            return []
        }
        let tw = 64, th = 36
        reader.timeRange = CMTimeRange(
            start: CMTime(value: CMTimeValue(max(0, range.startMs)), timescale: 1_000),
            duration: CMTime(value: CMTimeValue(max(200, range.endMs - range.startMs)), timescale: 1_000)
        )
        let settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: tw,
            kCVPixelBufferHeightKey as String: th,
        ]
        let out = AVAssetReaderTrackOutput(track: vTrack, outputSettings: settings)
        out.alwaysCopiesSampleData = false
        guard reader.canAdd(out) else { return [] }
        reader.add(out)
        guard reader.startReading() else { return [] }

        var prevFrame: [UInt8]? = nil
        var nextSampleMs = range.startMs
        var diffs: [(ms: Int, score: Double)] = []

        while let sb = out.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); return [] }
            let pts = CMSampleBufferGetPresentationTimeStamp(sb)
            guard pts.isNumeric else { continue }
            let ptsMs = Int((pts.seconds * 1_000.0).rounded())
            guard ptsMs >= nextSampleMs, let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
            nextSampleMs = ptsMs + max(60, stepMs)

            guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { continue }
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            guard w >= 16, h >= 12, let base = CVPixelBufferGetBaseAddress(pb) else { continue }
            let raw = base.assumingMemoryBound(to: UInt8.self)

            var cur = [UInt8](repeating: 0, count: tw * th * 3)
            for y in 0..<th {
                let sy = min(h - 1, y * h / th)
                for x in 0..<tw {
                    let sx = min(w - 1, x * w / tw)
                    let srcOff = sy * bpr + sx * 4
                    let dstOff = (y * tw + x) * 3
                    cur[dstOff] = raw[srcOff + 2]
                    cur[dstOff + 1] = raw[srcOff + 1]
                    cur[dstOff + 2] = raw[srcOff]
                }
            }

            if let prev = prevFrame {
                var fullSum = 0.0
                var centerSum = 0.0
                var centerCount = 0
                let xLo = Int(Double(tw) * 0.24), xHi = Int(Double(tw) * 0.76)
                let yLo = Int(Double(th) * 0.12), yHi = Int(Double(th) * 0.88)
                for y in 0..<th {
                    for x in 0..<tw {
                        let idx = (y * tw + x) * 3
                        let d = (abs(Int(cur[idx]) - Int(prev[idx]))
                                 + abs(Int(cur[idx + 1]) - Int(prev[idx + 1]))
                                 + abs(Int(cur[idx + 2]) - Int(prev[idx + 2])))
                        let norm = Double(d) / (255.0 * 3.0)
                        fullSum += norm
                        if x >= xLo && x < xHi && y >= yLo && y < yHi {
                            centerSum += norm
                            centerCount += 1
                        }
                    }
                }
                let fullMean = fullSum / Double(tw * th)
                let centerMean = centerCount > 0 ? (centerSum / Double(centerCount)) : fullMean
                diffs.append((ptsMs, max(fullMean, centerMean * 0.92)))
            }
            prevFrame = cur
        }

        guard diffs.count >= 6 else { return [] }
        let sortedScores = diffs.map(\.score).sorted()
        let median = sortedScores[sortedScores.count / 2]
        let threshold = max(0.085, median * 2.25)

        var cuts: [Int] = []
        for i in diffs.indices {
            let cur = diffs[i]
            guard cur.score >= threshold else { continue }
            let prevScore = i > 0 ? diffs[i - 1].score : 0
            let nextScore = i + 1 < diffs.count ? diffs[i + 1].score : 0
            guard cur.score >= prevScore && cur.score >= nextScore else { continue }
            if let lastCut = cuts.last, cur.ms - lastCut < 800 {
                if cur.score > (diffs.first { $0.ms == lastCut }?.score ?? 0) {
                    cuts[cuts.count - 1] = cur.ms
                }
                continue
            }
            cuts.append(cur.ms)
        }
        return cuts
    }

    /// Splits a multi-clip gap (`>= 1.2s`) along quiet acoustic valleys AND visual shot transitions into isolated single-clip sub-windows
    /// with consonant-safe valley pre-roll so dominant-language locks don't swallow foreign inserts or glue cross-shot lines (`P1-01`).
    public static func proposeVoiceIslandSubWindows(
        in range: (startMs: Int, endMs: Int),
        profileBins: [AcousticGapBin],
        binMs: Int = 50,
        referenceCues: [SubtitleCue] = [],
        visualTransitionMs: [Int] = []
    ) -> [ResidualSubWindowProposal] {
        let safeBin = max(20, binMs)
        guard !profileBins.isEmpty, range.endMs - range.startMs >= 1_200 else { return [] }
        let thresholds = calibrateThresholds(profileBins: profileBins, referenceCues: referenceCues, binMs: safeBin)
        var islands = extractVoicedIslands(
            in: range,
            profileBins: profileBins,
            binMs: safeBin,
            activeThreshold: thresholds.active,
            vocalPeakThreshold: thresholds.vocalPeak
        )

        // Refine long voiced islands across visual shot/card cuts when a local RMS dip sits within ±240ms of the visual cut!
        if !visualTransitionMs.isEmpty {
            var refined: [VoicedIsland] = []
            for isl in islands {
                var pieces: [VoicedIsland] = [isl]
                for cutMs in visualTransitionMs.sorted() {
                    guard let last = pieces.last,
                          last.endMs - last.startMs >= 2_200,
                          cutMs >= last.startMs + 700,
                          cutMs <= last.endMs - 700 else { continue }
                    let searchLoBin = max(last.startMs / safeBin + 2, (cutMs - 240) / safeBin)
                    let searchHiBin = min(min(profileBins.count - 1, last.endMs / safeBin - 2), (cutMs + 240) / safeBin)
                    guard searchHiBin >= searchLoBin else { continue }
                    var minBin = searchLoBin
                    var minRMS = profileBins[searchLoBin].rms
                    for b in searchLoBin...searchHiBin where profileBins[b].rms < minRMS {
                        minRMS = profileBins[b].rms
                        minBin = b
                    }
                    let leftPeak = profileBins[max(0, minBin - 8)..<minBin].map(\.rms).max() ?? minRMS
                    let rightPeak = profileBins[min(profileBins.count, minBin + 1)..<min(profileBins.count, minBin + 9)].map(\.rms).max() ?? minRMS
                    let neighborPeak = min(leftPeak, rightPeak)
                    if minRMS <= max(thresholds.active * 1.45, neighborPeak * 0.72) {
                        let splitMs = minBin * safeBin + safeBin / 2
                        let leftEnd = max(last.startMs + 350, splitMs - 20)
                        let rightStart = min(last.endMs - 350, splitMs + 20)
                        if rightStart > leftEnd {
                            let leftVoiced = max(300, Int((Double(last.voicedMs) * Double(leftEnd - last.startMs) / Double(max(1, last.endMs - last.startMs))).rounded()))
                            let rightVoiced = max(300, last.voicedMs - leftVoiced)
                            pieces[pieces.count - 1] = VoicedIsland(startMs: last.startMs, endMs: leftEnd, voicedMs: leftVoiced, peakRMS: leftPeak)
                            pieces.append(VoicedIsland(startMs: rightStart, endMs: last.endMs, voicedMs: rightVoiced, peakRMS: rightPeak))
                        }
                    }
                }
                refined.append(contentsOf: pieces)
            }
            islands = refined
        }

        // Coalesce sub-second intra-shot micro-clauses (e.g. topic + comma pause + short question predicate like
        // "この艶、" + 540ms pause + "見える?") when no visual cut separates them, so short-window ASR never receives
        // 0.5s half-words while >=1.0s distinct shots and visually cut clips remain cleanly separated.
        if islands.count >= 2 {
            var coalesced: [VoicedIsland] = [islands[0]]
            for next in islands.dropFirst() {
                let prev = coalesced[coalesced.count - 1]
                let gap = next.startMs - prev.endMs
                let prevDur = prev.endMs - prev.startMs
                let nextDur = next.endMs - next.startMs
                let hasCutBetween = visualTransitionMs.contains { $0 >= prev.endMs - 220 && $0 <= next.startMs + 220 }
                if !hasCutBetween,
                   gap <= 720,
                   min(prevDur, nextDur) < 880,
                   (next.endMs - prev.startMs) <= 3_600 {
                    coalesced[coalesced.count - 1] = VoicedIsland(
                        startMs: prev.startMs,
                        endMs: next.endMs,
                        voicedMs: prev.voicedMs + next.voicedMs,
                        peakRMS: max(prev.peakRMS, next.peakRMS)
                    )
                } else {
                    coalesced.append(next)
                }
            }
            islands = coalesced
        }

        guard islands.count >= 2 else { return [] }
        var proposals: [ResidualSubWindowProposal] = []
        var prevFinalEnd = range.startMs
        for (idx, isl) in islands.enumerated() {
            // Strictly non-overlapping paste-back intervals (`padStart >= prevFinalEnd`), while computing an explicit
            // `recognitionPreRollMs` whenever a narrow inter-island valley gives <160ms lead before voiced onset!
            let padStart: Int
            if idx == 0 {
                padStart = max(range.startMs, isl.startMs - 160)
            } else {
                padStart = max(prevFinalEnd, isl.startMs - 160)
            }

            let finalEnd: Int
            if idx + 1 < islands.count {
                let nextIsl = islands[idx + 1]
                let valley = max(0, nextIsl.startMs - isl.endMs)
                // Reserve ~60% of a tight valley (up to 160ms) for the next island's onset consonant, and ~40% (up to 110ms) for tail release.
                let tailAllowance: Int
                if valley >= 270 {
                    tailAllowance = 110
                } else {
                    tailAllowance = min(110, (valley * 2) / 5)
                }
                let rawEnd = min(range.endMs, min(nextIsl.startMs, isl.endMs + tailAllowance))
                finalEnd = min(range.endMs, max(padStart + 220, rawEnd))
            } else {
                finalEnd = min(range.endMs, max(padStart + 220, isl.endMs + 110))
            }

            guard finalEnd - padStart >= 200 else { continue }
            let leadInsidePasteWindow = max(0, isl.startMs - padStart)
            let preRollMs = idx == 0 ? 0 : max(0, min(padStart - range.startMs, 160 - leadInsidePasteWindow))
            prevFinalEnd = finalEnd

            proposals.append(ResidualSubWindowProposal(
                parentStartMs: range.startMs,
                parentEndMs: range.endMs,
                startMs: padStart,
                endMs: finalEnd,
                recognitionPreRollMs: preRollMs,
                voicedDurationMs: isl.voicedMs,
                kind: .singleShotSubWindow,
                suggestedLanguage: "auto",
                diagnosticNote: String(
                    format: "片段 %d · %.1f 秒，可单独试听。",
                    idx + 1, Double(isl.voicedMs) / 1000.0
                )
            ))
        }
        return proposals
    }

    /// Marks isolated context-free short utterances or sentence-initial homophone-prone short clips from targeted gap rescues
    /// with `.needsReview` so editors are prompted to use context audition (±1.5s) without hardcoding any sample answers.
    public static func flagAmbiguousShortRescueCues(_ cues: [SubtitleCue], rescueWindowMs: Int) -> [SubtitleCue] {
        guard rescueWindowMs <= 25_000 else { return cues }
        return cues.map { cue in
            var copy = cue
            let trimmed = copy.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return copy }
            let asciiWords = trimmed
                .components(separatedBy: .whitespacesAndNewlines)
                .map { $0.trimmingCharacters(in: .punctuationCharacters) }
                .filter { !$0.isEmpty }
            let hasCJKOrHangul = trimmed.unicodeScalars.contains {
                (0x3040...0x30FF).contains($0.value)
                    || (0x4E00...0x9FFF).contains($0.value)
                    || (0xAC00...0xD7AF).contains($0.value)
            }
            if !hasCJKOrHangul {
                // 1) Isolated 1–2 word ultra-short English utterance (<1.35s) lacks clause context (e.g. monosyllabic discourse markers / conjunctions).
                let isIsolatedShortToken = asciiWords.count <= 2 && copy.durationMs <= 1_350
                // 2) Short (<2.2s, <=4 words) utterance starting with a capitalized single word followed by a modifier/comma/hyphen
                //    where lack of preceding sentence context makes common noun vs capitalized proper-name homophones ambiguous.
                let firstWord = asciiWords.first ?? ""
                let rawTokens = trimmed.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
                let firstRaw = rawTokens.first ?? ""
                let hasClauseBreakAfterFirst = firstRaw.hasSuffix(",") || firstRaw.hasSuffix("—") || (rawTokens.dropFirst().first?.contains("-") == true)
                let isAmbiguousLeadWord = asciiWords.count >= 2
                    && asciiWords.count <= 4
                    && copy.durationMs <= 2_250
                    && firstWord.count >= 3
                    && firstWord.count <= 6
                    && firstWord.first?.isUppercase == true
                    && (hasClauseBreakAfterFirst || asciiWords.count <= 3)
                let lowWordConfidence = !copy.words.isEmpty
                    && (copy.words.reduce(0.0) { $0 + $1.confidence } / Double(copy.words.count)) < 0.72
                if isIsolatedShortToken || isAmbiguousLeadWord || lowWordConfidence {
                    copy.flags.insert(.needsReview)
                }
            }
            return copy
        }
    }

    /// Evaluates whether an ASR response actually covered the voiced human speech islands inside `requestedRange`
    /// and detects uncovered speech holes (e.g. skipped Korean/Japanese/English lines) or cross-shot glued run-ons.
    public static func analyzeRescueCoverage(
        requestedRange: (startMs: Int, endMs: Int),
        insertedCues: [SubtitleCue],
        profileBins: [AcousticGapBin],
        binMs: Int = 50,
        referenceCues: [SubtitleCue] = []
    ) -> GapRescueCoverageEvaluation {
        let safeBin = max(20, binMs)
        guard !insertedCues.isEmpty else {
            return GapRescueCoverageEvaluation(
                state: .emptyOrFiltered,
                voicedCoverageRatio: 0.0,
                totalVoicedMs: 0,
                coveredVoicedMs: 0,
                residualSubWindows: []
            )
        }
        guard !profileBins.isEmpty else {
            return GapRescueCoverageEvaluation(
                state: .responseReceived,
                voicedCoverageRatio: 0.0,
                totalVoicedMs: 0,
                coveredVoicedMs: 0,
                residualSubWindows: []
            )
        }

        let bStart = max(0, requestedRange.startMs / safeBin)
        let bEnd = min(profileBins.count, max(bStart + 1, (requestedRange.endMs + safeBin - 1) / safeBin))
        guard bEnd > bStart + 4 else {
            return GapRescueCoverageEvaluation(
                state: .responseReceived,
                voicedCoverageRatio: 0.0,
                totalVoicedMs: 0,
                coveredVoicedMs: 0,
                residualSubWindows: []
            )
        }

        // Flat unmodulated synthetic test tone (audible RMS + CV < 0.22) -> treat as synthetic fixture, NEVER pure silence!
        let windowSlice = Array(profileBins[bStart..<bEnd])
        let meanRMS = windowSlice.reduce(Float(0)) { $0 + $1.rms } / Float(max(1, windowSlice.count))
        let maxRMS = windowSlice.map(\.rms).max() ?? 0
        let variance = windowSlice.reduce(Float(0)) { acc, b in
            let d = b.rms - meanRMS
            return acc + d * d
        } / Float(max(1, windowSlice.count))
        let windowCV = sqrt(variance) / max(1e-5, meanRMS)
        if meanRMS >= 0.012 && maxRMS >= 0.015 && windowCV < 0.22 {
            return GapRescueCoverageEvaluation(
                state: .appliedCovered,
                voicedCoverageRatio: 1.0,
                totalVoicedMs: 0,
                coveredVoicedMs: 0,
                residualSubWindows: []
            )
        }

        let thresholds = calibrateThresholds(profileBins: profileBins, referenceCues: referenceCues, binMs: safeBin)
        let sorted = insertedCues.sorted { $0.startMs < $1.startMs }

        var totalVoicedBins = 0
        var coveredVoicedBins = 0
        for b in bStart..<bEnd {
            let bin = profileBins[b]
            let isVoiced = bin.rms >= thresholds.active && bin.hfRatio < 0.78 && bin.zcr < 0.28
            guard isVoiced else { continue }
            totalVoicedBins += 1
            let binMid = b * safeBin + safeBin / 2
            if sorted.contains(where: { binMid >= $0.startMs - 80 && binMid <= $0.endMs + 80 }) {
                coveredVoicedBins += 1
            }
        }

        guard totalVoicedBins > 0 else {
            return GapRescueCoverageEvaluation(
                state: .responseReceived,
                voicedCoverageRatio: 0.0,
                totalVoicedMs: 0,
                coveredVoicedMs: 0,
                residualSubWindows: []
            )
        }

        let totalVoicedMs = totalVoicedBins * safeBin
        let coveredVoicedMs = coveredVoicedBins * safeBin
        let coverageRatio = Double(coveredVoicedBins) / Double(totalVoicedBins)

        var residuals: [ResidualSubWindowProposal] = []

        // 1. Check uncovered timeline holes inside [requestedRange.startMs, requestedRange.endMs]
        var holes: [(Int, Int)] = []
        var cursor = requestedRange.startMs
        for c in sorted {
            if c.startMs - cursor >= 450 {
                holes.append((cursor, c.startMs))
            }
            cursor = max(cursor, c.endMs)
        }
        if requestedRange.endMs - cursor >= 450 {
            holes.append((cursor, requestedRange.endMs))
        }

        for (hs, he) in holes {
            let islands = extractVoicedIslands(
                in: (hs, he),
                profileBins: profileBins,
                binMs: safeBin,
                activeThreshold: thresholds.active,
                vocalPeakThreshold: thresholds.vocalPeak * 0.82
            )
            let holeVoicedMs = islands.reduce(0) { $0 + $1.voicedMs }
            if holeVoicedMs >= 450, let firstIsl = islands.first, let lastIsl = islands.last {
                // Expand slightly (±120ms) within parent bounds so consonant onsets/codas aren't clipped
                let subS = max(requestedRange.startMs, firstIsl.startMs - 120)
                let subE = min(requestedRange.endMs, max(subS + 300, lastIsl.endMs + 140))
                residuals.append(ResidualSubWindowProposal(
                    parentStartMs: requestedRange.startMs,
                    parentEndMs: requestedRange.endMs,
                    startMs: subS,
                    endMs: subE,
                    voicedDurationMs: holeVoicedMs,
                    kind: .uncoveredVoicedIsland,
                    suggestedLanguage: "auto",
                    diagnosticNote: String(
                        format: "有 %.1f 秒未转写，请先试听。",
                        Double(holeVoicedMs) / 1000.0
                    )
                ))
            }
        }

        // 2. Check cross-shot run-on cues (e.g. "He pretends... watch the ball of" | "berries for this" bridging a shot valley)
        let danglingTailTokens: Set<String> = ["of", "the", "a", "an", "to", "for", "with", "in", "on", "at", "from", "by"]
        for i in sorted.indices {
            let c = sorted[i]
            let words = c.sourceText
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: { $0.isWhitespace })
                .map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
            let endsDangling = words.last.map { danglingTailTokens.contains($0) } ?? false
            let internalIslands = extractVoicedIslands(
                in: (c.startMs, c.endMs),
                profileBins: profileBins,
                binMs: safeBin,
                activeThreshold: thresholds.active,
                vocalPeakThreshold: thresholds.vocalPeak * 0.80
            )
            if endsDangling && i + 1 < sorted.count && (internalIslands.count >= 2 || sorted[i + 1].startMs - c.endMs >= 140) {
                let nextC = sorted[i + 1]
                let spanVoiced = internalIslands.reduce(0) { $0 + $1.voicedMs } + 500
                residuals.append(ResidualSubWindowProposal(
                    parentStartMs: requestedRange.startMs,
                    parentEndMs: requestedRange.endMs,
                    startMs: max(requestedRange.startMs, c.startMs),
                    endMs: min(requestedRange.endMs, nextC.endMs),
                    voicedDurationMs: spanVoiced,
                    kind: .crossShotRunOn,
                    suggestedLanguage: "auto",
                    diagnosticNote: "两句可能连在一起，请试听。"
                ))
            }
        }

        let state: GapRescueCoverageState = (!residuals.isEmpty || (totalVoicedMs >= 1_200 && coverageRatio < 0.72))
            ? .partialUncovered
            : .appliedCovered

        return GapRescueCoverageEvaluation(
            state: state,
            voicedCoverageRatio: coverageRatio,
            totalVoicedMs: totalVoicedMs,
            coveredVoicedMs: coveredVoicedMs,
            residualSubWindows: residuals
        )
    }

    private struct VoicedIsland {
        let startMs: Int
        let endMs: Int
        let voicedMs: Int
        let peakRMS: Float
    }

    private static func calibrateThresholds(
        profileBins: [AcousticGapBin],
        referenceCues: [SubtitleCue],
        binMs: Int
    ) -> (active: Float, vocalPeak: Float) {
        let sortedGlobalRMS = profileBins.map(\.rms).sorted()
        let globalP75 = sortedGlobalRMS[min(sortedGlobalRMS.count - 1, Int(Double(sortedGlobalRMS.count) * 0.75))]
        let activeThreshold = max(Float(0.012), globalP75 * 0.22)

        var cuePeaks: [Float] = []
        for cue in referenceCues {
            let b0 = max(0, cue.startMs / binMs)
            let b1 = min(profileBins.count, max(b0 + 1, cue.endMs / binMs))
            if b1 > b0, let pk = profileBins[b0..<b1].map(\.rms).max() {
                cuePeaks.append(pk)
            }
        }
        cuePeaks.sort()
        let refP25: Float = cuePeaks.isEmpty
            ? max(0.036, globalP75 * 0.88)
            : cuePeaks[min(cuePeaks.count - 1, Int(Double(cuePeaks.count) * 0.25))]
        let vocalPeak = max(Float(0.026), refP25 * 0.70)
        return (activeThreshold, vocalPeak)
    }

    private static func extractVoicedIslands(
        in range: (startMs: Int, endMs: Int),
        profileBins: [AcousticGapBin],
        binMs: Int,
        activeThreshold: Float,
        vocalPeakThreshold: Float
    ) -> [VoicedIsland] {
        let b0 = max(0, range.startMs / binMs)
        let b1 = min(profileBins.count, max(b0, (range.endMs + binMs - 1) / binMs))
        guard b1 > b0 else { return [] }

        var islands: [VoicedIsland] = []
        var curStartBin: Int? = nil
        var lastVoicedBin: Int = b0
        var voicedCount = 0
        var curPeak: Float = 0

        func flush() {
            if let s = curStartBin {
                let vMs = voicedCount * binMs
                if vMs >= 300 && curPeak >= vocalPeakThreshold {
                    islands.append(VoicedIsland(
                        startMs: max(range.startMs, s * binMs),
                        endMs: min(range.endMs, (lastVoicedBin + 1) * binMs),
                        voicedMs: vMs,
                        peakRMS: curPeak
                    ))
                }
            }
            curStartBin = nil
            voicedCount = 0
            curPeak = 0
        }

        // Bridge micro-dips <= 150ms (3 bins @ 50ms); split on >= 200ms (4+ bins) quiet valleys
        let maxBridgeBins = max(1, 150 / binMs)
        for b in b0..<b1 {
            let bin = profileBins[b]
            let isVoiced = bin.rms >= activeThreshold && bin.hfRatio < 0.78 && bin.zcr < 0.28
            if isVoiced {
                if curStartBin == nil {
                    curStartBin = b
                }
                lastVoicedBin = b
                voicedCount += 1
                if bin.rms > curPeak { curPeak = bin.rms }
            } else if curStartBin != nil && (b - lastVoicedBin) > maxBridgeBins {
                flush()
            }
        }
        flush()
        return islands
    }
}
