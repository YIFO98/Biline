#if BILINE_OFFLINE_TESTS
import AppKit
import Foundation
@testable import BilineCore
import XCTest
@testable import Biline

final class CueEditingSafetyTests: XCTestCase {
    @MainActor private func editor(_ rows: [SubtitleCue], _ setup: (inout BilineProject) -> Void = { _ in }) throws -> AppState {
        let db = try SQLiteStore(path: ":memory:")
        var p = BilineProject(title: "synthetic", durationSeconds: 8)
        setup(&p)
        try db.saveProjectSnapshot(p, cues: rows, creating: true)
        return AppState(initialProjectId: p.id, store: db, keyStore: InMemoryAPIKeyStore())
    }
    private var rows: [SubtitleCue] {
        [SubtitleCue(index: 1, startMs: 200, endMs: 500, sourceText: "Huh?", flags: [.suspectedHallucination]),
         SubtitleCue(index: 2, startMs: 1000, endMs: 1800, sourceText: "Keep this one"),
         SubtitleCue(index: 3, startMs: 2100, endMs: 3000, sourceText: "And this one")]
    }
    @MainActor func testDeleteFinalAuthorizedRowReopen() throws {
        let data = rows
        let e = try editor(data) { p in
            p.plan[.translate] = .failed(message: "fixture", resumeFromChunk: 0)
            p.pendingResumeCheckpoint = .init(kind: "translate", remainingCueIds: [data[0].id], provider: .openAI, modelId: "fixture", glossaryPackId: "fixture")
        }
        XCTAssertEqual(e.liveTask?.latestCueId, data[0].id)
        XCTAssertTrue(e.deleteCue(id: data[0].id))
        XCTAssertTrue(e.reloadAfterConflict())
        XCTAssertNotEqual(e.liveTask?.canResume, true, e.liveTask?.title ?? "")
        XCTAssertTrue(e.undoLastCueBatchOperation())
        XCTAssertTrue(e.reloadAfterConflict())
        XCTAssertEqual(e.activeProject?.pendingResumeCheckpoint?.remainingCueIds, [data[0].id])
        XCTAssertTrue(e.store.loadUsageRecords().isEmpty)
    }
    @MainActor func testKeyboardNeverDeletesHiddenItemsOnSecondPress() throws {
        let data = rows
        let e = try editor(data)
        e.selectAllFilteredCues()
        e.cueFilter = .issues
        e.selectedIssueCategory = .suspectedHallucination
        XCTAssertEqual(e.visibleDeletionIDs, [data[0].id])
        XCTAssertEqual(e.deleteCues(ids: e.visibleDeletionIDs), 1)
        XCTAssertNil(e.selectedCue)
        XCTAssertEqual(e.deleteCues(ids: e.visibleDeletionIDs), 0, "Second keyboard action should not target hidden rows")
        XCTAssertEqual(e.cues.map(\.sourceText), Array(data.dropFirst().map(\.sourceText)))
    }
    @MainActor func testKeepDuringLoop() throws {
        var data = rows
        data[2].flags.insert(.suspectedHallucination)
        let e = try editor(data)
        e.cueFilter = .issues
        e.selectedIssueCategory = .suspectedHallucination
        e.loopActiveCue = true
        e.seek(toMs: data[0].startMs)
        e.clearHallucinationWarning(id: data[0].id)
        XCTAssertEqual(e.selectedCueId, data[2].id)
        e.syncSelectionToPlayheadIfNeeded()
        XCTAssertEqual(e.selectedCueId, data[2].id, "the observer picked an invisible row again")
        XCTAssertFalse(e.loopActiveCue && e.selectedCueId == data[0].id)
    }
    @MainActor func testLegacyUndoKeepsNewDraft() throws {
        let data = rows
        let e = try editor(data) { p in
            p.batchUndoHistory = [CueBatchUndoSnapshot(label: "legacy", previousCues: Array(data.dropFirst()))]
        }
        e.seek(toMs: 3600)
        let id = try XCTUnwrap(e.insertBlankCueAtPlayhead())
        e.updateCueTextInline(id: id, sourceText: "Never discard")
        e.updateCueTextInline(id: id, targetText: "手动新稿")
        _ = e.undoLastCueBatchOperation()
        XCTAssertEqual(e.cues.first(where: { $0.id == id })?.targetText, "手动新稿")
        XCTAssertTrue(e.reloadAfterConflict())
        XCTAssertEqual(e.cues.first(where: { $0.id == id })?.targetText, "手动新稿")
    }
    @MainActor func testBlankNotInPaidScope() throws {
        let e = try editor(rows)
        e.seek(toMs: 3600)
        let id = try XCTUnwrap(e.insertBlankCueAtPlayhead())
        let i = try XCTUnwrap(e.cues.firstIndex { $0.id == id })
        XCTAssertFalse(e.pendingDeltaReviewIndices.contains(i))
        XCTAssertEqual(StudioTranslationMode.pendingDeltaReview.eligibleIndices([i], in: e.cues), [])
        XCTAssertEqual(StudioTranslationMode.fastTranslate.eligibleIndices([i], in: e.cues), [])
    }
    @MainActor func testEqualStartUndoOrder() throws {
        var data = rows
        data[1].startMs = 200
        let e = try editor(data)
        XCTAssertTrue(e.deleteCue(id: data[0].id))
        XCTAssertTrue(e.undoLastCueBatchOperation())
        XCTAssertEqual(e.cues.map(\.id), data.map(\.id))
    }

