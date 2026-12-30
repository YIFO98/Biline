import XCTest
import Foundation
import AVFoundation
@testable import BilineCore

final class MockHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _callCount = 0
    private let handler: (Int, URLRequest) throws -> HTTPResponseData

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _callCount
    }

    init(handler: @escaping (Int, URLRequest) throws -> HTTPResponseData) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        let index: Int = {
            lock.lock()
            defer { lock.unlock() }
            _callCount += 1
            return _callCount
        }()
        return try handler(index, request)
    }
}

final class BilineCoreTests: XCTestCase {

    // MARK: 1. SRT / VTT (YouTube Rolling CC) / ASS Codec & Default Warm-Amber Styling

    func testSubtitleParsingAndDefaultWarmAmberASSExport() throws {
        let vtt = """
        WEBVTT

        00:00:00.500 --> 00:00:02.000
        <c>We lock character</c>

        00:00:02.000 --> 00:00:04.000
        We lock character
        blocking in Seedance.
        """
        let parsedVTT = SubtitleCodec.parseVTT(vtt)
        XCTAssertEqual(parsedVTT.cues.count, 2)
        XCTAssertFalse(parsedVTT.detectedBilingual)
        XCTAssertTrue(parsedVTT.cues[1].sourceText.contains("blocking in Seedance."))

        let bilingualSRT = """
        1
        00:00:01,000 --> 00:00:04,200
        我们先用 Seedance 锁定走位。
        We lock character blocking in Seedance.
        """
        let parsedSRT = SubtitleCodec.parseSRT(bilingualSRT)
        XCTAssertEqual(parsedSRT.cues.count, 1)
        XCTAssertTrue(parsedSRT.detectedBilingual)
        XCTAssertEqual(parsedSRT.cues[0].targetText, "我们先用 Seedance 锁定走位。")
        XCTAssertEqual(parsedSRT.cues[0].sourceText, "We lock character blocking in Seedance.")

        // Verify ASS export guarantees: Warm yellow Chinese top (&H005EC9F6), White original bottom (&H00ECF2F4), BorderStyle=1 (no black box)
        let ass = SubtitleCodec.exportASS(
            cues: parsedSRT.cues,
            preset: .warmAmberDefault,
            videoWidth: 1920,
            videoHeight: 1080,
            mode: .bilingual,
            title: "Test"
        )
        XCTAssertTrue(ass.contains("Style: Chinese,"))
        XCTAssertTrue(ass.contains("Style: Original,"))
        XCTAssertTrue(ass.contains("&H005EC9F6")) // #F6C95E -> BGR 5EC9F6
        XCTAssertTrue(ass.contains("&H00ECF2F4")) // #F4F2EC -> BGR ECF2F4
        XCTAssertTrue(ass.contains(",1,1.8,2.5,2,")) // BorderStyle = 1 (no black opaque box)
        XCTAssertTrue(ass.contains("Dialogue: 1,0:00:01.00,0:00:04.20,Chinese"))
        XCTAssertTrue(ass.contains("Dialogue: 0,0:00:01.00,0:00:04.20,Original"))

        // Round-trip ASS parse
        let roundTrip = SubtitleCodec.parseASS(ass)
        XCTAssertEqual(roundTrip.cues.count, 1)
        XCTAssertTrue(roundTrip.detectedBilingual)
        XCTAssertEqual(roundTrip.cues[0].targetText, "我们先用 Seedance 锁定走位。")
    }

    // MARK: 2. Smart Skip Planner (Avoid Unnecessary ASR & Translation)

    func testSmartSkipPlannerScenarios() {
        // Case A: Bilingual external ASS skips transcribe, align, AND translate ($0)
        let bilingualProbe = MediaProbeResult(
            sourceKind: "local",
            title: "Demo",
            videoPath: "/tmp/demo.mp4",
            externalSubtitlePath: "/tmp/demo.ass",
            detectedSubtitleIsBilingual: true
        )
        let planA = SmartSkipPlanner.makePlan(for: bilingualProbe)
        XCTAssertTrue(planA[.transcribe].isSkipped)
        XCTAssertTrue(planA[.alignSegment].isSkipped)
        XCTAssertTrue(planA[.translate].isSkipped)
        XCTAssertFalse(planA[.exportBurn].isSkipped)

        // Case B: YouTube with manual subtitles skips ASR, keeps align + translate
        let ytProbe = MediaProbeResult(
            sourceKind: "youtube",
            title: "YT Clip",
            sourceURL: "https://youtube.com/watch?v=test",
            youtubeManualSubs: ["en", "zh-Hans"]
        )
        let planB = SmartSkipPlanner.makePlan(for: ytProbe)
        XCTAssertTrue(planB[.transcribe].isSkipped)
        XCTAssertFalse(planB[.translate].isSkipped)

        // Case C: Raw local video without subtitles runs full pipeline
        let rawProbe = MediaProbeResult(sourceKind: "local", title: "Raw", videoPath: "/tmp/raw.mp4")
        let planC = SmartSkipPlanner.makePlan(for: rawProbe)
        XCTAssertFalse(planC[.transcribe].isSkipped)
        XCTAssertFalse(planC[.translate].isSkipped)
    }

    // MARK: 3. Segmentation, Overlap Fixing, VAD Snapping & Glossary Impact

    func testSegmentationQCAndGlossaryImpact() {
        let cues = [
            SubtitleCue(
                index: 1, startMs: 1000, endMs: 5200,
                sourceText: "Bring the footage into DaVinci Resolve and push the shadow contrast.",
                targetText: "把整段拍摄素材导进达芬奇调色台里再把暗部反差稳稳压实到电影质感级别。"
            ),
            SubtitleCue(
                index: 2, startMs: 5000, endMs: 7200, // overlaps cue 1 by 200ms
                sourceText: "Lock Seedance keyframes cleanly.",
                targetText: "稳稳锁定 Seedance 关键帧。"
            ),
        ]

        let qc = SegmentationAndQC.evaluateQC(cues: cues, preset: .warmAmberDefault)
        XCTAssertEqual(qc.summary.zhTooLongCount, 1)
        XCTAssertEqual(qc.summary.overlapCount, 1)

        let fixed = SegmentationAndQC.fixOverlaps(qc.cues, minGapMs: 40)
        XCTAssertLessThanOrEqual(fixed[0].endMs, fixed[1].startMs - 40)

        let split = SegmentationAndQC.splitAllOverlongCues(fixed, preset: .warmAmberDefault)
        XCTAssertGreaterThan(split.count, fixed.count)

        let affected = SegmentationAndQC.findCuesAffectedByGlossary(cues: cues, term: "DaVinci Resolve", caseSensitive: false)
        XCTAssertEqual(affected, [cues[0].id])
    }

    // MARK: 4. Log Redaction & Pacific Time

    func testLogRedactionNeverLeaksSecrets() {
        let syntheticOpenAI = "sk-proj-" + String(repeating: "x", count: 24)
        let syntheticGoogle = "AIzaSyD" + String(repeating: "y", count: 24)
        let dirty = "Failed auth header Bearer \(syntheticOpenAI) and \(syntheticGoogle)"
        XCTAssertFalse(LogRedactor.redact(syntheticOpenAI).contains(syntheticOpenAI))
        let clean = LogRedactor.redact(dirty)
        XCTAssertFalse(clean.contains("sk-proj"))
        XCTAssertFalse(clean.contains("AIzaSyD"))
        XCTAssertTrue(clean.contains("[REDACTED_SECRET]"))
    }

    // MARK: 5. Dual-Engine Translation, 429 Checkpoint Resume (Zero Double Billing) & Budget Breaker

    func testDualEngineTranslationCheckpointResumeZeroDoubleBilling() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let keys = InMemoryAPIKeyStore()
        try keys.saveKey("fixture-openai", for: .openAI)
        try keys.saveKey("fixture-gemini", for: .gemini)

        var cues: [SubtitleCue] = (1...6).map { i in
            SubtitleCue(index: i, startMs: i * 2000, endMs: i * 2000 + 1800, sourceText: "Line \(i) in Seedance studio.")
        }
        let project = BilineProject(title: "Checkpoint Test", activeProvider: .openAI, activeModelId: "gpt-5.4-mini", videoSummary: "Demo")
        try store.saveProject(project)
        try store.saveCues(cues, for: project.id)

        var settings = AppSettings()
        settings.chunkSizeCues = 2 // 6 cues -> 3 chunks (0, 1, 2)
        settings.monthlyBudgetLimitUSD = 5.0

        // Mock OpenAI: Chunk 1 succeeds, Chunk 2 returns HTTP 429, subsequent resume calls succeed!
        let openAIMock = MockHTTPTransport { callNumber, req in
            XCTAssertTrue(req.url?.absoluteString.contains("chat/completions") == true)
            if callNumber == 2 {
                return HTTPResponseData(statusCode: 429, body: Data("rate limit".utf8))
            }
            let payload: [String: Any] = [
                "choices": [[
                    "message": [
                        "content": "{\"items\":[{\"id\":0,\"zh\":\"译文A\"},{\"id\":1,\"zh\":\"译文B\"}]}"
                    ]
                ]],
                "usage": [
                    "prompt_tokens": 220,
                    "completion_tokens": 60,
                    "prompt_tokens_details": ["cached_tokens": 40]
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return HTTPResponseData(statusCode: 200, body: data)
        }

        let pipeline = TranslationPipeline(store: store, keyStore: keys, transport: openAIMock)

        // First run fails at Chunk 2 (HTTP 429), but Chunk 1 MUST be persisted in SQLite cache!
        do {
            _ = try await pipeline.translateCues(
                project: project,
                cues: cues,
                glossary: GlossaryEntry.defaultStarterEntries,
                provider: .openAI,
                modelId: "gpt-5.4-mini",
                settings: settings
            )
            XCTFail("Expected HTTP 429 rateLimited error on chunk 2")
        } catch let err as TranslationError {
            if case .rateLimited(let chunkIdx, _, _) = err {
                XCTAssertEqual(chunkIdx, 1)
            } else {
                XCTFail("Unexpected TranslationError: \(err)")
            }
        }
        XCTAssertEqual(openAIMock.callCount, 2)

        // Verify Pre-Call CostEstimate BEFORE resume shows 1 cached chunk & 2 remaining chunks
        let resumeEstimate = pipeline.estimateCost(
            cues: cues,
            videoSummary: project.videoSummary,
            glossary: GlossaryEntry.defaultStarterEntries,
            provider: .openAI,
            modelId: "gpt-5.4-mini",
            targetLanguage: "zh-Hans",
            maxZhChars: 20,
            chunkSize: 2
        )
        XCTAssertEqual(resumeEstimate.totalChunks, 3)
        XCTAssertEqual(resumeEstimate.cachedChunks, 1)
        XCTAssertEqual(resumeEstimate.cuesToTranslate, 4)
        XCTAssertGreaterThan(resumeEstimate.savedByCacheUSD, 0)

        // Resume run: MUST hit cache for Chunk 1 and ONLY call API twice (Chunks 2 & 3) -> total callCount = 2 + 2 = 4!
        let (resumedCues, summary) = try await pipeline.translateCues(
            project: project,
            cues: cues,
            glossary: GlossaryEntry.defaultStarterEntries,
            provider: .openAI,
            modelId: "gpt-5.4-mini",
            settings: settings
        )
        XCTAssertEqual(summary.cacheHitChunks, 1)
        XCTAssertEqual(summary.apiCalledChunks, 2)
        XCTAssertEqual(openAIMock.callCount, 4)
        XCTAssertTrue(resumedCues.allSatisfy { !$0.targetText.isEmpty })
        cues = resumedCues

        // Test Gemini responseSchema path on single cue A/B compare
        let geminiMock = MockHTTPTransport { _, req in
            XCTAssertTrue(req.url?.absoluteString.contains("generativelanguage.googleapis.com") == true)
            XCTAssertEqual(req.value(forHTTPHeaderField: "x-goog-api-key"), "fixture-gemini")
            let payload: [String: Any] = [
                "candidates": [[
                    "content": [
                        "parts": [["text": "{\"items\":[{\"id\":0,\"zh\":\"Gemini 精译版\"}]}"]]
                    ]
                ]],
                "usageMetadata": [
                    "promptTokenCount": 180,
                    "candidatesTokenCount": 42
                ]
            ]
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: payload))
        }
        let geminiPipeline = TranslationPipeline(store: store, keyStore: keys, transport: geminiMock)
        let (abCues, abSummary) = try await geminiPipeline.translateCues(
            project: project,
            cues: cues,
            indicesToTranslate: [0],
            glossary: GlossaryEntry.defaultStarterEntries,
            provider: .gemini,
            modelId: "gemini-3.8-flash",
            settings: settings,
            storeAsAlternateOnly: true
        )
        XCTAssertEqual(abSummary.apiCalledChunks, 1)
        XCTAssertEqual(abCues[0].altTranslations["gemini:gemini-3.8-flash"], "Gemini 精译版")
        XCTAssertEqual(abCues[0].targetText, "译文A") // alternateOnly preserves primary text!

