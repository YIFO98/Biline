#if BILINE_OFFLINE_TESTS
import Foundation
import XCTest
import BilineCore
@testable import Biline

final class DraftRecoveryTests: XCTestCase {
    @MainActor
    func testSaveAsForksOnlyLocalDraftAndProjectTerms() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let p = BilineProject(title: "两窗")
        let cue = SubtitleCue(index: 1, startMs: 30, endMs: 1_520, sourceText: "test", targetText: "原稿")
        try store.saveProjectSnapshot(p, cues: [cue], creating: true)
        try store.saveGlossaryEntry(GlossaryEntry(sourceTerm: "local", targetTerm: "本片", scope: .project, projectId: p.id))
        let a = AppState(initialProjectId: p.id, store: store)
        let b = AppState(initialProjectId: p.id, store: store)
        a.cues[0].targetText = "先保存的版本"
        XCTAssertTrue(a.persistActiveProject())
        b.cues[0].targetText = "本窗草稿"
        b.activeProject?.customStyle.lineSpacing = 17
        XCTAssertFalse(b.persistActiveProject())
        XCTAssertTrue(b.hasUnsavedDraft)
        XCTAssertEqual(b.saveProblem, .newer)
        XCTAssertFalse(b.reloadAfterConflict())
        XCTAssertFalse(b.saveDraftAsCopy(title: " \n "))
        XCTAssertTrue(b.saveDraftAsCopy(title: " 本窗保留 "))
        let fresh = try XCTUnwrap(b.activeProject)
        XCTAssertNotEqual(fresh.id, p.id)
        XCTAssertEqual(fresh.title, "本窗保留")
        XCTAssertEqual(fresh.customStyle.lineSpacing, 17)
        XCTAssertEqual(store.loadCues(for: fresh.id).first?.targetText, "本窗草稿")
        XCTAssertEqual(store.loadCues(for: p.id).first?.targetText, "先保存的版本")
        XCTAssertEqual(Set(store.loadGlossaryEntries().compactMap(\.projectId)), Set([p.id, fresh.id]))
        XCTAssertFalse(b.hasUnsavedDraft)
        XCTAssertNil(b.saveProblem)
    }

    @MainActor
    func testReloadUsesOneFreshSnapshotAndPreservesDraftAfterDelete() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let a = AppState(store: store)
        let id = try XCTUnwrap(a.activeProject?.id)
        let b = AppState(initialProjectId: id, store: store)
        a.activeProject?.title = "已更新标题"
        a.cues[0].targetText = "最新内容"
        XCTAssertTrue(a.persistActiveProject())
        b.cues[0].targetText = "未保存"
        XCTAssertFalse(b.persistActiveProject())
        XCTAssertTrue(b.reloadAfterConflict(discardLocalEdits: true))
        XCTAssertEqual(b.cues.first?.targetText, "最新内容")
        XCTAssertEqual(b.activeProject?.title, "已更新标题")
        XCTAssertNil(b.saveProblem)
        b.cues[0].targetText = "保留我"
        a.deleteProject(try XCTUnwrap(a.activeProject))
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(b.reloadAfterConflict(discardLocalEdits: true))
        XCTAssertEqual(b.saveProblem, .deleted)
        XCTAssertEqual(b.cues.first?.targetText, "保留我")
        XCTAssertTrue(b.saveDraftAsCopy(title: "救回"))
        XCTAssertEqual(store.loadProjects().count, 1)
        XCTAssertNotEqual(b.activeProject?.id, id)
    }

    @MainActor
    func testDroppedFileAndExitGuardDoNotDiscardAConflictingDraftOrRetainTheWindow() async throws {
        let db = try SQLiteStore(path: ":memory:")
        let p = BilineProject(title: "working")
        let original = SubtitleCue(index: 1, startMs: 0, endMs: 1_200, sourceText: "A")
        try db.saveProjectSnapshot(p, cues: [original], creating: true)
        let registry = WorkspaceExitGuard()
        let owner = AppState(initialProjectId: p.id, store: db)
        registry.register(owner)
        weak var released: AppState?
        do {
            let state = AppState(initialProjectId: p.id, store: db)
            released = state
            registry.register(state)
            XCTAssertFalse(registry.hasUnresolvedDraft)
            owner.cues[0].targetText = "获胜窗口"
            XCTAssertTrue(owner.persistActiveProject())
            state.cues[0].targetText = "冲突草稿"
            XCTAssertFalse(state.persistActiveProject())
            XCTAssertTrue(registry.hasUnresolvedDraft)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("BilineDrop-\(UUID()).srt")
            try "1\n00:00:00,000 --> 00:00:01,000\nElsewhere\n\n".write(to: url, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) }
            var opened: [UUID] = []
            await state.handleDroppedFileURLs([url]) { opened.append($0) }
            XCTAssertEqual(opened.count, 1)
            let id = try XCTUnwrap(opened.first)
            XCTAssertNotEqual(id, p.id)
            XCTAssertEqual(db.loadCues(for: id).first?.sourceText, "Elsewhere")
            state.attachExternalSubtitleToActiveProject(url: url)
            let newProject = try db.projectSnapshot(id: id).project
            XCTAssertFalse(state.openProject(newProject))
            XCTAssertTrue(state.protectsDraft)
            XCTAssertEqual(state.cues[0].targetText, "冲突草稿")
            XCTAssertEqual(db.loadCues(for: p.id).first?.targetText, "获胜窗口")
            registry.unregister(state)
            XCTAssertFalse(registry.hasUnresolvedDraft)
            registry.register(state)
            XCTAssertTrue(registry.hasUnresolvedDraft)
            XCTAssertTrue(state.saveDraftAsCopy(title: "保留草稿"))
            XCTAssertFalse(registry.hasUnresolvedDraft)
        }
        for _ in 0..<20 where released != nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(released)
    }

    @MainActor
    func testUnavailableStorageOpensVisibleTemporarySessionOnly() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("BilineStorage-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.trashItem(at: folder, resultingItemURL: nil) }
        let bad = try SQLiteStore.openWorkspace(at: folder.path)
        XCTAssertTrue(bad.recoveredFromOpenFailure)
        XCTAssertTrue(AppState(store: bad).isTemporarySession)
        let good = try SQLiteStore.openWorkspace(at: folder.appendingPathComponent("fixture.sqlite").path)
        XCTAssertFalse(good.isTemporarySession)
        XCTAssertFalse(good.recoveredFromOpenFailure)
        XCTAssertTrue(good.loadProjects().isEmpty)
    }
}
#endif