    @MainActor private func editor() throws -> AppState {
        let db = try SQLiteStore(path: ":memory:")
        let p = BilineProject(title: "synthetic", durationSeconds: 8)
        let data = [SubtitleCue(index: 1, startMs: 200, endMs: 500, sourceText: "Huh?", flags: [.suspectedHallucination]),
                    SubtitleCue(index: 2, startMs: 1000, endMs: 1800, sourceText: "A spoken line."),
                    SubtitleCue(index: 3, startMs: 2200, endMs: 3100, sourceText: "Another phrase")]
        try db.saveProjectSnapshot(p, cues: data, creating: true)
        return AppState(initialProjectId: p.id, store: db, keyStore: InMemoryAPIKeyStore())
    }
    @MainActor func testChineseDirectBlankCue() throws {
        let e = try editor()
        e.setWorkflowMode(.monolingualDirect)
        e.seek(toMs: 3200)
        let id = try XCTUnwrap(e.insertBlankCueAtPlayhead())
        e.updateCueTextInline(id: id, sourceText: "手动")
        e.updateCueTextInline(id: id, sourceText: "手动添加")
        e.commitInlineCueEdit()
        XCTAssertTrue(e.reloadAfterConflict())
        let newRow = try XCTUnwrap(e.cues.first { $0.id == id })
        let style = try XCTUnwrap(e.activeProject?.customStyle)
        XCTAssertTrue(SubtitleCodec.resolveVisibleTracks(for: newRow, preset: style, mode: .chineseOnly).isVisible)
        XCTAssertTrue(SubtitleCodec.exportSRT(cues: [newRow], mode: .chineseOnly).contains("手动添加"))
    }
    @MainActor func testUndoAfterPeerMetadataSave() throws {
        let e = try editor()
        let id = e.cues[1].id
        XCTAssertTrue(e.deleteCue(id: e.cues[0].id))
        e.beginInlineCueEdit(id: id)
        var peer = try XCTUnwrap(e.activeProject)
        peer.title = "New peer title"
        try e.store.saveProject(peer)
        _ = e.undoLastCueBatchOperation()
        XCTAssertEqual(try e.store.projectSnapshot(id: peer.id).project.title, peer.title)
    }
    @MainActor func testHiddenSidebarShortcuts() throws {
        let e = try editor()
        e.selectAllFilteredCues()
        e.editLayout.indexVisible = false
        XCTAssertTrue(e.visibleDeletionIDs.isEmpty)
    }
    @MainActor func testPinnedCorrectedTextCannotBeBatchDeletedAsSuspected() throws {
        let db = try SQLiteStore(path: ":memory:")
        let p = BilineProject(title: "synthetic", durationSeconds: 8)
        let data = [SubtitleCue(index: 1, startMs: 200, endMs: 500, sourceText: "Huh?", flags: [.suspectedHallucination]),
                    SubtitleCue(index: 2, startMs: 1000, endMs: 1800, sourceText: "Hmm", flags: [.suspectedHallucination]),
                    SubtitleCue(index: 3, startMs: 2200, endMs: 3100, sourceText: "Another phrase")]
        try db.saveProjectSnapshot(p, cues: data, creating: true)
        let e = AppState(initialProjectId: p.id, store: db, keyStore: InMemoryAPIKeyStore())
        e.cueFilter = .issues
        e.selectedIssueCategory = .suspectedHallucination
        e.beginInlineCueEdit(id: data[0].id)
        e.updateCueTextInline(id: data[0].id, sourceText: "Corrected now.")
        XCTAssertEqual(e.suspectedHallucinationCount, 1)
        e.selectAllFilteredCues()
        let capturedIDs = e.visibleDeletionIDs
        XCTAssertEqual(capturedIDs, [data[1].id])
        e.commitInlineCueEdit()
        _ = e.deleteCues(ids: capturedIDs)
        XCTAssertTrue(e.reloadAfterConflict())
        XCTAssertEqual(e.cues.first?.sourceText, "Corrected now.")
    }
    @MainActor func testUnsettledReceiptRemainsAfterDeletingUndoingAndRetyping() throws {
        let db = try SQLiteStore(path: ":memory:")
        let p = BilineProject(title: "receipts", durationSeconds: 8)
        let row = SubtitleCue(index: 1, startMs: 1000, endMs: 2500, sourceText: "Hold this line.")
        try db.saveProjectSnapshot(p, cues: [row], creating: true)
        let e = AppState(initialProjectId: p.id, store: db, keyStore: InMemoryAPIKeyStore())
        let scope = ReceiptScope(cues: [row]).batchKey(hash: "simulated", part: "unit")
        let receipt = try XCTUnwrap(db.reserveBudget(limitUSD: 1, amountUSD: 0.01, projectId: p.id, provider: "offline", modelId: "fixture", scopeKey: scope))
        db.markBudgetReservationUnknown(receipt, detail: "simulated")
        XCTAssertTrue(e.deleteCue(id: row.id))
        XCTAssertTrue(e.reloadAfterConflict())
        XCTAssertTrue(e.undoLastCueBatchOperation())
        XCTAssertTrue(db.hasUnresolvedBudgetReceipt(projectId: p.id, cues: e.cues))
        XCTAssertTrue(e.deleteCue(id: row.id))
        e.seek(toMs: 1000)
        let id = try XCTUnwrap(e.insertBlankCueAtPlayhead())
        e.updateCueTextInline(id: id, sourceText: row.sourceText)
        e.commitInlineCueEdit()
        XCTAssertTrue(e.reloadAfterConflict())
        XCTAssertTrue(db.hasUnresolvedBudgetReceipt(projectId: p.id, cues: e.cues))
        XCTAssertEqual(db.loadPendingBudgetReceipts().map(\.id), [receipt])
        XCTAssertTrue(e.store.loadUsageRecords().isEmpty)
    }
    @MainActor func testMixedUndoAcrossReload() throws {
        let db = try SQLiteStore(path: ":memory:")
        let p = BilineProject(title: "mixed", durationSeconds: 8)
        let data = [SubtitleCue(index: 1, startMs: 200, endMs: 600, sourceText: "take", targetText: "向"),
                    SubtitleCue(index: 2, startMs: 640, endMs: 1300, sourceText: "a turn.", targetText: "右转"),
                    SubtitleCue(index: 3, startMs: 2100, endMs: 2600, sourceText: "another", targetText: "再来")]
        try db.saveProjectSnapshot(p, cues: data, creating: true)
        let e = AppState(initialProjectId: p.id, store: db, keyStore: InMemoryAPIKeyStore())
        e.mergeSelectedWithNext()
        XCTAssertEqual(e.cues.count,2)
        XCTAssertTrue(e.deleteCue(id: e.cues[0].id))
        e.seek(toMs: 3000)
        let added = try XCTUnwrap(e.insertBlankCueAtPlayhead())
        e.updateCueTextInline(id: added, sourceText: "New cue", targetText: "新句")
        e.commitInlineCueEdit()
        XCTAssertTrue(e.reloadAfterConflict())
        XCTAssertTrue(e.undoLastCueBatchOperation())
        XCTAssertTrue(e.reloadAfterConflict())
        XCTAssertTrue(e.undoLastCueBatchOperation())
        XCTAssertTrue(e.reloadAfterConflict())
        XCTAssertEqual(e.cues.map(\.id), data.map(\.id) + [added])
        XCTAssertEqual(e.cues.last?.targetText,"新句")
        XCTAssertEqual(e.cues.last?.effectiveReviewState, .humanConfirmed)
        XCTAssertFalse(e.canUndoCueBatchOperation)
    }