        // Test Monthly Budget Circuit Breaker
        var tightSettings = settings
        tightSettings.monthlyBudgetLimitUSD = 0.0001
        do {
            _ = try await geminiPipeline.translateCues(
                project: project,
                cues: cues,
                indicesToTranslate: [1],
                glossary: [],
                provider: .gemini,
                modelId: "gemini-3.8-flash",
                settings: tightSettings
            )
            XCTFail("Expected budgetExceeded error")
        } catch let err as TranslationError {
            if case .budgetExceeded = err {
                // Passed!
            } else {
                XCTFail("Expected budgetExceeded, got \(err)")
            }
        }
    }

    // MARK: 6. Real End-to-End Apple Silicon Media Pipeline (Probe + Waveform + VideoToolbox Hard-Sub Burn-in)

    func testRealNativeVideoToolboxHardSubBurnInEndToEnd() async throws {
        guard let ffmpeg = ShellRunner.locateBinary("ffmpeg") else {
            throw XCTSkip("ffmpeg not installed to synthesize temporary test mp4")
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("biline_e2e_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let srcMP4 = tmpDir.appendingPathComponent("input_test.mp4")
        let outMP4 = tmpDir.appendingPathComponent("burned_bilingual.mp4")

        // Synthesize a clean 2-second 1280x720 24fps dark studio MP4 with 440Hz audio track
        let gen = try await ShellRunner.run(
            executable: ffmpeg,
            arguments: [
                "-y",
                "-f", "lavfi", "-i", "color=c=0x1e222a:s=1280x720:r=24:d=2",
                "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=2",
                "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest",
                srcMP4.path
            ],
            timeoutSeconds: 30
        )
        XCTAssertEqual(gen.exitCode, 0, "Synthetic MP4 creation failed: \(gen.stderr)")

        // 1. Media Probe
        let probe = try await MediaProbeService.probeLocalVideo(videoURL: srcMP4)
        XCTAssertEqual(probe.width, 1280)
        XCTAssertEqual(probe.height, 720)
        XCTAssertGreaterThan(probe.durationSeconds, 1.8)

        // 2. Waveform + VAD Extraction
        let wf = try await WaveformExtractor.extract(from: srcMP4, bucketsPerSecond: 20.0)
        XCTAssertGreaterThan(wf.peaks.count, 30)
        XCTAssertFalse(wf.speechRegionsMs.isEmpty)

        // 3. Real CoreText + VideoToolbox Hard-Subtitle Burn-in (H.264 + audio passthrough)
        let cues = [
            SubtitleCue(
                index: 1,
                startMs: 100,
                endMs: 1900,
                sourceText: "Biline native CoreText + VideoToolbox burn-in.",
                targetText: "字轨原生硬件硬字幕烧录验证（暖黄无黑底）"
            )
        ]
        let burnResult = try await SubtitleBurner.burnHardSubtitlesNative(
            sourceVideoURL: srcMP4,
            outputVideoURL: outMP4,
            cues: cues,
            preset: .warmAmberDefault,
            mode: .bilingual,
            codec: .h264
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: outMP4.path))
        XCTAssertGreaterThanOrEqual(burnResult.frameCount, 40)

        // 4. Verify output MP4 actually has both video & audio tracks intact
        let outAsset = AVURLAsset(url: outMP4)
        let vTracks = try await outAsset.loadTracks(withMediaType: .video)
        let aTracks = try await outAsset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(vTracks.count, 1)
        XCTAssertEqual(aTracks.count, 1)
    }

    // MARK: 7. Whisper Subword Merging & Legacy Settings Compatibility

    func testWhisperSubwordMergingAndLegacySettingsDecode() throws {
        let json = """
        {
          "transcription": [
            {
              "tokens": [
                {"text": "[_BEG_]", "offsets": {"from": 0, "to": 0}, "p": 0.99},
                {"text": " AI", "offsets": {"from": 100, "to": 300}, "p": 0.98},
                {"text": " sim", "offsets": {"from": 320, "to": 480}, "p": 0.95},
                {"text": "plified", "offsets": {"from": 480, "to": 820}, "p": 0.96},
                {"text": ".", "offsets": {"from": 820, "to": 860}, "p": 0.99}
              ]
            }
          ]
        }
        """
        let words = TranscriptionService.parseWhisperFullJSONWords(Data(json.utf8))
        XCTAssertEqual(words.count, 2)
        XCTAssertEqual(words[0].word, "AI")
        XCTAssertEqual(words[1].word, "simplified.")
        XCTAssertEqual(words[1].startMs, 320)
        XCTAssertEqual(words[1].endMs, 860)

        // Legacy AppSettings JSON without new workspace/export fields decodes cleanly
        let legacyJSON = #"{"defaultProvider":"openai","defaultOpenAIModel":"gpt-5.4-mini","chunkSizeCues":25}"#
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.appearanceMode, .system)
        XCTAssertEqual(decoded.transcriptionEngine, .geminiAPI)
        XCTAssertEqual(decoded.defaultOpenAIModel, "gpt-5.4-mini")
        XCTAssertEqual(decoded.workspaceStorageMode, .systemDefault)
        XCTAssertEqual(decoded.defaultExportDirMode, "source")
        XCTAssertEqual(decoded.askExportLocationOnSave, false)

        // Round-trip encode/decode new workspace & export preferences
        var updated = decoded
        updated.workspaceStorageMode = .alongsideSourceVideo
        updated.defaultExportDirMode = "custom"
        updated.customExportDirPath = "/tmp/biline-exports"
        updated.askExportLocationOnSave = true
        let rt = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(updated))
        XCTAssertEqual(rt.workspaceStorageMode, .alongsideSourceVideo)
        XCTAssertEqual(rt.defaultExportDirMode, "custom")
        XCTAssertEqual(rt.customExportDirPath, "/tmp/biline-exports")
        XCTAssertTrue(rt.askExportLocationOnSave)

        // Alongside Biline_Work directory trash guard allows UUID child and blocks arbitrary folders
        let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("biline-work-guard-\(UUID().uuidString)")
        let workRoot = tmpBase.appendingPathComponent("Biline_Work")
        let pid = UUID()
        let projWork = workRoot.appendingPathComponent(pid.uuidString)
        try FileManager.default.createDirectory(at: projWork, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpBase) }
        XCTAssertTrue(try ExportDestination.canTrashWorkDirectory(projWork, root: workRoot, projectID: pid, sourcePaths: []))
        XCTAssertFalse(try ExportDestination.canTrashWorkDirectory(tmpBase, root: tmpBase, projectID: pid, sourcePaths: []))

        // Visual style equality ignores preset id/name metadata and detects actual typography/offset edits
        var renamed = SubtitleStylePreset.warmAmberDefault
        renamed.id = "custom_1234"
        renamed.name = "我的样式 1"
        renamed.isBuiltIn = false
        XCTAssertTrue(renamed.hasSameVisualStyle(as: .warmAmberDefault))
        renamed.chineseTop.fontSizeAt1080p = 46
        XCTAssertFalse(renamed.hasSameVisualStyle(as: .warmAmberDefault))

        // SQLite custom style preset save/load/delete round-trip
        let dbURL = tmpBase.appendingPathComponent("preset-test.sqlite")
        let store = try SQLiteStore(path: dbURL.path)
        try store.saveStylePreset(renamed)
        let loadedPresets = store.loadCustomStylePresets()
        XCTAssertEqual(loadedPresets.count, 1)
        XCTAssertEqual(loadedPresets[0].name, "我的样式 1")
        XCTAssertEqual(loadedPresets[0].chineseTop.fontSizeAt1080p, 46)
        try store.deleteStylePreset(id: renamed.id)
        XCTAssertTrue(store.loadCustomStylePresets().isEmpty)

        // Built-in preset in-place override merges cleanly while preserving slot order & factory reset
        var ytOverride = SubtitleStylePreset.warmAmberDefault
        ytOverride.chineseTop.fontSizeAt1080p = 44
        let merged = SubtitleStylePreset.mergingStoredOverrides([ytOverride])
        XCTAssertEqual(merged.first?.id, SubtitleStylePreset.warmAmberDefault.id)
        XCTAssertEqual(merged.first?.isBuiltIn, true)
        XCTAssertEqual(merged.first?.chineseTop.fontSizeAt1080p, 44)
        let restored = SubtitleStylePreset.mergingStoredOverrides([])
        XCTAssertEqual(restored.first?.chineseTop.fontSizeAt1080p, 54)
    }

    // MARK: 8. Cloud Gemini & OpenAI ASR Parsing, Stretched-Word Clamp & SHA-256 ASR Cache

    func testCloudASRParsingCacheAndStretchedWordClamp() throws {
        // 1. Stretched Whisper first word ("What" spanning 00:00.01 -> 00:15.96) must be clamped near end!
        let stretchedWords = [
            WordTiming(word: "What", startMs: 10, endMs: 15_960),
            WordTiming(word: "you", startMs: 16_000, endMs: 16_250),
            WordTiming(word: "saw.", startMs: 16_280, endMs: 16_700),
        ]
        let clampedCues = SegmentationAndQC.segmentWordsIntoCues(words: stretchedWords, maxSourceChars: 46)
        XCTAssertFalse(clampedCues.isEmpty)
        XCTAssertGreaterThan(clampedCues[0].startMs, 13_000, "Intro silence must not stretch onto first spoken word")

        // 2. Gemini ASR JSON parser skips [Music] tags and clamps timestamps cleanly
        let geminiJSON = """
        {"segments":[
          {"start_sec":0.0,"end_sec":15.2,"text":"[Music]"},
          {"start_sec":15.6,"end_sec":18.9,"text":"What you just saw is Itokiri, our anime short made"},
          {"start_sec":19.0,"end_sec":21.6,"text":"entirely with Kling 4.5 on Higgsfield."}
        ]}
        """
        let gCues = try TranscriptionService.parseGeminiASRJSON(geminiJSON)
        XCTAssertEqual(gCues.count, 2)
        XCTAssertEqual(gCues[0].startMs, 15_600)
        XCTAssertTrue(gCues[1].sourceText.contains("Kling 4.5 on Higgsfield"))

        // 3. OpenAI whisper-1 verbose_json parser reads word-level timestamps accurately
        let openAIVerbose = """
        {"text":"Made with Kling 4.5 on Higgsfield.","words":[
          {"word":"Made","start":1.2,"end":1.5},
          {"word":"with","start":1.55,"end":1.75},
          {"word":"Kling","start":1.8,"end":2.1},
          {"word":"4.5","start":2.12,"end":2.5},
          {"word":"on","start":2.52,"end":2.65},
          {"word":"Higgsfield.","start":2.7,"end":3.25}
        ]}
        """
        let oaParsed = try TranscriptionService.parseOpenAIVerboseJSON(Data(openAIVerbose.utf8))
        XCTAssertEqual(oaParsed.words.count, 6)
        XCTAssertEqual(oaParsed.words.last?.word, "Higgsfield.")
        XCTAssertEqual(oaParsed.words.last?.endMs, 3250)

        // 4. SQLite SHA-256 ASR chunk cache persists and restores cleanly ($0 resume)
        let store = try SQLiteStore(path: ":memory:")
        try store.saveASRCache(hash: "asr_hash_demo_01", engine: "gemini_api", modelId: "gemini-3.8-flash", cues: gCues, words: oaParsed.words, costUSD: 0.006)
        let hit = store.lookupASRCache(hash: "asr_hash_demo_01")
        XCTAssertEqual(hit?.cues.count, 2)
        XCTAssertEqual(hit?.words.count, 6)
        XCTAssertEqual(hit?.savedCostHintUSD ?? 0, 0.006, accuracy: 0.0001)

        // 5. Cost estimates match official rates
        let s = AppSettings()
        let estOA = TranscriptionService.estimateCost(durationSeconds: 600, engine: .openAIWhisper, settings: s)
        XCTAssertEqual(estOA.estimatedCostUSD, 0.06, accuracy: 0.0001)
        let estGem = TranscriptionService.estimateCost(durationSeconds: 600, engine: .geminiAPI, settings: s)
        XCTAssertGreaterThan(estGem.estimatedCostUSD, 0.01)
        XCTAssertLessThan(estGem.estimatedCostUSD, 0.08)
    }

    // MARK: 9. Opt-in Live Cloud ASR (Gemini + OpenAI) + Dual-Engine Translation E2E

    func testLiveCloudASRWhenRequested() async throws {
        guard let videoPath = ProcessInfo.processInfo.environment["BILINE_LIVE_VIDEO_PATH"],
              !videoPath.isEmpty,
              FileManager.default.fileExists(atPath: videoPath) else {
            throw XCTSkip("Skipped by default; set BILINE_LIVE_VIDEO_PATH to run live Cloud ASR test.")
        }
        guard let ffmpeg = ShellRunner.locateBinary("ffmpeg") else {
            throw XCTSkip("ffmpeg not found")
        }

        let sourceURL = URL(fileURLWithPath: videoPath)
        let workDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["BILINE_LIVE_OUT_DIR"] ?? NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("biline_live_cloud_asr", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let clipStart = ProcessInfo.processInfo.environment["BILINE_LIVE_CLIP_START"] ?? "0"
        let clipDur = ProcessInfo.processInfo.environment["BILINE_LIVE_CLIP_DURATION"] ?? "20"
        let clipURL = workDir.appendingPathComponent("sample_clip.mp4")
        let cut = try await ShellRunner.run(
            executable: ffmpeg,
            arguments: ["-y", "-ss", clipStart, "-i", sourceURL.path, "-t", clipDur, "-c", "copy", clipURL.path],
            timeoutSeconds: 60
        )
        XCTAssertEqual(cut.exitCode, 0)

        let memStore = try SQLiteStore(path: ":memory:")
        let keyStore = KeychainAPIKeyStore.shared
        let settings = AppSettings()
        let liveLang = ProcessInfo.processInfo.environment["BILINE_LIVE_LANG"] ?? "auto"
        let rangeEndMs = ProcessInfo.processInfo.environment["BILINE_LIVE_RANGE_END_MS"].flatMap(Int.init)
        let timeRange: (startMs: Int, endMs: Int)? = rangeEndMs.map { (0, $0) }
        let skipOpenAI = ProcessInfo.processInfo.environment["BILINE_SKIP_OPENAI"] == "1"

        // 1. Live Gemini API Audio Transcription + $0 Cache Re-run Verification
        if keyStore.hasKey(for: .gemini) {
            let gRes = try await TranscriptionService.transcribe(
                videoURL: clipURL,
                engine: .geminiAPI,
                language: liveLang,
                videoTitle: sourceURL.deletingPathExtension().lastPathComponent,
                glossary: GlossaryEntry.defaultStarterEntries,
                timeRangeMs: timeRange,
                settings: settings,
                preset: .warmAmberDefault,
                workingDir: workDir,
                store: memStore,
                keyStore: keyStore
            )
            print(String(format: "[LIVE-CLOUD-ASR] Gemini OK (%@, lang=%@): cues=%d in=%d out=%d cost=$%.5f", gRes.modelUsed, liveLang, gRes.cues.count, gRes.inputTokens, gRes.outputTokens, gRes.actualCostUSD))
            for c in gRes.cues.prefix(12) {
                print("[LIVE-CLOUD-ASR]   G#\(c.index) [\(SubtitleCodec.formatSRTTime(c.startMs)) -> \(SubtitleCodec.formatSRTTime(c.endMs))] \(c.sourceText)")
            }
            XCTAssertFalse(gRes.cues.isEmpty)

            // Re-run MUST hit SQLite asr_cache with $0.00!
            let gRes2 = try await TranscriptionService.transcribe(
                videoURL: clipURL,
                engine: .geminiAPI,
                language: liveLang,
                videoTitle: sourceURL.deletingPathExtension().lastPathComponent,
                glossary: GlossaryEntry.defaultStarterEntries,
                timeRangeMs: timeRange,
                settings: settings,
                preset: .warmAmberDefault,
                workingDir: workDir,
                store: memStore,
                keyStore: keyStore
            )
            print(String(format: "[LIVE-CLOUD-ASR] Gemini Cache Re-run: apiCalls=%d cacheHits=%d cost=$%.5f saved=$%.5f", gRes2.apiCalledChunks, gRes2.cacheHitChunks, gRes2.actualCostUSD, gRes2.savedByCacheUSD))
            XCTAssertEqual(gRes2.apiCalledChunks, 0)
            XCTAssertEqual(gRes2.actualCostUSD, 0.0, accuracy: 0.000001)
        }

        // 2. Live OpenAI API Audio Transcription (whisper-1 word timestamps) + $0 Cache Re-run
        if !skipOpenAI && keyStore.hasKey(for: .openAI) {
            let oRes = try await TranscriptionService.transcribe(
                videoURL: clipURL,
                engine: .openAIWhisper,
                language: liveLang,
                videoTitle: sourceURL.deletingPathExtension().lastPathComponent,
                glossary: GlossaryEntry.defaultStarterEntries,
                timeRangeMs: timeRange,
                settings: settings,
                preset: .warmAmberDefault,
                workingDir: workDir,
                store: memStore,
                keyStore: keyStore
            )
            print(String(format: "[LIVE-CLOUD-ASR] OpenAI OK (%@, lang=%@): cues=%d words=%d cost=$%.5f", oRes.modelUsed, liveLang, oRes.cues.count, oRes.words.count, oRes.actualCostUSD))
            for c in oRes.cues.prefix(12) {
                print("[LIVE-CLOUD-ASR]   O#\(c.index) [\(SubtitleCodec.formatSRTTime(c.startMs)) -> \(SubtitleCodec.formatSRTTime(c.endMs))] \(c.sourceText)")
            }
            XCTAssertFalse(oRes.cues.isEmpty)
            XCTAssertFalse(oRes.words.isEmpty)

            let oRes2 = try await TranscriptionService.transcribe(
                videoURL: clipURL,
                engine: .openAIWhisper,
                language: liveLang,
                videoTitle: sourceURL.deletingPathExtension().lastPathComponent,
                glossary: GlossaryEntry.defaultStarterEntries,
                timeRangeMs: timeRange,
                settings: settings,
                preset: .warmAmberDefault,
                workingDir: workDir,
                store: memStore,
                keyStore: keyStore
            )
            print(String(format: "[LIVE-CLOUD-ASR] OpenAI Cache Re-run: apiCalls=%d cacheHits=%d cost=$%.5f saved=$%.5f", oRes2.apiCalledChunks, oRes2.cacheHitChunks, oRes2.actualCostUSD, oRes2.savedByCacheUSD))
            XCTAssertEqual(oRes2.apiCalledChunks, 0)
            XCTAssertEqual(oRes2.actualCostUSD, 0.0, accuracy: 0.000001)
        }
    }

    // MARK: 8. Opt-in Live Media + Dual-Engine API E2E (Skipped unless BILINE_LIVE_VIDEO_PATH is set)

    func testRealLiveE2EWhenRequested() async throws {
        guard let videoPath = ProcessInfo.processInfo.environment["BILINE_LIVE_VIDEO_PATH"],
              !videoPath.isEmpty,
              FileManager.default.fileExists(atPath: videoPath) else {
            throw XCTSkip("Skipped by default; set BILINE_LIVE_VIDEO_PATH to run live E2E.")
        }
        guard let ffmpeg = ShellRunner.locateBinary("ffmpeg") else {
            throw XCTSkip("ffmpeg not found")
        }

        let sourceURL = URL(fileURLWithPath: videoPath)
        let workDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["BILINE_LIVE_OUT_DIR"] ?? NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("biline_live_e2e", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        // 1. Full Video Probe + Waveform
        let fullProbe = try await MediaProbeService.probeLocalVideo(videoURL: sourceURL)
        print("[LIVE-E2E] Full Probe: \(fullProbe.width)x\(fullProbe.height) @ \(String(format: "%.2f", fullProbe.fps))fps, duration=\(String(format: "%.2f", fullProbe.durationSeconds))s")
        XCTAssertGreaterThan(fullProbe.width, 0)
        XCTAssertGreaterThan(fullProbe.durationSeconds, 10)

        let fullWf = try await WaveformExtractor.extract(from: sourceURL, bucketsPerSecond: 10.0)
        print("[LIVE-E2E] Full Waveform: \(fullWf.peaks.count) peaks, speechRegions=\(fullWf.speechRegionsMs.count)")
        XCTAssertGreaterThan(fullWf.peaks.count, 100)

        // 2. Cut a short 18-second sample clip (fast ASR + < $0.002 API cost + fast 1440p burn-in)
        let clipStart = ProcessInfo.processInfo.environment["BILINE_LIVE_CLIP_START"] ?? "0"
        let clipDur = ProcessInfo.processInfo.environment["BILINE_LIVE_CLIP_DURATION"] ?? "20"
        let clipURL = workDir.appendingPathComponent("sample_clip.mp4")
        let cut = try await ShellRunner.run(
            executable: ffmpeg,
            arguments: ["-y", "-ss", clipStart, "-i", sourceURL.path, "-t", clipDur, "-c", "copy", clipURL.path],
            timeoutSeconds: 60
        )
        XCTAssertEqual(cut.exitCode, 0, "ffmpeg clip cut failed: \(cut.stderr)")

        // 3. Whisper Metal GPU Offline Transcription ($0)
        let discoveredModels = TranscriptionService.discoverWhisperModels()
        print("[LIVE-E2E] Discovered Whisper models: \(discoveredModels.map(\.lastPathComponent))")
        XCTAssertFalse(discoveredModels.isEmpty, "Expected local Whisper ggml model to be discovered")

        var settings = AppSettings()
        settings.whisperModelPath = discoveredModels.first?.path ?? ""
        let asr = try await TranscriptionService.transcribeLocal(
            videoURL: clipURL,
            language: "en",
            settings: settings,
            preset: .warmAmberDefault,
            workingDir: workDir
        )
        print("[LIVE-E2E] ASR Engine: \(asr.engineUsed), cues=\(asr.cues.count), words=\(asr.words.count)")
        for c in asr.cues.prefix(6) {
            print("[LIVE-E2E]   #\(c.index) [\(SubtitleCodec.formatSRTTime(c.startMs)) -> \(SubtitleCodec.formatSRTTime(c.endMs))] \(c.sourceText)")
        }
        XCTAssertFalse(asr.cues.isEmpty)
        XCTAssertLessThan(asr.cues.first?.startMs ?? 999999, 5000, "First cue should start near 00:00, not truncated!")

        // 4. Real Dual-Engine Translation via User's Keychain Keys (In-memory DB, NEVER prints keys)
        let memStore = try SQLiteStore(path: ":memory:")
        let keyStore = KeychainAPIKeyStore.shared
        let hasOpenAI = keyStore.hasKey(for: .openAI)
        let hasGemini = keyStore.hasKey(for: .gemini)
        print("[LIVE-E2E] Keychain presence -> OpenAI: \(hasOpenAI), Gemini: \(hasGemini)")

        let project = BilineProject(
            title: sourceURL.deletingPathExtension().lastPathComponent,
            sourceKind: "local",
            videoPath: clipURL.path,
            sourceLanguage: "en",
            targetLanguage: "zh-Hans",
            width: fullProbe.width,
            height: fullProbe.height,
            fps: fullProbe.fps,
            durationSeconds: 18
        )
        try memStore.saveProject(project)
        var workingCues = asr.cues

        let pipeline = TranslationPipeline(store: memStore, keyStore: keyStore)
        var openAISucceeded = false
        var geminiSucceeded = false

        if hasOpenAI {
            let est = pipeline.estimateCost(
                cues: workingCues,
                videoSummary: project.videoSummary,
                glossary: GlossaryEntry.defaultStarterEntries,
                provider: .openAI,
                modelId: settings.defaultOpenAIModel
            )
            print(String(format: "[LIVE-E2E] OpenAI pre-estimate (%@): estCost=$%.5f (%d cues)", settings.defaultOpenAIModel, est.estimatedCostUSD, est.cuesToTranslate))
            do {
                let (translated, run1) = try await pipeline.translateCues(
                    project: project,
                    cues: workingCues,
                    glossary: GlossaryEntry.defaultStarterEntries,
                    provider: .openAI,
                    modelId: settings.defaultOpenAIModel,
                    settings: settings
                )
                workingCues = translated
                openAISucceeded = true
                print(String(format: "[LIVE-E2E] OpenAI Run1 OK: in=%d cached=%d out=%d cost=$%.5f", run1.totalInputTokens, run1.totalCachedInputTokens, run1.totalOutputTokens, run1.actualCostUSD))
                for c in workingCues.prefix(6) {
                    print("[LIVE-E2E]   ZH #\(c.index): \(c.targetText)  |  EN: \(c.sourceText)")
                }

                // Second identical call MUST hit SHA-256 cache with $0.00 cost!
                let (_, run2) = try await pipeline.translateCues(
                    project: project,
                    cues: workingCues,
                    glossary: GlossaryEntry.defaultStarterEntries,
                    provider: .openAI,
                    modelId: settings.defaultOpenAIModel,
                    settings: settings
                )
                print(String(format: "[LIVE-E2E] OpenAI Run2 Cache-Shield: apiCalls=%d cacheHits=%d cost=$%.5f saved=$%.5f", run2.apiCalledChunks, run2.cacheHitChunks, run2.actualCostUSD, run2.savedByCacheUSD))
                XCTAssertEqual(run2.apiCalledChunks, 0)
                XCTAssertEqual(run2.actualCostUSD, 0.0, accuracy: 0.000001)
            } catch {
                print("[LIVE-E2E] OpenAI Error (\(settings.defaultOpenAIModel)): \(error.localizedDescription)")
            }
        }

        if hasGemini {
            let useAlternate = openAISucceeded
            let indices = openAISucceeded ? [0] : Array(workingCues.indices)
            do {
                let (gCues, gRun) = try await pipeline.translateCues(
                    project: project,
                    cues: workingCues,
                    indicesToTranslate: indices,
                    glossary: GlossaryEntry.defaultStarterEntries,
                    provider: .gemini,
                    modelId: settings.defaultGeminiModel,
                    settings: settings,
                    storeAsAlternateOnly: useAlternate
                )
                workingCues = gCues
                geminiSucceeded = true
                let altKey = "gemini:\(settings.defaultGeminiModel)"
                print(String(format: "[LIVE-E2E] Gemini OK (%@, altOnly=%@): in=%d out=%d cost=$%.5f", settings.defaultGeminiModel, useAlternate ? "true" : "false", gRun.totalInputTokens, gRun.totalOutputTokens, gRun.actualCostUSD))
                if useAlternate {
                    print("[LIVE-E2E]   Gemini A/B #1: \(workingCues[0].altTranslations[altKey] ?? "<missing>")")
                } else {
                    for c in workingCues.prefix(6) {
                        print("[LIVE-E2E]   ZH(Gemini) #\(c.index): \(c.targetText)  |  EN: \(c.sourceText)")
                    }
                    // Verify Gemini cache shield too!
                    let (_, gRun2) = try await pipeline.translateCues(
                        project: project,
                        cues: workingCues,
                        indicesToTranslate: indices,
                        glossary: GlossaryEntry.defaultStarterEntries,
                        provider: .gemini,
                        modelId: settings.defaultGeminiModel,
                        settings: settings,
                        storeAsAlternateOnly: false
                    )
                    print(String(format: "[LIVE-E2E] Gemini Run2 Cache-Shield: apiCalls=%d cacheHits=%d cost=$%.5f saved=$%.5f", gRun2.apiCalledChunks, gRun2.cacheHitChunks, gRun2.actualCostUSD, gRun2.savedByCacheUSD))
                    XCTAssertEqual(gRun2.apiCalledChunks, 0)
                }
            } catch {
                print("[LIVE-E2E] Gemini Error (\(settings.defaultGeminiModel)): \(error.localizedDescription)")
            }
        }
        print("[LIVE-E2E] API Summary -> OpenAI=\(openAISucceeded), Gemini=\(geminiSucceeded)")
        XCTAssertTrue(openAISucceeded || geminiSucceeded, "Expected at least one live translation API to succeed")

        // 5. ASS/SRT Export + Real 2560x1440 AV1 -> VideoToolbox Hard-Sub Burn-in (first 6s clip)
        let assText = SubtitleCodec.exportASS(cues: workingCues, preset: .warmAmberDefault, videoWidth: fullProbe.width, videoHeight: fullProbe.height, mode: .bilingual)
        let srtText = SubtitleCodec.exportSRT(cues: workingCues, mode: .bilingual)
        let assURL = workDir.appendingPathComponent("sample_bilingual.ass")
        let srtURL = workDir.appendingPathComponent("sample_bilingual.srt")
        try assText.write(to: assURL, atomically: true, encoding: .utf8)
        try srtText.write(to: srtURL, atomically: true, encoding: .utf8)
        XCTAssertTrue(assText.contains("[Events]"))
        XCTAssertTrue(srtText.contains("-->"))

        let burnInSrc = workDir.appendingPathComponent("sample_6s.mp4")
        let cut6 = try await ShellRunner.run(
            executable: ffmpeg,
            arguments: ["-y", "-ss", "0", "-t", "6", "-i", sourceURL.path, "-c", "copy", burnInSrc.path],
            timeoutSeconds: 60
        )
        XCTAssertEqual(cut6.exitCode, 0)

        let burnedURL = workDir.appendingPathComponent("sample_6s_burned.mp4")
        let burn = try await SubtitleBurner.burnHardSubtitlesNative(
            sourceVideoURL: burnInSrc,
            outputVideoURL: burnedURL,
            cues: workingCues,
            preset: .warmAmberDefault,
            mode: .bilingual,
            codec: .h264
        )
        print("[LIVE-E2E] Burn-in OK: \(burn.frameCount) frames in \(String(format: "%.2f", burn.elapsedSeconds))s -> \(burnedURL.lastPathComponent)")
        XCTAssertGreaterThan(burn.frameCount, 100)

        // Extract frame at 2.5s for visual verification
        let framePNG = workDir.appendingPathComponent("burned_frame.png")
        let snap = try await ShellRunner.run(
            executable: ffmpeg,
            arguments: ["-y", "-ss", "2.5", "-i", burnedURL.path, "-frames:v", "1", framePNG.path],
            timeoutSeconds: 30
        )
        XCTAssertEqual(snap.exitCode, 0)
        print("[LIVE-E2E] Extracted frame: \(framePNG.path)")
    }

    // MARK: 10. Multi-Pack Glossary Codec, Legacy Decode, VTT Export & History/Cache Cleanup

    func testMultiPackGlossaryCodecVTTAndHistoryCleanup() throws {
        // 1. Legacy JSON backward compatibility (no packId / selectedGlossaryPackId / discovered models)
        let legacyEntryJSON = #"{"id":"11111111-1111-1111-1111-111111111111","sourceTerm":"Seedance","targetTerm":"Seedance","policy":"keep_original","scope":"global","caseSensitive":false,"notes":""}"#
        let decodedEntry = try JSONDecoder().decode(GlossaryEntry.self, from: Data(legacyEntryJSON.utf8))
        XCTAssertEqual(decodedEntry.packId, GlossaryPack.defaultPack.id)

        let legacyProjectJSON = #"{"id":"22222222-2222-2222-2222-222222222222","title":"Legacy","sourceKind":"local","sourceLanguage":"en","targetLanguage":"zh-Hans","width":1920,"height":1080,"fps":24,"durationSeconds":60,"createdAt":0,"updatedAt":0,"stageStatuses":{},"activeProvider":"openai","activeModelId":"gpt-5.4-mini","activeStylePresetId":"warm_amber_default","videoSummary":"","totalCostUSD":0}"#
        let decodedProject = try JSONDecoder().decode(BilineProject.self, from: Data(legacyProjectJSON.utf8))
        XCTAssertEqual(decodedProject.selectedGlossaryPackId, GlossaryPack.allPacksId)

        // 2. GlossaryPackCodec: CSV / TSV / TXT / JSON import & export round-trip
        let csvSample = """
        source,target,policy,notes
        "DaVinci Resolve, Studio",达芬奇调色,force_translate,"NLE, color"
        Higgsfield,Higgsfield,keep_original,平台名
        """
        let fromCSV = GlossaryPackCodec.importEntries(fromText: csvSample, filename: "terms.csv", packId: "pack_a")
        XCTAssertEqual(fromCSV.count, 2)
        XCTAssertEqual(fromCSV[0].sourceTerm, "DaVinci Resolve, Studio")
        XCTAssertEqual(fromCSV[0].targetTerm, "达芬奇调色")
        XCTAssertEqual(fromCSV[0].policy, .forceTranslate)
        XCTAssertEqual(fromCSV[1].policy, .keepOriginal)
        XCTAssertEqual(fromCSV[1].packId, "pack_a")

        let txtSample = """
        # comment line
        Itokiri => 丝切
        Kling 4.5 = 可灵 4.5
        Seedance
        """
        let fromTXT = GlossaryPackCodec.importEntries(fromText: txtSample, filename: "anime.txt", packId: "pack_anime")
        XCTAssertEqual(fromTXT.count, 3)
        XCTAssertEqual(fromTXT[0].targetTerm, "丝切")
        XCTAssertEqual(fromTXT[1].targetTerm, "可灵 4.5")
        XCTAssertEqual(fromTXT[2].policy, .keepOriginal)

        let pack = GlossaryPack(id: "pack_anime", name: "动漫专有名词", notes: "测试词库")
        let exportedJSON = GlossaryPackCodec.exportJSON(pack: pack, entries: fromTXT)
        let roundTrippedJSON = GlossaryPackCodec.importEntries(fromText: exportedJSON, filename: "anime.json", packId: "pack_reimport")
        XCTAssertEqual(roundTrippedJSON.count, 3)
        XCTAssertEqual(roundTrippedJSON.first?.packId, "pack_reimport")

        let exportedCSV = GlossaryPackCodec.exportCSV(entries: fromCSV)
        XCTAssertTrue(exportedCSV.contains("\"DaVinci Resolve, Studio\""))

        // 3. VTT Export
        let cues = [SubtitleCue(index: 1, startMs: 1250, endMs: 3500, sourceText: "Hello world", targetText: "你好世界")]
        let vtt = SubtitleCodec.exportVTT(cues: cues, mode: .bilingual)
        XCTAssertTrue(vtt.hasPrefix("WEBVTT"))
        XCTAssertTrue(vtt.contains("00:00:01.250 --> 00:00:03.500"))
        XCTAssertTrue(vtt.contains("你好世界\nHello world"))

        // 4. SQLiteStore multi-pack CRUD + history & cache cleanup
        let store = try SQLiteStore(path: ":memory:")
        try store.saveGlossaryPack(pack)
        XCTAssertEqual(store.loadGlossaryPacks().map(\.id), ["pack_anime"])
        try store.deleteGlossaryPack(id: "pack_anime")
        XCTAssertTrue(store.loadGlossaryPacks().isEmpty)

        let p1 = BilineProject(title: "P1")
        try store.saveProject(p1)
        try store.saveCues(cues, for: p1.id)
        try store.saveJob(TaskJob(projectId: p1.id, projectTitle: "P1", kind: "translate", status: .completed))
        try store.appendUsage(UsageRecord(projectId: p1.id, projectTitle: "P1", provider: "openai", modelId: "gpt-5.4-mini", costUSD: 0.01))
        try store.appendLog(RunLogEntry(projectId: p1.id, level: .info, tag: "Test", message: "ok"))
        try store.saveTranslationCache(hash: "h1", provider: .openAI, modelId: "gpt-5.4-mini", translations: ["你好"], costUSD: 0.01)
        try store.saveASRCache(hash: "a1", engine: "gemini_api", modelId: "gemini-2.5-flash", cues: cues, words: [], costUSD: 0.01)

        XCTAssertEqual(store.cacheCounts().translationChunks, 1)
        XCTAssertEqual(store.cacheCounts().asrChunks, 1)

        try store.clearCompletedJobs()
        XCTAssertTrue(store.loadJobs().isEmpty)
        try store.clearUsageLedger()
        XCTAssertTrue(store.loadUsageRecords().isEmpty)
        try store.clearRunLogs()
        XCTAssertTrue(store.loadLogs().isEmpty)
        try store.clearTranslationCache()
        try store.clearASRCache()
        XCTAssertEqual(store.cacheCounts().translationChunks, 0)
        XCTAssertEqual(store.cacheCounts().asrChunks, 0)
        try store.deleteAllProjects()
        XCTAssertTrue(store.loadProjects().isEmpty)
    }

    // MARK: 11. Model Auto-Discovery Parsers & Force Re-Translation (Bypass Cache)

    func testModelDiscoveryParsersAndForceBypassCache() async throws {
        // 1. OpenAI /models parser
        let openAIModelsJSON = """
        {
          "data": [
            {"id": "gpt-5.4-mini"},
            {"id": "gpt-4o"},
            {"id": "gpt-4o-2024-08-06"},
            {"id": "whisper-1"},
            {"id": "gpt-4o-transcribe"},
            {"id": "tts-1"},
            {"id": "text-embedding-3-large"},
            {"id": "gpt-4o-realtime-preview"},
            {"id": "dall-e-3"}
          ]
        }
        """
        let openAIModels = try ModelDiscoveryService.parseOpenAIModelsJSON(Data(openAIModelsJSON.utf8))
        let oaIds = Set(openAIModels.map(\.id))
        XCTAssertTrue(oaIds.contains("gpt-5.4-mini"))
        XCTAssertTrue(oaIds.contains("gpt-4o"))
        XCTAssertTrue(oaIds.contains("whisper-1"))
        XCTAssertTrue(oaIds.contains("gpt-4o-transcribe"))
        XCTAssertFalse(oaIds.contains("gpt-4o-2024-08-06"))
        XCTAssertFalse(oaIds.contains("tts-1"))
        XCTAssertFalse(oaIds.contains("text-embedding-3-large"))
        XCTAssertFalse(oaIds.contains("gpt-4o-realtime-preview"))
        XCTAssertFalse(oaIds.contains("dall-e-3"))
        XCTAssertTrue(openAIModels.first(where: { $0.id == "whisper-1" })?.supportsAudioTranscription == true)
        XCTAssertTrue(openAIModels.first(where: { $0.id == "whisper-1" })?.supportsTranslation == false)

        // 2. Gemini /v1beta/models parser
        let geminiModelsJSON = """
        {
          "models": [
            {"name": "models/gemini-2.5-flash", "displayName": "Gemini 2.5 Flash", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/gemini-3.8-flash", "displayName": "Gemini 3.8 Flash", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/text-embedding-004", "displayName": "Embedding", "supportedGenerationMethods": ["embedContent"]},
            {"name": "models/imagen-3.0-generate-002", "displayName": "Imagen 3", "supportedGenerationMethods": ["predict"]},
            {"name": "models/gemini-2.5-flash-preview-tts", "displayName": "TTS", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/gemini-2.0-flash-live-001", "displayName": "Live", "supportedGenerationMethods": ["generateContent"]}
          ]
        }
        """
        let geminiModels = try ModelDiscoveryService.parseGeminiModelsJSON(Data(geminiModelsJSON.utf8))
        let gemIds = Set(geminiModels.map(\.id))
        XCTAssertEqual(gemIds, ["gemini-2.5-flash", "gemini-3.8-flash"])
        XCTAssertTrue(geminiModels.allSatisfy { $0.supportsTranslation && $0.supportsAudioTranscription })

        // 3. TranslationPipeline forceBypassCache=true ignores existing cache, false hits $0 cache
        let store = try SQLiteStore(path: ":memory:")
        let keys = InMemoryAPIKeyStore()
        try keys.saveKey("fixture-openai", for: .openAI)
        let project = BilineProject(title: "BypassTest")
        try store.saveProject(project)
        let cues = [SubtitleCue(index: 1, startMs: 0, endMs: 2000, sourceText: "Hello anime world.")]

        let mock = MockHTTPTransport { callIdx, _ in
            let text = callIdx == 1 ? "初译版本" : "强制重译版本"
            let payload: [String: Any] = [
                "choices": [["message": ["content": "{\"items\":[{\"id\":0,\"zh\":\"\(text)\"}]}"]]],
                "usage": ["prompt_tokens": 100, "completion_tokens": 20]
            ]
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: payload))
        }
        let pipeline = TranslationPipeline(store: store, keyStore: keys, transport: mock)
        let settings = AppSettings()

        let (c1, r1) = try await pipeline.translateCues(project: project, cues: cues, glossary: [], provider: .openAI, modelId: "gpt-5.4-mini", settings: settings)
        XCTAssertEqual(c1[0].targetText, "初译版本")
        XCTAssertEqual(r1.apiCalledChunks, 1)

        // Default re-run hits cache ($0)
        let (_, r2) = try await pipeline.translateCues(project: project, cues: c1, glossary: [], provider: .openAI, modelId: "gpt-5.4-mini", settings: settings, forceBypassCache: false)
        XCTAssertEqual(r2.apiCalledChunks, 0)
        XCTAssertEqual(r2.cacheHitChunks, 1)

        // Force bypass cache calls API again and updates translation!
        let (c3, r3) = try await pipeline.translateCues(project: project, cues: c1, glossary: [], provider: .openAI, modelId: "gpt-5.4-mini", settings: settings, forceBypassCache: true)
        XCTAssertEqual(r3.apiCalledChunks, 1)
        XCTAssertEqual(r3.cacheHitChunks, 0)
        XCTAssertEqual(c3[0].targetText, "强制重译版本")
        XCTAssertEqual(mock.callCount, 2)
    }

    // MARK: 12. Opt-in Live $0.00 Read-Only API Model Discovery Test

    func testLiveModelDiscoveryWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["BILINE_RUN_LIVE_MODEL_DISCOVERY"] == "1" else {
            throw XCTSkip("Skipped by default; set BILINE_RUN_LIVE_MODEL_DISCOVERY=1 to run $0.00 model discovery test.")
        }
        let keyStore = KeychainAPIKeyStore.shared
        var testedAny = false

        if let openAIKey = keyStore.loadKey(for: .openAI), !openAIKey.isEmpty {
            let models = try await ModelDiscoveryService.fetchAvailableModels(provider: .openAI, apiKey: openAIKey)
            let chat = models.filter(\.supportsTranslation)
            let asr = models.filter(\.supportsAudioTranscription)
            print("[LIVE-MODELS] OpenAI OK: total=\(models.count), translation=\(chat.count), asr=\(asr.count)")
            print("[LIVE-MODELS]   OpenAI sample translation: \(chat.prefix(8).map(\.id).joined(separator: ", "))")
            print("[LIVE-MODELS]   OpenAI sample ASR: \(asr.prefix(6).map(\.id).joined(separator: ", "))")
            XCTAssertFalse(chat.isEmpty)
            XCTAssertFalse(asr.isEmpty)
            testedAny = true
        }

        if let geminiKey = keyStore.loadKey(for: .gemini), !geminiKey.isEmpty {
            let models = try await ModelDiscoveryService.fetchAvailableModels(provider: .gemini, apiKey: geminiKey)
            let chat = models.filter(\.supportsTranslation)
            let asr = models.filter(\.supportsAudioTranscription)
            print("[LIVE-MODELS] Gemini OK: total=\(models.count), translation=\(chat.count), asr=\(asr.count)")
            print("[LIVE-MODELS]   Gemini sample models: \(chat.prefix(8).map(\.id).joined(separator: ", "))")
            XCTAssertFalse(chat.isEmpty)
            XCTAssertFalse(asr.isEmpty)
            testedAny = true
        }

        XCTAssertTrue(testedAny, "No API keys found in Keychain for live model discovery")
    }

    // MARK: 13. GPT-6 & Gemini 4 Latest Model Ranking, Junk Filtering & Role Recommendations

    func testLatestModelDiscoveryRankingAndRecommendations() throws {
        // 1. OpenAI GPT-6 series + healthcare exclusion
        let oaJSON = """
        {
          "data": [
            {"id": "gpt-4o-mini"},
            {"id": "gpt-5.4-mini"},
            {"id": "gpt-5.6-terra"},
            {"id": "gpt-6-luna"},
            {"id": "gpt-6.1-terra"},
            {"id": "gpt-6.2-sol"},
            {"id": "gpt-6.3-astra"},
            {"id": "gpt-6-healthcare-preview"},
            {"id": "whisper-1"},
            {"id": "gpt-transcribe"}
          ]
        }
        """
        let oaModels = try ModelDiscoveryService.parseOpenAIModelsJSON(Data(oaJSON.utf8))
        let oaChat = oaModels.filter(\.supportsTranslation)
        let oaIds = oaChat.map(\.id)
        XCTAssertFalse(oaIds.contains("gpt-6-healthcare-preview"), "Domain-specific healthcare model must be excluded")
        XCTAssertTrue(oaIds.contains("gpt-6.1-terra"))
        XCTAssertTrue(oaIds.contains("gpt-6.2-sol"))
        XCTAssertEqual(ModelDiscoveryService.recommendedTranslationModel(for: .openAI, from: oaModels), "gpt-6.1-terra")
        XCTAssertEqual(ModelDiscoveryService.recommendedEditorialModel(for: .openAI, from: oaModels), "gpt-6.2-sol")
        XCTAssertEqual(ModelDiscoveryService.recommendedASRModel(for: .openAIWhisper, from: oaModels), "whisper-1")
        // Verify GPT-6 ranks above GPT-5.4 and GPT-4o
        let idx61 = oaIds.firstIndex(of: "gpt-6.1-terra")!
        let idx54 = oaIds.firstIndex(of: "gpt-5.4-mini")!
        XCTAssertLessThan(idx61, idx54)

        // 2. Gemini 4 series + nano-banana exclusion
        let gemJSON = """
        {
          "models": [
            {"name": "models/gemini-2.5-flash", "displayName": "Gemini 2.5 Flash", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/gemini-3.8-flash", "displayName": "Gemini 3.8 Flash", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/gemini-3.5-transcribe", "displayName": "Gemini 3.5 Transcribe", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/gemini-4-helium", "displayName": "Gemini 4 Helium", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/gemini-4-neon", "displayName": "Gemini 4 Neon", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/gemini-4-carbon", "displayName": "Gemini 4 Carbon", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/gemini-nano-banana-3", "displayName": "Nano Banana 3", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/gemini-nano-banana-2.1", "displayName": "Nano Banana 2.1", "supportedGenerationMethods": ["generateContent"]}
          ]
        }
        """
        let gemModels = try ModelDiscoveryService.parseGeminiModelsJSON(Data(gemJSON.utf8))
        let gemChat = gemModels.filter(\.supportsTranslation)
        let gemIds = gemChat.map(\.id)
        XCTAssertFalse(gemIds.contains("gemini-nano-banana-3"), "Image-only Nano Banana model must be excluded")
        XCTAssertFalse(gemIds.contains("gemini-nano-banana-2.1"))
        XCTAssertEqual(ModelDiscoveryService.recommendedTranslationModel(for: .gemini, from: gemModels), "gemini-4-helium")
        XCTAssertEqual(ModelDiscoveryService.recommendedEditorialModel(for: .gemini, from: gemModels), "gemini-4-neon")
        XCTAssertEqual(ModelDiscoveryService.recommendedASRModel(for: .geminiAPI, from: gemModels), "gemini-3.8-flash")
        let idx4 = gemIds.firstIndex(of: "gemini-4-helium")!
        let idx25 = gemIds.firstIndex(of: "gemini-2.5-flash")!
        XCTAssertLessThan(idx4, idx25)
    }

    // MARK: 14. Lenient Chunk Translation Parsing (30-for-25 Fix) & Self-Healing Bisect + Streaming Progress

    func testTranslationLenientParserAndSelfHealingBisect() async throws {
        // 1. Exact reproduction of the 50-cue stall: model returns 30 items (including 5 extra context IDs) when 25 were requested
        var extraItems: [[String: Any]] = []
        for i in 0..<30 {
            extraItems.append(["id": i, "zh": "译文第\(i)句"])
        }
        let extraJSON = String(decoding: try JSONSerialization.data(withJSONObject: ["items": extraItems]), as: UTF8.self)
        let parsed25 = try TranslationPipeline.parseTranslatedItemsStatic(from: extraJSON, expectedCount: 25, chunkIndex: 2)
        XCTAssertEqual(parsed25.count, 25)
        XCTAssertEqual(parsed25[0], "译文第0句")
        XCTAssertEqual(parsed25[24], "译文第24句")

        // 2. 1-based IDs (1...3) handled seamlessly
        let oneBasedJSON = #"{"items":[{"id":1,"zh":"第一句"},{"id":2,"zh":"第二句"},{"id":3,"zh":"第三句"}]}"#
        let parsed3 = try TranslationPipeline.parseTranslatedItemsStatic(from: oneBasedJSON, expectedCount: 3, chunkIndex: 0)
        XCTAssertEqual(parsed3, ["第一句", "第二句", "第三句"])

        // 3. Self-healing retry + binary bisect when full 6-cue chunk keeps returning bad JSON, splitting into 3+3!
        let store = try SQLiteStore(path: ":memory:")
        let keys = InMemoryAPIKeyStore()
        try keys.saveKey("fixture-openai", for: .openAI)
        let project = BilineProject(title: "Bisect Test")
        try store.saveProject(project)
        let cues = (1...6).map { i in
            SubtitleCue(index: i, startMs: i * 1500, endMs: i * 1500 + 1300, sourceText: "Cue line \(i).")
        }
        var settings = AppSettings()
        settings.chunkSizeCues = 6

        let mock = MockHTTPTransport { callIdx, _ in
            // Attempt 1 (normal 6) & Attempt 2 (strict 6) fail with truncated JSON + explicit zero usage so recovery
            // is authorized to proceed; bisect calls 3 & 4 (3 cues each) succeed!
            if callIdx <= 2 {
                let bad: [String: Any] = [
                    "choices": [["message": ["content": "{\"items\":[{\"id\":0,\"zh\":\"only one\"}]}"]]],
                    "usage": ["prompt_tokens": 0, "completion_tokens": 0]
                ]
                return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: bad))
            }
            let content = "{\"items\":[{\"id\":0,\"zh\":\"稳健A\"},{\"id\":1,\"zh\":\"稳健B\"},{\"id\":2,\"zh\":\"稳健C\"}]}"
            let ok: [String: Any] = [
                "choices": [["message": ["content": content]]],
                "usage": ["prompt_tokens": 120, "completion_tokens": 45]
            ]
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: ok))
        }
        let pipeline = TranslationPipeline(store: store, keyStore: keys, transport: mock)
        let receivedCues = expectation(description: "Progress streams translated cues")
        receivedCues.assertForOverFulfill = false
        let (doneCues, summary) = try await pipeline.translateCues(
            project: project,
            cues: cues,
            glossary: [],
            provider: .openAI,
            modelId: "gpt-6.1-terra",
            settings: settings,
            onProgress: { update in
                if update.updatedCues != nil {
                    receivedCues.fulfill()
                }
            }
        )
        XCTAssertEqual(summary.translatedCuesCount, 6)
        XCTAssertEqual(mock.callCount, 4, "Should do initial + strict retry + 2 bisected sub-chunks")
        XCTAssertTrue(doneCues.allSatisfy { !$0.targetText.isEmpty })
        await fulfillment(of: [receivedCues], timeout: 1)

        // Negative control (A1): when an incomplete HTTP 200 reply omits `usage` completely,
        // stop after 1 call and keep 1 pending budget receipt instead of retrying blindly.
        let unbilledStore = try SQLiteStore(path: ":memory:")
        let unbilledProject = BilineProject(title: "Missing Usage Control")
        try unbilledStore.saveProjectSnapshot(unbilledProject, cues: cues, creating: true)
        let missingUsageMock = MockHTTPTransport { _, _ in
            let bad: [String: Any] = ["choices": [["message": ["content": "{\"items\":[{\"id\":0,\"zh\":\"only one\"}]}"]]]]
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: bad))
        }
        let unbilledPipeline = TranslationPipeline(store: unbilledStore, keyStore: keys, transport: missingUsageMock)
        do {
            _ = try await unbilledPipeline.translateCues(
                project: unbilledProject,
                cues: cues,
                glossary: [],
                provider: .openAI,
                modelId: "gpt-6.1-terra",
                settings: settings
            )
            XCTFail("Missing usage on malformed HTTP 200 reply must stop instead of retrying")
        } catch TranslationError.malformedJSON {}
        XCTAssertEqual(missingUsageMock.callCount, 1)
        XCTAssertEqual(unbilledStore.loadPendingBudgetReceipts().count, 1)
        XCTAssertGreaterThan(try unbilledStore.heldBudgetUSD(), 0)
        XCTAssertEqual(try unbilledStore.monthSpendUSD(), 0, accuracy: 1e-12)
        XCTAssertEqual(unbilledStore.loadCues(for: unbilledProject.id), cues)
    }

    // MARK: 15. AI Editorial Polish (Cross-Cue Natural Reflow + 100% Locked Timestamps + ASR Typo Guard + Cache)

    func testEditorialPolishLockedTimestampsSnapshotAndCache() async throws {
        // Legacy SubtitleCue & AppSettings decode cleanly without editorial fields
        let legacyCueJSON = #"{"id":"33333333-3333-3333-3333-333333333333","index":1,"startMs":1000,"endMs":3000,"sourceText":"Hi","targetText":"嗨","words":[],"altTranslations":{},"flags":[]}"#
        let decodedCue = try JSONDecoder().decode(SubtitleCue.self, from: Data(legacyCueJSON.utf8))
        XCTAssertFalse(decodedCue.isPolished)
        XCTAssertNil(decodedCue.prePolishTargetText)

        let store = try SQLiteStore(path: ":memory:")
        let keys = InMemoryAPIKeyStore()
        try keys.saveKey("fixture-openai", for: .openAI)
        let project = BilineProject(title: "Editorial Test", videoSummary: "AI anime workflow")
        try store.saveProject(project)

        let originalCues = [
            SubtitleCue(index: 1, startMs: 15_760, endMs: 18_720, sourceText: "What you just saw is Itokiri, our anime short", targetText: "你刚才看到的是 Itokiri，我们的动画短片"),
            SubtitleCue(index: 2, startMs: 18_760, endMs: 20_960, sourceText: "made entirely with Kling 4.5 and Higgsfield", targetText: "完全由可灵 4.5 和 Higgsfield 制作"),
            SubtitleCue(index: 3, startMs: 21_210, endMs: 22_680, sourceText: "inside one chachapiti chat.", targetText: "在一个 chachapiti 对话里。"),
        ]
        try store.saveCues(originalCues, for: project.id)

        let mock = MockHTTPTransport { _, _ in
            let responseObj: [String: Any] = [
                "items": [
                    ["id": 0, "zh": "你刚才看到的动画短片《Itokiri》", "src": "", "changed": true, "note": "顺跨句语序，提前点出短片主题"],
                    ["id": 1, "zh": "全程只用可灵 4.5 和 Higgsfield", "src": "", "changed": true, "note": "与前后槽衔接更自然紧凑"],
                    ["id": 2, "zh": "在一个 ChatGPT 对话里就做完了。", "src": "inside one ChatGPT chat.", "changed": true, "note": "修正听写错词并收束整句"],
                ]
            ]
            let content = String(decoding: try JSONSerialization.data(withJSONObject: responseObj), as: UTF8.self)
            let payload: [String: Any] = [
                "choices": [["message": ["content": content]]],
                "usage": ["prompt_tokens": 360, "completion_tokens": 110]
            ]
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: payload))
        }

        let editorial = EditorialPolishPipeline(store: store, keyStore: keys, transport: mock)
        let settings = AppSettings()

        // Run 1: fixObviousASRTypos = true
        let (polished, sum1) = try await editorial.polishCues(
            project: project,
            cues: originalCues,
            glossary: GlossaryEntry.defaultStarterEntries,
            provider: .openAI,
            modelId: "gpt-6.2-sol",
            style: .cinemaFlow,
            fixObviousASRTypos: true,
            settings: settings
        )

        // 100% locked timestamps check!
        for i in originalCues.indices {
            XCTAssertEqual(polished[i].startMs, originalCues[i].startMs, "Editorial polish MUST NEVER alter startMs")
            XCTAssertEqual(polished[i].endMs, originalCues[i].endMs, "Editorial polish MUST NEVER alter endMs")
        }
        XCTAssertEqual(sum1.modifiedCuesCount, 3)
        XCTAssertEqual(sum1.sourceFixedCount, 1)
        XCTAssertTrue(polished[0].isPolished)
        XCTAssertEqual(polished[0].targetText, "你刚才看到的动画短片《Itokiri》")
        XCTAssertEqual(polished[0].prePolishTargetText, "你刚才看到的是 Itokiri，我们的动画短片")
        XCTAssertEqual(polished[2].sourceText, "inside one ChatGPT chat.")
        XCTAssertEqual(polished[2].prePolishSourceText, "inside one chachapiti chat.")

        // Run 2 on identical input MUST hit cache ($0)
        let (_, sum2) = try await editorial.polishCues(
            project: project,
            cues: originalCues,
            glossary: GlossaryEntry.defaultStarterEntries,
            provider: .openAI,
            modelId: "gpt-6.2-sol",
            style: .cinemaFlow,
            fixObviousASRTypos: true,
            settings: settings
        )
        XCTAssertEqual(sum2.apiCalledChunks, 0)
        XCTAssertEqual(sum2.cacheHitChunks, 1)
        XCTAssertEqual(sum2.actualCostUSD, 0, accuracy: 0.000001)

        // Run 3 with fixObviousASRTypos = false MUST NOT touch sourceText even if model returns src!
        let (noSrcFix, sum3) = try await editorial.polishCues(
            project: project,
            cues: originalCues,
            glossary: GlossaryEntry.defaultStarterEntries,
            provider: .openAI,
            modelId: "gpt-6.2-sol",
            style: .cinemaFlow,
            fixObviousASRTypos: false,
            settings: settings
        )
        XCTAssertEqual(sum3.sourceFixedCount, 0)
        XCTAssertEqual(noSrcFix[2].sourceText, "inside one chachapiti chat.")
        XCTAssertNil(noSrcFix[2].prePolishSourceText)
    }

    // MARK: 16. Code Signing Inspector & Privacy Guard

    func testCodeSigningClassifierAndCurrentProcessInspection() {
        XCTAssertEqual(
            CodeSigningInspector.classifyCertificateSummary("Developer ID Application: Example Studio (TEST)"),
            .developerID
        )
        XCTAssertTrue(AppSigningKind.developerID.isStableForKeychain)

        XCTAssertEqual(
            CodeSigningInspector.classifyCertificateSummary("Apple Development: Dev User (TEST)"),
            .appleDevelopment
        )
        XCTAssertTrue(AppSigningKind.appleDevelopment.isStableForKeychain)

        XCTAssertEqual(
            CodeSigningInspector.classifyCertificateSummary("Biline Local Signer"),
            .localCertificate
        )
        XCTAssertTrue(AppSigningKind.localCertificate.isStableForKeychain)

        XCTAssertEqual(CodeSigningInspector.classifyCertificateSummary(""), .adHoc)
        XCTAssertFalse(AppSigningKind.adHoc.isStableForKeychain)
        XCTAssertFalse(AppSigningKind.unsigned.isStableForKeychain)

        let current = CodeSigningInspector.inspectCurrentApp()
        XCTAssertFalse(current.kind.displayTitle.contains("@"), "UI signing label must never expose personal email")
        XCTAssertFalse(current.kind.plainSummary.contains("@"), "UI signing summary must never expose personal email")
    }

    // MARK: 17. Forced Aligner (Word Anchors, Speech Islands, VAD Pause-Valley Chunking & Opening Gap Detector)

    func testForcedAlignerWordAnchorsSpeechIslandsAndOpeningGap() {
        // 1. Word-anchor alignment locks punctuated gpt-transcribe text onto millisecond anchors with zero drift
        let anchors: [WordTiming] = [
            WordTiming(word: "What", startMs: 15_800, endMs: 16_050),
            WordTiming(word: "you", startMs: 16_080, endMs: 16_250),
            WordTiming(word: "just", startMs: 16_280, endMs: 16_520),
            WordTiming(word: "saw", startMs: 16_550, endMs: 16_850),
            WordTiming(word: "used", startMs: 42_100, endMs: 42_400),
            WordTiming(word: "Kling", startMs: 42_450, endMs: 42_850),
            WordTiming(word: "4", startMs: 42_880, endMs: 43_050),
            WordTiming(word: "5", startMs: 43_080, endMs: 43_300),
            WordTiming(word: "inside", startMs: 43_350, endMs: 43_700),
            WordTiming(word: "chachapiti", startMs: 43_750, endMs: 44_300),
            WordTiming(word: "today", startMs: 44_350, endMs: 44_850),
        ]
        let punctuatedText = "What you just saw used Kling 4.5 inside ChatGPT today."
        let aligned = ForcedAligner.alignTokensToAnchors(
            transcriptText: punctuatedText,
            anchorWords: anchors,
            chunkDurationMs: 60_000
        )
        XCTAssertEqual(aligned.count, 10)
        XCTAssertEqual(aligned[0].word, "What")
        XCTAssertEqual(aligned[0].startMs, 15_800)
        // Verify 2-anchor merge ("4" + "5" -> "4.5") locks accurately after the 25s pause!
        XCTAssertEqual(aligned[6].word, "4.5")
        XCTAssertEqual(aligned[6].startMs, 42_880)
        XCTAssertEqual(aligned[6].endMs, 43_300)
        // Verify interior unmatched word ("ChatGPT" vs "chachapiti") stays strictly bounded between "inside" (43700) and "today." (44350)
        XCTAssertEqual(aligned[8].word, "ChatGPT")
        XCTAssertGreaterThanOrEqual(aligned[8].startMs, 43_700)
        XCTAssertLessThanOrEqual(aligned[8].endMs, 44_350)
        XCTAssertEqual(aligned[9].word, "today.")
        XCTAssertEqual(aligned[9].startMs, 44_350)

        // 2. Speech-island energy fallback skips dead silence and snaps text onto active vocal islands
        var energyBins = Array(repeating: Float(0.001), count: 250) // 25.0s @ 100ms bins
        for i in 100..<140 { energyBins[i] = 0.09 } // 10.0s - 14.0s active speech
        for i in 200..<240 { energyBins[i] = 0.11 } // 20.0s - 24.0s active speech

        let (islandWords, islandCues) = ForcedAligner.alignTranscriptToSpeechIslands(
            transcriptText: "First sentence spoken here. Second sentence spoken later.",
            energyBins: energyBins,
            binMs: 100,
            chunkDurationMs: 25_000,
            maxSourceChars: 46
        )
        XCTAssertFalse(islandWords.isEmpty)
        XCTAssertFalse(islandCues.isEmpty)
        XCTAssertGreaterThanOrEqual(islandWords.first?.startMs ?? 0, 9_800, "Must skip initial 10s dead silence")
        XCTAssertGreaterThanOrEqual(islandWords.last?.endMs ?? 0, 21_000, "Must distribute tail into second speech island")

        // 3. Audible opening gap detector: detects audible 0-15.8s anime intro, ignores dead silence
        let lateCue = [SubtitleCue(index: 1, startMs: 15_800, endMs: 18_500, sourceText: "What you just saw")]
        var audibleOpeningBins = Array(repeating: Float(0.06), count: 200)
        for i in 0..<25 { audibleOpeningBins[i] = 0.08 } // audible Japanese dialogue
        let detected = ForcedAligner.detectOpeningSpeechGap(cues: lateCue, energyBins: audibleOpeningBins, binMs: 100)
        XCTAssertEqual(detected?.startMs, 0)
        XCTAssertEqual(detected?.endMs, 15_800)

        var silentOpeningBins = Array(repeating: Float(0.08), count: 200)
        for i in 0..<158 { silentOpeningBins[i] = 0.001 } // pure silence before 15.8s
        let notDetected = ForcedAligner.detectOpeningSpeechGap(cues: lateCue, energyBins: silentOpeningBins, binMs: 100)
        XCTAssertNil(notDetected, "Dead silence before first cue should NOT trigger intro rescue")

        // 4. Pause-valley VAD chunk planner cuts near quiet valleys (~60s)
        var longEnergy = Array(repeating: Float(0.08), count: 1_800) // 180s
        for i in 570..<580 { longEnergy[i] = 0.001 }  // quiet pause at 57.0s-58.0s
        for i in 1180..<1190 { longEnergy[i] = 0.001 } // quiet pause at 118.0s-119.0s
        let chunks = ForcedAligner.planVADSpeechChunkRanges(totalDurationMs: 180_000, energyBins: longEnergy, binMs: 100)
        XCTAssertEqual(chunks.count, 3)
        XCTAssertGreaterThanOrEqual(chunks[0].endMs, 56_800)
        XCTAssertLessThanOrEqual(chunks[0].endMs, 58_200)
    }

    // MARK: 18. OpenAI gpt-transcribe HTTP 400 Negotiation, Strict Single-Line Splitting & Auto Intro Rescue

    func testOpenAIGptTranscribeNegotiationAndAutoIntroRescue() async throws {
        // Synthesize a lightweight 16-second audible 16kHz WAV file offline ($0)
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("biline_test_asr_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let wavURL = tmpDir.appendingPathComponent("mixed_intro.wav")
        let sampleRate: Double = 16_000
        let totalSeconds = 16.0
        let totalFrames = AVAudioFrameCount(sampleRate * totalSeconds)
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true)!
        // Finalize the WAV header before AVURLAsset reads it. An open WAV
        // can report zero duration and used to exercise the blind rescue path.
        try autoreleasepool {
            let audioFile = try AVAudioFile(forWriting: wavURL, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
            let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames)!
            buf.frameLength = totalFrames
            if let samples = buf.int16ChannelData?[0] {
                for i in 0..<Int(totalFrames) {
                    // Audible 440Hz tone throughout so opening 0-10s is genuinely audible
                    let val = sin(2.0 * .pi * 440.0 * Double(i) / sampleRate) * 0.25 * 32767.0
                    samples[i] = Int16(val)
                }
            }
            try audioFile.write(from: buf)
        }
        let profile = await ForcedAligner.extractAudioEnergyBins(from: wavURL)
        XCTAssertEqual(profile.durationMs, 16_000)
        XCTAssertEqual(profile.bins.count, 160)

        final class MockKeys: APIKeyStore, @unchecked Sendable {
            func saveKey(_ key: String, for provider: TranslationProvider) throws {}
            func loadKey(for provider: TranslationProvider) -> String? { "test-key-\(provider.rawValue)" }
            func deleteKey(for provider: TranslationProvider) throws {}
            func hasKey(for provider: TranslationProvider) -> Bool { true }
        }

        let transport = MockHTTPTransport { callIdx, req in
            let urlStr = req.url?.absoluteString ?? ""
            if urlStr.contains("/audio/transcriptions") {
                let bodyStr = req.httpBody.map { String(decoding: $0.prefix(1024), as: UTF8.self) } ?? ""
                // Simulate OpenAI rejecting verbose_json on gpt-transcribe with HTTP 400 -> must seamlessly negotiate diarized_json!
                if bodyStr.contains("verbose_json") {
                    let err = #"{"error":{"message":"response_format verbose_json not supported for gpt-transcribe"}}"#
                    return HTTPResponseData(statusCode: 400, body: Data(err.utf8))
                }
                // Simulate diarized_json returning an English body starting at 10.2s (skipping opening 0-10s Japanese!) + overlong 105-char line
                let payload = """
                {
                  "segments": [
                    {
                      "start": 10.2,
                      "end": 15.8,
                      "text": "What you just saw is Itokiri, our anime short made entirely with Kling 4.5 on Higgsfield inside one ChatGPT chat."
                    }
                  ]
                }
                """
                return HTTPResponseData(statusCode: 200, body: Data(payload.utf8))
            }
            if urlStr.contains("generativelanguage.googleapis.com") {
                // Automatic Gemini opening intro rescue on 00:00 -> 00:10.2!
                let gemResp: [String: Any] = [
                    "candidates": [[
                        "content": [
                            "parts": [[
                                "text": #"{"segments":[{"start_sec":0.3,"end_sec":2.7,"text":"わしらはいい人なんだ"},{"start_sec":6.8,"end_sec":9.1,"text":"逃げろ"}]}"#,
                            ]],
                        ],
                    ]],
                    "usageMetadata": ["promptTokenCount": 300, "candidatesTokenCount": 60],
                ]
                let data = try JSONSerialization.data(withJSONObject: gemResp)
                return HTTPResponseData(statusCode: 200, body: data)
            }
            XCTFail("Unexpected request #\(callIdx) to \(urlStr)")
            return HTTPResponseData(statusCode: 500, body: Data())
        }

        var settings = AppSettings()
        settings.openAIASRModel = "gpt-transcribe"
        settings.geminiASRModel = "gemini-3.8-flash"
        settings.autoRescueIntroGap = true
        settings.whisperCLIPath = "__disabled__"

        let result = try await TranscriptionService.transcribe(
            videoURL: wavURL,
            engine: .openAIWhisper,
            language: "auto",
            videoTitle: "How To Make Insane AI Anime",
            glossary: GlossaryEntry.defaultStarterEntries,
            settings: settings,
            preset: .warmAmberDefault,
            workingDir: tmpDir.appendingPathComponent("work", isDirectory: true),
            store: nil,
            keyStore: MockKeys(),
            transport: transport,
            reviewIntro: { offer in
                XCTAssertEqual(offer.provider, .gemini)
                XCTAssertEqual(offer.endMs, 10_200)
                return .approve(offer.id)
            }
        )

        // 1. Opening Japanese cues explicitly approved, rescued and prepended!
        XCTAssertEqual(result.rescuedIntroCueCount, 2)
        XCTAssertEqual(result.cues.first?.sourceText, "わしらはいい人なんだ")
        XCTAssertEqual(result.cues[1].sourceText, "逃げろ")
        XCTAssertLessThan(result.cues[1].endMs, 10_200)

        // 2. Overlong 115-char English line was split into clean single-line cues (each <= 46 chars)
        let englishCues = result.cues.dropFirst(2)
        XCTAssertGreaterThanOrEqual(englishCues.count, 3, "Long 115-char English block must split into crisp single lines")
        for c in englishCues {
            XCTAssertLessThanOrEqual(c.sourceText.count, SubtitleStylePreset.warmAmberDefault.maxSourceCharsPerLine)
            XCTAssertFalse(c.sourceText.contains("\n"))
        }

        // 3. Monotonic non-overlapping timeline across rescued intro + English body
        for i in 0..<(result.cues.count - 1) {
            XCTAssertLessThanOrEqual(result.cues[i].endMs, result.cues[i + 1].startMs)
        }
    }

    // MARK: 19. Strict Single-Line Sanitizer (Translation + Editorial + Multi-Pass Split)

    func testStrictSingleLineSanitizationAcrossPipelines() throws {
        XCTAssertEqual(SegmentationAndQC.sanitizeSingleLine("第一行\n第二行"), "第一行第二行")
        XCTAssertEqual(SegmentationAndQC.sanitizeSingleLine("Hello\r\n  world\nnow"), "Hello world now")

        let transJSON = #"{"items":[{"id":0,"zh":"第一句中文\n不小心换行了"}]}"#
        let parsedTrans = try TranslationPipeline.parseTranslatedItemsStatic(from: transJSON, expectedCount: 1, chunkIndex: 0)
        XCTAssertEqual(parsedTrans[0], "第一句中文不小心换行了")
        XCTAssertFalse(parsedTrans[0].contains("\n"))

        let edJSON = #"{"items":[{"id":0,"zh":"影视级顺句\n绝不折行","src":"Hello\nworld","changed":true,"note":"顺句\n压缩"}]}"#
        let parsedEd = try EditorialPolishPipeline.parseEditorialItems(from: edJSON, expectedCount: 1, chunkIndex: 0)
        XCTAssertEqual(parsedEd[0].zh, "影视级顺句绝不折行")
        XCTAssertEqual(parsedEd[0].src, "Hello world")
        XCTAssertFalse(parsedEd[0].zh.contains("\n"))

        let giantCue = SubtitleCue(
            index: 1,
            startMs: 0,
            endMs: 9_000,
            sourceText: "This is a deliberately very long English subtitle sentence that would otherwise wrap onto three ugly lines on screen unless iteratively split."
        )
        let splitCues = SegmentationAndQC.splitAllOverlongCues([giantCue], preset: .warmAmberDefault)
        XCTAssertGreaterThanOrEqual(splitCues.count, 4)
        for c in splitCues {
            XCTAssertLessThanOrEqual(c.sourceText.count, SubtitleStylePreset.warmAmberDefault.maxSourceCharsPerLine)
        }
    }

    // MARK: 20. 4K AV1 Quality Bitrate Floor & Delivery Preset Estimates

    func testRecommendedVideoBitrateFloorAndDeliveryEstimates() {
        let av1FourCC: FourCharCode = 0x61763031 // 'av01'
        // Exact regression check: 4K 24fps YouTube AV1 at 2.63 Mbps MUST NOT starve HW H.264/HEVC to ~3.5 Mbps!
        let h264Bps = SubtitleBurner.recommendedVideoBitrateBps(
            width: 3840,
            height: 2160,
            fps: 24.0,
            codec: .h264,
            sourceBitrateBps: 2_630_000,
            sourceCodecFourCC: av1FourCC,
            bitrateMultiplier: 1.0
        )
        let hevcBps = SubtitleBurner.recommendedVideoBitrateBps(
            width: 3840,
            height: 2160,
            fps: 24.0,
            codec: .hevc,
            sourceBitrateBps: 2_630_000,
            sourceCodecFourCC: av1FourCC,
            bitrateMultiplier: 1.0
        )
        XCTAssertGreaterThanOrEqual(h264Bps, 22_000_000, "4K24 HW H.264 must have transparent bitrate floor >= 22 Mbps")
        XCTAssertLessThanOrEqual(h264Bps, 28_000_000, "4K24 HW H.264 should not bloat low-bitrate YouTube AV1 to 40+ Mbps")
        XCTAssertGreaterThanOrEqual(hevcBps, 14_000_000, "4K24 HW HEVC must have transparent bitrate floor >= 14 Mbps")
        XCTAssertLessThanOrEqual(hevcBps, 18_000_000, "4K24 HW HEVC should stay compact (~15 Mbps) without multi-GB bloat")

        // Verify bitrate multiplier scales appropriately across 0.75 (省空间) < 1.0 (原画质) < 1.4 (极清母带)
        let hevcCompact = SubtitleBurner.recommendedVideoBitrateBps(width: 3840, height: 2160, fps: 24, codec: .hevc, sourceBitrateBps: 2_630_000, sourceCodecFourCC: av1FourCC, bitrateMultiplier: 0.75)
        let hevcMaster = SubtitleBurner.recommendedVideoBitrateBps(width: 3840, height: 2160, fps: 24, codec: .hevc, sourceBitrateBps: 2_630_000, sourceCodecFourCC: av1FourCC, bitrateMultiplier: 1.4)
        XCTAssertLessThan(hevcCompact, hevcBps)
        XCTAssertGreaterThan(hevcMaster, hevcBps)

        // Delivery preset time & size estimates across all 3 presets
        let estMP4 = SubtitleBurner.estimateBurn(width: 3840, height: 2160, fps: 24, durationSeconds: 600, preset: .universalMP4)
        let estHEVC = SubtitleBurner.estimateBurn(width: 3840, height: 2160, fps: 24, durationSeconds: 600, preset: .compactHEVC)
        let estProRes = SubtitleBurner.estimateBurn(width: 3840, height: 2160, fps: 24, durationSeconds: 600, preset: .resolveProResMOV)
        XCTAssertGreaterThan(estMP4.estimatedSecondsHigh, estMP4.estimatedSecondsLow)
        XCTAssertLessThan(estHEVC.estimatedFileSizeMB, estMP4.estimatedFileSizeMB)
        XCTAssertGreaterThan(estProRes.estimatedFileSizeMB, estMP4.estimatedFileSizeMB)
        XCTAssertEqual(estMP4.totalFrames, 14_400)
    }

    // MARK: 21. DaVinci Resolve Delivery Presets (Universal H.264 MP4 + ProRes 422 LT MOV)

    func testDaVinciCompatibleUniversalMP4AndProResMOVBurn() async throws {
        guard let ffmpeg = ShellRunner.locateBinary("ffmpeg") else {
            throw XCTSkip("ffmpeg not installed to synthesize test clip")
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("biline_resolve_burn_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let srcMP4 = tmpDir.appendingPathComponent("source_nle.mp4")
        let gen = try await ShellRunner.run(
            executable: ffmpeg,
            arguments: [
                "-y",
                "-f", "lavfi", "-i", "testsrc2=s=1280x720:r=24:d=1.5",
                "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=44100:duration=1.5",
                "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest",
                srcMP4.path
            ],
            timeoutSeconds: 30
        )
        XCTAssertEqual(gen.exitCode, 0, "Synthetic test clip failed: \(gen.stderr)")

        let cues = [
            SubtitleCue(index: 1, startMs: 100, endMs: 1400, sourceText: "DaVinci Resolve 48kHz delivery check", targetText: "达芬奇兼容交付预设自检")
        ]

        // 1. Universal MP4 (H.264 + normalized 48kHz stereo AAC)
        let outMP4 = tmpDir.appendingPathComponent("out_universal.mp4")
        let resMP4 = try await SubtitleBurner.burnHardSubtitlesNative(
            sourceVideoURL: srcMP4,
            outputVideoURL: outMP4,
            cues: cues,
            preset: .warmAmberDefault,
            mode: .bilingual,
            codec: .h264,
            options: BurnCustomOptions(bitrateMultiplier: 1.0, normalizeAudioForNLE: true)
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: outMP4.path))
        XCTAssertGreaterThanOrEqual(resMP4.frameCount, 30)
        XCTAssertTrue(resMP4.audioStrategy.contains("AAC"))

        let mp4Asset = AVURLAsset(url: outMP4)
        let mp4V = try await mp4Asset.loadTracks(withMediaType: .video)
        let mp4A = try await mp4Asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(mp4V.count, 1)
        XCTAssertEqual(mp4A.count, 1)

        // 2. DaVinci Master MOV (ProRes 422 LT + 48kHz 16-bit stereo LPCM)
        let outMOV = tmpDir.appendingPathComponent("out_prores.mov")
        let resMOV = try await SubtitleBurner.burnHardSubtitlesNative(
            sourceVideoURL: srcMP4,
            outputVideoURL: outMOV,
            cues: cues,
            preset: .warmAmberDefault,
            mode: .bilingual,
            codec: .prores422LT,
            options: BurnCustomOptions(bitrateMultiplier: 1.0, normalizeAudioForNLE: true)
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: outMOV.path))
        XCTAssertGreaterThanOrEqual(resMOV.frameCount, 30)
        XCTAssertTrue(resMOV.audioStrategy.contains("LPCM"))

        let movAsset = AVURLAsset(url: outMOV)
        let movV = try await movAsset.loadTracks(withMediaType: .video)
        let movA = try await movAsset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(movV.count, 1)
        XCTAssertEqual(movA.count, 1)
    }

    // MARK: 22. Open-Source Sanitized Starter Glossaries & Subtitle Edit Settings Parser

    func testSanitizedPublicStarterGlossariesAndSubtitleEditParser() throws {
        let packs = DefaultGlossaries.publicStarterPacks
        let entries = DefaultGlossaries.publicStarterEntries
        XCTAssertEqual(packs.count, 3)
        XCTAssertGreaterThanOrEqual(entries.count, 100)

        let packIds = Set(packs.map(\.id))
        for e in entries {
            XCTAssertTrue(packIds.contains(e.packId), "Entry \(e.sourceTerm) references unknown pack \(e.packId)")
            let combined = "\(e.sourceTerm) \(e.targetTerm) \(e.notes)".lowercased()
            XCTAssertFalse(combined.contains("@gmail"), "Starter glossary must not contain personal email")
            XCTAssertFalse(combined.contains("/users/"), "Starter glossary must not contain local paths")
            XCTAssertFalse(combined.contains("sk-proj"), "Starter glossary must not contain secrets")
        }

        // Parse a synthetic Subtitle Edit Settings.json payload
        let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent("se_settings_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        let sampleSE: [String: Any] = [
            "AutoTranslate": [
                "LlamaCppAdvanced": [
                    "Glossary": "Seedance=Seedance\nDaVinci Resolve=达芬奇\n# comment\nKling 4.5=可灵 4.5\nSeedance=DuplicateIgnored"
                ]
            ]
        ]
        try JSONSerialization.data(withJSONObject: sampleSE).write(to: tmpFile)
        let parsed = try DefaultGlossaries.parseSubtitleEditSettingsJSON(at: tmpFile, targetPackId: "pack_test")
        XCTAssertEqual(parsed.count, 3)
        XCTAssertEqual(parsed[0].sourceTerm, "Seedance")
        XCTAssertEqual(parsed[0].policy, .keepOriginal)
        XCTAssertEqual(parsed[1].targetTerm, "达芬奇")
        XCTAssertEqual(parsed[1].policy, .forceTranslate)
        XCTAssertEqual(parsed[2].packId, "pack_test")
    }

    // MARK: 23. Opt-In Offline 4K AV1 Quality Benchmark (Zero API Cost)

    func testOffline4KAV1QualityProofWhenRequested() async throws {
        guard let clipPath = ProcessInfo.processInfo.environment["BILINE_BENCH_4K_CLIP"],
              !clipPath.isEmpty,
              FileManager.default.fileExists(atPath: clipPath),
              let outDirPath = ProcessInfo.processInfo.environment["BILINE_BENCH_OUT_DIR"],
              !outDirPath.isEmpty else {
            throw XCTSkip("Skipped by default; set BILINE_BENCH_4K_CLIP & BILINE_BENCH_OUT_DIR for offline 4K quality proof.")
        }
        let srcURL = URL(fileURLWithPath: clipPath)
        let outDir = URL(fileURLWithPath: outDirPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let cues = [
            SubtitleCue(index: 1, startMs: 3500, endMs: 6500, sourceText: "Dark anime combat quality verification", targetText: "4K 暗场动画高码率无损感烧录实测")
        ]

        let h264Out = outDir.appendingPathComponent("bench_new_h264.mp4")
        let h264Res = try await SubtitleBurner.burnHardSubtitlesNative(
            sourceVideoURL: srcURL,
            outputVideoURL: h264Out,
            cues: cues,
            preset: .warmAmberDefault,
            mode: .bilingual,
            codec: .h264,
            options: BurnCustomOptions(bitrateMultiplier: 1.0, normalizeAudioForNLE: true)
        )
        print("[BENCH-4K] H.264 OK: frames=\(h264Res.frameCount), elapsed=\(String(format: "%.2f", h264Res.elapsedSeconds))s, audio=\(h264Res.audioStrategy)")

        let hevcOut = outDir.appendingPathComponent("bench_new_hevc.mp4")
        let hevcRes = try await SubtitleBurner.burnHardSubtitlesNative(
            sourceVideoURL: srcURL,
            outputVideoURL: hevcOut,
            cues: cues,
            preset: .warmAmberDefault,
            mode: .bilingual,
            codec: .hevc,
            options: BurnCustomOptions(bitrateMultiplier: 1.0, normalizeAudioForNLE: true)
        )
        print("[BENCH-4K] HEVC OK: frames=\(hevcRes.frameCount), elapsed=\(String(format: "%.2f", hevcRes.elapsedSeconds))s, audio=\(hevcRes.audioStrategy)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: h264Out.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: hevcOut.path))
    }
}
