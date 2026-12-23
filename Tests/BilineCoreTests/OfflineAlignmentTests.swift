import Foundation
import XCTest
@testable import BilineCore

final class OfflineAlignmentTests: XCTestCase {
    private func fixture(_ seconds: Double) async throws -> (URL, URL) {
        guard let ffmpeg = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("ffmpeg unavailable") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BilineMock-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let audio = root.appendingPathComponent("signal.wav")
        let result = try await ShellRunner.run(executable: ffmpeg, arguments: [
            "-nostdin", "-n", "-f", "lavfi", "-i", "sine=frequency=420:sample_rate=16000:duration=\(seconds)",
            "-ac", "1", audio.path
        ])
        XCTAssertEqual(result.exitCode, 0)
        return (root, audio)
    }

    func testAnchorTailAndGapRemainInsideClip() {
        let aligned = ForcedAligner.alignTokensToAnchors(
            transcriptText: "Hello beyond", anchorWords: [WordTiming(word: "Hello", startMs: 750, endMs: 990)],
            chunkDurationMs: 1_000
        )
        XCTAssertEqual(aligned.count, 2)
        XCTAssertLessThanOrEqual(aligned[0].endMs, aligned[1].startMs)
        XCTAssertLessThanOrEqual(aligned[1].endMs, 1_000)
        XCTAssertTrue(aligned.allSatisfy { $0.endMs > $0.startMs })
        var bins = [Float](repeating: 0.0, count: 40)
        for i in 0..<9 { bins[i] = 0.1; bins[20+i] = 0.1 }
        let split = ForcedAligner.alignTranscriptToSpeechIslands(transcriptText: "first later", energyBins: bins,
                                                                 chunkDurationMs: 4_000)
        XCTAssertEqual(split.words.count, 2)
        XCTAssertEqual(split.words[1].startMs, 2_000, "A word at the exact junction belongs to the second island")
    }

    func testVADCoverageAndFractionalTail() async throws {
        for ms in [1, 240, 500, 85_000, 85_001, 180_240, 3_605_021] {
            let ranges = ForcedAligner.planVADSpeechChunkRanges(
                totalDurationMs: ms, energyBins: [Float](repeating: 0.012, count: ms / 100)
            )
            XCTAssertEqual(ranges.first?.startMs, 0)
            XCTAssertEqual(ranges.last?.endMs, ms)
            XCTAssertTrue(ranges.allSatisfy { $0.startMs < $0.endMs })
            for (a,b) in zip(ranges, ranges.dropFirst()) { XCTAssertEqual(a.endMs, b.startMs) }
        }
        let (root, audio) = try await fixture(30.100)
        let split = try await TranscriptionService.extractCompressedAudioChunks(
            from: audio, chunkSeconds: 30, outputDir: root.appendingPathComponent("split")
        )
        XCTAssertEqual(split.chunks.count, 1)
        XCTAssertEqual(split.chunks[0].durationSeconds, 30.100, accuracy: 0.001)
    }

