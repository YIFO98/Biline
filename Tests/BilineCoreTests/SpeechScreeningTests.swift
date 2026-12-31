import CryptoKit
import Foundation
import XCTest
@testable import BilineCore

final class SpeechScreeningTests: XCTestCase {
    private func cue(_ text: String, _ start: Int = 0, _ duration: Int = 700) -> SubtitleCue {
        SubtitleCue(index: 1, startMs: start, endMs: start + duration, sourceText: text)
    }

    func testQualityThresholdsAndQuietClearSpeech() throws {
        let cases: [(Double, Double?, Double, Bool)] = [
            (0.72, -0.75, 1, true), (0.719, -1, 1, false), (0.72, -0.749, 1, false),
            (0.82, -0.15, 1, false), (0.8499, nil, 1, false), (0.85, nil, 1, true),
            (0.01, -0.2, 2.4, true), (0.01, -0.2, 2.399, false)
        ]
        for (prob, log, ratio, reject) in cases {
            var segment: [String: Any] = ["text": "Wait for me.", "start": 0, "end": 1,
                                          "no_speech_prob": prob, "compression_ratio": ratio]
            segment["avg_logprob"] = log
            let json = try JSONSerialization.data(withJSONObject: [
                "text": "Wait for me.", "segments": [segment],
                "words": [["word": "Wait", "start": 0, "end": 0.3]],
                "usage": ["type": "duration", "seconds": 7]
            ])
            let result = try TranscriptionService.parseOpenAITranscriptionPayload(json)
            XCTAssertEqual(result.screening.rejectedCount, reject ? 1 : 0)
            let row = try XCTUnwrap(result.screening.segments.first)
            XCTAssertEqual(row.averageLogProbability, log)
            XCTAssertEqual(row.noSpeechProbability, prob, "\(prob)")
            XCTAssertEqual(row.compressionRatio, ratio)
            XCTAssertEqual(result.billedDurationSeconds, 7)
            XCTAssertEqual(result.words.isEmpty, reject)
            XCTAssertEqual(result.fallbackCues.isEmpty, reject)
            XCTAssertEqual(result.plainText == nil, reject)
            if !reject {
                XCTAssertTrue(try XCTUnwrap(result.fallbackCues.first).flags.contains(.suspectedHallucination))
            }
        }
        let invalid = #"{"segments":[{"text":"Whisper.","start":0,"end":2,"no_speech_prob":true,"avg_logprob":-2,"compression_ratio":"99"}]}"#
        let result = try TranscriptionService.parseOpenAITranscriptionPayload(Data(invalid.utf8))
        XCTAssertNil(result.screening.segments.first?.noSpeechProbability)
        XCTAssertEqual(result.fallbackCues.count, 1)
        XCTAssertFalse(result.fallbackCues[0].flags.contains(.suspectedHallucination))
    }

