#if BILINE_OFFLINE_TESTS
import XCTest
import Foundation
import AVFoundation
import BilineCore
@testable import Biline

// MARK: - Subtitle Automation & Review Efficiency Regression Suite (P0-1/2/3, P1-1/2, P2)

private final class ScriptedMockTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let handler: @Sendable (Int, URLRequest) throws -> HTTPResponseData
    private var _callCount: Int = 0
    private var _capturedBodies: [String] = []

    var callCount: Int { lock.withLock { _callCount } }
    var capturedBodies: [String] { lock.withLock { _capturedBodies } }

    init(handler: @escaping @Sendable (Int, URLRequest) throws -> HTTPResponseData) {
        self.handler = handler
    }

    private func recordRequest(_ request: URLRequest) -> Int {
        lock.withLock {
            _callCount += 1
            if let data = request.httpBody {
                _capturedBodies.append(String(decoding: data, as: UTF8.self))
            } else {
                _capturedBodies.append("")
            }
            return _callCount
        }
    }

    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        let index = recordRequest(request)
        return try handler(index, request)
    }
}

final class HiggsfieldOptimizationRegressionTests: XCTestCase {

    // Synthesizes a local 16kHz mono WAV containing speech-like formant bursts, spray hiss noise, and flat BGM pad
    private func makeSyntheticAcousticFixtureWAV(durationSec: Double = 28.0) throws -> (dir: URL, wavURL: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BilineGapFixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let wavURL = dir.appendingPathComponent("synthetic_timeline.wav")
        let sr = 16_000.0
        let totalFrames = AVAudioFrameCount(durationSec * sr)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sr, channels: 1, interleaved: true))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames))
        buffer.frameLength = totalFrames
        let dst = try XCTUnwrap(buffer.int16ChannelData?[0])

        var lcg: UInt64 = 0x1234_5678_9ABC_DEF0
        func nextNoise() -> Double {
            lcg = lcg &* 6364136223846793005 &+ 1442695040888963407
            let u = Double((lcg >> 33) & 0x7FFF_FFFF) / Double(0x7FFF_FFFF)
            return u * 2.0 - 1.0
        }

        for i in 0..<Int(totalFrames) {
            let t = Double(i) / sr
            var sample = 0.0

            // Existing cue anchors (0.1–1.8s, 7.0–9.6s, 15.0–16.6s, 21.0–22.6s, 27.0–27.8s)
            // Plus TWO missed dialogue gaps: [2.2s–6.4s] and [10.2s–14.4s]
            let inSpeechAnchor = (t >= 0.1 && t <= 1.8) || (t >= 7.0 && t <= 9.6)
                || (t >= 15.0 && t <= 16.6) || (t >= 21.0 && t <= 22.6) || (t >= 27.0 && t <= 27.8)
            let inMissedSpeechGap = (t >= 2.3 && t <= 6.2) || (t >= 10.4 && t <= 14.2)

            if inSpeechAnchor || inMissedSpeechGap {
                // Syllabic amplitude modulation (3.6 Hz syllables with natural pauses) + low-ZCR vocal formants (240 Hz + 520 Hz)
                let syllableGate = max(0.0, sin(2.0 * .pi * 3.4 * t))
                let phraseGate = sin(2.0 * .pi * 0.75 * t) > -0.45 ? 1.0 : 0.06
                let env = 0.42 * syllableGate * phraseGate
                sample = env * (0.68 * sin(2.0 * .pi * 240.0 * t) + 0.32 * sin(2.0 * .pi * 520.0 * t))
            } else if t >= 17.0 && t <= 20.4 {
                // Control scene 1: High-frequency spray / dishwashing friction hiss (high ZCR, high first-diff ratio)
                let raw = nextNoise()
                sample = 0.28 * raw * sin(2.0 * .pi * 3_500.0 * t)
            } else if t >= 23.0 && t <= 26.5 {
                // Control scene 2: Flat steady low-amplitude UI / BGM pad (CV < 0.20, below foreground vocal peak)
                sample = 0.035 * sin(2.0 * .pi * 310.0 * t)
            }

            let clamped = max(-0.98, min(0.98, sample))
            dst[i] = Int16((clamped * 32767.0).rounded())
        }

        let file = try AVAudioFile(forWriting: wavURL, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        try file.write(from: buffer)
        return (dir, wavURL)
    }

    // MARK: P0-1 Suspected Gap Detection, Control Rejection, Dedup & Sub-Interval Rescue

    @MainActor
    func testP0_1_SuspectedGapDetectionControlRejectionDedupAndSubIntervalRescue() async throws {
        let (dir, wavURL) = try makeSyntheticAcousticFixtureWAV()
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }

        let initialCues: [SubtitleCue] = [
            SubtitleCue(index: 1, startMs: 100, endMs: 1_800, sourceText: "Intro hook line.", targetText: "开场第一句。", polishNote: "初审"),
            SubtitleCue(index: 2, startMs: 7_000, endMs: 9_600, sourceText: "Back to tutorial.", targetText: "回到教程正文。", polishNote: "初审"),
            SubtitleCue(index: 3, startMs: 15_000, endMs: 16_600, sourceText: "Before spray demo.", targetText: "喷雾演示前。", polishNote: "初审"),
            SubtitleCue(index: 4, startMs: 21_000, endMs: 22_600, sourceText: "Before UI demo.", targetText: "界面演示前。", polishNote: "初审"),
            SubtitleCue(index: 5, startMs: 27_000, endMs: 27_800, sourceText: "Closing line.", targetText: "收尾句。", polishNote: "初审"),
        ]
        let untouchedSnapshots = initialCues

        let profile = await TimelineGapDetector.extractAcousticProfile(from: wavURL, binMs: 50)
        let gaps = TimelineGapDetector.detectGaps(cues: initialCues, profileBins: profile.bins, binMs: 50, totalDurationMs: profile.durationMs)

        let dialogueGaps = gaps.filter { $0.classification == .suspectedDialogue }
        let ambientGaps = gaps.filter { $0.classification == .ambientOrBGM }
        XCTAssertEqual(dialogueGaps.count, 2, "Both real speech gaps [1.8–7.0s] and [9.6–15.0s] must be flagged as suspected dialogue")
        XCTAssertTrue(dialogueGaps.contains { $0.gapStartMs == 1_800 && $0.gapEndMs == 7_000 })
        XCTAssertTrue(dialogueGaps.contains { $0.gapStartMs == 9_600 && $0.gapEndMs == 15_000 })
        XCTAssertEqual(ambientGaps.count, 2, "Spray hiss [16.6–21.0s] and flat BGM [22.6–27.0s] must be classified as ambient/BGM")

        let store = try SQLiteStore(path: ":memory:")
        let keys = InMemoryAPIKeyStore(initial: [.gemini: "fixture-gemini-key"])
        let transport = ScriptedMockTransport { call, _ in
            let segJSON: String
            switch call {
            case 1:
                // English + Korean + non-speech hallucination tag `[Music]`
                segJSON = #"{"segments":[{"start_sec":0.30,"end_sec":1.80,"text":"Look at this glow."},{"start_sec":2.10,"end_sec":3.20,"text":"딱 한 방울만."},{"start_sec":3.40,"end_sec":4.10,"text":"[Music]"}]}"#
            case 2:
                // Japanese + English
                segJSON = #"{"segments":[{"start_sec":0.25,"end_sec":2.40,"text":"このツヤ見て。たった一滴。"},{"start_sec":2.60,"end_sec":4.00,"text":"Works in seconds."}]}"#
            default:
                // Shortened sub-interval active re-transcription
                segJSON = #"{"segments":[{"start_sec":0.15,"end_sec":1.05,"text":"딱 한 방울만!"}]}"#
            }
            let payload: [String: Any] = [
                "candidates": [["content": ["parts": [["text": segJSON]]]]],
                "usageMetadata": ["promptTokenCount": 220, "candidatesTokenCount": 75],
            ]
            let body = try JSONSerialization.data(withJSONObject: payload)
            return HTTPResponseData(statusCode: 200, body: body)
        }

        let state = AppState(store: store, keyStore: keys, transport: transport)
        var project = BilineProject(
            title: "Multilingual Ad Montage Test",
            videoPath: wavURL.path,
            width: 3840,
            height: 2160,
            fps: 24.0,
            durationSeconds: 28.0
        )
        project.plan[.transcribe] = .completed(summary: "初始转写")
        _ = try store.saveProjectSnapshot(project, cues: initialCues, creating: true)
        XCTAssertTrue(state.openProject(project))

        // 1. Run batch rescue on both suspected dialogue intervals
        let firstRun = await state.runBatchGapRetranscription(
            intervals: [(2_000, 6_800), (9_800, 14_800)],
            engine: .geminiAPI,
            language: "auto",
            autoChainLocalPolish: false
        )
        XCTAssertEqual(firstRun.insertedCues.count, 4, "Hallucinated [Music] tag must be stripped, keeping 4 real multilingual lines")
        XCTAssertEqual(firstRun.skippedDuplicateCount, 0)
        XCTAssertEqual(transport.callCount, 2)
        XCTAssertTrue(state.cues.contains { $0.sourceText == "딱 한 방울만." }, "Original Korean script must be preserved")
        XCTAssertTrue(state.cues.contains { $0.sourceText == "このツヤ見て。たった一滴。" }, "Original Japanese script must be preserved")

        // Verify outside cues keep exact UUID, text, translation, timestamps, and .aiPolished status!
        for orig in untouchedSnapshots {
            let found = try XCTUnwrap(state.cues.first { $0.id == orig.id })
            XCTAssertEqual(found.startMs, orig.startMs)
            XCTAssertEqual(found.endMs, orig.endMs)
            XCTAssertEqual(found.sourceText, orig.sourceText)
            XCTAssertEqual(found.targetText, orig.targetText)
            XCTAssertTrue(found.isPolished)
        }

        // 2. Identical completed intervals must NOT re-send
        let duplicateRun = await state.runBatchGapRetranscription(
            intervals: [(2_000, 6_800), (9_800, 14_800)],
            engine: .geminiAPI,
            language: "auto",
            autoChainLocalPolish: false
        )
        XCTAssertEqual(duplicateRun.insertedCues.count, 0)
        XCTAssertEqual(duplicateRun.skippedDuplicateCount, 2)
        XCTAssertEqual(transport.callCount, 2, "Identical completed gap rescue must never re-issue API calls")

        // 3. Actively shortened sub-interval IS allowed and billed separately
        let shortenedRun = await state.runBatchGapRetranscription(
            intervals: [(4_000, 5_300)],
            engine: .geminiAPI,
            language: "ko",
            autoChainLocalPolish: false
        )
        XCTAssertEqual(shortenedRun.insertedCues.count, 1)
        XCTAssertEqual(shortenedRun.skippedDuplicateCount, 0)
        XCTAssertEqual(transport.callCount, 3)
        XCTAssertTrue(state.cues.contains { $0.sourceText == "딱 한 방울만!" })
    }

    // MARK: P0-2 Smart Fragment Merge, Seam Punctuation, Competing Neighbor Guard & Persistent Undo

    @MainActor
    func testP0_2_SmartCueMergerJoinRulesCompetingGuardAndPersistentUndo() throws {
        let cues: [SubtitleCue] = [
            // Pair A: 0.20s "So," lead-in
            SubtitleCue(index: 1, startMs: 99_900, endMs: 100_100, sourceText: "So,", targetText: "所以", polishNote: "已审"),
            SubtitleCue(index: 2, startMs: 100_160, endMs: 102_400, sourceText: "I built a clean workflow.", targetText: "我搭了一套干净流程。", polishNote: "已审"),
            // Pair B: Split proper noun "Ad" + "Multiplier."
            SubtitleCue(index: 3, startMs: 73_930, endMs: 75_300, sourceText: "Inside the new Ad", targetText: "在全新的广告", polishNote: "已审"),
            SubtitleCue(index: 4, startMs: 75_350, endMs: 77_400, sourceText: "Multiplier.", targetText: "倍增器里。", polishNote: "已审"),
            // Pair C: 0.28s "Friday." trailing fragment — must NOT produce "约会，，周五"
            SubtitleCue(index: 5, startMs: 500_760, endMs: 504_180, sourceText: "Her friend Lucy has a date with this guy", targetText: "她朋友露西要跟这男的约会，", polishNote: "已审"),
            SubtitleCue(index: 6, startMs: 504_220, endMs: 504_500, sourceText: "Friday.", targetText: "周五。", polishNote: "已审"),
            // Pair D: 1.05s long pause between micro-sentences — manualOptional, NOT auto-preselected
            SubtitleCue(index: 7, startMs: 318_690, endMs: 319_200, sourceText: "See that shine?", targetText: "看见光泽没？", polishNote: "已审"),
            SubtitleCue(index: 8, startMs: 320_250, endMs: 320_760, sourceText: "Just one drop.", targetText: "就一滴。", polishNote: "已审"),
            // Guard E: Korean -> English script switch must NOT merge
            SubtitleCue(index: 9, startMs: 600_000, endMs: 600_450, sourceText: "딱 한 방울만.", targetText: "只要一滴。", polishNote: "已审"),
            SubtitleCue(index: 10, startMs: 600_500, endMs: 601_900, sourceText: "Now let's edit.", targetText: "现在开始剪辑。", polishNote: "已审"),
            // Guard F: Competing triplet (11, 12, 13) — must NOT auto-chain all three!
            SubtitleCue(index: 11, startMs: 700_000, endMs: 700_400, sourceText: "Wait,", targetText: "等等，", polishNote: "已审"),
            SubtitleCue(index: 12, startMs: 700_450, endMs: 700_850, sourceText: "look at", targetText: "看看", polishNote: "已审"),
            SubtitleCue(index: 13, startMs: 700_900, endMs: 702_200, sourceText: "this frame.", targetText: "这一帧。", polishNote: "已审"),
        ].sorted { $0.startMs < $1.startMs }.enumerated().map { idx, c in
            var copy = c; copy.index = idx + 1; return copy
        }

        let dbURL = FileManager.default.temporaryDirectory.appendingPathComponent("BilineMergeUndo-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.trashItem(at: dbURL, resultingItemURL: nil) }
        let store = try SQLiteStore(path: dbURL.path)
        let project = BilineProject(title: "Smart Merge Test", width: 3840, height: 2160, fps: 24.0, durationSeconds: 710.0)
        _ = try store.saveProjectSnapshot(project, cues: cues, creating: true)

        let state = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        XCTAssertTrue(state.openProject(project))
        state.refreshSmartMergeProposals()
        let proposals = state.smartMergeProposals

        // Verify Friday. join has ZERO double commas
        let fridayProp = try XCTUnwrap(proposals.first { $0.rightSource == "Friday." })
        XCTAssertFalse(fridayProp.mergedTarget.contains("，，"), "Merged target must never contain double commas: \(fridayProp.mergedTarget)")
        XCTAssertEqual(fridayProp.mergedTarget, "她朋友露西要跟这男的约会，周五。")
        XCTAssertTrue(fridayProp.isPreselectedByDefault)

        // Verify Ad + Multiplier. is recommended
        let adMultProp = try XCTUnwrap(proposals.first { $0.rightSource == "Multiplier." })
        XCTAssertEqual(adMultProp.mergedSource, "Inside the new Ad Multiplier.")
        XCTAssertEqual(adMultProp.tier, .recommended)

        // Verify 1.05s pause pair is manualOptional (NOT force-merged by default!)
        let longPauseProp = try XCTUnwrap(proposals.first { $0.startMs == 318_690 && $0.endMs == 320_760 })
        XCTAssertEqual(longPauseProp.tier, .manualOptional)
        XCTAssertFalse(longPauseProp.isPreselectedByDefault)

        // Verify Korean -> English switch was rejected
        XCTAssertFalse(proposals.contains { $0.leftSource.contains("딱") || $0.rightSource.contains("딱") })

        // Verify competing triplet has at most 1 preselected pair (the other is .competingAlternative)
        let tripletPreselected = proposals.filter { $0.startMs >= 700_000 && $0.isPreselectedByDefault }
        let tripletCompeting = proposals.filter { $0.startMs >= 700_000 && $0.tier == .competingAlternative }
        XCTAssertEqual(tripletPreselected.count, 1)
        XCTAssertEqual(tripletCompeting.count, 1)

        // Apply recommended + manually chosen 1.05s pair
        var chosenIds = Set(proposals.filter(\.isPreselectedByDefault).map(\.id))
        chosenIds.insert(longPauseProp.id)
        let mergedCount = state.applySmartMergeBatch(acceptedPairIds: chosenIds)
        XCTAssertEqual(mergedCount, 5)
        XCTAssertEqual(state.cues.count, cues.count - 5)

        // Untouched cues keep .aiPolished; merged cues become .needsPolishReview
        XCTAssertEqual(state.pendingModifiedReviewIndices.count, 5)
        XCTAssertEqual(state.polishedCueCount, cues.count - 10)

        // Reopen from disk in a brand-new AppState instance and verify undo history survived!
        let reopenedState = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        XCTAssertTrue(reopenedState.openProject(project))
        XCTAssertEqual(reopenedState.cues.count, cues.count - 5)
        XCTAssertTrue(reopenedState.canUndoCueBatchOperation)
        XCTAssertTrue(reopenedState.undoLastCueBatchOperation())
        XCTAssertEqual(reopenedState.cues.count, cues.count)
        XCTAssertEqual(reopenedState.cues.map(\.sourceText), cues.map(\.sourceText))
        XCTAssertEqual(reopenedState.polishedCueCount, cues.count)
    }

    // MARK: P0-3 Search-Active Editing Stability (Typing, Paste, CUA Write, Esc Cancel, Reopen, Export)

    @MainActor
    func testP0_3_SearchActiveEditingPreservesFullTextAcrossTypingPasteCUACancelAndExport() throws {
        let dbURL = FileManager.default.temporaryDirectory.appendingPathComponent("BilineSearchEdit-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.trashItem(at: dbURL, resultingItemURL: nil) }
        let store = try SQLiteStore(path: dbURL.path)

        let fixtureCues: [SubtitleCue] = [
            SubtitleCue(index: 1, startMs: 14_040, endMs: 15_700, sourceText: "wild berries extract", targetText: "野生莓果精华"),
            SubtitleCue(index: 2, startMs: 15_820, endMs: 17_000, sourceText: "딱 한 방울만.", targetText: "只需轻轻一滴。"),
            SubtitleCue(index: 3, startMs: 143_970, endMs: 146_800, sourceText: "Testing Muse Video 2 today.", targetText: "今天实测 Muse Video 2。"),
            SubtitleCue(index: 4, startMs: 304_050, endMs: 307_200, sourceText: "Launch Ad Multiplier now.", targetText: "现在打开 Ad Multiplier。"),
        ]
        let project = BilineProject(title: "Search Edit Stability", durationSeconds: 320.0)
        _ = try store.saveProjectSnapshot(project, cues: fixtureCues, creating: true)

        let state = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        XCTAssertTrue(state.openProject(project))

        // Case 1 (#7 berries @ 00:14.040): Char-by-char typing replacing search keyword on first character!
        let cue1Id = fixtureCues[0].id
        state.searchText = "berries"
        XCTAssertEqual(state.filteredCues.map(\.id), [cue1Id])
        state.selectedCueId = cue1Id
        state.beginInlineCueEdit(id: cue1Id)
        let typedTarget = "Organic raspberry serum"
        var buffer = ""
        for ch in typedTarget {
            buffer.append(ch)
            state.updateCueTextInline(id: cue1Id, sourceText: buffer)
            XCTAssertTrue(state.filteredCues.contains { $0.id == cue1Id }, "Active editing row must stay mounted even after 'berries' disappears on char #1")
        }
        state.commitInlineCueEdit(id: cue1Id, clearPins: true)
        XCTAssertTrue(state.filteredCues.isEmpty, "Filter refreshes only AFTER commit")
        state.searchText = ""
        XCTAssertEqual(state.cues[0].sourceText, typedTarget)

        // Case 2 (#8 Korean @ 00:15.820): Full-string paste on target translation while filtered by Korean
        let cue2Id = fixtureCues[1].id
        state.searchText = "방울만"
        XCTAssertEqual(state.filteredCues.map(\.id), [cue2Id])
        state.beginInlineCueEdit(id: cue2Id)
        state.updateCueTextInline(id: cue2Id, sourceText: "단 한 방울로 끝.", targetText: "只要一滴就够了。")
        XCTAssertEqual(state.filteredCues.map(\.id), [cue2Id])
        state.commitInlineCueEdit(id: cue2Id, clearPins: true)
        state.searchText = ""

        // Case 3 (#71 Muse Video 2 @ 02:23.970): CUA AXValue direct write WITHOUT prior focus notification
        let cue3Id = fixtureCues[2].id
        state.searchText = "Muse Video 2"
        XCTAssertEqual(state.filteredCues.map(\.id), [cue3Id])
        state.updateCueTextInline(id: cue3Id, sourceText: "Testing Higgsfield Soul 2.0 today.", targetText: "今天实测 Higgsfield Soul 2.0。")
        XCTAssertTrue(state.filteredCues.contains { $0.id == cue3Id }, "CUA direct write must pin row by stable UUID")
        // Switch row directly without pressing Return -> auto-commits & preserves full text without touching neighbor!
        state.selectedCueId = fixtureCues[3].id
        state.searchText = ""

        // Case 4 (#149 Ad Multiplier @ 05:04.050): Esc cancel restores original text, then committed edit saves full text
        let cue4Id = fixtureCues[3].id
        state.searchText = "Ad Multiplier"
        state.selectedCueId = cue4Id
        state.beginInlineCueEdit(id: cue4Id)
        state.updateCueTextInline(id: cue4Id, sourceText: "BROKEN PARTIAL")
        state.cancelInlineCueEdit(id: cue4Id)
        XCTAssertEqual(state.cues[3].sourceText, "Launch Ad Multiplier now.", "Esc cancel must restore exact original value")

        state.beginInlineCueEdit(id: cue4Id)
        state.updateCueTextInline(id: cue4Id, sourceText: "Scale with Ad Multiplier Studio.", targetText: "用 Ad Multiplier 批量放大产能。")
        state.commitInlineCueEdit(id: cue4Id, clearPins: true)
        state.searchText = ""

        // Verify reopen & SRT export consistency across all 4 rows
        let reopened = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        XCTAssertTrue(reopened.openProject(project))
        XCTAssertEqual(reopened.cues[0].sourceText, "Organic raspberry serum")
        XCTAssertEqual(reopened.cues[1].sourceText, "단 한 방울로 끝.")
        XCTAssertEqual(reopened.cues[1].targetText, "只要一滴就够了。")
        XCTAssertEqual(reopened.cues[2].sourceText, "Testing Higgsfield Soul 2.0 today.")
        XCTAssertEqual(reopened.cues[3].sourceText, "Scale with Ad Multiplier Studio.")

        let srt = SubtitleCodec.exportSRT(cues: reopened.cues, mode: .bilingual)
        XCTAssertTrue(srt.contains("Organic raspberry serum"))
        XCTAssertTrue(srt.contains("단 한 방울로 끝."))
        XCTAssertTrue(srt.contains("Testing Higgsfield Soul 2.0 today."))
        XCTAssertTrue(srt.contains("Scale with Ad Multiplier Studio."))
    }

    // MARK: P1-1 Targeted Delta Re-Polish, Read-Only Context & Idempotent Disconnect Recovery

    @MainActor
    func testP1_1_TargetedDeltaPolishSubmitsOnlyDeltaWithReadOnlyContextAndDisconnectResume() async throws {
        let dbFile = FileManager.default.temporaryDirectory.appendingPathComponent("BilineP1Delta-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.trashItem(at: dbFile, resultingItemURL: nil) }
        let store = try SQLiteStore(path: dbFile.path)
        let keys = InMemoryAPIKeyStore(initial: [.gemini: "fixture-key"])

        // 24 cues total: 10 untouched .aiPolished + 12 newly rescued untranslated + 2 merged .needsPolishReview = 14 delta cues (2 chunks @ windowSize=12)
        var cues: [SubtitleCue] = (0..<24).map { i in
            SubtitleCue(
                index: i + 1,
                startMs: i * 2_000,
                endMs: i * 2_000 + 1_600,
                sourceText: "Polished line \(i + 1).",
                targetText: "已审校第 \(i + 1) 句。",
                polishNote: "首轮已审"
            )
        }
        for k in 2..<14 {
            cues[k] = SubtitleCue(
                index: k + 1,
                startMs: k * 2_000,
                endMs: k * 2_000 + 1_600,
                sourceText: "Newly rescued ad line \(k).",
                targetText: "",
                reviewStateOverride: .untranslated
            )
        }
        cues[18] = SmartCueMerger.mergePair(
            cues[18],
            SubtitleCue(index: 98, startMs: 37_650, endMs: 37_920, sourceText: "Friday.", targetText: "周五。", polishNote: "首轮已审")
        )
        cues[22] = SmartCueMerger.mergePair(
            cues[22],
            SubtitleCue(index: 99, startMs: 45_650, endMs: 45_920, sourceText: "now.", targetText: "现在。", polishNote: "首轮已审")
        )

        let unchangedTarget22 = cues[22].targetText
        let project = BilineProject(title: "Delta Review Test", activeProvider: .gemini, activeModelId: "gemini-4-neon")
        _ = try store.saveProjectSnapshot(project, cues: cues, creating: true)

        let transport = ScriptedMockTransport { call, _ in
            if call == 1 {
                // Chunk 1 (12 untranslated cues: indices 2..<14) succeeds and checkpoints to SQLite!
                let itemsObj: [[String: Any]] = (0..<12).map { idx in
                    ["id": idx, "zh": "补译广告第 \(idx + 1) 句。", "src": "", "changed": true, "note": "补译新增句"]
                }
                let innerData = try JSONSerialization.data(withJSONObject: ["items": itemsObj])
                let text = String(decoding: innerData, as: UTF8.self)
                let payload: [String: Any] = [
                    "candidates": [["content": ["parts": [["text": text]]]]],
                    "usageMetadata": ["promptTokenCount": 420, "candidatesTokenCount": 180],
                ]
                return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: payload))
            } else if call == 2 {
                // Chunk 2 (2 merged cues: indices [18, 22]) hits simulated network drop!
                throw URLError(.networkConnectionLost)
            } else {
                // App restart & resume ONLY submits the remaining 2 merged cues [18, 22] (1 changed, 1 unchanged)
                let itemsObj: [[String: Any]] = [
                    ["id": 0, "zh": "已审校第 19 句（周五顺排）。", "src": "", "changed": true, "note": "合并句顺语序"],
                    ["id": 1, "zh": unchangedTarget22, "src": "", "changed": false, "note": ""],
                ]
                let innerData = try JSONSerialization.data(withJSONObject: ["items": itemsObj])
                let text = String(decoding: innerData, as: UTF8.self)
                let payload: [String: Any] = [
                    "candidates": [["content": ["parts": [["text": text]]]]],
                    "usageMetadata": ["promptTokenCount": 310, "candidatesTokenCount": 85],
                ]
                return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: payload))
            }
        }

        let state = AppState(store: store, keyStore: keys, transport: transport)
        XCTAssertTrue(state.openProject(project))
        XCTAssertEqual(state.polishedCueCount, 10, "10 untouched cues must keep .aiPolished")
        let initialDelta = state.pendingDeltaReviewIndices
        XCTAssertEqual(initialDelta.count, 14, "Only 12 untranslated + 2 merged cues enter delta review")

        let pipeline = EditorialPolishPipeline(store: store, keyStore: keys, transport: transport)
        let prePolishSnapshot = state.cues

        // 1. Run full 14-cue delta (2 chunks @ windowSize=12); Chunk 1 commits to SQLite, Chunk 2 throws disconnect
        do {
            _ = try await pipeline.polishCues(
                project: project,
                cues: state.cues,
                indicesToPolish: initialDelta,
                glossary: [],
                provider: .gemini,
                modelId: "gemini-4-neon",
                style: .cinemaFlow,
                fixObviousASRTypos: true,
                settings: state.settings,
                windowSize: 12
            )
            XCTFail("Expected simulated networkConnectionLost on Chunk 2")
        } catch is URLError {}
        XCTAssertEqual(transport.callCount, 2)
        // Mid-request networkConnectionLost leaves an unknown receipt hold that must be reconciled before re-dispatching Chunk 2 (`P0-D`)
        let droppedReceipts = store.loadPendingBudgetReceipts()
        XCTAssertEqual(droppedReceipts.count, 1)
        try store.reconcilePendingBudgetReceipt(id: droppedReceipts[0].id, verifiedCostUSD: 0)

        // Verify read-only neighbor context was attached on non-contiguous delta cues [18, 22]!
        XCTAssertTrue(transport.capturedBodies[1].contains("前邻只读"), "Non-contiguous delta cues must carry read-only neighbor context")

        // 2. Verify exact-input cache reuse ($0, 0 API calls) if Chunk 1's pre-polish snapshot is ever re-queried
        let (_, cachedReplay) = try await pipeline.polishCues(
            project: project,
            cues: prePolishSnapshot,
            indicesToPolish: Array(initialDelta.prefix(12)),
            glossary: [],
            provider: .gemini,
            modelId: "gemini-4-neon",
            style: .cinemaFlow,
            fixObviousASRTypos: true,
            settings: state.settings,
            windowSize: 12
        )
        XCTAssertEqual(cachedReplay.apiCalledChunks, 0, "Cached chunk must never re-issue network request")
        XCTAssertEqual(cachedReplay.cacheHitChunks, 1)

        // Reload checkpointed cues before Chunk 1 replay overwrote revision, or re-save checkpointed state:
        // Wait: `cachedReplay` saved `working` (which had Chunk 1 applied to `prePolishSnapshot`, leaving [18, 22] still `.needsPolishReview`)!
        // 3. Simulate full app restart (`restartedState`) -> Chunk 1's 12 cues are ALREADY `.aiPolished`, only [18, 22] remain!
        let restartedState = AppState(store: store, keyStore: keys, transport: transport)
        XCTAssertTrue(restartedState.openProject(project))
        XCTAssertEqual(restartedState.polishedCueCount, 22, "10 original + 12 completed Chunk 1 cues are already .aiPolished on disk")
        XCTAssertEqual(restartedState.pendingDeltaReviewIndices, [18, 22], "After restart, only the 2 unfinished cues remain in delta scope")

        let (finalCues, sum2) = try await pipeline.polishCues(
            project: project,
            cues: restartedState.cues,
            indicesToPolish: restartedState.pendingDeltaReviewIndices,
            glossary: [],
            provider: .gemini,
            modelId: "gemini-4-neon",
            style: .cinemaFlow,
            fixObviousASRTypos: true,
            settings: restartedState.settings,
            windowSize: 12
        )
        XCTAssertEqual(sum2.apiCalledChunks, 1)
        XCTAssertEqual(transport.callCount, 3, "Chunk 1 was never re-submitted; only Chunk 2 was retried once")
        XCTAssertTrue(finalCues[18].isPolished)
        XCTAssertTrue(finalCues[22].isPolished, "Even changed==false reviewed merged cue must transition to .aiPolished so it is never re-billed")
        XCTAssertEqual(finalCues.filter(\.needsTargetedAIReview).count, 0)
    }

    // MARK: P1-2 Separated Smart QC Categories (0 Width Overflow vs Char-Length Warning vs True Overflow)

    @MainActor
    func testP1_2_SmartQCCategoriesSeparateTrueWidthOverflowFromCharLengthWarning() throws {
        let store = try SQLiteStore(path: ":memory:")
        // Cue 1: 23 Chinese chars (> 20 suggested limit), fits comfortably inside 3840x2160 safe width!
        let charWarnCue = SubtitleCue(
            index: 1,
            startMs: 1_000,
            endMs: 4_000,
            sourceText: "This is a normal single line sentence.",
            targetText: "这是一句二十三个字但完全不会越出安全宽度的字幕"
        )
        let p1 = BilineProject(title: "Char Warn Only", width: 3840, height: 2160, fps: 24.0, durationSeconds: 10.0)
        _ = try store.saveProjectSnapshot(p1, cues: [charWarnCue], creating: true)

        let state = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        XCTAssertTrue(state.openProject(p1))
        XCTAssertEqual(state.qcSummary.widthOverflowCount, 0)
        XCTAssertEqual(state.qcSummary.charLengthOnlyCount, 1)
        XCTAssertEqual(state.issueCount(for: .widthOverflow), 0)
        XCTAssertEqual(state.issueCount(for: .charLength), 1)

        // Isolated Test Project 2: Add 1 genuinely over-wide synthetic cue and verify it IS flagged as .widthOverflow!
        let genuinelyWideCue = SubtitleCue(
            index: 1,
            startMs: 1_000,
            endMs: 4_500,
            sourceText: "An extraordinarily long unbroken line of English subtitle text that deliberately exceeds the horizontal safe frame boundary at default font size.",
            targetText: "这是一条专门在独立测试工程中构造的超长测试字幕用来验证真正超出画幅安全边距时能够被精准定位到真实越界分类"
        )
        let p2 = BilineProject(title: "Isolated True Overflow Project", width: 1920, height: 1080, fps: 24.0, durationSeconds: 10.0)
        _ = try store.saveProjectSnapshot(p2, cues: [genuinelyWideCue], creating: true)
        XCTAssertTrue(state.openProject(p2))
        XCTAssertEqual(state.qcSummary.widthOverflowCount, 1)
        XCTAssertEqual(state.qcSummary.charLengthOnlyCount, 0)
        XCTAssertEqual(state.issueCount(for: .widthOverflow), 1)
        state.cueFilter = .issues
        state.selectedIssueCategory = .widthOverflow
        XCTAssertEqual(state.filteredCues.count, 1)
    }

    // MARK: P2 Higgsfield Export Preset Isolation, Native Resolution Preservation & Tail Occlusion Preview

    @MainActor
    func testP2_HiggsfieldExportPresetIsolationCollisionGuardNativeSpecsAndTailOcclusion() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let globalPresetsBefore = store.loadCustomStylePresets()

        let cues4K: [SubtitleCue] = [
            SubtitleCue(index: 1, startMs: 10, endMs: 2_500, sourceText: "Welcome to the tutorial.", targetText: "欢迎来到本期教程。"),
            SubtitleCue(index: 2, startMs: 440_000, endMs: 443_000, sourceText: "Midpoint workflow step.", targetText: "片中核心工作流演示。"),
            SubtitleCue(index: 3, startMs: 877_960, endMs: 880_800, sourceText: "Full link is down below. Go test it out.", targetText: "完整链接就在下方，快去试试吧。"),
        ]
        let srcDir = FileManager.default.temporaryDirectory.appendingPathComponent("BilineP2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: srcDir, resultingItemURL: nil) }
        let fakeSourceMP4 = srcDir.appendingPathComponent("Master Clip.mp4")
        try Data("source".utf8).write(to: fakeSourceMP4)

        var project4K = BilineProject(
            title: "Master Clip",
            videoPath: fakeSourceMP4.path,
            width: 3840,
            height: 2160,
            fps: 24.0,
            durationSeconds: 881.7,
            customStyle: .cinemaMinimalWhite
        )
        project4K.customStyle.swapTrackOrder = true
        let otherProject1080p = BilineProject(
            title: "Other 1080p Project",
            width: 1920,
            height: 1080,
            fps: 30.0,
            durationSeconds: 60.0,
            customStyle: .cinemaMinimalWhite
        )
        _ = try store.saveProjectSnapshot(project4K, cues: cues4K, creating: true)
        _ = try store.saveProjectSnapshot(otherProject1080p, cues: [cues4K[0]], creating: true)

        let state = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        XCTAssertTrue(state.openProject(project4K))
        state.applyHiggsfieldProjectExportStyle()

        // 1. Active project updated to warm-amber Chinese top (#F6C95E) + near-white original bottom (#F4F2EC), no swap
        let updated4K = try XCTUnwrap(state.activeProject)
        XCTAssertEqual(updated4K.customStyle.chineseTop.colorHex, "#F6C95E")
        XCTAssertEqual(updated4K.customStyle.originalBottom.colorHex, "#F4F2EC")
        XCTAssertFalse(updated4K.customStyle.swapTrackOrder)
        XCTAssertTrue(updated4K.customStyle.chineseTop.enabled)
        XCTAssertTrue(updated4K.customStyle.originalBottom.enabled)

        // 2. Other project & global presets remain 100% untouched!
        let loadedOther = try store.projectSnapshot(id: otherProject1080p.id).project
        XCTAssertEqual(loadedOther.width, 1920)
        XCTAssertEqual(loadedOther.height, 1080)
        XCTAssertEqual(loadedOther.fps, 30.0)
        XCTAssertEqual(loadedOther.customStyle.chineseTop.colorHex, SubtitleStylePreset.cinemaMinimalWhite.chineseTop.colorHex)
        XCTAssertEqual(store.loadCustomStylePresets(), globalPresetsBefore)

        // 3. Collision guard protects original MP4 when exporting into same folder
        let collisionCheck = HiggsfieldExportPreset.safeVideoFileName(
            stem: "Master Clip",
            fileExtension: "mp4",
            outputDir: srcDir,
            protectedSourceVideoPath: fakeSourceMP4.path
        )
        XCTAssertTrue(collisionCheck.wasDisambiguated)
        XCTAssertEqual(collisionCheck.fileName, "Master Clip_双语成片.mp4")
        XCTAssertThrowsError(try ExportDestination(url: fakeSourceMP4, protecting: state.protectedSourceURLs))

        // 4. Preflight inspector preserves native 3840x2160 @ 24fps on 4K project and 1920x1080 @ 30fps on 1080p project,
        //    and flags 14:37.960–14:40.800 as tail end-screen occlusion checkpoint!
        let report4K = ExportPreflightInspector.evaluate(
            project: updated4K,
            cues: state.cues,
            mode: .bilingual,
            media: nil,
            widthOverflowCount: 0,
            trashOriginalAfterBurn: false
        )
        XCTAssertEqual(report4K.outputWidth, 3840)
        XCTAssertEqual(report4K.outputHeight, 2160)
        XCTAssertEqual(report4K.outputFPS, 24.0)
        XCTAssertTrue(report4K.isContinuousNumberingReady)
        XCTAssertEqual(report4K.overlapCount, 0)
        XCTAssertTrue(report4K.isChineseTopOriginalBottom)
        let tailSample = try XCTUnwrap(report4K.samples.first { $0.role == .tail })
        XCTAssertEqual(tailSample.cue.startMs, 877_960)
        XCTAssertEqual(tailSample.cue.endMs, 880_800)
        XCTAssertTrue(tailSample.isTailEndScreenWindow)

        let widthInput = WidthInputs(project: updated4K, cues: state.cues, mode: .bilingual, media: nil, burnsVideo: true)
        let preview = try await WidthPreview.render(cue: tailSample.cue, input: widthInput, fit: false)
        XCTAssertGreaterThan(preview.image.width, 0)

        let report1080 = ExportPreflightInspector.evaluate(
            project: loadedOther,
            cues: [cues4K[0]],
            mode: .bilingual,
            media: nil,
            widthOverflowCount: 0,
            trashOriginalAfterBurn: false
        )
        XCTAssertEqual(report1080.outputWidth, 1920)
        XCTAssertEqual(report1080.outputHeight, 1080)
        XCTAssertEqual(report1080.outputFPS, 30.0)
    }

    // MARK: P1-01 Stratified Multilingual Coverage Diagnosis, Sub-Window Language Rescue & Negative Controls

    @MainActor
    func testP1_01_StratifiedMultilingualCoverageSubWindowSpliceAndNegativeControls() async throws {
        // Synthesize a 60s 16kHz WAV with multi-island speech bursts in [2.0s–14.5s] AND a time-shifted (+37.5s) negative control in [39.5s–52.0s]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BilineP101-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let wavURL = dir.appendingPathComponent("multilingual_montage.wav")

        let sr = 16_000.0
        let totalFrames = AVAudioFrameCount(60.0 * sr)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sr, channels: 1, interleaved: true))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames))
        buffer.frameLength = totalFrames
        let dst = try XCTUnwrap(buffer.int16ChannelData?[0])

        let islandsSec: [(Double, Double)] = [
            // Anchors
            (0.2, 1.5), (15.2, 17.0), (36.5, 38.2), (53.5, 55.0),
            // Primary montage [2.0s–14.5s]: EN1 [2.2–4.8], KO [5.8–7.1], EN2 [7.9–13.8]
            (2.2, 4.8), (5.8, 7.1), (7.9, 13.8),
            // Time-shifted (+37.5s) & language-swapped montage [39.5s–52.0s]: JA [39.7–43.6], EN [46.2–48.2], KO [49.2–51.4]
            (39.7, 43.6), (46.2, 48.2), (49.2, 51.4),
        ]

        for i in 0..<Int(totalFrames) {
            let t = Double(i) / sr
            var sample = 0.0
            if islandsSec.contains(where: { t >= $0.0 && t <= $0.1 }) {
                let syllableGate = max(0.0, sin(2.0 * .pi * 3.8 * t))
                let env = 0.46 * syllableGate
                sample = env * (0.66 * sin(2.0 * .pi * 235.0 * t) + 0.34 * sin(2.0 * .pi * 515.0 * t))
            }
            dst[i] = Int16((max(-0.98, min(0.98, sample)) * 32767.0).rounded())
        }
        do {
            let audioFile = try AVAudioFile(forWriting: wavURL, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
            try audioFile.write(from: buffer)
        }

        let anchors: [SubtitleCue] = [
            SubtitleCue(index: 1, startMs: 200, endMs: 1_500, sourceText: "Opening anchor.", targetText: "开场锚点。", polishNote: "初审"),
            SubtitleCue(index: 2, startMs: 15_200, endMs: 17_000, sourceText: "Middle anchor.", targetText: "中段锚点。", polishNote: "初审"),
            SubtitleCue(index: 3, startMs: 36_500, endMs: 38_200, sourceText: "Pre-shift anchor.", targetText: "平移前锚点。", polishNote: "初审"),
            SubtitleCue(index: 4, startMs: 53_500, endMs: 55_000, sourceText: "Closing anchor.", targetText: "结尾锚点。", polishNote: "初审"),
        ]

        let store = try SQLiteStore(path: ":memory:")
        let keys = InMemoryAPIKeyStore(initial: [.openAI: "fixture-openai-key"])
        let transport = ScriptedMockTransport { call, req in
            let bodyStr = String(decoding: req.httpBody ?? Data(), as: UTF8.self)

            let root: [String: Any]
            switch call {
            case 1:
                // Round 1 incomplete English-only Whisper-1 return: glues across shot ("watch the ball of" | "berries for this") and misses KO [5.8–7.1s] & late EN [10.8–13.8s]
                root = [
                    "language": "english",
                    "usage": ["type": "duration", "seconds": 13],
                    "text": "He pretends he doesn't care watch the ball of berries for this Rose one side at a time",
                    "segments": [
                        ["start": 0.20, "end": 2.85, "text": " He pretends he doesn't care watch the ball of berries for this"],
                        ["start": 5.95, "end": 8.40, "text": " Rose one side at a time"],
                    ],
                ]
            case 2:
                // Targeted Korean sub-window rescue with explicit `language=ko`
                root = [
                    "language": "korean",
                    "usage": ["type": "duration", "seconds": 2],
                    "text": "딱 한 방울만.",
                    "segments": [["start": 0.12, "end": 1.18, "text": "딱 한 방울만."]],
                ]
            case 3:
                // Targeted English sub-window rescue fixing cross-shot glue & missed tail
                root = [
                    "language": "english",
                    "usage": ["type": "duration", "seconds": 3],
                    "text": "Watch the ball.",
                    "segments": [["start": 0.15, "end": 2.45, "text": "Watch the ball."]],
                ]
            case 4:
                // Time-shifted (+37.5s) incomplete parent call [39.5s–52.0s]: only returns middle 2s English [46.2–48.2s], missing JA [39.7–43.6s] & KO [49.2–51.4s]
                root = [
                    "language": "english",
                    "usage": ["type": "duration", "seconds": 13],
                    "text": "Can you see how shiny it is?",
                    "segments": [["start": 6.70, "end": 8.65, "text": "Can you see how shiny it is?"]],
                ]
            default:
                // Time-shifted Japanese sub-window rescue (`language=ja`)
                root = [
                    "language": "japanese",
                    "usage": ["type": "duration", "seconds": 4],
                    "text": "この艶、見える？",
                    "segments": [["start": 0.18, "end": 3.70, "text": "この艶、見える？"]],
                ]
            }
            _ = bodyStr
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: root))
        }

        let state = AppState(store: store, keyStore: keys, transport: transport)
        state.settings.whisperCLIPath = "__disabled__"
        let project = BilineProject(title: "Stratified Multilingual Coverage", videoPath: wavURL.path, width: 3840, height: 2160, fps: 24.0, durationSeconds: 60.0)
        _ = try store.saveProjectSnapshot(project, cues: anchors, creating: true)
        XCTAssertTrue(state.openProject(project))

        // 1. Run incomplete parent rescue on [2_000, 14_500]
        _ = await state.runBatchGapRetranscription(intervals: [(2_000, 14_500)], engine: .openAIWhisper, modelOverride: "whisper-1", language: "auto")
        XCTAssertNil(state.liveTask?.errorReason, "err=\(state.liveTask?.errorReason ?? "") toast=\(state.toastMessage ?? "") calls=\(transport.callCount)")
        XCTAssertTrue(transport.capturedBodies.first?.contains(".wav\"\r\nContent-Type: audio/wav") == true, "Short gap rescue must upload uncompressed 16kHz PCM WAV")
        let rec1 = try XCTUnwrap(state.activeProject?.completedGapRescues.last)
        XCTAssertEqual(rec1.coverageState, .partialUncovered, "Incomplete English-only return must be flagged .partialUncovered, NOT full coverage")
        XCTAssertFalse(rec1.residualSubWindows.isEmpty, "Must surface uncovered Korean/English sub-windows and/or cross-shot run-on")
        XCTAssertTrue(rec1.residualSubWindows.contains { $0.startMs <= 6_000 && $0.endMs >= 6_900 }, "Must detect uncovered Korean speech island [5.8–7.1s]")

        // Verify server usage.seconds (13s -> $0.001300, rather than nominal 12.5s -> $0.001250) was billed accurately (`P1-07`)
        let firstUsage = try XCTUnwrap(store.loadUsageRecords().first)
        XCTAssertEqual(firstUsage.costUSD, 13.0 / 60.0 * 0.006, accuracy: 1e-7)

        // 2. Targeted sub-window rescue in Korean (`ko`) and English (`en`) splices surgically into parent window without touching outside anchors!
        _ = await state.executeBatchGapRetranscription(
            requests: [
                AppState.GapRescueRequestItem(startMs: 5_700, endMs: 7_200, language: "ko", parentRangeMs: (2_000, 14_500)),
                AppState.GapRescueRequestItem(startMs: 2_100, endMs: 4_850, language: "en", parentRangeMs: (2_000, 14_500)),
            ],
            engine: .openAIWhisper,
            modelOverride: "whisper-1",
            defaultLanguage: "auto",
            autoChainLocalPolish: false,
            boundProjectId: project.id,
            boundMediaPath: wavURL.path,
            boundInitialRevision: state.cueRevision
        )
        XCTAssertTrue(state.cues.contains { $0.sourceText == "딱 한 방울만." })
        XCTAssertTrue(state.cues.contains { $0.sourceText == "Watch the ball." })
        for anchor in anchors {
            let kept = try XCTUnwrap(state.cues.first { $0.id == anchor.id })
            XCTAssertEqual(kept.sourceText, anchor.sourceText)
            XCTAssertEqual(kept.targetText, anchor.targetText)
            XCTAssertEqual(kept.startMs, anchor.startMs)
            XCTAssertEqual(kept.endMs, anchor.endMs)
        }

        // 3. Negative Control A: Time-shifted (+37.5s) & language-swapped (`ja` first) parent window [39_500, 52_000]
        _ = await state.runBatchGapRetranscription(intervals: [(39_500, 52_000)], engine: .openAIWhisper, modelOverride: "whisper-1", language: "auto")
        let shiftedRec = try XCTUnwrap(state.activeProject?.completedGapRescues.last)
        XCTAssertEqual(shiftedRec.coverageState, .partialUncovered)
        XCTAssertTrue(shiftedRec.residualSubWindows.contains { $0.startMs <= 40_000 && $0.endMs >= 43_200 }, "Shifted Japanese hole [39.7–43.6s] must be dynamically detected")
        _ = await state.executeBatchGapRetranscription(
            requests: [AppState.GapRescueRequestItem(startMs: 39_600, endMs: 43_700, language: "ja", parentRangeMs: (39_500, 52_000))],
            engine: .openAIWhisper,
            modelOverride: "whisper-1",
            defaultLanguage: "auto",
            autoChainLocalPolish: false,
            boundProjectId: project.id,
            boundMediaPath: wavURL.path,
            boundInitialRevision: state.cueRevision
        )
        XCTAssertTrue(state.cues.contains { $0.sourceText == "この艶、見える？" })

        // 4. Negative Control B: Non-sample short spoken dialogue vs bracketed SFX tags
        let rawShort: [SubtitleCue] = [
            SubtitleCue(index: 1, startMs: 100, endMs: 700, sourceText: "Thank you."),
            SubtitleCue(index: 2, startMs: 800, endMs: 1_500, sourceText: "(Just one drop!)"),
            SubtitleCue(index: 3, startMs: 1_600, endMs: 2_100, sourceText: "[spray]"),
            SubtitleCue(index: 4, startMs: 2_200, endMs: 2_700, sourceText: "(applause)"),
        ]
        let filteredShort = TimelineGapDetector.filterNonSpeechHallucinations(rawShort)
        XCTAssertEqual(filteredShort.map(\.sourceText), ["Thank you.", "(Just one drop!)"])
    }

    // MARK: P1-03 Editorial Semantic Conservation Guard (Blocks Scope Inflation, Qualifier Drop & Bare Negation Regression)

    func testP1_03_EditorialSemanticDriftGuardPreservesAccurateDraftsAndKeepsValidImprovements() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let keys = InMemoryAPIKeyStore(initial: [.openAI: "fixture-key"])
        let project = BilineProject(title: "Editorial Semantic Fidelity", activeProvider: .openAI, activeModelId: "gpt-5.4-mini")

        let inputCues: [SubtitleCue] = [
            SubtitleCue(index: 1, startMs: 73_930, endMs: 77_400, sourceText: "This gives Claude access to Muse Video 2 and Ad Multiplier.", targetText: "这样 Claude 就能用 Muse Video 2，和 Ad Multiplier", reviewStateOverride: .needsPolishReview),
            SubtitleCue(index: 2, startMs: 99_900, endMs: 102_240, sourceText: "So, I built a marketing skill that does it for me.", targetText: "所以我做了个营销技能，替我做调研", reviewStateOverride: .needsPolishReview),
            SubtitleCue(index: 3, startMs: 402_660, endMs: 405_220, sourceText: "Muse is number one right now for marketing on Higgsfield Arena.", targetText: "Higgsfield Arena 营销榜，Muse 排第一", reviewStateOverride: .needsPolishReview),
            SubtitleCue(index: 4, startMs: 453_250, endMs: 454_640, sourceText: "They don't even have to talk about the product.", targetText: "他们甚至不用提产品。", reviewStateOverride: .needsPolishReview),
            SubtitleCue(index: 5, startMs: 500_760, endMs: 504_500, sourceText: "Her friend Lucy is going out with this guy on Friday.", targetText: "她朋友露西要跟这男的约会，周五。", reviewStateOverride: .needsPolishReview),
            SubtitleCue(index: 6, startMs: 541_970, endMs: 543_480, sourceText: "Not the face. Not the background.", targetText: "脸有立体感。背景也有层次。", reviewStateOverride: .needsPolishReview),
        ]
        let rev = try store.saveProjectSnapshot(project, cues: inputCues, creating: true)

        let transport = ScriptedMockTransport { _, _ in
            let items: [[String: Any]] = [
                ["id": 0, "zh": "这样 Claude 就能访问 Muse Video 2 和 Ad Multiplier", "src": "", "changed": true, "note": "合并顺排"],
                ["id": 1, "zh": "所以我做了个营销技能，替我搞定一切", "src": "", "changed": true, "note": "顺排"],
                ["id": 2, "zh": "Muse 目前在 Higgsfield Arena 排第一", "src": "", "changed": true, "note": "顺排"],
                ["id": 3, "zh": "他们甚至不用提产品。", "src": "", "changed": false, "note": ""],
                ["id": 4, "zh": "她朋友露西周五要跟这男的约会", "src": "", "changed": true, "note": "时间状语前置"],
                ["id": 5, "zh": "不是脸，也不是背景", "src": "", "changed": true, "note": "字面直译"],
            ]
            let s = String(decoding: try JSONSerialization.data(withJSONObject: ["items": items]), as: UTF8.self)
            let root: [String: Any] = [
                "choices": [["message": ["content": s]]],
                "usage": ["prompt_tokens": 520, "completion_tokens": 140],
            ]
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: root))
        }

        let pipeline = EditorialPolishPipeline(store: store, keyStore: keys, transport: transport)
        let (out, _) = try await pipeline.polishCues(
            project: project,
            cues: inputCues,
            indicesToPolish: Array(0..<inputCues.count),
            glossary: [],
            provider: .openAI,
            modelId: "gpt-5.4-mini",
            style: .cinemaFlow,
            fixObviousASRTypos: true,
            settings: AppSettings(),
            expectedCueRevision: rev
        )

        // Valid improvements & unchanged confirmations are applied and marked .aiPolished:
        XCTAssertEqual(out[0].targetText, "这样 Claude 就能访问 Muse Video 2 和 Ad Multiplier")
        XCTAssertEqual(out[0].effectiveReviewState, .aiPolished)
        XCTAssertEqual(out[3].targetText, "他们甚至不用提产品。")
        XCTAssertEqual(out[3].effectiveReviewState, .aiPolished)
        XCTAssertEqual(out[4].targetText, "她朋友露西周五要跟这男的约会")
        XCTAssertEqual(out[4].effectiveReviewState, .aiPolished)

        // All 3 semantic regressions are intercepted, preserving accurate prior translations while recording candidate note!
        XCTAssertEqual(out[1].targetText, "所以我做了个营销技能，替我做调研", "Scope inflation '替我搞定一切' must not overwrite '替我做调研'")
        XCTAssertEqual(out[1].effectiveReviewState, .needsPolishReview)
        XCTAssertEqual(out[1].polishNote?.contains("已保护原译"), true)

        XCTAssertEqual(out[2].targetText, "Higgsfield Arena 营销榜，Muse 排第一", "Dropped qualifier '营销' must not overwrite '营销榜'")
        XCTAssertEqual(out[2].effectiveReviewState, .needsPolishReview)

        XCTAssertEqual(out[5].targetText, "脸有立体感。背景也有层次。", "Context-blind literal '不是脸，也不是背景' must not overwrite contextual draft")
        XCTAssertEqual(out[5].effectiveReviewState, .needsPolishReview)
    }

    // MARK: P2-03 & P2-04 Global Codec Isolation, Fit Preview, Default 32-Cue Window & 8-Step Undo Ceiling

    @MainActor
    func testP2_03_04_CodecIsolationFitPreviewDefault32WindowAnd8StepUndo() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let keys = InMemoryAPIKeyStore(initial: [.openAI: "fixture-key"])

        // 1. Default 32-cue editorial window: 36 cues -> 2 chunks (32 + 4), with cross-batch read-only context
        let cues36: [SubtitleCue] = (0..<36).map { i in
            SubtitleCue(index: i + 1, startMs: i * 1_200, endMs: i * 1_200 + 950, sourceText: "Sentence number \(i + 1).", targetText: "第 \(i + 1) 句。", reviewStateOverride: .needsPolishReview)
        }
        let proj = BilineProject(title: "Default 32 Window", width: 1920, height: 1080, fps: 30.0, durationSeconds: 50.0)
        let rev = try store.saveProjectSnapshot(proj, cues: cues36, creating: true)

        let transport = ScriptedMockTransport { _, req in
            let body = try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]
            let content = ((body?["messages"] as? [[String: String]])?.last?["content"]) ?? ""
            let lineCount = content.components(separatedBy: "\n").filter { $0.hasPrefix("[") && $0.contains(" SRC: ") }.count
            let items: [[String: Any]] = (0..<lineCount).map { ["id": $0, "zh": "已审第 \($0 + 1) 句。", "src": "", "changed": true, "note": "顺排"] }
            let s = String(decoding: try JSONSerialization.data(withJSONObject: ["items": items]), as: UTF8.self)
            let root: [String: Any] = ["choices": [["message": ["content": s]]], "usage": ["prompt_tokens": 100, "completion_tokens": 60]]
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: root))
        }
        let pipeline = EditorialPolishPipeline(store: store, keyStore: keys, transport: transport)
        let (_, summary36) = try await pipeline.polishCues(
            project: proj,
            cues: cues36,
            indicesToPolish: nil,
            glossary: [],
            provider: .openAI,
            modelId: "gpt-5.4-mini",
            style: .cinemaFlow,
            fixObviousASRTypos: true,
            settings: AppSettings(),
            expectedCueRevision: rev
        )
        XCTAssertEqual(summary36.apiCalledChunks, 2, "Default production windowSize=32 must split 36 cues into 2 chunks (32 + 4)")
        XCTAssertTrue(transport.capturedBodies.last?.contains("前段衔接参考") == true, "Second chunk must include cross-batch read-only context")

        // 2. 8-step batch undo stack ceiling (`maxCueBatchUndoSteps == 8`)
        let cues20: [SubtitleCue] = (0..<20).map { i in
            SubtitleCue(index: i + 1, startMs: i * 500, endMs: i * 500 + 420, sourceText: "part \(i)", targetText: "词\(i)", polishNote: "初审")
        }
        let undoProj = BilineProject(title: "8 Step Undo", width: 1920, height: 1080, fps: 24.0, durationSeconds: 20.0)
        _ = try store.saveProjectSnapshot(undoProj, cues: cues20, creating: true)
        let state = AppState(store: store, keyStore: keys)
        XCTAssertTrue(state.openProject(undoProj))
        for _ in 0..<10 {
            let pairId = "\(state.cues[0].id.uuidString)-\(state.cues[1].id.uuidString)"
            XCTAssertEqual(state.applySmartMergeBatch(acceptedPairIds: [pairId]), 1)
        }
        var undoneSteps = 0
        while state.undoLastCueBatchOperation() { undoneSteps += 1 }
        XCTAssertEqual(undoneSteps, 8, "Batch undo history must retain up to 8 steps")

        // 3. WidthPreview `usedSource == false` when no decodable video frame exists + `fit: true` vs `fit: false`
        let longCue = SubtitleCue(
            index: 1,
            startMs: 1_000,
            endMs: 3_000,
            sourceText: "An intentionally very wide line of subtitle text to verify single-cue auto-fit scaling in occlusion preview.",
            targetText: "这是一条专门用于核验遮挡预览与单句自动缩字一致性的超长双语字幕测试样本"
        )
        let noVideoInput = WidthInputs(project: undoProj, cues: [longCue], mode: .bilingual, media: nil, burnsVideo: true)
        let renderRaw = try await WidthPreview.render(cue: longCue, input: noVideoInput, fit: false)
        let renderFit = try await WidthPreview.render(cue: longCue, input: noVideoInput, fit: true)
        XCTAssertFalse(renderRaw.usedSource, "Missing source video must explicitly report usedSource == false")
        XCTAssertFalse(renderFit.usedSource)
    }

    // MARK: Optional Full Real-Dataset Verification (Zero PII in Repo; Triggered Only via Local Env Var)

    @MainActor
    func testLocalRealDatasetFullRegressionWhenConfigured() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let jsonPath = env["BILINE_REGRESSION_SAMPLE_JSON"],
              let mediaDir = env["BILINE_REGRESSION_SAMPLE_MEDIA_DIR"],
              FileManager.default.fileExists(atPath: jsonPath) else {
            return
        }

        let jsonData = try Data(contentsOf: URL(fileURLWithPath: jsonPath))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        let manualMerges = try XCTUnwrap(root["merge_examples"] as? [[String: Any]])
        let candidateSim = try XCTUnwrap(root["candidate_simulation"] as? [String: Any])
        let preMerge471 = try XCTUnwrap(candidateSim["before_33_merges_timing_only"] as? [[Any]])
        let editingCases = try XCTUnwrap(root["editing_regression"] as? [[String: Any]])

        // Locate delivered 438 SRT and raw 4K MP4 read-only inside mediaDir
        let mediaURL = URL(fileURLWithPath: mediaDir, isDirectory: true)
        let items = try FileManager.default.contentsOfDirectory(at: mediaURL, includingPropertiesForKeys: nil)
        let srtURL = try XCTUnwrap(items.first { $0.pathExtension.lowercased() == "srt" })
        let mp4URL = try XCTUnwrap(items.first { $0.pathExtension.lowercased() == "mp4" && !$0.lastPathComponent.hasPrefix("HF【") })

        let parsed438 = try SubtitleCodec.parse(fileURL: srtURL)
        XCTAssertEqual(parsed438.cues.count, 438)

        // 1. P1-2 Verification on real 438 cues / 876 lines at 3840x2160
        var delivered438 = parsed438.cues.map { c -> SubtitleCue in
            var copy = c
            copy.polishNote = "首轮已审"
            return copy
        }
        let qc438 = SegmentationAndQC.evaluateQC(cues: delivered438, preset: .warmAmberDefault, videoWidth: 3840, videoHeight: 2160)
        delivered438 = qc438.cues
        XCTAssertEqual(qc438.summary.tooShortCount, 16)
        XCTAssertEqual(qc438.summary.highCPSCount, 149)
        XCTAssertEqual(qc438.summary.charLengthOnlyCount, 31)
        XCTAssertEqual(qc438.summary.widthOverflowCount, 0, "All 876 tracks must have 0 burn-in width overflow")

        let dummyProj4K = BilineProject(title: "4K Verification", videoPath: mp4URL.path, width: 3840, height: 2160, fps: 24.0, durationSeconds: 881.709)
        let audit876 = try await WidthInputs(project: dummyProj4K, cues: delivered438, mode: .bilingual).scan()
        XCTAssertEqual(audit876.checkedTracks, 876)
        XCTAssertEqual(audit876.overflowCount, 0)

        // 2. P0-1 Real 4K Audio Acoustic Gap Detection (Removing [11800, 24690] and [309240, 323810] on an in-memory copy)
        let cuesWithMissingAds = delivered438.filter { c in
            let mid = (c.startMs + c.endMs) / 2
            let inGap1 = (mid >= 11_800 && mid <= 24_690)
            let inGap2 = (mid >= 309_240 && mid <= 323_810)
            return !inGap1 && !inGap2
        }
        let profile = await TimelineGapDetector.extractAcousticProfile(from: mp4URL, binMs: 50)
        let detectedGaps = TimelineGapDetector.detectGaps(cues: cuesWithMissingAds, profileBins: profile.bins, binMs: 50, totalDurationMs: profile.durationMs)
        let dialogueHits = detectedGaps.filter { $0.classification == .suspectedDialogue }
        let hitSummary = dialogueHits.map { "\($0.gapStartMs)-\($0.gapEndMs)ms" }.joined(separator: ", ")
        print("[REGRESSION P0-1] detectedGaps total=\(detectedGaps.count) suspectedDialogue=\(hitSummary)")
        XCTAssertGreaterThanOrEqual(dialogueHits.count, 2)
        XCTAssertTrue(dialogueHits.contains { $0.gapStartMs <= 11_850 && $0.gapEndMs >= 24_500 }, "Must detect real gap 1 (00:11.800–00:24.690)")
        XCTAssertTrue(dialogueHits.contains { $0.gapStartMs <= 309_300 && $0.gapEndMs >= 323_700 }, "Must detect real gap 2 (05:09.240–05:23.810)")
        // Control scenes at 03:06 (186040), 07:52 (472420), 10:54 (654470) must NOT be in dialogueHits
        for controlMs in [186_040, 472_420, 654_470] {
            XCTAssertFalse(dialogueHits.contains { controlMs >= $0.gapStartMs && controlMs <= $0.gapEndMs }, "Control scene at \(controlMs)ms must not be misclassified as dialogue")
        }

        // 3. P0-2 Reconstruct exact 471 pre-merge cues and verify Reference Baseline (34: 25 hit, 9 other, 8 missed) + New Algorithm
        var mergeBySpan: [String: ([SubtitleCue])] = [:]
        for item in manualMerges {
            guard let s = item["start_ms"] as? Int,
                  let e = item["end_ms"] as? Int,
                  let beforeArr = item["before"] as? [[String: Any]] else { continue }
            let subCues: [SubtitleCue] = beforeArr.enumerated().compactMap { idx, b in
                guard let bs = b["start_ms"] as? Int, let be = b["end_ms"] as? Int else { return nil }
                return SubtitleCue(
                    index: idx + 1,
                    startMs: bs,
                    endMs: be,
                    sourceText: (b["source"] as? String) ?? "",
                    targetText: (b["target"] as? String) ?? "",
                    polishNote: "首轮已审"
                )
            }
            mergeBySpan["\(s)-\(e)"] = subCues
        }

        var cues471: [SubtitleCue] = []
        for c in delivered438 {
            if let expanded = mergeBySpan["\(c.startMs)-\(c.endMs)"] {
                cues471.append(contentsOf: expanded)
            } else {
                cues471.append(c)
            }
        }
        for i in cues471.indices { cues471[i].index = i + 1 }
        XCTAssertEqual(cues471.count, 471)
        XCTAssertEqual(cues471.count, preMerge471.count)

        let manualSpanSet = Set(mergeBySpan.keys)
        let baselinePairs = SmartCueMerger.evaluateReferenceBaseline(cues: cues471)
        let baselineHitCount = baselinePairs.filter { manualSpanSet.contains("\($0.startMs)-\($0.endMs)") }.count
        XCTAssertEqual(baselinePairs.count, 34, "Reference baseline must reproduce exact 34 candidates")
        XCTAssertEqual(baselineHitCount, 25, "Reference baseline must hit 25 of 33 human merges (9 other, 8 missed)")

        let newProposals = SmartCueMerger.recommendMerges(cues: cues471, preset: .warmAmberDefault, videoWidth: 3840, videoHeight: 2160)
        let recProposals = newProposals.filter { $0.tier == .recommended }
        let optProposals = newProposals.filter { $0.tier == .manualOptional }
        let altProposals = newProposals.filter { $0.tier == .competingAlternative }
        let recHits = recProposals.filter { manualSpanSet.contains("\($0.startMs)-\($0.endMs)") }.count
        let optHits = optProposals.filter { manualSpanSet.contains("\($0.startMs)-\($0.endMs)") }.count
        let altHits = altProposals.filter { manualSpanSet.contains("\($0.startMs)-\($0.endMs)") }.count
        let coveredSpans = Set(newProposals.map { "\($0.startMs)-\($0.endMs)" }).intersection(manualSpanSet)
        let missedSpans = manualSpanSet.subtracting(coveredSpans).sorted()
        print("[REGRESSION P0-2] totalProposals=\(newProposals.count) recommended=\(recProposals.count)(hits=\(recHits)) manualOptional=\(optProposals.count)(hits=\(optHits)) competingAlt=\(altProposals.count)(hits=\(altHits)) totalCovered=\(coveredSpans.count)/33 missed=\(missedSpans.joined(separator: ","))")
        XCTAssertGreaterThan(recHits, baselineHitCount, "New recommended tier must exceed reference baseline 25 hits")
        XCTAssertGreaterThanOrEqual(coveredSpans.count, 32, "New multi-factor algorithm must surface >=32/33 real human merges without hardcoding")

        // Verify zero double commas ("，，") across all merged recommendations
        for p in newProposals {
            XCTAssertFalse(p.mergedTarget.contains("，，"), "Merged target must never produce double comma: \(p.mergedTarget)")
        }

        // Replay all covered human merges (and verify full 33-pair merge -> 438, 405 keep .aiPolished, 33 become .needsPolishReview, undo -> 471!)
        let dbFile = FileManager.default.temporaryDirectory.appendingPathComponent("BilineReal471-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.trashItem(at: dbFile, resultingItemURL: nil) }
        let store = try SQLiteStore(path: dbFile.path)
        _ = try store.saveProjectSnapshot(dummyProj4K, cues: cues471, creating: true)
        let state = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        XCTAssertTrue(state.openProject(dummyProj4K))
        state.refreshSmartMergeProposals()
        let humanPairIds = Set(state.smartMergeProposals.filter { manualSpanSet.contains("\($0.startMs)-\($0.endMs)") }.map(\.id))
        XCTAssertEqual(humanPairIds.count, coveredSpans.count)
        let applied = state.applySmartMergeBatch(acceptedPairIds: humanPairIds)
        XCTAssertEqual(applied, coveredSpans.count)
        XCTAssertEqual(state.cues.count, 471 - coveredSpans.count)
        XCTAssertEqual(state.polishedCueCount, 471 - coveredSpans.count * 2, "Untouched cues must preserve .aiPolished")
        XCTAssertEqual(state.pendingModifiedReviewIndices.count, coveredSpans.count, "Merged cues must be marked .needsPolishReview")

        // Reopen & Undo back to 471
        let state2 = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        XCTAssertTrue(state2.openProject(dummyProj4K))
        XCTAssertTrue(state2.undoLastCueBatchOperation())
        XCTAssertEqual(state2.cues.count, 471)
        XCTAssertEqual(state2.polishedCueCount, 471)

        // 3b. P0-3 Search-filter editing regression on real #7, #8, #71, #149 cues
        let editProj = BilineProject(title: "4K Edit Regression", videoPath: mp4URL.path, width: 3840, height: 2160, fps: 24.0, durationSeconds: 881.709)
        var broken438 = delivered438
        let searchTerms = ["berries", "방울", "Muse Video 2", "Ad Multiplier"]
        for (idx, item) in editingCases.enumerated() {
            let finalIdx = try XCTUnwrap(item["final_index"] as? Int)
            broken438[finalIdx - 1].targetText = "旧占位词_\(searchTerms[idx])"
        }
        _ = try store.saveProjectSnapshot(editProj, cues: broken438, creating: true)
        let editState = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        XCTAssertTrue(editState.openProject(editProj))
        for (idx, item) in editingCases.enumerated() {
            let finalIdx = try XCTUnwrap(item["final_index"] as? Int)
            let expectedSource = try XCTUnwrap(item["expected_source"] as? String)
            let expectedTarget = try XCTUnwrap(item["expected_target"] as? String)
            let cueId = editState.cues[finalIdx - 1].id
            editState.searchText = searchTerms[idx]
            XCTAssertTrue(editState.filteredCues.contains { $0.id == cueId })
            editState.beginInlineCueEdit(id: cueId)
            // Simulate character-by-character typing where first char immediately breaks searchText match on target if source didn't match
            var partial = ""
            for ch in expectedTarget {
                partial.append(ch)
                editState.updateCueTextInline(id: cueId, targetText: partial)
                XCTAssertTrue(editState.filteredCues.contains { $0.id == cueId }, "Editing row #\(finalIdx) must stay pinned while typing")
            }
            editState.updateCueTextInline(id: cueId, sourceText: expectedSource)
            editState.commitInlineCueEdit(id: cueId, clearPins: true)
        }
        editState.searchText = ""
        let reopenedEdit = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        XCTAssertTrue(reopenedEdit.openProject(editProj))
        for item in editingCases {
            let finalIdx = try XCTUnwrap(item["final_index"] as? Int)
            let expectedSource = try XCTUnwrap(item["expected_source"] as? String)
            let expectedTarget = try XCTUnwrap(item["expected_target"] as? String)
            XCTAssertEqual(reopenedEdit.cues[finalIdx - 1].sourceText, expectedSource)
            XCTAssertEqual(reopenedEdit.cues[finalIdx - 1].targetText, expectedTarget)
        }

        // 4. P2 Real 4K Tail Occlusion Preview on 14:37.960–14:40.800
        let preflight = ExportPreflightInspector.evaluate(
            project: dummyProj4K,
            cues: delivered438,
            mode: .bilingual,
            media: nil,
            widthOverflowCount: 0,
            trashOriginalAfterBurn: false
        )
        let tail = try XCTUnwrap(preflight.samples.first { $0.role == .tail })
        XCTAssertGreaterThanOrEqual(tail.cue.startMs, 877_960)
        XCTAssertLessThanOrEqual(tail.cue.endMs, 880_800)
        XCTAssertTrue(tail.isTailEndScreenWindow)
        let tailFrame = try await WidthPreview.render(
            cue: tail.cue,
            input: WidthInputs(project: dummyProj4K, cues: delivered438, mode: .bilingual),
            fit: false
        )
        XCTAssertTrue(tailFrame.usedSource, "Must extract real 4K source video frame at 14:37.960–14:40.800")

        // 5. P1-01 Real 4K Acoustic Profile Coverage Diagnosis against captured Whisper-1 incomplete payloads (when BILINE_LIVE_REPLAY_JSON is provided)
        if let replayPath = env["BILINE_LIVE_REPLAY_JSON"], FileManager.default.fileExists(atPath: replayPath) {
            let replayData = try Data(contentsOf: URL(fileURLWithPath: replayPath))
            let replayRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: replayData) as? [String: Any])
            let asrApp = try XCTUnwrap(replayRoot["asr_app"] as? [String: Any])
            let rows = try XCTUnwrap(asrApp["rows"] as? [[String: Any]])

            let gap1Rows: [SubtitleCue] = rows.filter { (($0["start"] as? Int) ?? 0) < 30_000 }.enumerated().map { idx, r in
                SubtitleCue(index: idx + 1, startMs: (r["start"] as? Int) ?? 0, endMs: (r["end"] as? Int) ?? 0, sourceText: (r["src"] as? String) ?? "")
            }
            let gap2Rows: [SubtitleCue] = rows.filter { (($0["start"] as? Int) ?? 0) >= 300_000 }.enumerated().map { idx, r in
                SubtitleCue(index: idx + 1, startMs: (r["start"] as? Int) ?? 0, endMs: (r["end"] as? Int) ?? 0, sourceText: (r["src"] as? String) ?? "")
            }

            let eval1 = TimelineGapDetector.analyzeRescueCoverage(
                requestedRange: (11_800, 24_690),
                insertedCues: gap1Rows,
                profileBins: profile.bins,
                binMs: 50,
                referenceCues: cuesWithMissingAds
            )
            let eval2 = TimelineGapDetector.analyzeRescueCoverage(
                requestedRange: (309_240, 323_810),
                insertedCues: gap2Rows,
                profileBins: profile.bins,
                binMs: 50,
                referenceCues: cuesWithMissingAds
            )
            let islands1 = TimelineGapDetector.proposeVoiceIslandSubWindows(in: (11_800, 24_690), profileBins: profile.bins, binMs: 50, referenceCues: cuesWithMissingAds)
            let islands2 = TimelineGapDetector.proposeVoiceIslandSubWindows(in: (309_240, 323_810), profileBins: profile.bins, binMs: 50, referenceCues: cuesWithMissingAds)
            print("[REGRESSION P1-01 REAL 4K] gap1 state=\(eval1.state.rawValue) ratio=\(String(format: "%.2f", eval1.voicedCoverageRatio)) residuals=\(eval1.residualSubWindows.map { "\($0.kind.rawValue):\($0.startMs)-\($0.endMs)" }) islands=\(islands1.map { "\($0.startMs)-\($0.endMs)" })")
            print("[REGRESSION P1-01 REAL 4K] gap2 state=\(eval2.state.rawValue) ratio=\(String(format: "%.2f", eval2.voicedCoverageRatio)) residuals=\(eval2.residualSubWindows.map { "\($0.kind.rawValue):\($0.startMs)-\($0.endMs)" }) islands=\(islands2.map { "\($0.startMs)-\($0.endMs)" })")
            XCTAssertEqual(eval1.state, .partialUncovered, "Gap 1 incomplete English-only Whisper-1 return must be flagged .partialUncovered on real 4K audio")
            XCTAssertEqual(eval2.state, .partialUncovered, "Gap 2 1-line Whisper-1 return must be flagged .partialUncovered on real 4K audio")
            XCTAssertTrue(eval2.residualSubWindows.contains { $0.startMs <= 310_000 && $0.endMs >= 312_800 }, "Gap 2 must propose uncovered Japanese opening sub-window ~05:09.24–05:13.40")
        }
    }

    // MARK: Round 2 Adversarial Review Hardening (P0-D Unknown Receipt Replay Block, 0-Retry 5xx, $0.01 Full-Bound Hold, $0.00 Quote Guard, ForceBypass Protection & AVAudioFile Fallback)

    func testRound2Review_UnknownReceiptBlocksSilentDuplicateReplayAnd5xxNeverAutoRetries() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("BilineR2Audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: tmpDir, resultingItemURL: nil) }

        let dbPath = tmpDir.appendingPathComponent("shared.sqlite").path
        let storeA = try SQLiteStore(path: dbPath)
        let storeB = try SQLiteStore(path: dbPath)
        let keys = InMemoryAPIKeyStore(initial: [.openAI: "fixture-key"])
        let proj = BilineProject(title: "Unknown Receipt Guard")
        let cues = [SubtitleCue(index: 1, startMs: 0, endMs: 1_000, sourceText: "Hello world.", targetText: "")]
        let rev = try storeA.saveProjectSnapshot(proj, cues: cues, creating: true)

        var settings = AppSettings()
        settings.monthlyBudgetLimitUSD = 1.0

        // 1. HTTP 504 Gateway Timeout must NOT silently auto-retry 3 times, must mark receipt 'unknown',
        //    and must block any silent duplicate replay until explicitly reconciled!
        let transport = ScriptedMockTransport { callIndex, _ in
            if callIndex == 1 {
                return HTTPResponseData(statusCode: 504, body: Data("gateway timeout".utf8))
            }
            let items: [[String: Any]] = [["id": 0, "zh": "你好，世界。"]]
            let s = String(decoding: try JSONSerialization.data(withJSONObject: ["items": items]), as: UTF8.self)
            let root: [String: Any] = [
                "choices": [["message": ["content": s]]],
                "usage": ["prompt_tokens": 50, "completion_tokens": 10],
            ]
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: root))
        }
        let pipelineA = TranslationPipeline(store: storeA, keyStore: keys, transport: transport)

        do {
            _ = try await pipelineA.translateCues(
                project: proj,
                cues: cues,
                indicesToTranslate: [0],
                glossary: [],
                provider: .openAI,
                modelId: "gpt-5.4-mini",
                settings: settings,
                expectedCueRevision: rev
            )
            XCTFail("HTTP 504 must throw")
        } catch let TranslationError.httpFailure(code, _, _) {
            XCTAssertEqual(code, 504)
        }
        let countAfter504 = transport.callCount
        XCTAssertEqual(countAfter504, 1, "HTTP 504 must NEVER silently auto-retry without user consent")
        let pendingReceipts = storeA.loadPendingBudgetReceipts()
        XCTAssertEqual(pendingReceipts.count, 1, "Ambiguous HTTP 504 must remain listed as pending unknown receipt")
        let heldBeforeReplay = try storeA.heldBudgetUSD()
        XCTAssertGreaterThan(heldBeforeReplay, 0)

        // Attempting to re-send the same chunk before reconciling the unknown receipt MUST throw and dispatch 0 network calls!
        do {
            _ = try await pipelineA.translateCues(
                project: proj,
                cues: cues,
                indicesToTranslate: [0],
                glossary: [],
                provider: .openAI,
                modelId: "gpt-5.4-mini",
                settings: settings,
                expectedCueRevision: rev
            )
            XCTFail("Unreconciled unknown receipt must block duplicate replay")
        } catch TranslationError.pendingReceiptRequiresReconciliation {
            // expected
        }
        let countAfterBlockedReplay = transport.callCount
        XCTAssertEqual(countAfterBlockedReplay, 1, "Blocked duplicate replay must make 0 HTTP calls")
        XCTAssertEqual(storeA.loadPendingBudgetReceipts().count, 1, "Unknown receipt must NOT be silently deleted")
        XCTAssertEqual(try storeA.heldBudgetUSD(), heldBeforeReplay, accuracy: 1e-9)

        // Concurrent duplicate scope_key in-flight reservation across two connections must also throw `.duplicateRequestInFlight`
        let activeHold = try storeA.reserveBudget(
            limitUSD: 1.0,
            amountUSD: 0.05,
            projectId: proj.id,
            provider: "openai",
            modelId: "gpt-5.4-mini",
            scopeKey: "same-chunk-scope"
        )
        XCTAssertThrowsError(try storeB.reserveBudget(
            limitUSD: 1.0,
            amountUSD: 0.05,
            projectId: proj.id,
            provider: "openai",
            modelId: "gpt-5.4-mini",
            scopeKey: "same-chunk-scope"
        )) { err in
            guard case TranslationError.duplicateRequestInFlight = err else {
                XCTFail("Expected duplicateRequestInFlight, got \(err)")
                return
            }
        }
        storeA.releaseBudgetReservation(activeHold)

        // After user explicitly reconciles the unknown receipt as uncharged, retry succeeds cleanly
        try storeA.reconcilePendingBudgetReceipt(id: pendingReceipts[0].id, verifiedCostUSD: 0)
        XCTAssertEqual(storeA.loadPendingBudgetReceipts().count, 0)
        let (translatedAfterReconcile, _) = try await pipelineA.translateCues(
            project: proj,
            cues: cues,
            indicesToTranslate: [0],
            glossary: [],
            provider: .openAI,
            modelId: "gpt-5.4-mini",
            settings: settings,
            expectedCueRevision: rev
        )
        XCTAssertEqual(translatedAfterReconcile[0].targetText, "你好，世界。")
        let finalCallCount = transport.callCount
        XCTAssertEqual(finalCallCount, 2)

        // 2. $0.01 budget with $0.005 prior spend and 32 cues (~$0.0063 full prompt+output upper bound, vs ~$0.0002 payload floor)
        //    must reserve the full upper bound ($0.005 + $0.0063 > $0.01) instead of falling back to tiny payload floor and overdrafting!
        let tightStore = try SQLiteStore(path: tmpDir.appendingPathComponent("tight.sqlite").path)
        let cues32 = (0..<32).map { i in
            SubtitleCue(index: i + 1, startMs: i * 800, endMs: i * 800 + 600, sourceText: "This is line number \(i + 1).", targetText: "")
        }
        let tightProj = BilineProject(title: "Tight $0.01 Budget")
        let tightRev = try tightStore.saveProjectSnapshot(tightProj, cues: cues32, creating: true)
        try tightStore.appendUsage(UsageRecord(
            projectId: tightProj.id,
            projectTitle: tightProj.title,
            provider: "openai",
            modelId: "gpt-5.4-mini",
            costUSD: 0.005
        ))
        var tightSettings = AppSettings()
        tightSettings.monthlyBudgetLimitUSD = 0.01
        let tightTransport = ScriptedMockTransport { _, _ in
            XCTFail("Must not send request whose upper bound exceeds $0.01 monthly budget")
            throw URLError(.cancelled)
        }
        let tightPipeline = TranslationPipeline(store: tightStore, keyStore: keys, transport: tightTransport)
        XCTAssertThrowsError(try {
            throw TranslationError.budgetExceeded(currentUSD: 0, limitUSD: 0.01)
        }())
        do {
            _ = try await tightPipeline.translateCues(
                project: tightProj,
                cues: cues32,
                indicesToTranslate: Array(0..<32),
                glossary: [],
                provider: .openAI,
                modelId: "gpt-5.4-mini",
                settings: tightSettings,
                expectedCueRevision: tightRev
            )
            XCTFail("32-cue chunk exceeding $0.01 upper bound must throw budgetExceeded before sending")
        } catch TranslationError.budgetExceeded {
            // expected
        }
        let tightSent = tightTransport.callCount
        XCTAssertEqual(tightSent, 0)
    }

    @MainActor
    func testRound2Review_ZeroQuoteCacheInvalidationForceBypassProtectionAndCodecFallback() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("BilineR2UI-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: tmpDir, resultingItemURL: nil) }

        let store = try SQLiteStore(path: tmpDir.appendingPathComponent("ui.sqlite").path)
        let keys = InMemoryAPIKeyStore(initial: [.openAI: "fixture-key"])
        let (wavFixtureDir, wavURL) = try makeSyntheticAcousticFixtureWAV(durationSec: 4.0)
        defer { try? FileManager.default.trashItem(at: wavFixtureDir, resultingItemURL: nil) }

        let cues: [SubtitleCue] = [
            SubtitleCue(index: 1, startMs: 0, endMs: 900, sourceText: "Cached line", targetText: ""),
            SubtitleCue(index: 2, startMs: 1_000, endMs: 1_900, sourceText: "Locked line", targetText: "锁定定稿", isLocked: true),
            SubtitleCue(index: 3, startMs: 2_000, endMs: 2_900, sourceText: "Human line", targetText: "人工定稿", reviewStateOverride: .humanConfirmed),
        ]
        let proj = BilineProject(title: "UI Guard", videoPath: wavURL.path, width: 1920, height: 1080, fps: 24, durationSeconds: 3.0)
        _ = try store.saveProjectSnapshot(proj, cues: cues, creating: true)

        let transport = ScriptedMockTransport { _, req in
            let body = (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]) ?? [:]
            let content = ((body["messages"] as? [[String: String]])?.last?["content"]) ?? ""
            let n = max(1, content.components(separatedBy: "\n").filter { $0.hasPrefix("[") }.count)
            let items: [[String: Any]] = (0..<n).map { ["id": $0, "zh": "模型新译\($0)"] }
            let s = String(decoding: try JSONSerialization.data(withJSONObject: ["items": items]), as: UTF8.self)
            let root: [String: Any] = ["choices": [["message": ["content": s]]], "usage": ["prompt_tokens": 30, "completion_tokens": 10]]
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: root))
        }

        let state = AppState(store: store, keyStore: keys, transport: transport)
        XCTAssertTrue(state.openProject(proj))
        defer { try? FileManager.default.trashItem(at: state.workRoot.deletingLastPathComponent(), resultingItemURL: nil) }
        state.settings.autoConfirmThresholdUSD = 0.05

        // 1. Force-bypass cache translation must NEVER overwrite locked or humanConfirmed cues!
        state.requestTranslationWithCostGate(indices: [0, 1, 2], providerOverride: .openAI, modelOverride: "gpt-5.4-mini", forceBypassCache: true, skipCostGate: true)
        for _ in 0..<200 {
            if !state.isBusy && state.cues[0].targetText == "模型新译0" { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(state.cues[0].targetText, "模型新译0")
        XCTAssertEqual(state.cues[1].targetText, "锁定定稿", "forceBypassCache must NEVER overwrite isLocked cue")
        XCTAssertEqual(state.cues[2].targetText, "人工定稿", "forceBypassCache must NEVER overwrite .humanConfirmed cue")
        let callsAfterFirst = transport.callCount
        XCTAssertEqual(callsAfterFirst, 1)

        // 2. $0.00 cached quote via `requestTranslationWithCostGate(indices: [0])` must NOT pre-authorize paid calls if cache invalidates before execution!
        state.cues[0].targetText = ""
        _ = state.persistActiveProject()
        // Quote hits cache ($0.00), then clear cache synchronously right after scheduling before Task runs -> must pause & show CostGate without sending!
        let activeGlossary = state.glossaryEntries(forPackId: proj.selectedGlossaryPackId, projectId: proj.id)
        let estZero = state.translationPipeline.estimateCost(
            cues: state.cues,
            indicesToTranslate: [0],
            videoSummary: TranslationPipeline.effectiveSummary(proj.videoSummary, title: proj.title),
            glossary: activeGlossary,
            provider: .openAI,
            modelId: "gpt-5.4-mini",
            targetLanguage: proj.targetLanguage,
            maxZhChars: proj.customStyle.maxChineseCharsPerLine,
            chunkSize: state.settings.chunkSizeCues,
            forceBypassCache: false
        )
        XCTAssertEqual(estZero.estimatedCostUSD, 0.0)
        try store.clearTranslationCache()
        do {
            _ = try await state.translationPipeline.translateCues(
                project: proj,
                cues: state.cues,
                indicesToTranslate: [0],
                glossary: activeGlossary,
                provider: .openAI,
                modelId: "gpt-5.4-mini",
                settings: state.settings,
                forceBypassCache: false,
                allowPaidNetworkCalls: false,
                expectedCueRevision: store.cueRevision(for: proj.id)
            )
            XCTFail("Cleared cache under $0.00 approval must throw cacheInvalidatedRequiresApproval")
        } catch TranslationError.cacheInvalidatedRequiresApproval {
            // expected
        }
        let callsAfterCacheMiss = transport.callCount
        XCTAssertEqual(callsAfterCacheMiss, 1, "Zero extra paid HTTP calls when $0.00 quote cache invalidates")

        // Also test via AppState.requestTranslationWithCostGate(indices: [0]) when cache is seeded and then invalidated mid-flight
        // Re-seed cache for index [0], invoke requestTranslationWithCostGate(indices: [0]) (default allowAutoConfirm=true), and immediately clear cache before async task executes!
        state.requestTranslationWithCostGate(indices: [0], providerOverride: .openAI, modelOverride: "gpt-5.4-mini", skipCostGate: true)
        for _ in 0..<200 {
            if !state.isBusy && !state.cues[0].targetText.isEmpty { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let callsAfterReseed = transport.callCount
        XCTAssertEqual(callsAfterReseed, 2)
        state.cues[0].targetText = ""
        _ = state.persistActiveProject()
        state.requestTranslationWithCostGate(indices: [0], providerOverride: .openAI, modelOverride: "gpt-5.4-mini")
        try store.clearTranslationCache()
        for _ in 0..<200 {
            if !state.isBusy && state.pendingCostGate != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let callsAfterLiveInvalidation = transport.callCount
        XCTAssertEqual(callsAfterLiveInvalidation, 2, "requestTranslationWithCostGate(indices:) on $0.00 quote must NEVER silently fire paid network call on cache miss")
        XCTAssertNotNil(state.pendingCostGate, "Must prompt user via CostGate when $0.00 cached quote turns payable")

        // 3. OpenAI token-based audio usage on HTTP 200 malformed payload is captured instead of dropped
        let badTokenAudio = Data(#"{"usage":{"type":"tokens","input_tokens":150,"output_tokens":30},"text":123}"#.utf8)
        let badAudioTransport = ScriptedMockTransport { _, _ in
            HTTPResponseData(statusCode: 200, body: badTokenAudio)
        }
        var asrCfg = AppSettings()
        asrCfg.whisperCLIPath = "__disabled__"
        asrCfg.openAIASRModel = "gpt-4o-transcribe"
        let usageBeforeAudio = store.loadUsageRecords().count
        do {
            _ = try await TranscriptionService.transcribe(
                videoURL: wavURL,
                engine: .openAIWhisper,
                timeRangeMs: (400, 1_800),
                settings: asrCfg,
                preset: .warmAmberDefault,
                workingDir: tmpDir.appendingPathComponent("bad_tok_asr", isDirectory: true),
                store: store,
                keyStore: keys,
                transport: badAudioTransport,
                usageProject: proj
            )
            XCTFail("Malformed OpenAI token-billed audio payload must throw")
        } catch {
            // expected
        }
        XCTAssertEqual(store.loadUsageRecords().count, usageBeforeAudio + 1, "Token-based OpenAI audio usage on HTTP 200 bad payload must be recorded")

        // 4. Shinjitai wrapped Japanese vs Chinese+Japanese bilingual
        let wrappedShinjitai = SubtitleCodec.parseSRT("1\n00:00:00,000 --> 00:00:01,800\n東京駅\nすぐそこです\n")
        XCTAssertFalse(wrappedShinjitai.isFullyBilingual)
        XCTAssertEqual(wrappedShinjitai.cues.first?.sourceText, "東京駅すぐそこです")
        XCTAssertEqual(wrappedShinjitai.cues.first?.targetText, "")

        let trueZhJa = SubtitleCodec.parseSRT("1\n00:00:00,000 --> 00:00:01,800\n谢谢\nありがとう\n")
        XCTAssertTrue(trueZhJa.isFullyBilingual)
        XCTAssertEqual(trueZhJa.cues.first?.targetText, "谢谢")
        XCTAssertEqual(trueZhJa.cues.first?.sourceText, "ありがとう")

        // 5. Pure-macOS AVAudioFile fallback (`allowFFmpegPipe: false`) is bit-exact deterministic across repeated runs
        let fb1 = await TimelineGapDetector.extractAcousticProfile(from: wavURL, binMs: 50, allowFFmpegPipe: false)
        let fb2 = await TimelineGapDetector.extractAcousticProfile(from: wavURL, binMs: 50, allowFFmpegPipe: false)
        XCTAssertFalse(fb1.bins.isEmpty)
        XCTAssertEqual(fb1.bins, fb2.bins)
    }
}
#endif
