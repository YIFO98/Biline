import AVFoundation
import SoundAnalysis

/// Runs the system's on-device sound classifier on the same downmix the meter sees.
/// This never opens a microphone or transcribes speech. Retain only one small PCM
/// block and one score per analysis window, even for a multi-hour movie.
final class GapSpeechAnalysis {
    static let windowMs = 750
    private static let rate = 8_000
    private let format: AVAudioFormat
    private let analyzer: SNAudioStreamAnalyzer
    private let observer = Observer()
    private var samples: [Float] = []
    private var position: AVAudioFramePosition = 0
    private var failed = false

    init?() {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(Self.rate), channels: 1),
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1),
              request.knownClassifications.contains("speech") else { return nil }
        self.format = format
        self.analyzer = SNAudioStreamAnalyzer(format: format)
        // Overlap short windows so a single syllable can straddle a window boundary.
        request.windowDuration = CMTime(value: CMTimeValue(Self.windowMs), timescale: 1_000)
        request.overlapFactor = 0.75
        do {
            try analyzer.add(request, withObserver: observer)
        } catch {
            return nil
        }
    }

    func append(_ sample: Float) {
        guard !failed else { return }
        samples.append(sample)
        if samples.count >= 4_096 { flush() }
    }

    /// Preserve discontinuities on the PTS-based reader instead of assigning
    /// scores from a later sample to a gap before the discontinuity.
    func align(toMs timeMs: Double) {
        let expected = position + AVAudioFramePosition(samples.count)
        let actual = AVAudioFramePosition((timeMs * Double(Self.rate) / 1_000).rounded())
        guard abs(actual - expected) > Self.rate / 50 else { return }
        guard actual >= expected else { failed = true; return }
        flush()
        position = actual
    }

    private func flush() {
        guard !samples.isEmpty else { return }
        autoreleasepool {
            let count = AVAudioFrameCount(samples.count)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
                  let channel = buffer.floatChannelData?[0] else {
                failed = true
                return
            }
            buffer.frameLength = count
            channel.update(from: samples, count: samples.count)
            analyzer.analyze(buffer, atAudioFramePosition: position)
            position += AVAudioFramePosition(count)
            samples.removeAll(keepingCapacity: true)
        }
    }

    func finish(into bins: inout [AcousticGapBin], binMs: Int) {
        guard !failed, !Task.isCancelled else { return }
        flush()
        analyzer.completeAnalysis()
        guard !failed, !Task.isCancelled else { return }
        for result in observer.completedScores {
            let i = result.centerMs / binMs
            guard bins.indices.contains(i) else { continue }
            bins[i].speechConfidence = max(bins[i].speechConfidence ?? 0, result.score)
        }
    }

    private final class Observer: NSObject, SNResultsObserving {
        private let lock = NSLock()
        private var scores: [(centerMs: Int, score: Float)] = []
        private var complete = false
        private var failed = false

        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let result = result as? SNClassificationResult else { return }
            let center = result.timeRange.start.seconds + result.timeRange.duration.seconds / 2
            guard center.isFinite, center >= 0 else { return }
            // Speech and whispering may both occur. Shouts, singing and screams
            // alone are not positive evidence of intelligible dialogue.
            let speech = result.classification(forIdentifier: "speech")?.confidence ?? 0
            let whisper = result.classification(forIdentifier: "whispering")?.confidence ?? 0
            lock.withLock { scores.append((Int(center * 1_000), Float(max(speech, whisper)))) }
        }

        func requestDidComplete(_ request: SNRequest) {
            lock.withLock { complete = true }
        }

        func request(_ request: SNRequest, didFailWithError error: Error) {
            lock.withLock { failed = true }
        }

        var completedScores: [(centerMs: Int, score: Float)] {
            lock.withLock { complete && !failed ? scores : [] }
        }
    }
}
