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

    func testNeedlemanWunschGlobalAlignmentEliminatesStopwordJumpsAndSquashing() {
        // Real-world regression: contractions ("I" vs "I'll"), misheard proper nouns ("Pixel" vs "Kiksold", "ChatGPT" vs "Chaji PT"),
        // number compounds ("four-minute" vs "4" + "minute"), and repeated stopwords ("I", "my", "and", "this")
        // previously caused greedy lookahead=28 to jump 17 words forward and crush 3 sentences into 0.20s!
        let anchors: [WordTiming] = [
            WordTiming(word: "All", startMs: 1_000, endMs: 1_220),
            WordTiming(word: "right", startMs: 1_220, endMs: 1_550),
            WordTiming(word: "Chaji", startMs: 1_600, endMs: 1_950),
            WordTiming(word: "PT", startMs: 1_950, endMs: 2_300),
            WordTiming(word: "so", startMs: 2_500, endMs: 2_750),
            WordTiming(word: "I'll", startMs: 2_760, endMs: 3_050),
            WordTiming(word: "just", startMs: 3_060, endMs: 3_400),
            WordTiming(word: "click", startMs: 3_420, endMs: 3_800),
            WordTiming(word: "add", startMs: 3_820, endMs: 4_200),
            WordTiming(word: "sign", startMs: 4_250, endMs: 4_600),
            WordTiming(word: "into", startMs: 4_620, endMs: 4_950),
            WordTiming(word: "my", startMs: 4_960, endMs: 5_200),
            WordTiming(word: "Kiksold", startMs: 5_220, endMs: 5_800),
            WordTiming(word: "account", startMs: 5_820, endMs: 6_450),
            WordTiming(word: "And", startMs: 7_000, endMs: 7_250),
            WordTiming(word: "from", startMs: 7_260, endMs: 7_550),
            WordTiming(word: "here", startMs: 7_560, endMs: 7_950),
            WordTiming(word: "I", startMs: 8_000, endMs: 8_200),
            WordTiming(word: "can", startMs: 8_220, endMs: 8_500),
            WordTiming(word: "create", startMs: 8_520, endMs: 9_000),
            WordTiming(word: "my", startMs: 9_020, endMs: 9_250),
            WordTiming(word: "characters", startMs: 9_260, endMs: 10_100),
            WordTiming(word: "write", startMs: 10_200, endMs: 10_600),
            WordTiming(word: "my", startMs: 10_620, endMs: 10_850),
            WordTiming(word: "prompts", startMs: 10_860, endMs: 11_550),
            WordTiming(word: "And", startMs: 12_000, endMs: 12_300),
            WordTiming(word: "here's", startMs: 12_320, endMs: 12_750),
            WordTiming(word: "my", startMs: 12_760, endMs: 13_000),
            WordTiming(word: "idea", startMs: 13_020, endMs: 13_650),
            WordTiming(word: "I", startMs: 14_000, endMs: 14_200),
            WordTiming(word: "want", startMs: 14_220, endMs: 14_600),
            WordTiming(word: "a", startMs: 14_620, endMs: 14_800),
            WordTiming(word: "4", startMs: 14_820, endMs: 15_150),
            WordTiming(word: "minute", startMs: 15_160, endMs: 15_700),
            WordTiming(word: "anime", startMs: 15_720, endMs: 16_350),
        ]

        let transcript = "Alright, ChatGPT, so I just click Add, sign into my Pixel account. And from here, I can create my characters, write my prompts. And here's my idea. I want a four-minute anime."
        let aligned = ForcedAligner.alignTokensToAnchors(
            transcriptText: transcript,
            anchorWords: anchors,
            chunkDurationMs: 18_000
        )
        let cues = SegmentationAndQC.segmentWordsIntoCues(words: aligned, maxSourceChars: 46)
        XCTAssertGreaterThanOrEqual(cues.count, 4)
        // Zero squashed 0.20s cues! Every multi-word sentence must keep natural duration >= 800ms
        for cue in cues where cue.sourceText.count >= 12 {
            XCTAssertGreaterThanOrEqual(cue.durationMs, 800, "Sentence must never squash into 0.20s: \(cue.sourceText) (\(cue.durationMs)ms)")
        }
        // Verify compound & fuzzy matches locked onto true anchor milliseconds
        let byWord = Dictionary(grouping: aligned, by: \.word)
        XCTAssertEqual(byWord["ChatGPT,"]?.first?.startMs, 1_600)
        XCTAssertEqual(byWord["ChatGPT,"]?.first?.endMs, 2_300)
        XCTAssertEqual(byWord["click"]?.first?.startMs, 3_420, "Contraction 'I' vs 'I\\'ll' must not skip ahead to 'I can create'")
        XCTAssertEqual(byWord["create"]?.first?.startMs, 8_520)
        XCTAssertEqual(byWord["four-minute"]?.first?.startMs, 14_820)
        XCTAssertEqual(byWord["four-minute"]?.first?.endMs, 15_700)
    }

    func testWhisperSplitUTF8JapaneseRecoveryAndDTWHeaderAndStretchedFirstToken() throws {
        // 1. Construct raw whisper.cpp JSON bytes where 3-byte Japanese kanji '姉' (\xE5\xA7\x89) is split across 2 BPE tokens,
        //    plus a post-[_BEG_] English token stretched across 40 -> 16560 ms of skipped cold-open audio.
        var rawJSON = Data()
        rawJSON.append(Data(#"{"transcription":[{"offsets":{"from":2000,"to":6000},"text":"「お姉ちゃん…」","tokens":[{"text":"[_BEG_]","offsets":{"from":0,"to":0}},{"text":"「","offsets":{"from":2030,"to":2570}},{"text":"お","offsets":{"from":2570,"to":3140}},{"text":""#.utf8))
        rawJSON.append(contentsOf: [0xE5, 0xA7]) // first 2 bytes of '姉' (invalid standalone UTF-8!)
        rawJSON.append(Data(#"","offsets":{"from":3140,"to":3520}},{"text":""#.utf8))
        rawJSON.append(contentsOf: [0x89])       // 3rd byte of '姉' (invalid standalone UTF-8!)
        rawJSON.append(Data(#"","offsets":{"from":3520,"to":3710}},{"text":"ちゃん","offsets":{"from":3710,"to":5410}},{"text":"」","offsets":{"from":5410,"to":6000}}]},{"offsets":{"from":0,"to":17000},"text":" What you","tokens":[{"text":"[_BEG_]","offsets":{"from":0,"to":0}},{"text":" What","offsets":{"from":40,"to":16560}},{"text":" you","offsets":{"from":16560,"to":16720}}]}]}"#.utf8))

        let words = TranscriptionService.parseWhisperFullJSONWords(rawJSON)
        XCTAssertFalse(words.isEmpty, "Split multi-byte UTF-8 BPE tokens must not cause JSON parser to drop Japanese output")
        let combinedText = words.map(\.word).joined(separator: " ")
        XCTAssertTrue(combinedText.contains("姉"), "Must recover intact kanji 姉 without U+FFFD corruption: \(combinedText)")
        XCTAssertFalse(combinedText.contains("\u{FFFD}"))

        // Verify stretched 'What' (40 -> 16560 ms) was clamped right before 'you' (16560 ms) instead of absorbing 16.5s of cold open!
        let whatWord = try XCTUnwrap(words.first(where: { $0.word == "What" }))
        XCTAssertGreaterThanOrEqual(whatWord.startMs, 15_800)
        XCTAssertEqual(whatWord.endMs, 16_560)

        // 2. Verify 48-byte ggml header detection for generic 'large.bin' -> 'large.v3'
        let tmpModel = FileManager.default.temporaryDirectory.appendingPathComponent("large_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tmpModel) }
        let headerInts: [Int32] = [0x67676d6c, 51866, 1500, 1280, 20, 32, 448, 1280, 20, 32, 128, 1]
        var headerData = Data()
        for v in headerInts {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { headerData.append(contentsOf: $0) }
        }
        try headerData.write(to: tmpModel)
        XCTAssertEqual(TranscriptionService.detectWhisperDTWPreset(modelURL: tmpModel), "large.v3")
    }

    func testGemini429QuotaSurfacesWarningAndOffersOpenAIFallback() async throws {
        let (dir, audio) = try await fixture(9)
        var settings = AppSettings()
        settings.openAIASRModel = "gpt-transcribe"
        settings.autoRescueIntroGap = true
        settings.whisperCLIPath = "__disabled__"
        let keys = InMemoryAPIKeyStore(initial: [.openAI: "fixture-oa", .gemini: "fixture-gem"])

        // Scenario A: User approves Gemini -> Gemini returns HTTP 429 RESOURCE_EXHAUSTED -> user skips OpenAI fallback
        // Must surface explicit Gemini quota warning (NEVER fail silently!)
        let transportSkipFallback = MockHTTPTransport { callIdx, req in
            let url = req.url?.absoluteString ?? ""
            if callIdx == 1 {
                return HTTPResponseData(statusCode: 200, body: Data(#"{"segments":[{"start":4.2,"end":8.4,"text":"Main English narration"}]}"#.utf8))
            }
            XCTAssertTrue(url.contains("generativelanguage.googleapis.com"))
            let quotaErr = #"{"error":{"code":429,"message":"Resource has been exhausted (e.g. check quota).","status":"RESOURCE_EXHAUSTED"}}"#
            return HTTPResponseData(statusCode: 429, body: Data(quotaErr.utf8))
        }
        let resSkipped = try await TranscriptionService.transcribe(
            videoURL: audio, engine: .openAIWhisper, settings: settings, preset: .warmAmberDefault,
            workingDir: dir.appendingPathComponent("s1"), keyStore: keys, transport: transportSkipFallback,
            reviewIntro: { offer in
                return offer.provider == .gemini ? .approve(offer.id) : .skip
            }
        )
        let warn1 = try XCTUnwrap(resSkipped.warningMessage, "Gemini 429 quota error must never fail silently")
        XCTAssertTrue(warn1.contains("额度") || warn1.contains("429"), "Unexpected warning: \(warn1)")

        // Scenario B: User approves Gemini -> Gemini 429 RESOURCE_EXHAUSTED -> user approves OpenAI enhanced fallback -> rescues Japanese intro!
        let seenProviders = ReviewedOffers()
        let transportApproveFallback = MockHTTPTransport { callIdx, req in
            let url = req.url?.absoluteString ?? ""
            if callIdx == 1 {
                return HTTPResponseData(statusCode: 200, body: Data(#"{"segments":[{"start":4.2,"end":8.4,"text":"Main English narration"}]}"#.utf8))
            }
            if url.contains("generativelanguage.googleapis.com") {
                let quotaErr = #"{"error":{"code":429,"message":"Quota exceeded for quota metric","status":"RESOURCE_EXHAUSTED"}}"#
                return HTTPResponseData(statusCode: 429, body: Data(quotaErr.utf8))
            }
            return HTTPResponseData(statusCode: 200, body: Data(#"{"segments":[{"start":0.2,"end":2.8,"text":"わしらはいい人なんだ"}]}"#.utf8))
        }
        let resRescued = try await TranscriptionService.transcribe(
            videoURL: audio, engine: .openAIWhisper, settings: settings, preset: .warmAmberDefault,
            workingDir: dir.appendingPathComponent("s2"), keyStore: keys, transport: transportApproveFallback,
            reviewIntro: { offer in
                seenProviders.add(offer)
                return .approve(offer.id)
            }
        )
        XCTAssertEqual(seenProviders.all.map(\.provider), [.gemini, .openAI])
        XCTAssertEqual(resRescued.rescuedIntroCueCount, 1)
        XCTAssertEqual(resRescued.cues.first?.sourceText, "わしらはいい人なんだ")
        XCTAssertNotNil(resRescued.warningMessage)
    }

    func testStretchedSegmentRightCompressionAndMixedCharacterJapaneseAlignment() throws {
        // 1. Smeared `-sow` segment (10.0s -> 29.2s for 8 words) + stranded-lead segment ('Did' 30.0->42.7s, 'you' 42.7->56.8s)
        let whisperJSON = """
        {
          "transcription": [
            {
              "offsets": { "from": 10000, "to": 29200 },
              "text": " Alright, the opening works so much better here.",
              "tokens": [
                { "text": " Alright", "offsets": { "from": 10300, "to": 13300 } },
                { "text": ",", "offsets": { "from": 13300, "to": 14100 } },
                { "text": " the", "offsets": { "from": 14100, "to": 15600 } },
                { "text": " opening", "offsets": { "from": 15800, "to": 18900 } },
                { "text": " works", "offsets": { "from": 18900, "to": 21300 } },
                { "text": " so", "offsets": { "from": 21300, "to": 22300 } },
                { "text": " much", "offsets": { "from": 22300, "to": 24200 } },
                { "text": " better", "offsets": { "from": 24200, "to": 27100 } },
                { "text": " here.", "offsets": { "from": 27100, "to": 29200 } }
              ]
            },
            {
              "offsets": { "from": 30000, "to": 57920 },
              "text": " Did you hear what she said?",
              "tokens": [
                { "text": " Did", "offsets": { "from": 30000, "to": 42710 } },
                { "text": " you", "offsets": { "from": 42720, "to": 56800 } },
                { "text": " hear", "offsets": { "from": 56810, "to": 56980 } },
                { "text": " what", "offsets": { "from": 56980, "to": 57120 } },
                { "text": " she", "offsets": { "from": 57130, "to": 57320 } },
                { "text": " said?", "offsets": { "from": 57330, "to": 57920 } }
              ]
            }
          ]
        }
        """
        let anchors = TranscriptionService.parseWhisperFullJSONWords(Data(whisperJSON.utf8))
        let aligned = ForcedAligner.alignTokensToAnchors(
            transcriptText: "All right, the opening works so much better here. Did you hear what she said?",
            anchorWords: anchors,
            chunkDurationMs: 60_000
        )
        let cues = SegmentationAndQC.segmentWordsIntoCues(words: aligned, maxSourceChars: 52)
        // Must NOT shatter into 7 single-word floating cues or strand "Did" 14 seconds early!
        XCTAssertEqual(cues.count, 2, "Expected 2 intact sentences, got: \(cues.map { "\($0.startMs)->\($0.endMs): \($0.sourceText)" })")
        XCTAssertGreaterThanOrEqual(cues[0].startMs, 25_000, "Smeared sentence must right-anchor near 26-29.2s")
        XCTAssertGreaterThanOrEqual(cues[1].startMs, 55_800, "'Did you' must pack right before 'hear what she said?' instead of stranding at 42s")

        // 2. Per-character Japanese alignment keeps 'わしらはいい人なんだ。' and 'お姉ちゃん。' intact without 'お姉ちゃ' / 'ん。' mid-word tearing!
        let jaWhisperJSON = """
        {
          "transcription": [
            {
              "offsets": { "from": 30, "to": 1740 },
              "text": "わしらはいい人なんだ",
              "tokens": [
                { "text": "わ", "offsets": { "from": 30, "to": 170 } },
                { "text": "し", "offsets": { "from": 170, "to": 340 } },
                { "text": "ら", "offsets": { "from": 340, "to": 510 } },
                { "text": "はい", "offsets": { "from": 510, "to": 850 } },
                { "text": "い", "offsets": { "from": 850, "to": 1020 } },
                { "text": "人", "offsets": { "from": 1020, "to": 1190 } },
                { "text": "なんだ", "offsets": { "from": 1190, "to": 1740 } }
              ]
            },
            {
              "offsets": { "from": 1810, "to": 5410 },
              "text": "お姉ちゃん",
              "tokens": [
                { "text": "お", "offsets": { "from": 1810, "to": 2620 } },
                { "text": "姉", "offsets": { "from": 2620, "to": 3710 } },
                { "text": "ちゃん", "offsets": { "from": 3710, "to": 5410 } }
              ]
            }
          ]
        }
        """
        let jaAnchors = TranscriptionService.parseWhisperFullJSONWords(Data(jaWhisperJSON.utf8))
        let jaAligned = ForcedAligner.alignTokensToAnchors(
            transcriptText: "わしらはいい人なんだ。お姉ちゃん。",
            anchorWords: jaAnchors,
            chunkDurationMs: 16_080
        )
        let jaCues = SegmentationAndQC.segmentWordsIntoCues(words: jaAligned, maxSourceChars: 46)
        XCTAssertEqual(jaCues.map(\.sourceText), ["わしらはいい人なんだ。", "お姉ちゃん。"])
        XCTAssertLessThanOrEqual(jaCues[0].startMs, 200)
        XCTAssertLessThanOrEqual(jaCues[0].endMs, 2_000)
        XCTAssertGreaterThanOrEqual(jaCues[1].startMs, 1_800)
        XCTAssertLessThanOrEqual(jaCues[1].endMs, 5_600)

        // 3. Workspace root path Codable persistence
        var s = AppSettings()
        s.workspaceRootPath = "/tmp/CustomBilineWork"
        let encoded = try JSONEncoder().encode(s)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: encoded)
        XCTAssertEqual(decoded.workspaceRootPath, "/tmp/CustomBilineWork")

        // 4. Consecutive BGM hallucination deduplication ('お姉ちゃん' echoed 3x + 6x BGM loop + 'Teksting av Nicolai Winther')
        //    + Left-anchored mid-sentence continuation ("...and kept everything" -> "consistent across 40 seconds.")
        let hallucinatedJSON = """
        {
          "transcription": [
            { "offsets": { "from": 30, "to": 1740 }, "text": "わしらはいい人なんだ",
              "tokens": [{ "text": "わしらはいい人なんだ", "offsets": { "from": 30, "to": 1740 } }] },
            { "offsets": { "from": 1810, "to": 5410 }, "text": "お姉ちゃん",
              "tokens": [{ "text": "お姉ちゃん", "offsets": { "from": 1810, "to": 5410 } }] },
            { "offsets": { "from": 6180, "to": 14000 }, "text": "お姉ちゃん",
              "tokens": [{ "text": "お姉ちゃん", "offsets": { "from": 12990, "to": 14000 } }] },
            { "offsets": { "from": 14000, "to": 16080 }, "text": "お姉ちゃん",
              "tokens": [{ "text": "お姉ちゃん", "offsets": { "from": 14440, "to": 16040 } }] },
            { "offsets": { "from": 17000, "to": 18000 }, "text": " Teksting av Nicolai Winther",
              "tokens": [{ "text": " Teksting av Nicolai Winther", "offsets": { "from": 17000, "to": 18000 } }] }
          ]
        }
        """
        let dedupAnchors = TranscriptionService.parseWhisperFullJSONWords(Data(hallucinatedJSON.utf8))
        let dedupAligned = ForcedAligner.alignTokensToAnchors(
            transcriptText: "わしらはいい人なんだ。お姉ちゃん。",
            anchorWords: dedupAnchors,
            chunkDurationMs: 16_080
        )
        let dedupCues = SegmentationAndQC.segmentWordsIntoCues(words: dedupAligned, maxSourceChars: 46)
        XCTAssertEqual(dedupCues.map(\.sourceText), ["わしらはいい人なんだ。", "お姉ちゃん。"], "Must not split お at 13s and 姉ちゃん at 14.4s")
        XCTAssertLessThanOrEqual(dedupCues[1].endMs, 6_000)

        let midSentenceJSON = """
        {
          "transcription": [
            { "offsets": { "from": 1000, "to": 4000 }, "text": " and kept everything",
              "tokens": [
                { "text": " and", "offsets": { "from": 1000, "to": 1400 } },
                { "text": " kept", "offsets": { "from": 1400, "to": 2000 } },
                { "text": " everything", "offsets": { "from": 2000, "to": 4000 } }
              ] },
            { "offsets": { "from": 4010, "to": 21000 }, "text": " consistent across 40 seconds.",
              "tokens": [
                { "text": " consistent", "offsets": { "from": 4010, "to": 8000 } },
                { "text": " across", "offsets": { "from": 8000, "to": 12000 } },
                { "text": " 40", "offsets": { "from": 12000, "to": 16000 } },
                { "text": " seconds.", "offsets": { "from": 16000, "to": 21000 } }
              ] }
          ]
        }
        """
        let midAnchors = TranscriptionService.parseWhisperFullJSONWords(Data(midSentenceJSON.utf8))
        let consistentWord = try XCTUnwrap(midAnchors.first(where: { $0.word == "consistent" }))
        XCTAssertLessThanOrEqual(consistentWord.startMs, 4_500, "Mid-sentence continuation must left-anchor right after 'everything' (4.0s)")
    }
}
