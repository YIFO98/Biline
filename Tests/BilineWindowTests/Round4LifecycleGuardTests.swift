#if BILINE_OFFLINE_TESTS
import Foundation
import XCTest
import BilineCore
@testable import Biline

/// Round-4 cross-entry lifecycle guard tests verifying production paths directly across
/// storage, queueing, quote binding, permanent deletion, export readiness, tail sync,
/// and cross-connection session recovery.
final class Round4LifecycleGuardTests: XCTestCase {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BilineR4-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: 1. Production Tail Sync Excludes Trailing Invisible Punctuation Rows

    func testProductionUnsyncedTailSiblingsExcludesInvisibleRowsAndIncludesVisibleSiblings() {
        var style = SubtitleStylePreset.warmAmberDefault
        style.punctuationStyle = .stripAll

        let rows = (0..<10).map { i in
            SubtitleCue(
                index: i + 1,
                startMs: 2_000 * i,
                endMs: 2_000 * i + 1_900,
                sourceText: i == 9 ? "" : "Word \(i)",
                targetText: i == 9 ? "！？" : "字 \(i)"
            )
        }
        let nav = rows.filter { ExportPreflightInspector.hasExportableText($0, mode: .bilingual, punctuation: .stripAll) }
        XCTAssertEqual(nav.count, 9)
        guard let lastVisible = nav.last else { return XCTFail("Missing visible tail cue") }
        XCTAssertEqual(lastVisible.index, 9)

        let siblings = ExportPreflightInspector.unsyncedTailSiblings(
            for: lastVisible,
            in: rows,
            mode: .bilingual,
            punctuation: .stripAll,
            targetOffset1080: -30
        )
        // Row #10 (index 10, "！？") MUST be excluded; visible row #8 (startMs 14000 >= 17900 - 3500 = 14400? No, 14000 < 14400, so empty or visible-only)
        XCTAssertTrue(siblings.allSatisfy { sib in nav.contains(where: { $0.id == sib.id }) })
        XCTAssertFalse(siblings.contains(where: { $0.index == 10 }))

        // Positive control: visible sibling inside the 3.5s tail window IS returned for sync
        var closeRows = rows
        closeRows[7].startMs = 15_000
        closeRows[7].endMs = 16_000
        let closeSiblings = ExportPreflightInspector.unsyncedTailSiblings(
            for: closeRows[8],
            in: closeRows,
            mode: .bilingual,
            punctuation: .stripAll,
            targetOffset1080: -30
        )
        XCTAssertEqual(closeSiblings.map(\.index), [8])
    }

    // MARK: 2. Unified Export Plan Validation Parity (Primary + Save As + Visible Track Consistency)

    func testUnifiedExportPlanValidationBlocksInvalidCombosAndEmptyTracks() {
        let bilingualCue = SubtitleCue(index: 1, startMs: 0, endMs: 1_500, sourceText: "Hello", targetText: "你好")
        let untranslatedCue = SubtitleCue(index: 1, startMs: 0, endMs: 1_500, sourceText: "Hello", targetText: "")

        // Combined video + subtitles with 0 subtitle extensions checked MUST be blocked for BOTH Primary and Save As
        let emptySubs = TaskLifecycleGuards.validateExportPlan(
            includesVideo: true,
            includesSubtitles: true,
            selectedSubtitleExtensions: [],
            hasVideo: true,
            sourceAllowsBurn: true,
            hasSaveProblem: false,
            isBusy: false,
            hasDelivery: true,
            cues: [bilingualCue],
            preset: .warmAmberDefault,
            mode: .bilingual
        )
        XCTAssertFalse(emptySubs.canExecute)
        XCTAssertNotNil(emptySubs.blockingReason)

        // Mono Chinese preset (`originalBottom.enabled == false`) + `.sourceOnly` MUST be blocked
        let disabledTrack = TaskLifecycleGuards.validateExportPlan(
            includesVideo: true,
            includesSubtitles: true,
            selectedSubtitleExtensions: ["srt", "ass"],
            hasVideo: true,
            sourceAllowsBurn: true,
            hasSaveProblem: false,
            isBusy: false,
            hasDelivery: true,
            cues: [bilingualCue],
            preset: .monoChinesePreset,
            mode: .sourceOnly
        )
        XCTAssertFalse(disabledTrack.canExecute)

        // Untranslated cues + `.chineseOnly`: SRT, ASS, burn, Preflight, and ExportPlan MUST all agree (0 visible, blocked!)
        let emptyTargetSRT = SubtitleCodec.exportSRT(cues: [untranslatedCue], mode: .chineseOnly)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(emptyTargetSRT.isEmpty)
        XCTAssertFalse(ExportPreflightInspector.hasExportableText(untranslatedCue, mode: .chineseOnly, punctuation: .keepAll))
        let emptyTargetPlan = TaskLifecycleGuards.validateExportPlan(
            includesVideo: true,
            includesSubtitles: true,
            selectedSubtitleExtensions: ["srt"],
            hasVideo: true,
            sourceAllowsBurn: true,
            hasSaveProblem: false,
            isBusy: false,
            hasDelivery: true,
            cues: [untranslatedCue],
            preset: .warmAmberDefault,
            mode: .chineseOnly
        )
        XCTAssertFalse(emptyTargetPlan.canExecute)

        // Positive control: valid combined export passes cleanly
        let validPlan = TaskLifecycleGuards.validateExportPlan(
            includesVideo: true,
            includesSubtitles: true,
            selectedSubtitleExtensions: ["srt"],
            hasVideo: true,
            sourceAllowsBurn: true,
            hasSaveProblem: false,
            isBusy: false,
            hasDelivery: true,
            cues: [bilingualCue],
            preset: .warmAmberDefault,
            mode: .bilingual
        )
        XCTAssertTrue(validPlan.canExecute)
        XCTAssertNil(validPlan.blockingReason)
    }

