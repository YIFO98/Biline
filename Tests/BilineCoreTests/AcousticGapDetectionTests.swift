import Foundation
import XCTest
@testable import BilineCore

final class AcousticGapDetectionTests: XCTestCase {
    private func bursts() -> [AcousticGapBin] {
        (0..<120).map { i in
            AcousticGapBin(rms: i % 7 < 3 ? 0.18 : 0.001, zcr: 0.085, hfRatio: 0.30)
        }
    }

    private func gap(_ bins: [AcousticGapBin]) throws -> SuspectedSpeechGap {
        let candidates = TimelineGapDetector.detectGaps(cues: [], profileBins: bins,
                                                         totalDurationMs: bins.count * 50)
        XCTAssertEqual(candidates.count, 1)
        return try XCTUnwrap(candidates.first)
    }

    func testRepeatedBurstsNeedIndependentSpeechEvidence() throws {
        var bins = bursts()
        for i in stride(from: 7, to: bins.count, by: 4) { bins[i].speechConfidence = 0.05 }
        // Sustained effects can look like speech in a single overlapping window.
        bins[23].speechConfidence = 0.99
        bins[43].speechConfidence = 0.67
        XCTAssertEqual(try gap(bins).classification, .ambientOrBGM)

        bins[51].speechConfidence = 0.64
        let dialogue = try gap(bins)
        XCTAssertEqual(dialogue.classification, .suspectedDialogue)
        XCTAssertFalse(dialogue.isRecommendedByDefault)
    }

    func testSoftSpeechInsideLongNoisyPauseSurvivesAndNarrowsTheRange() throws {
        var bins = [AcousticGapBin](repeating: AcousticGapBin(rms: 0.002, zcr: 0.44, hfRatio: 1.0), count: 1_000)
        bins[408].speechConfidence = 0.9
        bins[412].speechConfidence = 0.8
        let dialogue = try gap(bins)
        XCTAssertEqual(dialogue.classification, .suspectedDialogue)
        XCTAssertLessThan(dialogue.suggestedStartMs, 20_400)
        XCTAssertGreaterThan(dialogue.suggestedEndMs, 20_600)
        XCTAssertLessThan(dialogue.suggestedDurationMs, 7_000)
    }

    func testAdjacentCaptionCannotLeakSpeechAcrossGapBoundaries() throws {
        var bins = bursts()
        let cues = [
            SubtitleCue(index: 1, startMs: 0, endMs: 1_000, sourceText: "Start"),
            SubtitleCue(index: 2, startMs: 5_000, endMs: 6_000, sourceText: "End")
        ]
        for i in [18,22,26,30,70,90,94,98,102] { bins[i].speechConfidence = 0.99 }
        let result = TimelineGapDetector.detectGaps(cues: cues, profileBins: bins, totalDurationMs: 6_000)
        XCTAssertEqual(result.map(\.classification), [.ambientOrBGM])
        let candidate = try XCTUnwrap(result.first)
        XCTAssertGreaterThan(candidate.suggestedStartMs, 1_000)
        XCTAssertLessThan(candidate.suggestedEndMs, 5_000)
    }

    func testOlderProfilesRejectRumbleSustainedScreamsAndSingleImpacts() throws {
        let data = Data(#"{"rms":0.10,"zcr":0.02,"hfRatio":0.08}"#.utf8)
        let low = try JSONDecoder().decode(AcousticGapBin.self, from: data)
        XCTAssertNil(low.speechConfidence)
        XCTAssertEqual(try gap(bursts()).classification, .suspectedDialogue)
        let rumble = bursts().map { AcousticGapBin(rms: $0.rms, zcr: low.zcr, hfRatio: low.hfRatio) }
        XCTAssertEqual(try gap(rumble).classification, .ambientOrBGM)

        let impact = (0..<120).map { i in
            AcousticGapBin(rms: (20...50).contains(i) ? 0.32 : 0.002, zcr: 0.15, hfRatio: 0.52)
        }
        XCTAssertEqual(try gap(impact).classification, .ambientOrBGM)
        let scream = (0..<120).map { i in
            AcousticGapBin(rms: i % 7 < 4 ? 0.27 : 0.06, zcr: 0.21, hfRatio: 0.63)
        }
        XCTAssertEqual(try gap(scream).classification, .ambientOrBGM)
    }

    func testShortVoicedTransitionIsNotLostWithoutModelScores() throws {
        // Same duration and envelope, but one sound has alternating vowel and
        // consonant-like bands while the other is a stationary tonal burst.
        var bins = [AcousticGapBin](repeating: AcousticGapBin(rms: 0, zcr: 0, hfRatio: 0), count: 60)
        for i in 22...28 {
            bins[i] = AcousticGapBin(rms: i.isMultiple(of: 2) ? 0.08 : 0.025, zcr: 0.08, hfRatio: 0.25)
        }
        XCTAssertEqual(try gap(bins).classification, .ambientOrBGM)
        for i in [23, 25, 27] {
            bins[i].zcr = 0.19
            bins[i].hfRatio = 0.56
        }
        XCTAssertEqual(try gap(bins).classification, .suspectedDialogue)

        // Explicit low scores trump the signal-only fallback.
        bins[25].speechConfidence = 0.03
        XCTAssertTrue(TimelineGapDetector.detectGaps(cues: [], profileBins: bins,
                                                       totalDurationMs: 3_000).isEmpty)
    }

    func testMeterPaddingDoesNotExtendClipOrProducePhantomGap() throws {
        let bins = bursts()
        let gaps = TimelineGapDetector.detectGaps(cues: [], profileBins: bins, totalDurationMs: 5_750)
        XCTAssertEqual(gaps.first?.gapEndMs, 5_750)
        let nearEnd = SubtitleCue(index: 1, startMs: 0, endMs: 4_400, sourceText: "Done")
        XCTAssertTrue(TimelineGapDetector.detectGaps(cues: [nearEnd], profileBins: bins, totalDurationMs: 5_750).isEmpty)
    }
}
