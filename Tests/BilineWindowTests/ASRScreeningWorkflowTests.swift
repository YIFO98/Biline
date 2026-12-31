#if BILINE_OFFLINE_TESTS
import Foundation
import XCTest
import BilineCore
@testable import Biline

final class ASRScreeningWorkflowTests: XCTestCase {
    private actor AudioReply: HTTPTransport {
        let body: String
        private(set) var sends = 0

        init(_ body: String) { self.body = body }

        func send(_ request: URLRequest) async throws -> HTTPResponseData {
            sends += 1
            XCTAssertTrue(request.url?.path.hasSuffix("/audio/transcriptions") == true)
            return HTTPResponseData(statusCode: 200, body: Data(body.utf8))
        }
    }

    @MainActor
    private func session(_ reply: AudioReply) async throws -> (AppState, BilineProject, URL) {
        guard let binary = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("Requires ffmpeg") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Biline-Filter-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.trashItem(at: folder, resultingItemURL: nil) }
        let audio = folder.appendingPathComponent("sample.wav")
        let code = try await ShellRunner.run(executable: binary, arguments: [
            "-nostdin", "-v", "error", "-n", "-f", "lavfi", "-i", "sine=frequency=350:duration=8:sample_rate=16000",
            "-ac", "1", audio.path
        ])
        XCTAssertEqual(code.exitCode, 0)
        let store = try SQLiteStore(path: ":memory:")
        let project = BilineProject(title: "Offline", videoPath: audio.path, durationSeconds: 8,
                                    selectedGlossaryPackId: GlossaryPack.noPackId)
        let prior = SubtitleCue(index: 1, startMs: 4100, endMs: 6400, sourceText: "My own words.",
                                targetText: "我的手稿。", reviewStateOverride: .humanConfirmed)
        try store.saveProjectSnapshot(project, cues: [prior], creating: true)
        let state = AppState(initialProjectId: project.id, store: store,
                             keyStore: InMemoryAPIKeyStore(initial: [.openAI: "fixture"]), transport: reply)
        state.settings.openAIASRModel = "whisper-1"
        state.settings.autoRescueIntroGap = false
        state.settings.whisperCLIPath = "__disabled__"
        return (state, project, folder)
    }

    @MainActor
    func testRejectedGapReportsCountAndSettlesOnceWithoutChangingDraft() async throws {
        let reply = AudioReply(#"{"duration":2,"segments":[{"start":0,"end":0.6,"text":"Theme!"},{"start":0.8,"end":1.8,"text":"a a a a"}]}"#)
        let (state, project, _) = try await session(reply)
        let before = try state.store.projectSnapshot(id: project.id)
        for _ in 0..<2 {
            let result = await state.runBatchGapRetranscription(intervals: [(1000, 3000)], engine: .openAIWhisper)
            XCTAssertTrue(result.insertedCues.isEmpty)
            XCTAssertTrue(state.liveTask?.subtitle.contains("拦截 2 条") == true)
            XCTAssertTrue(state.activeProject?.completedGapRescues.isEmpty == true)
            XCTAssertEqual(try state.store.projectSnapshot(id: project.id).revision, before.revision)
            XCTAssertEqual(state.store.loadCues(for: project.id), before.cues)
        }
        let count = await reply.sends
        XCTAssertEqual(count, 1)
        XCTAssertEqual(state.store.loadUsageRecords().count, 1)
        XCTAssertEqual(try state.store.heldBudgetUSD(), 0, accuracy: 1e-9)
    }

    @MainActor
    func testFullRejectionKeepsOriginalAndIndicatesUnknownEvenOnReplay() async throws {
        let reply = AudioReply(#"{"usage":{"type":"duration"},"segments":[{"start":0,"end":2,"text":"Thanks for watching!"}]}"#)
        let (state, project, _) = try await session(reply)
        let before = try state.store.projectSnapshot(id: project.id)
        for i in 0...2 {
            await state.runTranscription(engine: .openAIWhisper, language: "auto")
            XCTAssertTrue(state.liveTask?.subtitle.contains("拦截 1 条") == true)
            XCTAssertEqual(state.liveTask?.subtitle.contains("待核"), i != 2)
            XCTAssertEqual(state.store.loadCues(for: project.id), before.cues)
            XCTAssertEqual(try state.store.projectSnapshot(id: project.id).revision, before.revision)
            let pending = state.store.loadPendingBudgetReceipts()
            XCTAssertEqual(pending.count, i < 2 ? 1 : 0)
            if i == 1 {
                try state.store.reconcilePendingBudgetReceipt(id: XCTUnwrap(pending.first).id, verifiedCostUSD: 0)
            }
        }
        let count = await reply.sends
        XCTAssertEqual(count, 1)
    }

    @MainActor
    func testPartialResultIsFlaggedFilterableAndUndoable() async throws {
        let reply = AudioReply(#"{"duration":2,"segments":[{"start":0,"end":0.4,"text":"theme"},{"start":0.9,"end":1.8,"text":"Wait!","no_speech_prob":0.73,"avg_logprob":-0.1}]}"#)
        let (state, project, _) = try await session(reply)
        let result = await state.runBatchGapRetranscription(intervals: [(1000, 3000)], engine: .openAIWhisper)
        XCTAssertEqual(result.insertedCues.map(\.sourceText), ["Wait!"])
        XCTAssertTrue(state.liveTask?.subtitle.contains("拦截 1 条") == true)
        XCTAssertTrue(state.reloadAfterConflict())
        state.cueFilter = .issues
        state.selectedIssueCategory = .suspectedHallucination
        XCTAssertEqual(state.filteredCues.map(\.sourceText), ["Wait!"])
        state.selectAllFilteredCues()
        XCTAssertEqual(state.deleteCues(ids: state.visibleDeletionIDs), 1)
        XCTAssertEqual(state.store.loadCues(for: project.id).map(\.targetText), ["我的手稿。"])
        XCTAssertTrue(state.reloadAfterConflict())
        XCTAssertTrue(state.undoLastCueBatchOperation())
        XCTAssertEqual(state.suspectedHallucinationCount, 1)
        let count = await reply.sends
        XCTAssertEqual(count, 1)
    }

    @MainActor
    func testBatchFullTrackReplacementCannotReviveDeletedTrackOrExportOnlyNoise() async throws {
        for noisy in [true, false] {
            let reply = AudioReply(noisy
                ? #"{"duration":8,"segments":[{"start":0,"end":0.8,"text":"theme"}]}"#
                : #"{"duration":8,"segments":[{"start":0,"end":1,"text":"Hello!"}]}"#)
            let (state, project, folder) = try await session(reply)
            XCTAssertTrue(state.deleteCue(id: try XCTUnwrap(state.selectedCueId)))
            let db = state.store
            let queue = BatchPipelineStore()
            queue.recipe = BatchWorkflowRecipe(flowMode: .transcribeAndTranslateOnly,
                targetLanguage: TranslationTargetLanguage.none, enableEditorialPolish: false,
                deliveryMode: .studioOnly, asrEngine: .openAIWhisper, autoCleanTempCache: false)
            queue.enqueue(projects: [try db.projectSnapshot(id: project.id).project], store: db)
            let plan = queue.batchApproval(settings: state.settings, stylePresets: state.stylePresets,
                glossary: state.glossary, store: db, translator: state.translationPipeline, editorial: state.editorialPipeline)
            queue.startBatch(settings: state.settings, stylePresets: state.stylePresets, glossary: state.glossary,
                store: db, keyStore: state.keyStore, transport: reply, approval: plan,
                workRootResolver: { _ in folder.appendingPathComponent("work") }, onProjectsUpdated: {})
            for _ in 0..<1000 where queue.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertFalse(queue.isRunning)
            let item = try XCTUnwrap(queue.items.first)
            let saved = try db.projectSnapshot(id: project.id)
            if noisy {
                XCTAssertTrue(item.statusDetail.contains("拦截 1 条"), item.statusDetail)
                XCTAssertTrue(saved.cues.isEmpty)
                XCTAssertEqual(saved.project.batchUndoHistory.count, 1)
            } else {
                XCTAssertEqual(saved.cues.map(\.sourceText), ["Hello!"], item.statusDetail)
                XCTAssertTrue(saved.project.batchUndoHistory.isEmpty)
            }
            let count = await reply.sends
            XCTAssertEqual(count, 1)
        }
    }

    @MainActor
    func testCueCheckResultsCannotAuthorizeAnotherFileOrSurviveWindowClose() async throws {
        let reply = AudioReply(#"{"duration":2,"text":"Cached"}"#)
        let (state, project, folder) = try await session(reply)
        await state.scanTimelineSpeechGaps()
        XCTAssertNotNil(state.audioProfile.stamp)
        let audio = URL(fileURLWithPath: try XCTUnwrap(project.videoPath))
        let another = folder.appendingPathComponent("other.wav")
        try FileManager.default.moveItem(at: audio, to: another)
        try FileManager.default.copyItem(at: another, to: audio)
        state.startApprovedGapRetranscription(
            approvedProjectId: project.id, approvedMediaPath: audio.path, approvedRevision: state.cueRevision,
            requests: [.init(startMs: 1000, endMs: 3000)], engine: .openAIWhisper)
        XCTAssertNil(state.audioProfile.stamp)
        XCTAssertTrue(state.suspectedGaps.isEmpty)
        XCTAssertTrue(state.toastMessage?.contains("原片已变化") == true)
        await state.scanTimelineSpeechGaps()
        XCTAssertNotNil(state.audioProfile.samples)
        state.stopWorkspaceChecks()
        XCTAssertNil(state.audioProfile.samples)
        XCTAssertFalse(state.isScanningGaps)
        let count = await reply.sends
        XCTAssertEqual(count, 0)
    }
}
#endif