    @MainActor
    func testCombinedBurnRejectsEmptyCompanionSubtitlesAtAppStateBoundary() throws {
        let dir = try makeTempDir("combined-reject")
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let video = dir.appendingPathComponent("src.mp4")
        try Data(repeating: 0x11, count: 2048).write(to: video)
        let db = try SQLiteStore(path: dir.appendingPathComponent("db.sqlite").path)
        let project = BilineProject(title: "Combined", videoPath: video.path, width: 640, height: 360)
        try db.saveProjectSnapshot(project, cues: [
            SubtitleCue(index: 1, startMs: 0, endMs: 1_000, sourceText: "Hi", targetText: "嗨")
        ], creating: true)
        let state = AppState(initialProjectId: project.id, store: db, keyStore: InMemoryAPIKeyStore())
        let out = dir.appendingPathComponent("out.mp4")
        state.startBurnHardSubtitles(
            to: out,
            mode: .bilingual,
            preset: .universalMP4,
            companionSubtitles: [],
            requiresCompanionSubtitles: true,
            revealInFinder: false
        )
        XCTAssertFalse(state.isBusy)
        XCTAssertEqual(state.jobs.first?.status, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
    }

    // MARK: 3. Immediate Post-Panel Destination Capture Detects Late File Arrival

    func testImmediatePostPanelCaptureBlocksFileArrivingDuringSlowCheckSource() throws {
        let dir = try makeTempDir("post-panel")
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let src = dir.appendingPathComponent("src.mp4")
        try Data("source-bytes".utf8).write(to: src)
        let target = dir.appendingPathComponent("delivery.mp4")
        let staged = dir.appendingPathComponent("staged.mp4")
        try Data("new-delivery".utf8).write(to: staged)

        // New pickSavePanelAndBurn order: capture ExportDestination FIRST immediately on `.OK`
        let confirmed = try ExportDestination(url: target, protecting: [src])
        XCTAssertFalse(confirmed.hasExistingFile)

        // Concurrent process creates an unseen file at `target` during `checkSource()`
        let outsider = Data("unseen-concurrent-file".utf8)
        try outsider.write(to: target, options: .withoutOverwriting)

        XCTAssertThrowsError(try ExportDestination.publishStagedGroup(
            [ExportDestination.StagedItem(destination: confirmed, stagedURL: staged, allowOverwrite: confirmed.hasExistingFile)],
            rollbackBackupDir: dir.appendingPathComponent("rollback")
        ))
        XCTAssertEqual(try Data(contentsOf: target), outsider)
    }

    // MARK: 4. Stale Permanent-Delete Confirmation on Non-Active History Project

    @MainActor
    func testStalePermanentDeleteOnNonActiveHistoryProjectPreservesNewerSave() throws {
        let dir = try makeTempDir("non-active-wipe")
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let dbPath = dir.appendingPathComponent("db.sqlite").path
        let dbA = try SQLiteStore(path: dbPath)
        let dbB = try SQLiteStore(path: dbPath)

        let activeProj = BilineProject(title: "Active")
        let targetProj = BilineProject(title: "HistoryTarget")
        let cue = SubtitleCue(index: 1, startMs: 0, endMs: 1_200, sourceText: "Hi", targetText: "旧稿")
        try dbA.saveProjectSnapshot(activeProj, cues: [cue], creating: true)
        let initialRev = try dbA.saveProjectSnapshot(targetProj, cues: [cue], creating: true)

        let historyWindow = AppState(initialProjectId: activeProj.id, store: dbA, keyStore: InMemoryAPIKeyStore())
        let peerWindow = AppState(initialProjectId: targetProj.id, store: dbB, keyStore: InMemoryAPIKeyStore())

        // Peer edits `targetProj` AFTER `historyWindow` opened its confirmation sheet with `initialRev`
        peerWindow.updateCueTextInline(id: cue.id, targetText: "他窗新定稿")
        peerWindow.commitInlineCueEdit()

        historyWindow.permanentlyWipeProjects(
            [targetProj],
            label: targetProj.title,
            expectedRevisions: [targetProj.id: initialRev]
        )

        let reopened = try SQLiteStore(path: dbPath)
        let saved = try XCTUnwrap(reopened.loadCues(for: targetProj.id).first)
        XCTAssertEqual(saved.targetText, "他窗新定稿")
        XCTAssertTrue(saved.isProtectedFromAutomatedOverwrite)

        // Positive control: fresh revision wipes cleanly
        let latestRev = try XCTUnwrap(reopened.cueRevision(for: targetProj.id))
        historyWindow.permanentlyWipeProjects(
            [targetProj],
            label: targetProj.title,
            expectedRevisions: [targetProj.id: latestRev]
        )
        XCTAssertNil(reopened.cueRevision(for: targetProj.id))
    }

    // MARK: 5. Connection Deinit Promotes Active Budget Hold to Pending Receipt Immediately

    func testConnectionDeinitPromotesUnsettledActiveHoldToUnknownPendingReceipt() throws {
        let dir = try makeTempDir("deinit-hold")
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let dbPath = dir.appendingPathComponent("session.sqlite").path
        var holder: SQLiteStore? = try SQLiteStore(path: dbPath)
        _ = try holder?.reserveBudget(
            limitUSD: 5.0,
            amountUSD: 0.25,
            projectId: nil,
            provider: "openAI",
            modelId: "gpt-5.4-mini",
            scopeKey: "deinit-test-scope"
        )
        holder = nil // triggers `SQLiteStore.deinit` while process stays alive

        let observer = try SQLiteStore(path: dbPath)
        let pending = observer.loadPendingBudgetReceipts()
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending[0].scopeKey, "deinit-test-scope")
        XCTAssertEqual(try observer.heldBudgetUSD(), 0.25, accuracy: 1e-9)

        // Re-attempting same scope is blocked until reconciled
        XCTAssertThrowsError(try observer.reserveBudget(
            limitUSD: 5.0,
            amountUSD: 0.25,
            projectId: nil,
            provider: "openAI",
            modelId: "gpt-5.4-mini",
            scopeKey: "deinit-test-scope"
        ))
    }

