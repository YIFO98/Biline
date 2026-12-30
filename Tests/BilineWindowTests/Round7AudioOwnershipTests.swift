#if BILINE_OFFLINE_TESTS
import Foundation
import XCTest
import BilineCore
@testable import Biline

/// The first response is already billable. A changed input must stop the next
/// request without losing the first receipt or applying its text to another file.
final class Round7AudioOwnershipTests: XCTestCase {
    private enum Mutation: String, Sendable { case none, importDraft, swapMedia, droppedReply }
    private enum Entry: String { case studio, batch, gap }

    private actor SourceProbe: HTTPTransport {
        let mutation: Mutation
        let peer: SQLiteStore
        let project: BilineProject
        let url: URL
        private(set) var calls = 0
        init(_ mutation: Mutation, peer: SQLiteStore, project: BilineProject, url: URL) {
            self.mutation = mutation
            self.peer = peer
            self.project = project
            self.url = url
        }
        func send(_ request: URLRequest) async throws -> HTTPResponseData {
            calls += 1
            if calls == 1 {
                switch mutation {
                case .none: break
                case .droppedReply: throw URLError(.timedOut)
                case .importDraft:
                    var user = SubtitleCue(index: 1, startMs: 100, endMs: 1100, sourceText: "Imported draft")
                    user.isLocked = true
                    let latest = try peer.projectSnapshot(id: project.id)
                    try peer.saveProjectSnapshot(latest.project, cues: [user], expectedCueRevision: latest.revision)
                case .swapMedia:
                    let old = url.deletingLastPathComponent().appendingPathComponent("original.wav")
                    try FileManager.default.moveItem(at: url, to: old)
                    try FileManager.default.copyItem(at: old, to: url)
                }
            }
            if request.url?.path.hasSuffix("/audio/transcriptions") == true {
                return HTTPResponseData(statusCode: 200, body: Data(#"{"duration":1,"text":"Hello there.","words":[{"start":0.1,"end":1.0,"word":"Hello there."}],"segments":[{"start":0.1,"end":1.0,"text":"Hello there."}]}"#.utf8))
            }
            let text = #"{"segments":[{"start_sec":0.1,"end_sec":1.2,"text":"A short line."}]}"#
            let obj: [String: Any] = [
                "candidates": [["content": ["parts": [["text": text]]]]],
                "usageMetadata": ["promptTokenCount": 1000, "candidatesTokenCount": 20]
            ]
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: obj))
        }
    }