#if BILINE_OFFLINE_TESTS
extension DraftRecoveryTests {
    @MainActor
    func testTwoTrialPanelsShareBalanceAndRequireExplicitResolution() async throws {
        let sandbox = try BudgetTrial(limitMicros:100_000)
        let a = TrialBudgetWindow(trial:sandbox)
        let b = TrialBudgetWindow(trial:sandbox)
        await a.run(project:"A", loseSecond:true, delay:0)
        b.reload()
        let entry = try XCTUnwrap(b.unresolved)
        XCTAssertEqual(entry.phase,.unknown)
        XCTAssertEqual(b.balance?.available,40_000)
        await b.run(project:"B", delay:0)
        XCTAssertEqual(b.rows.count,2)
        b.resolve(entry,paid:true)
        await a.run(project:"A", delay:0)
        XCTAssertEqual(a.rows.count,2)
        XCTAssertEqual(a.unresolved?.phase,.paidWithoutResult)
        await a.run(project:"A", retry:entry.id, delay:0)
        XCTAssertNil(a.unresolved)
        XCTAssertEqual(a.balance?.spent,80_000)
        XCTAssertEqual(a.rows.count,3)
        XCTAssertTrue(a.message.contains("复用 1 块"))
        await b.run(project:"A", delay:0)
        XCTAssertEqual(b.rows.count,3)
        XCTAssertTrue(b.message.contains("复用 2 块"))
    }
}
#endif