    // MARK: 6. Controlled-Waitpoint Interleaving (Queue Wait + In-Flight + Reopen DB Audit)

    private actor BarrierMockTransport: HTTPTransport {
        private(set) var requestBodies: [String] = []
        private var released = false
        private var rejectFirst = false
        private var onFirstSend: (@Sendable () throws -> Void)?

        func configure(rejectFirst: Bool = false, released: Bool = false, onFirstSend: (@Sendable () throws -> Void)? = nil) {
            self.rejectFirst = rejectFirst
            self.released = released
            self.onFirstSend = onFirstSend
            self.requestBodies = []
        }

        func release() { released = true }

        func send(_ request: URLRequest) async throws -> HTTPResponseData {
            let bodyStr = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            requestBodies.append(bodyStr)
            let callNum = requestBodies.count
            if callNum == 1 {
                try onFirstSend?()
            }
            for _ in 0..<2_000 {
                if released { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            guard released else { throw URLError(.timedOut) }
            let items: [[String: Any]] = (callNum == 1 && rejectFirst)
                ? []
                : [["id": 0, "zh": "模拟译文", "src": "", "changed": true, "note": ""]]
            let content = String(decoding: try JSONSerialization.data(withJSONObject: ["items": items]), as: UTF8.self)
            let payload: [String: Any] = [
                "choices": [["message": ["content": content]]],
                "usage": ["prompt_tokens": 120, "completion_tokens": 30]
            ]
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: payload))
        }
    }