    func testMalformedOrOutOfRangeTimestampsCannotOverflow() throws {
        let json = #"{"words":[{"word":"late","start":0.9,"end":1e90},{"word":"distant","start":1e60,"end":1e90}],"segments":[{"text":"near","start":0.89,"end":2}]}"#
        let result = try TranscriptionService.parseOpenAITranscriptionPayload(Data(json.utf8), chunkDurationSec: 1)
        XCTAssertEqual(result.words.count, 1)
        XCTAssertEqual(result.words.first?.endMs, 1_000)
        XCTAssertEqual(result.fallbackCues.first?.endMs, 1_000)
        XCTAssertThrowsError(try TranscriptionService.parseGeminiASRJSON(#"{"segments":[{"text":"bad","start_sec":1e60,"end_sec":1e80}]}"#))
        XCTAssertThrowsError(try TranscriptionService.parseOpenAITranscriptionPayload(Data("{}".utf8)))
        XCTAssertNil(PacificTime.parseTimecodeMs("1e99"))
        XCTAssertNil(PacificTime.parseTimecodeMs("00:inf"))
        XCTAssertEqual(PacificTime.parseTimecodeMs("1:02:03.5"), 3_723_500)
    }

    func testNoTranscriptCannotEraseExistingCuesAndRangeIsHalfOpen() throws {
        let before = SubtitleCue(index: 1, startMs: 0, endMs: 1_200, sourceText: "before", targetText: "前")
        let within = SubtitleCue(index: 2, startMs: 1_300, endMs: 1_700, sourceText: "old", targetText: "旧")
        let after = SubtitleCue(index: 3, startMs: 1_800, endMs: 2_200, sourceText: "after", targetText: "后")
        let old = [before, within, after]
        for whole in [true,false] {
            XCTAssertThrowsError(try TranscriptionService.replacingCues(existing: old, incoming: [], range: (1_000,2_000), wholeFile: whole))
        }
        let partial = try TranscriptionService.replacingCues(
            existing: old, incoming: [SubtitleCue(index: 1, startMs: 950, endMs: 2_350, sourceText: "new")],
            range: (1_000,2_000), wholeFile: false
        )
        XCTAssertEqual(partial.cues.count, 3)
        XCTAssertEqual(partial.cues.first, before)
        XCTAssertEqual(partial.cues.last, after)
        XCTAssertEqual(partial.inserted[0].startMs, 1_200)
        XCTAssertEqual(partial.inserted[0].endMs, 1_800)
    }

    func testOpenAIOnlyRescueIsCachedAndBilledOnce() async throws {
        let (root, audio) = try await fixture(8)
        let store = try SQLiteStore(path: ":memory:")
        let project = BilineProject(title: "clip")
        let keys = InMemoryAPIKeyStore(initial: [.openAI: "fixture"])
        let mock = MockHTTPTransport { call, _ in
            let body = call == 1 ? #"{"segments":[{"start":4,"end":7,"text":"main text"}]}"#
                : #"{"segments":[{"start":0.1,"end":2,"text":"おはよう"}]}"#
            return HTTPResponseData(statusCode: 200, body: Data(body.utf8))
        }
        var settings = AppSettings()
        settings.whisperCLIPath = "__disabled__"
        settings.autoRescueIntroGap = true
        for i in 0..<2 {
            let result = try await TranscriptionService.transcribe(
                videoURL: audio, engine: .openAIWhisper, settings: settings, preset: .warmAmberDefault,
                workingDir: root, store: store, keyStore: keys, transport: mock, usageProject: project,
                reviewIntro: { offer in .approve(offer.id) }
            )
            XCTAssertEqual(result.cues.map(\.sourceText), ["おはよう","main text"])
            XCTAssertEqual(result.rescuedIntroCueCount, 1)
            XCTAssertEqual(result.cacheHitChunks, i == 0 ? 0 : 2)
            XCTAssertEqual(result.apiCalledChunks, i == 0 ? 2 : 0)
            if i == 1 { XCTAssertEqual(result.actualCostUSD, 0) }
        }
        XCTAssertEqual(mock.callCount, 2)
        XCTAssertEqual(store.loadUsageRecords().count, 2)
    }

    func testLocalWhisperDoesNotSendAudioByDefaultEvenWhenCloudKeysExist() async throws {
        let (root, audio) = try await fixture(8)
        let script = root.appendingPathComponent("mock-whisper")
        let model = root.appendingPathComponent("dummy.bin")
        try Data().write(to: model)
        let cli = """
        #!/bin/sh
        while [ "$#" -gt 1 ]; do
            if [ "$1" = "-of" ]; then
                echo '{"transcription":[{"tokens":[{"text":"Intro","offsets":{"from":4000,"to":4700}}]}]}' > "$2.json"
                exit 0
            fi
            shift
        done
        exit 2
        """
        try cli.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        var settings = AppSettings()
        settings.autoRescueIntroGap = true
        settings.whisperCLIPath = script.path
        settings.whisperModelPath = model.path
        let mock = MockHTTPTransport { _, _ in
            XCTFail("An offline local run cannot fall back to either cloud")
            throw URLError(.notConnectedToInternet)
        }
        let result = try await TranscriptionService.transcribe(
            videoURL: audio, engine: .localWhisper, settings: settings, preset: .warmAmberDefault,
            workingDir: root, keyStore: InMemoryAPIKeyStore(initial: [.gemini:"dummy", .openAI:"dummy"]), transport: mock
        )
        XCTAssertEqual(result.cues.first?.startMs, 4_000)
        XCTAssertEqual(result.apiCalledChunks, 0)
        XCTAssertEqual(mock.callCount, 0)
    }

    func testGeminiCachesSilenceAndChangesPromptKey() async throws {
        let (root, audio) = try await fixture(4)
        let store = try SQLiteStore(path: ":memory:")
        let mock = MockHTTPTransport { _,_ in
            let response = #"{"candidates":[{"content":{"parts":[{"text":"{\"segments\":[]}"}]}}],"usageMetadata":{"promptTokenCount":350,"candidatesTokenCount":50}}"#
            return HTTPResponseData(statusCode: 200, body: Data(response.utf8))
        }
        for (title,note) in [("A","hint"),("A","hint"),("B","hint"),("B","new hint")] {
            _ = try await TranscriptionService.transcribe(videoURL: audio, engine: .geminiAPI, videoTitle: title,
                glossary: [GlossaryEntry(sourceTerm:"Fixture", targetTerm:"样片", notes:note)],
                settings: AppSettings(), preset: .warmAmberDefault, workingDir: root, store: store,
                keyStore: InMemoryAPIKeyStore(initial:[.gemini:"test"]), transport: mock)
        }
        XCTAssertEqual(mock.callCount, 3)
    }
}

private final class ReviewedOffers: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [IntroOffer] = []
    var all: [IntroOffer] { lock.lock(); defer { lock.unlock() }; return values }
    func add(_ value: IntroOffer) { lock.lock(); values.append(value); lock.unlock() }
}

extension OfflineAlignmentTests {
    func testOpeningSkipWrongGrantAndNoReviewerAllPreventSecondaryUpload() async throws {
        let (dir,audio) = try await fixture(9)
        var settings = AppSettings()
        settings.autoRescueIntroGap = true
        settings.whisperCLIPath = "__disabled__"
        let keys = InMemoryAPIKeyStore(initial:[.openAI:"fixture",.gemini:"fixture"])
        for variant in 0..<3 {
            let transport = MockHTTPTransport { index,_ in
                XCTAssertEqual(index,1)
                return HTTPResponseData(statusCode:200,body:Data(#"{"segments":[{"start":4,"end":8,"text":"original"}]}"#.utf8))
            }
            let callback: IntroReviewer = { offer in
                XCTAssertEqual(offer.provider,.gemini)
                XCTAssertEqual(offer.endMs,4_000)
                return variant == 1 ? .skip : .approve(UUID())
            }
            let run = try await TranscriptionService.transcribe(
                videoURL:audio,engine:.openAIWhisper,settings:settings,preset:.warmAmberDefault,workingDir:dir,
                keyStore:keys,transport:transport,reviewIntro: variant == 0 ? nil : callback
            )
            XCTAssertEqual(run.cues.map(\.sourceText),["original"])
            XCTAssertEqual(transport.callCount,1)
        }
    }

    func testPreviewBytesAreSubmittedUnchangedAndProviderChangeNeedsNewDecision() async throws {
        let (dir,audio) = try await fixture(9)
        var settings = AppSettings()
        settings.autoRescueIntroGap = true
        settings.whisperCLIPath = "__disabled__"
        let log = ReviewedOffers()
        let keys = InMemoryAPIKeyStore(initial:[.openAI:"fixture",.gemini:"fixture"])
        let transport = MockHTTPTransport { index,req in
            if index == 1 {
                XCTAssertTrue(log.all.isEmpty)
                return HTTPResponseData(statusCode:200,body:Data(#"{"segments":[{"start":4,"end":8,"text":"main"}]}"#.utf8))
            }
            XCTAssertEqual(index,2)
            let reviewed = try XCTUnwrap(log.all.first)
            XCTAssertEqual(reviewed.provider,.gemini)
            XCTAssertGreaterThan(reviewed.estimateUSD,0)
            let payload = try XCTUnwrap(req.httpBody)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with:payload) as? [String:Any])
            let c = try XCTUnwrap((json["contents"] as? [[String:Any]])?.first)
            let parts = try XCTUnwrap(c["parts"] as? [[String:Any]])
            let raw = try XCTUnwrap(parts.compactMap { ($0["inlineData"] as? [String:Any])?["data"] as? String }.first)
            XCTAssertTrue(Data(base64Encoded:raw) == reviewed.audio)
            return HTTPResponseData(statusCode:200,body:Data(#"{"candidates":[{"content":{"parts":[{"text":"{\"segments\":[]}"}]}}]}"#.utf8))
        }
        let run = try await TranscriptionService.transcribe(
            videoURL:audio,engine:.openAIWhisper,settings:settings,preset:.warmAmberDefault,workingDir:dir,
            keyStore:keys,transport:transport, reviewIntro:{ offer in
                log.add(offer)
                return offer.provider == .gemini ? .approve(offer.id) : .skip
            })
        XCTAssertEqual(log.all.map(\.provider),[.gemini,.openAI])
        XCTAssertEqual(Set(log.all.map(\.id)).count,2)
        XCTAssertEqual(run.rescuedIntroCueCount,0)
        XCTAssertEqual(transport.callCount,2)
    }

    func testManualIntroCannotSendBeforeConfirmation() async throws {
        let (dir,audio) = try await fixture(5)
        for engine in [TranscriptionEngine.openAIWhisper,.geminiAPI] {
            let transport = MockHTTPTransport { _,_ in XCTFail("must not send"); throw CancellationError() }
            do {
                _ = try await TranscriptionService.transcribe(
                    videoURL:audio,engine:engine,timeRangeMs:(0,3_000),settings:AppSettings(),
                    preset:.warmAmberDefault,workingDir:dir,keyStore:InMemoryAPIKeyStore(),transport:transport,
                    reviewIntro:{ offer in
                        XCTAssertFalse(offer.audio.isEmpty)
                        XCTAssertEqual(offer.startMs,0)
                        XCTAssertEqual(offer.endMs,3_000)
                        return .skip
                    })
                XCTFail("Unconfirmed manual opening")
            } catch IntroReviewError.skipped {}
            XCTAssertEqual(transport.callCount,0)
        }
    }
}