#if BILINE_OFFLINE_TESTS
private struct ConcurrentSaveReply: HTTPTransport {
    let other: SQLiteStore
    let projectID: UUID
    let limited: Bool
    var transcribing = false
    var delete = false

    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        if delete {
            try other.deleteProject(id: projectID)
            throw CancellationError()
        }
        let prior = try other.projectSnapshot(id:projectID)
        var metadata = prior.project
        metadata.title = "另窗标题"
        var captions = prior.cues
        captions[0].targetText = "另窗手工稿"
        try other.saveProjectSnapshot(metadata,cues:captions,expectedCueRevision:prior.revision)
        if limited { return HTTPResponseData(statusCode:429,body:Data()) }
        if transcribing {
            return HTTPResponseData(statusCode:200,body:Data(#"{"segments":[{"start":0.1,"end":2.7,"text":"late text"}]}"#.utf8))
        }
        let body = #"{"choices":[{"message":{"content":"{\"items\":[{\"id\":0,\"zh\":\"到达太晚的结果\",\"src\":\"\",\"note\":\"\",\"changed\":true}]}"}}],"usage":{"prompt_tokens":12,"completion_tokens":6}}"#
        return HTTPResponseData(statusCode:200,body:Data(body.utf8))
    }
}

extension DraftRecoveryTests {
    @MainActor
    func testLateTranslationOrPolishNeverReplacesForeignMetadata() async throws {
        for editorial in [false,true] {
            for limited in [false,true] {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BilineTwoWriters-\(UUID())")
                defer { try? FileManager.default.trashItem(at:dir,resultingItemURL:nil) }
                let path = dir.appendingPathComponent("scratch.sqlite").path
                let store = try SQLiteStore(path:path)
                let other = try SQLiteStore(path:path)
                let p = BilineProject(title:"原始标题")
                let cue = SubtitleCue(index:1,startMs:0,endMs:1_300,sourceText:"line",targetText:"本窗原稿")
                try store.saveProjectSnapshot(p,cues:[cue],creating:true)
                let state = AppState(initialProjectId:p.id, store:store,
                    keyStore:InMemoryAPIKeyStore(initial:[.openAI:"mock"]),
                    transport:ConcurrentSaveReply(other:other,projectID:p.id,limited:limited))
                if editorial {
                    state.requestEditorialPolish(indices:[0],providerOverride:.openAI,modelOverride:"mock",
                                                 skipCostGate:true,onlyExisting:true)
                } else {
                    state.requestTranslationWithCostGate(indices:[0],providerOverride:.openAI,
                                                         modelOverride:"mock",skipCostGate:true)
                }
                for _ in 0..<100 where state.liveTask?.phase != .failed {
                    try await Task.sleep(nanoseconds:10_000_000)
                }
                let latest = try other.projectSnapshot(id:p.id)
                XCTAssertEqual(latest.project.title,"另窗标题")
                XCTAssertEqual(latest.cues.first?.targetText,"另窗手工稿")
                XCTAssertEqual(state.saveProblem,.newer)
                XCTAssertEqual(state.cues.first?.targetText,"本窗原稿")
                XCTAssertFalse(state.liveTask?.canResume ?? true)
                XCTAssertTrue(state.reloadAfterConflict(discardLocalEdits:true))
                XCTAssertEqual(state.activeProject?.title,"另窗标题")
                XCTAssertEqual(state.cues.first?.targetText,"另窗手工稿")
            }
        }
    }