    @MainActor
    private func probe(_ entry: Entry, _ mutation: Mutation, duration: Int = 193) async throws {
        guard let ffmpeg = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("Requires ffmpeg") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("BilineAudioGuard-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.trashItem(at: folder, resultingItemURL: nil) }
        let source = folder.appendingPathComponent("source.wav")
        let result = try await ShellRunner.run(executable: ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-n", "-f", "lavfi", "-i",
            "sine=frequency=433:duration=\(duration):sample_rate=16000", "-ac", "1", "-c:a", "pcm_s16le", source.path
        ])
        XCTAssertEqual(result.exitCode, 0)
        let stamp = try MediaStamp(source)
        let sql = folder.appendingPathComponent("test.sqlite").path
        let db = try SQLiteStore(path: sql)
        let project = BilineProject(title: "Audio", videoPath: source.path, width: 640, height: 360,
                                    fps: 24, durationSeconds: Double(duration), selectedGlossaryPackId: GlossaryPack.noPackId)
        try db.saveProjectSnapshot(project, cues: [], creating: true)
        let wire = SourceProbe(mutation, peer: try SQLiteStore(path: sql), project: project, url: source)
        let local = InMemoryAPIKeyStore(initial: [.gemini: "offline-only", .openAI: "offline-only"])
        let state = AppState(initialProjectId: project.id, store: db, keyStore: local, transport: wire)
        state.player.isMuted = true
        state.settings.geminiASRModel = "gemini-3.8-flash"
        let queue = BatchPipelineStore()
        switch entry {
        case .studio:
            await state.runTranscription(engine: .geminiAPI, language: "auto")
        case .batch:
            queue.recipe = BatchWorkflowRecipe(flowMode: .transcribeAndTranslateOnly,
                targetLanguage: TranslationTargetLanguage.none, enableEditorialPolish: false,
                deliveryMode: .studioOnly, asrEngine: .geminiAPI, autoCleanTempCache: false)
            queue.enqueue(projects: [project], store: db)
            let plan = queue.batchApproval(settings: state.settings, stylePresets: state.stylePresets,
                glossary: state.glossary, store: db, translator: state.translationPipeline, editorial: state.editorialPipeline)
            queue.startBatch(settings: state.settings, stylePresets: state.stylePresets, glossary: state.glossary,
                store: db, keyStore: local, transport: wire, approval: plan,
                workRootResolver: { _ in folder.appendingPathComponent("work") }, onProjectsUpdated: {})
            for _ in 0..<3000 where queue.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertFalse(queue.isRunning)
        case .gap:
            _ = await state.runBatchGapRetranscription(intervals: [(1200, 2800), (5100, 7200)],
                                                       engine: .openAIWhisper, modelOverride: "whisper-1")
        }
        let count = await wire.calls
        let snapshot = try db.projectSnapshot(id: project.id)
        let fromWire = db.loadUsageRecords().filter { $0.projectId == project.id && $0.costUSD > 0 }
        let expected = mutation == .none ? 2 : 1
        print("R7_AUDIO \(entry.rawValue) \(mutation.rawValue) requests=\(count) receipts=\(fromWire.count) rows=\(snapshot.cues.count) held=\(try db.heldBudgetUSD())")
        XCTAssertEqual(count, expected)
        if mutation == .droppedReply {
            XCTAssertTrue(fromWire.isEmpty)
            XCTAssertGreaterThan(try db.heldBudgetUSD(), 0)
            XCTAssertEqual(db.loadPendingBudgetReceipts().filter { $0.projectId == project.id }.count, 1)
            XCTAssertTrue(snapshot.cues.isEmpty)
            return
        }
        XCTAssertEqual(fromWire.count, expected)
        XCTAssertEqual(try db.heldBudgetUSD(), 0, accuracy: 1e-10)
        XCTAssertTrue(db.loadPendingBudgetReceipts().isEmpty)
        switch mutation {
        case .droppedReply: XCTFail("Missing pending request")
        case .none:
            XCTAssertEqual(snapshot.cues.count, 2)
        case .importDraft:
            XCTAssertEqual(snapshot.cues.map(\.sourceText), ["Imported draft"])
            XCTAssertTrue(snapshot.cues.first?.isLocked == true)
        case .swapMedia:
            XCTAssertNotEqual(try MediaStamp(source), stamp)
            XCTAssertTrue(snapshot.cues.isEmpty)
        }
        if entry == .batch {
            let item = try XCTUnwrap(queue.items.first)
            XCTAssertEqual(item.actualCostUSD, fromWire.reduce(0.0) { $0 + $1.costUSD }, accuracy: 1e-9)
        }
    }

    @MainActor func testDroppedReplyKeepsTheAudioReservation() async throws { try await probe(.batch, .droppedReply, duration: 5) }
    @MainActor func testEachCompletedBatchChunkIsCountedOnce() async throws { try await probe(.batch, .none) }
    @MainActor func testNextGapUsesTheCommittedRevisionOfTheFirst() async throws { try await probe(.gap, .none, duration: 9) }
    @MainActor func testUnchangedChunksContinueNormally() async throws { try await probe(.studio, .none) }
    @MainActor func testAnotherWindowImportStopsTheNextAudioCharge() async throws { try await probe(.studio, .importDraft) }
    @MainActor func testBatchImportAfterChunkOneStopsTheNextAudioCharge() async throws { try await probe(.batch, .importDraft) }
    @MainActor func testReplacedAudioCannotReceivePriorTranscript() async throws { try await probe(.studio, .swapMedia, duration: 5) }
    @MainActor func testReplacingTheSourceDuringGapFillDoesNotModifyItsReplacement() async throws { try await probe(.gap, .swapMedia, duration: 9) }
}
#endif