    @MainActor func testMenuUndoAndEditGuardsBlockOutsideStudioModalAndTextFocus() throws {
        let e = try editor(rows)
        let deletedId = e.cues[0].id
        XCTAssertTrue(e.deleteCue(id: deletedId))
        XCTAssertEqual(e.cues.count, 2)
        XCTAssertTrue(e.canUndoCueBatchOperation)

        // 1. Non-studio tabs (Settings / Batch / Glossary) must block menu undo.
        e.selectedSection = .settings
        XCTAssertFalse(e.isStudioInteractionActive)
        XCTAssertFalse(e.canTriggerStudioMenuEdit)
        XCTAssertFalse(e.undoSubtitleFromMenu())
        XCTAssertEqual(e.cues.count, 2)
        e.selectedSection = .studio

        // 2. Open modal sheets (Export / GapRescue / SmartMerge / Translate / Import) must block menu undo.
        e.showExportSheet = true
        XCTAssertFalse(e.isStudioInteractionActive)
        XCTAssertFalse(e.undoSubtitleFromMenu())
        XCTAssertEqual(e.cues.count, 2)
        e.showExportSheet = false

        // 3. Cinema preview overlay must block menu undo.
        e.showCinemaPreview = true
        XCTAssertFalse(e.isStudioInteractionActive)
        XCTAssertFalse(e.undoSubtitleFromMenu())
        XCTAssertEqual(e.cues.count, 2)
        e.showCinemaPreview = false

        // 4. Text field focus inside Studio must block menu undo so ⌘Z while typing never alters cues.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let field = NSTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 24))
        host.addSubview(field)
        window.contentView = host
        e.workspaceHost = host
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertTrue(StudioFocus.editing(window.firstResponder))
        XCTAssertFalse(e.canTriggerStudioMenuEdit)
        XCTAssertFalse(e.undoSubtitleFromMenu())
        XCTAssertEqual(e.cues.count, 2)

        // 5. Once focus leaves the field in clean Studio mode, menu undo succeeds immediately.
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertTrue(e.canTriggerStudioMenuEdit)
        XCTAssertTrue(e.undoSubtitleFromMenu())
        XCTAssertEqual(e.cues.count, 3)
        XCTAssertEqual(e.cues[0].id, deletedId)
    }
}
#endif