    func testRejectedWordsNeverReappearThroughPlainTextOrBoundaryBleed() throws {
        let json = #"""
        {"text":"Go! Jack! Tim!","segments":[{"start":0,"end":1,"text":"Go!"},
          {"start":1,"end":1.11,"text":"Jack!","no_speech_prob":0.94},
          {"start":1.11,"end":1.8,"text":"Tim!","no_speech_prob":0.78,"avg_logprob":-0.2}],
         "words":[{"word":"Go","start":0.5,"end":1},{"word":"Jack","start":1,"end":1.11},
                  {"word":"Tim","start":1.11,"end":1.4}]}
        """#
        let result = try TranscriptionService.parseOpenAITranscriptionPayload(Data(json.utf8))
        XCTAssertEqual(result.words.map(\.word), ["Go!", "Tim!"])
        XCTAssertEqual(result.fallbackCues.map(\.index), [1, 2])
        XCTAssertEqual(result.plainText, "Go! Tim!")
        XCTAssertEqual(result.screening.rejectedCount, 1)
        let bad = #"{"text":"Jack!","segments":[{"start":0,"end":1.5,"text":"Jack!","no_speech_prob":0.95}],"words":[{"word":"Jack","start":0,"end":1}]}"#
        let parsed = try TranscriptionService.parseOpenAIVerboseJSON(Data(bad.utf8))
        XCTAssertTrue(parsed.words.isEmpty)
        XCTAssertTrue(parsed.fallbackCues.isEmpty)
        let plain = try TranscriptionService.parseOpenAIVerboseJSON(Data(#"{"text":"Thanks for watching!"}"#.utf8))
        XCTAssertTrue(plain.fallbackCues.isEmpty)
    }

    func testFormulaeLoopsAndSFXWithoutBlockingRealDialogue() {
        let garbage = ["  THEME… ", "theme,  theme!", "a", "A a a a", "x x x x", "Aaaaaahhhhh!",
                       "Thanks for watching!", "Thanks for watching! No!", "PLEASE SUBSCRIBE...",
                       "Subscribe to my channel.", "Like & subscribe!", "share with your friends!",
                       "Thanks so much for watching!", "Please subscribe to the channel for more videos!",
                       "If you enjoyed this video, make sure to subscribe!",
                       "If you enjoyed this video, please subscribe to my channel, add comments and share with your friends.",
                       "[Music]", "[Music]!", "（音乐）。", "Please like, comment, and subscribe!", "Like, share and subscribe!", "（音乐）", "♪", "(applause)", "ご視聴ありがとうございました！"]
        for text in garbage {
            XCTAssertTrue(TimelineGapDetector.filterNonSpeechHallucinations([cue(text)]).isEmpty, text)
        }
        for (text, duration) in [("Oh, no.", 280), ("Oh, no. Oh, no.", 550), ("Uh!", 110)] {
            XCTAssertTrue(TimelineGapDetector.filterNonSpeechHallucinations([cue(text, 0, duration)]).isEmpty)
        }
        let speech = ["No!", "Go! Go! Go!", "Tim!", "Oh, no.", "Thank you.", "I don't know.", "A new theme!",
                      "Thanks for watching my dog.", "Thanks for watching my family!", "(I need water)", "(Music to my ears!)", "Please subscribe to the service.", "我", "走！", "いいえ", "예", "(Wait for me!)"]
        for text in speech {
            XCTAssertEqual(TimelineGapDetector.filterNonSpeechHallucinations([cue(text)]).map(\.sourceText), [text])
        }
        let short = TimelineGapDetector.filterNonSpeechHallucinations([cue("No!", 0, 120), cue("Tim!", 700, 290), cue("呃", 1400, 320)])
        XCTAssertEqual(short.count, 3)
        XCTAssertTrue(short.allSatisfy { $0.flags.contains(.suspectedHallucination) })
    }

    func testVeryShortWordsAreClassifiedBeforeDurationPadding() throws {
        let json = #"{"text":"Noise","words":[{"start":1,"end":1.02,"word":"Noise"}],"segments":[{"start":1,"end":1.02,"text":"Noise","no_speech_prob":0.94}]}"#
        let parsed = try TranscriptionService.parseOpenAIVerboseJSON(Data(json.utf8))
        XCTAssertTrue(parsed.words.isEmpty)
        XCTAssertTrue(parsed.fallbackCues.isEmpty)
        let gem = #"{"segments":[{"start_sec":1,"end_sec":1.11,"text":"Uh!"},{"start_sec":2,"end_sec":2.12,"text":"No!"}]}"#
        let cues = try TranscriptionService.parseGeminiASRJSON(gem)
        XCTAssertEqual(cues.map(\.sourceText), ["No!"])
        XCTAssertEqual(cues.first?.durationMs, 280)
        XCTAssertTrue(try XCTUnwrap(cues.first).flags.contains(.suspectedHallucination))
    }

    func testSplitOutroDoesNotEatAdjacentSpeech() {
        let parts = [cue("If", 0, 200), cue("you enjoyed this video, please subscribe to my", 220, 1950),
                     cue("channel, add comments and share with your friends.", 2200, 2500), cue("No!", 5000)]
        XCTAssertEqual(TimelineGapDetector.filterNonSpeechHallucinations(parts).map(\.sourceText), ["No!"])
    }

    func testReviewSurvivesQCAndResegmentation() throws {
        var line = cue("Go to the doorway. Keep going.", 0, 4500)
        line.flags = [.suspectedHallucination]
        let segments = SegmentationAndQC.splitCue(line)
        XCTAssertEqual(segments.count, 2)
        XCTAssertTrue(segments.allSatisfy { $0.flags.contains(.suspectedHallucination) })
        let merged = SegmentationAndQC.mergeCues(segments[0], segments[1])
        let rows = SegmentationAndQC.evaluateQC(cues: [merged], preset: .warmAmberDefault, videoWidth: 1920, videoHeight: 1080)
        XCTAssertTrue(try XCTUnwrap(rows.cues.first).flags.contains(.suspectedHallucination))
    }

    private func fixture(seconds: Int = 7) async throws -> URL {
        guard let ffmpeg = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("Requires ffmpeg") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BilineSpeech-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let audio = root.appendingPathComponent("test.wav")
        let job = try await ShellRunner.run(executable: ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-n", "-f", "lavfi", "-i", "sine=frequency=425:sample_rate=16000:duration=\(seconds)",
            "-ac", "1", audio.path
        ])
        XCTAssertEqual(job.exitCode, 0)
        return audio
    }

    func testFullTrackAndGapScreeningReuseCacheWithoutRebilling() async throws {
        let audio = try await fixture()
        var settings = AppSettings()
        settings.autoRescueIntroGap = false
        settings.openAIASRModel = "whisper-1"
        let keys = InMemoryAPIKeyStore(initial: [.openAI: "fixture", .gemini: "fixture"])
        let project = BilineProject(title: "Audio")
        for engine in [TranscriptionEngine.openAIWhisper, .geminiAPI] {
            for partial in [false, true] {
                let store = try SQLiteStore(path: ":memory:")
                let mock = MockHTTPTransport { _, _ in
                    if engine == .geminiAPI {
                        let text = #"{"segments":[{"start_sec":0,"end_sec":1,"text":"theme"},{"start_sec":1.2,"end_sec":2.2,"text":"[Music]"},{"start_sec":2.4,"end_sec":2.7,"text":"Tim!"}]}"#
                        let body = try JSONSerialization.data(withJSONObject: [
                            "candidates": [["content": ["parts": [["text": text]]]]],
                            "usageMetadata": ["promptTokenCount": 200, "candidatesTokenCount": 16]
                        ])
                        return HTTPResponseData(statusCode: 200, body: body)
                    }
                    let body = #"""
                    {"duration":4,"text":"theme Jack! Tim!",
                     "segments":[{"start":0,"end":1,"text":"theme"},
                       {"start":1.2,"end":2.2,"text":"Jack!","no_speech_prob":0.9},
                       {"start":2.4,"end":3.2,"text":"Tim!","no_speech_prob":0.78,"avg_logprob":-0.2}],
                     "words":[{"word":"theme","start":0,"end":1},{"word":"Jack","start":1.2,"end":2.2},
                              {"word":"Tim","start":2.4,"end":3.2}]}
                    """#
                    return HTTPResponseData(statusCode: 200, body: Data(body.utf8))
                }
                for round in 0...1 {
                    let result = try await TranscriptionService.transcribe(
                        videoURL: audio, engine: engine, timeRangeMs: partial ? (1100, 5100) : nil,
                        settings: settings, preset: .warmAmberDefault, workingDir: audio.deletingLastPathComponent(),
                        store: store, keyStore: keys, transport: mock, usageProject: project)
                    XCTAssertEqual(result.rejectedNonSpeechCount, 2)
                    XCTAssertEqual(result.cues.map(\.sourceText), ["Tim!"])
                    XCTAssertTrue(try XCTUnwrap(result.cues.first).flags.contains(.suspectedHallucination))
                    if engine == .openAIWhisper {
                        XCTAssertEqual(result.words.map(\.word), ["Tim!"])
                        XCTAssertEqual(result.actualCostUSD, round == 0 ? 0.0004 : 0, accuracy: 1e-9)
                    }
                    XCTAssertEqual(result.cacheHitChunks, round)
                    XCTAssertEqual(result.apiCalledChunks, 1 - round)
                }
                XCTAssertEqual(mock.callCount, 1)
                XCTAssertEqual(store.loadUsageRecords().count, 1)
                XCTAssertEqual(try store.heldBudgetUSD(), 0, accuracy: 1e-9)
            }
        }
    }

    func testSentenceFragmentsAndStretchedWords() throws {
        let spoken = [cue("But I have", 0), cue("a", 740, 120), cue("better idea.", 920)]
        XCTAssertEqual(TimelineGapDetector.filterNonSpeechHallucinations(spoken), spoken)
        let outro = [cue("If you enjoyed this video,", 0), cue("please subscribe", 800), cue("to my channel.", 1600)]
        XCTAssertTrue(TimelineGapDetector.filterNonSpeechHallucinations(outro).isEmpty)
        let rapid = [cue("Go!", 0, 200), cue("Go!", 250, 200), cue("Go!", 500, 200)]
        XCTAssertEqual(TimelineGapDetector.filterNonSpeechHallucinations(rapid), rapid)
        let word = WordTiming(word: "theme", startMs: 700, endMs: 6500)
        let rows = SegmentationAndQC.segmentWordsIntoCues(words: [word])
        let result = ASRScreening.review(rows, words: [word])
        XCTAssertTrue(result.words.isEmpty)
        XCTAssertTrue(result.cues.isEmpty)
        for invalidEnd in ["0", "null", "true"] {
            let data = """
            {"segments":[{"text":"theme","start":0,"end":\(invalidEnd)},{"text":"No!","start":0.2,"end":0.7}],
             "words":[{"word":"No","start":0.2,"end":0.7}]}
            """
            let parsed = try TranscriptionService.parseOpenAIVerboseJSON(Data(data.utf8))
            XCTAssertEqual(parsed.words.map(\.word), ["No!"])
        }
    }

    func testGeminiNoiseInPreviousTailCannotInvalidateLegacyCacheOrBypassReceipt() async throws {
        let audio = try await fixture(seconds: 182)
        let dir = audio.deletingLastPathComponent()
        let chunks = try await TranscriptionService.extractCompressedAudioChunks(
            from: audio, chunkSeconds: 180, outputDir: dir.appendingPathComponent("legacy")).chunks
        XCTAssertEqual(chunks.count, 2)
        var settings = AppSettings()
        settings.geminiASRModel = "gemini-3.8-flash"
        let preset = SubtitleStylePreset.warmAmberDefault
        let project = BilineProject(title: "Test")
        let keys = InMemoryAPIKeyStore(initial: [.gemini: "fixture"])
        let mock = MockHTTPTransport { _, _ in XCTFail("Unexpected send"); throw CancellationError() }
        let glossary = TranslationPipeline.glossaryFingerprint([])
        let hashes = try chunks.enumerated().map { i, chunk in
            let prior = i == 0 ? [] : ["theme"]
            let inputs = ["", String(preset.maxSourceCharsPerLine), String(preset.maxChineseCharsPerLine)] + prior
            let tag = TranslationPipeline.sha256Hex(String(decoding: try JSONEncoder().encode(inputs), as: UTF8.self))
            var h = SHA256()
            h.update(data: Data("asr-v2|gemini_api|gemini-3.8-flash|auto|\(glossary)|\(tag)|".utf8))
            h.update(data: try Data(contentsOf: chunk.url))
            return h.finalize().map { String(format: "%02x", $0) }.joined()
        }
        for state in ["cached", "active", "unknown"] {
            let store = try SQLiteStore(path: ":memory:")
            try store.saveASRCache(hash: hashes[0], engine: "gemini_api", modelId: settings.geminiASRModel,
                                   cues: [cue("theme")], words: [], costUSD: 0.002)
            if state == "cached" {
                try store.saveASRCache(hash: hashes[1], engine: "gemini_api", modelId: settings.geminiASRModel,
                                       cues: [cue("Tim!")], words: [], costUSD: 0.001)
            } else {
                let id = try store.reserveBudget(limitUSD: 1, amountUSD: 0.001, projectId: project.id,
                                                 provider: "gemini_api", modelId: settings.geminiASRModel, scopeKey: hashes[1])
                if state == "unknown" { store.markBudgetReservationUnknown(id, detail: "fixture") }
            }
            do {
                let result = try await TranscriptionService.transcribe(
                    videoURL: audio, engine: .geminiAPI, settings: settings, preset: preset,
                    workingDir: dir, store: store, keyStore: keys, transport: mock, usageProject: project)
                XCTAssertEqual(state, "cached")
                XCTAssertEqual(result.cues.map(\.sourceText), ["Tim!"])
                XCTAssertEqual(result.cacheHitChunks, 2)
                XCTAssertEqual(result.actualCostUSD, 0)
            } catch TranslationError.pendingReceiptRequiresReconciliation {
                XCTAssertEqual(state, "unknown")
            } catch TranslationError.duplicateRequestInFlight {
                XCTAssertEqual(state, "active")
            }
            XCTAssertEqual(mock.callCount, 0)
            XCTAssertTrue(store.loadUsageRecords().isEmpty)
        }
    }

    func testEmptySegmentCannotOverrideAnExistingRejection() throws {
        let json = #"""
        {"segments":[{"start":0,"end":1,"text":"Jack!","no_speech_prob":0.97},
          {"start":0.1,"end":0.12,"text":" "},{"start":1.1,"end":1.9,"text":"Tim!"}],
         "words":[{"word":"Jack","start":0.5,"end":0.9},{"word":"Tim","start":1.1,"end":1.9}]}
        """#
        let parsed = try TranscriptionService.parseOpenAITranscriptionPayload(Data(json.utf8))
        XCTAssertEqual(parsed.words.map(\.word), ["Tim!"])
        XCTAssertEqual(parsed.fallbackCues.map(\.sourceText), ["Tim!"])
    }

    func testMissingWordTimesDoNotDropInterveningSpeechOrCreateFakeWords() {
        let timed = [WordTiming(word: "Come", startMs: 0, endMs: 300), WordTiming(word: "along", startMs: 620, endMs: 1000)]
        let segments = [cue("Come", 0, 300), cue("Tim!", 340, 260), cue("along", 620, 380)]
        let regrouped = ASRScreening.regroup(timed, segments: segments, preset: .warmAmberDefault)
        XCTAssertEqual(regrouped.map(\.sourceText), ["Come", "Tim!", "along"])
        XCTAssertTrue(regrouped[1].words.isEmpty)
        let short = ASRScreening.regroup([WordTiming(word: "Go!", startMs: 0, endMs: 120)],
            segments: [cue("Go!", 0, 120), cue("Tim!", 120, 130)], preset: .warmAmberDefault)
        XCTAssertEqual(short.map(\.sourceText), ["Go!", "Tim!"])
    }

    func testHeadlessSplitOutroTripleOhNoAndSingleAScream() throws {
        // Real split outro with 16.14s gap after orphaned "If" must be fully rejected without touching dialogue.
        let wideSplit = [
            cue("If", 154_940, 1_400),
            cue("you enjoyed this video, please subscribe to my", 172_480, 1_680),
            cue("channel, add comments and share with your friends.", 174_200, 280),
            cue("What happened?", 174_520, 1_220)
        ]
        XCTAssertEqual(TimelineGapDetector.filterNonSpeechHallucinations(wideSplit).map(\.sourceText), ["What happened?"])

        // Headless two-line & single-line outro variants
        let headlessTwo = [
            cue("you enjoyed this video, please subscribe to my", 1000, 1680),
            cue("channel, add comments and share with your friends.", 2720, 280)
        ]
        XCTAssertTrue(TimelineGapDetector.filterNonSpeechHallucinations(headlessTwo).isEmpty)

        // OpenAI verbose_json split segments with wide gap before headless outro
        let payload = #"""
        {"duration":20,"text":"If you enjoyed this video, please subscribe to my channel, add comments and share with your friends.",
         "segments":[
           {"start":1.0,"end":2.4,"text":"If","no_speech_prob":0.40,"avg_logprob":-0.5},
           {"start":18.0,"end":19.6,"text":"you enjoyed this video, please subscribe to my","no_speech_prob":0.40,"avg_logprob":-0.5},
           {"start":19.64,"end":19.92,"text":"channel, add comments and share with your friends.","no_speech_prob":0.40,"avg_logprob":-0.5}
         ]}
        """#
        let parsed = try TranscriptionService.parseOpenAITranscriptionPayload(Data(payload.utf8), chunkDurationSec: 20)
        XCTAssertTrue(parsed.fallbackCues.isEmpty)
        XCTAssertEqual(parsed.screening.rejectedCount, 3)

        // Legitimate dialogue mentioning a video must NOT be falsely rejected!
        for dialogue in ["You liked this video?", "You enjoyed this video.", "If you want to leave.", "Ahead!"] {
            XCTAssertEqual(TimelineGapDetector.filterNonSpeechHallucinations([cue(dialogue)]).map(\.sourceText), [dialogue], dialogue)
        }

        // Rapid 3x Oh no loop & single-a elongated scream rejected; slow spoken 3x Oh no preserved.
        XCTAssertTrue(TimelineGapDetector.filterNonSpeechHallucinations([cue("Oh, no. Oh, no. Oh, no.", 0, 600)]).isEmpty)
        XCTAssertEqual(TimelineGapDetector.filterNonSpeechHallucinations([cue("Oh, no. Oh, no. Oh, no.", 0, 1800)]).count, 1)
        XCTAssertTrue(TimelineGapDetector.filterNonSpeechHallucinations([cue("Ahhhhh!", 0, 800)]).isEmpty)
        XCTAssertTrue(TimelineGapDetector.filterNonSpeechHallucinations([cue("Ahhh!", 0, 500)]).isEmpty)
    }
}