    @MainActor
    func testTranscriptionInterruptedByEditOrDeletionKeepsTheLocalDraft() async throws {
        guard let ffmpeg = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("ffmpeg unavailable") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BilineASRWindows-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let clip = dir.appendingPathComponent("fixture.mp4")
        let process = try await ShellRunner.run(executable: ffmpeg, arguments: [
            "-n", "-nostdin", "-f", "lavfi", "-i", "color=s=320x180:d=4",
            "-f", "lavfi", "-i", "sine=frequency=420:sample_rate=16000:duration=4",
            "-c:v", "libx264", "-c:a", "aac", clip.path
        ])
        XCTAssertEqual(process.exitCode, 0)
        for variant in 0...2 {
            let path = dir.appendingPathComponent("\(variant).sqlite").path
            let store = try SQLiteStore(path: path)
            let other = try SQLiteStore(path: path)
            let p = BilineProject(title: "原始标题", videoPath: clip.path, durationSeconds: 4)
            let cue = SubtitleCue(index: 1, startMs: 0, endMs: 1_300, sourceText: "line", targetText: "本窗原稿")
            try store.saveProjectSnapshot(p, cues: [cue], creating: true)
            let state = AppState(initialProjectId: p.id, store: store,
                keyStore: InMemoryAPIKeyStore(initial: [.openAI:"mock"]),
                transport: ConcurrentSaveReply(other: other, projectID: p.id, limited: variant == 1,
                                               transcribing: true, delete: variant == 2))
            defer { try? FileManager.default.trashItem(at: state.workRoot.deletingLastPathComponent(), resultingItemURL: nil) }
            state.settings.whisperCLIPath = "__disabled__"
            state.settings.autoRescueIntroGap = false
            await state.runTranscription(engine: .openAIWhisper, language: "auto", modelOverride: "whisper-1")
            XCTAssertEqual(state.saveProblem, variant == 2 ? .deleted : .newer)
            XCTAssertEqual(state.cues.first?.targetText, "本窗原稿")
            XCTAssertEqual(state.selectedCueId, cue.id)
            XCTAssertFalse(state.liveTask?.canResume ?? true)
            XCTAssertFalse(state.isBusy)
            if variant == 2 {
                XCTAssertTrue(other.loadProjects().isEmpty)
                XCTAssertTrue(other.loadJobs().isEmpty)
                XCTAssertTrue(state.saveDraftAsCopy(title: "保留本窗"))
                XCTAssertNotEqual(state.activeProject?.id, p.id)
            } else {
                XCTAssertEqual(try other.projectSnapshot(id: p.id).project.title, "另窗标题")
                XCTAssertEqual(other.loadCues(for: p.id).first?.targetText, "另窗手工稿")
                XCTAssertTrue(state.reloadAfterConflict(discardLocalEdits: true))
                XCTAssertEqual(state.activeProject?.title, "另窗标题")
            }
        }
    }

    @MainActor
    func testReleasedRetryCannotHideAnEarlierChargeWithoutResult() async throws {
        for sent in [false, true] {
            let trial = try BudgetTrial(limitMicros: 100_000)
            let window = TrialBudgetWindow(trial: trial)
            let other = try trial.connect()
            await window.run(project: "A", loseSecond: true, delay: 0)
            let first = try XCTUnwrap(window.unresolved)
            window.resolve(first, paid: true)
            let request = try TrialRequest(operation: "mock", label: "工程 A · 第 2 块",
                                           fingerprint: "demo-v1-A-1", estimateMicros: 20_000)
            guard case .reserved(let second) = try other.reserve(request, retrying: first.id) else {
                return XCTFail("Expected a new reservation")
            }
            if sent {
                try other.markSent(second)
                try other.markUnknown(second)
                try other.reconcile(second, verifiedChargeMicros: 0)
            } else {
                try other.releaseUnsent(second)
            }
            window.reload()
            XCTAssertEqual(window.unresolved?.id, first.id)
            XCTAssertEqual(window.balance?.spent, 60_000)
            XCTAssertEqual(window.balance?.held, 0)
            await window.run(project: "A", delay: 0)
            XCTAssertEqual(window.rows.count, 3, "No new request without a fresh confirmation")
            XCTAssertEqual(window.balance?.spent, 60_000)
            await window.run(project: "A", retry: first.id, delay: 0)
            XCTAssertNil(window.unresolved)
            XCTAssertEqual(window.rows.count, 4)
            XCTAssertEqual(window.balance?.spent, 80_000)
            XCTAssertEqual(window.balance?.held, 0)
        }
    }
}
#endif