    @MainActor
    func testLifecycleInterleavingDuringQueueWaitAndInFlightPreservesManualSaves() async throws {
        let dir = try makeTempDir("interleave-queue")
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let dbPath = dir.appendingPathComponent("queue.sqlite").path
        let db = try SQLiteStore(path: dbPath)
        let peerDB = try SQLiteStore(path: dbPath)

        let titles = ["Alpha", "Beta", "Gamma"]
        let projects = titles.map { BilineProject(title: $0, durationSeconds: 2, selectedGlossaryPackId: GlossaryPack.noPackId) }
        for p in projects {
            try db.saveProjectSnapshot(p, cues: [
                SubtitleCue(index: 1, startMs: 0, endMs: 1_000, sourceText: "Cue for \(p.title).")
            ], creating: true)
        }

        let transport = BarrierMockTransport()
        let batch = BatchPipelineStore()
        batch.recipe = BatchWorkflowRecipe(
            flowMode: .bilingualFull,
            enableEditorialPolish: false,
            deliveryMode: .studioOnly,
            outputDestination: .unifiedFolder,
            unifiedOutputDirPath: dir.path,
            autoSkipTranslationForChinese: false,
            autoCleanTempCache: false
        )
        XCTAssertEqual(batch.enqueue(projects: projects, store: db), 3)

        var settings = AppSettings()
        settings.defaultProvider = .openAI
        settings.defaultOpenAIModel = "gpt-5.4-mini"
        settings.monthlyBudgetLimitUSD = 10

        batch.startBatch(
            settings: settings,
            stylePresets: SubtitleStylePreset.builtInPresets,
            glossary: [],
            store: db,
            keyStore: InMemoryAPIKeyStore(initial: [.openAI: "offline-only"]),
            transport: transport,
            workRootResolver: { p in
                let d = dir.appendingPathComponent(p.id.uuidString, isDirectory: true)
                try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
                return d
            },
            onProjectsUpdated: {}
        )
        defer { if batch.isRunning { batch.cancelBatch() } }

        for _ in 0..<800 {
            let ready = projects.allSatisfy { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.id.uuidString).path) }
            let count = await transport.requestBodies.count
            if ready && count == 2 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        let initialBodies = await transport.requestBodies
        let sent = projects.filter { p in initialBodies.contains { $0.contains(p.title) } }
        let waiting = try XCTUnwrap(projects.first { p in !initialBodies.contains { $0.contains(p.title) } })
        XCTAssertEqual(sent.count, 2)

        // Mutate waiting project #3 while queued behind 2-way concurrency limiter
        let waitWin = AppState(initialProjectId: waiting.id, store: peerDB, keyStore: InMemoryAPIKeyStore())
        let waitCue = try XCTUnwrap(waitWin.cues.first)
        waitWin.updateCueTextInline(id: waitCue.id, targetText: "队列等待人工定稿")
        waitWin.commitInlineCueEdit()

        // Mutate in-flight project #1 before response returns
        let flightWin = AppState(initialProjectId: sent[0].id, store: peerDB, keyStore: InMemoryAPIKeyStore())
        let flightCue = try XCTUnwrap(flightWin.cues.first)
        flightWin.updateCueTextInline(id: flightCue.id, targetText: "在途回包前人工定稿")
        flightWin.commitInlineCueEdit()

        await transport.release()
        for _ in 0..<1_600 where batch.isRunning {
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        let finalBodies = await transport.requestBodies
        XCTAssertEqual(finalBodies.filter { $0.contains(waiting.title) }.count, 0)
        XCTAssertEqual(finalBodies.count, 2)

        let reopened = try SQLiteStore(path: dbPath)
        XCTAssertEqual(reopened.loadUsageRecords().count, 2)
        XCTAssertEqual(try reopened.heldBudgetUSD(), 0, accuracy: 1e-12)
        XCTAssertEqual(reopened.loadCues(for: waiting.id).first?.targetText, "队列等待人工定稿")
        XCTAssertEqual(reopened.loadCues(for: sent[0].id).first?.targetText, "在途回包前人工定稿")
        XCTAssertEqual(reopened.loadCues(for: sent[1].id).first?.targetText, "模拟译文")
    }

    // MARK: 7. Peer Finalization During Malformed Reply Stops Strict Retry

    @MainActor
    func testPeerFinalizationDuringMalformedReplyStopsStrictRetryAndKeepsReopenedLedgerAccurate() async throws {
        let dir = try makeTempDir("peer-malformed")
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let dbPath = dir.appendingPathComponent("peer.sqlite").path
        let db = try SQLiteStore(path: dbPath)
        let peerDB = try SQLiteStore(path: dbPath)
        let project = BilineProject(title: "RetryGuard", selectedGlossaryPackId: GlossaryPack.noPackId)
        try db.saveProjectSnapshot(project, cues: [
            SubtitleCue(index: 1, startMs: 0, endMs: 1_200, sourceText: "Check retry guard.")
        ], creating: true)

        let transport = BarrierMockTransport()
        let pid = project.id
        await transport.configure(rejectFirst: true, released: true) {
            let live = try peerDB.projectSnapshot(id: pid)
            var edited = live.cues
            edited[0].targetText = "并发人工确认"
            edited[0].reviewStateOverride = .humanConfirmed
            try peerDB.saveCues(edited, for: pid, expectedRevision: live.revision)
        }

        let app = AppState(
            initialProjectId: project.id,
            store: db,
            keyStore: InMemoryAPIKeyStore(initial: [.openAI: "offline-only"]),
            transport: transport
        )
        app.settings.strictSingleLineGuard = false
        app.requestTranslationWithCostGate(indices: [0], providerOverride: .openAI, modelOverride: "gpt-5.4-mini", allowAutoConfirm: false)
        let gate = try XCTUnwrap(app.pendingCostGate)
        app.pendingCostGate = nil
        gate.onConfirm()
        for _ in 0..<600 {
            try await Task.sleep(nanoseconds: 5_000_000)
            if !app.isBusy && (app.saveProblem != nil || !app.jobs.isEmpty) { break }
        }

        let calls = await transport.requestBodies.count
        XCTAssertEqual(calls, 1)
        let reopened = try SQLiteStore(path: dbPath)
        XCTAssertEqual(reopened.loadCues(for: pid).first?.targetText, "并发人工确认")
        XCTAssertEqual(reopened.loadUsageRecords().count, 1)
        XCTAssertEqual(try reopened.heldBudgetUSD(), 0, accuracy: 1e-12)
    }

    // MARK: 8. Timing Undo Preserves Orthogonal Placement, Blocks Lock, Reverts Cleanly

    @MainActor
    func testTimingUndoPreservesManualOffsetBlocksLockAndRevertsCleanCue() throws {
        for mode in ["clean", "offset", "lock"] {
            let dir = try makeTempDir("timing-undo-\(mode)")
            defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
            let dbPath = dir.appendingPathComponent("undo.sqlite").path
            let db = try SQLiteStore(path: dbPath)
            let p = BilineProject(title: "Timing", durationSeconds: 3)
            let cue = SubtitleCue(index: 1, startMs: 0, endMs: 500, sourceText: "Go.", targetText: "走。")
            try db.saveProjectSnapshot(p, cues: [cue], creating: true)
            let win = AppState(initialProjectId: p.id, store: db, keyStore: InMemoryAPIKeyStore())
            XCTAssertEqual(win.extendShortCuesIntoSafeTrailingSilence(), 1)
            var current = try XCTUnwrap(win.cues.first)
            XCTAssertEqual(current.endMs, 820)
            if mode == "offset" {
                current.verticalOffsetAt1080p = 268
                win.updateCue(current)
            } else if mode == "lock" {
                current.isLocked = true
                win.updateCue(current)
            }
            let applied = win.undoLastCueBatchOperation()
            let reopened = try SQLiteStore(path: dbPath)
            let saved = try XCTUnwrap(reopened.loadCues(for: p.id).first)
            if mode == "clean" {
                XCTAssertTrue(applied)
                XCTAssertEqual(saved.endMs, 500)
                XCTAssertNil(saved.verticalOffsetAt1080p)
            } else if mode == "offset" {
                XCTAssertTrue(applied)
                XCTAssertEqual(saved.endMs, 500)
                XCTAssertEqual(saved.verticalOffsetAt1080p, 268)
            } else {
                XCTAssertFalse(applied)
                XCTAssertTrue(saved.isLocked)
                XCTAssertEqual(saved.endMs, 820)
            }
        }
    }
}
#endif
