#if BILINE_OFFLINE_TESTS
import AppKit
import BilineCore
import XCTest
@testable import Biline

final class CueEditingTests: XCTestCase {
    private var rows: [SubtitleCue] {
        [
            SubtitleCue(index: 1, startMs: 300, endMs: 1200, sourceText: "Keep.", targetText: "保留。"),
            SubtitleCue(index: 2, startMs: 1600, endMs: 2100, sourceText: "Ah!", targetText: "啊！",
                        words: [WordTiming(word: "Ah!", startMs: 1600, endMs: 2100)],
                        altTranslations: ["fixture": "啊"], flags: [.suspectedHallucination],
                        reviewStateOverride: .humanConfirmed, verticalOffsetAt1080p: 73),
            SubtitleCue(index: 3, startMs: 3000, endMs: 4000, sourceText: "Locked.", targetText: "锁定。", isLocked: true),
            SubtitleCue(index: 4, startMs: 5000, endMs: 5450, sourceText: "Huh!", flags: [.suspectedHallucination])
        ]
    }

    @MainActor private func editor(_ rows: [SubtitleCue], database: SQLiteStore? = nil) throws -> AppState {
        let store = try database ?? SQLiteStore(path: ":memory:")
        let project = BilineProject(title: "Editing", durationSeconds: 8)
        try store.saveProjectSnapshot(project, cues: rows, creating: true)
        let state = AppState(initialProjectId: project.id, store: store, keyStore: InMemoryAPIKeyStore())
        XCTAssertEqual(state.activeProject?.id, project.id)
        return state
    }

    @MainActor func testDeleteMaintainsTimeAndSelectionThenUndoPreservesNewText() throws {
        let editor = try editor(rows)
        let initial = editor.cues
        editor.seek(toMs: 1750)
        editor.loopActiveCue = true
        editor.gapAuditionEndMs = 1950
        XCTAssertTrue(editor.deleteCue(id: initial[1].id))
        XCTAssertEqual(editor.cues.map(\.index), [1, 2, 3])
        XCTAssertEqual(editor.currentTimeMs, 1750)
        XCTAssertNil(editor.activeCueAtPlayhead)
        XCTAssertEqual(editor.selectedCueId, initial[2].id)
        XCTAssertFalse(editor.loopActiveCue)
        XCTAssertNil(editor.gapAuditionEndMs)
        XCTAssertFalse(editor.hasUnsavedDraft)
        editor.updateCueTextInline(id: initial[0].id, targetText: "其他句的新稿")
        XCTAssertTrue(editor.undoLastCueBatchOperation())
        XCTAssertEqual(editor.cues[0].targetText, "其他句的新稿")
        XCTAssertEqual(editor.cues[1], initial[1])
        XCTAssertEqual(editor.activeCueAtPlayhead?.id, initial[1].id)
        XCTAssertEqual(editor.cues.map(\.index), [1, 2, 3, 4])
        XCTAssertFalse(editor.canUndoCueBatchOperation)
        XCTAssertFalse(editor.hasUnsavedDraft)
    }

    @MainActor func testFilteredDeletionDoesNotTouchHiddenOrLockedRows() throws {
        let editor = try editor(rows)
        let original = editor.cues
        editor.cueFilter = .issues
        editor.selectedIssueCategory = .suspectedHallucination
        XCTAssertEqual(editor.suspectedHallucinationCount, 2)
        editor.selectAllFilteredCues()
        XCTAssertEqual(editor.selectedCueIds, [original[1].id, original[3].id])
        editor.selectedCueIds.insert(original[2].id)
        editor.searchText = "Huh"
        XCTAssertEqual(editor.visibleDeletionIDs, [original[3].id])
        XCTAssertEqual(editor.deleteCues(ids: editor.visibleDeletionIDs), 1)
        XCTAssertTrue(editor.visibleDeletionIDs.isEmpty)
        XCTAssertTrue(editor.selectedCueIds.isEmpty)
        XCTAssertEqual(editor.searchText, "Huh")
        XCTAssertEqual(editor.cues.map(\.id), Array(original.prefix(3)).map(\.id))
        XCTAssertFalse(editor.deleteCue(id: original[2].id))
        XCTAssertTrue(editor.undoLastCueBatchOperation())
        XCTAssertEqual(editor.cues, original)
        editor.clearHallucinationWarning(id: original[1].id)
        XCTAssertEqual(editor.cues[1].reviewStateOverride, .humanConfirmed)
        XCTAssertEqual(editor.cues[1].sourceText, original[1].sourceText)
        XCTAssertEqual(editor.suspectedHallucinationCount, 1)
        XCTAssertTrue(editor.reloadAfterConflict())
        XCTAssertEqual(editor.suspectedHallucinationCount, 1)
    }

    @MainActor func testBatchDeleteAllReopenSQLiteAndRestoreMetadata() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Biline-Editing-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let path = dir.appendingPathComponent("scratch.sqlite").path
        let first = try editor(rows.filter { !$0.isLocked }, database: SQLiteStore(path: path))
        let original = first.cues
        let id = try XCTUnwrap(first.activeProject?.id)
        first.selectAllFilteredCues()
        XCTAssertEqual(first.deleteCues(ids: first.selectedCueIds), original.count)
        XCTAssertNil(first.selectedCueId)
        XCTAssertFalse(first.isMultiSelectMode)
        XCTAssertTrue(first.cues.isEmpty)
        XCTAssertTrue(first.canUndoCueBatchOperation)
        let db = try SQLiteStore(path: path)
        let second = AppState(initialProjectId: id, store: db, keyStore: InMemoryAPIKeyStore())
        XCTAssertTrue(second.cues.isEmpty)
        XCTAssertTrue(second.undoLastCueBatchOperation())
        XCTAssertEqual(db.loadCues(for: id), original)
        XCTAssertEqual(try db.projectSnapshot(id: id).project.batchUndoHistory.count, 0)
    }

    @MainActor func testInsertInsideGapIsImmediatelyEditableNeverMovesNeighbours() throws {
        let editor = try editor(rows)
        let original = editor.cues
        editor.currentTimeMs = 1100
        XCTAssertNil(editor.insertBlankCueAtPlayhead())
        editor.currentTimeMs = 1490
        XCTAssertNil(editor.insertBlankCueAtPlayhead())
        editor.currentTimeMs = 1200
        editor.searchText = "abc"
        editor.cueFilter = .issues
        editor.selectAllFilteredCues()
        editor.editLayout.indexVisible = false
        let id = try XCTUnwrap(editor.insertBlankCueAtPlayhead())
        XCTAssertTrue(editor.editLayout.indexVisible)
        XCTAssertEqual(editor.newCueFocusId, id)
        XCTAssertEqual(editor.selectedCueId, id)
        XCTAssertEqual(editor.cueFilter, .all)
        XCTAssertFalse(editor.isMultiSelectMode)
        XCTAssertEqual(editor.activeCueAtPlayhead?.endMs, 1600)
        XCTAssertEqual(editor.activeCueAtPlayhead?.startMs, 1200)
        XCTAssertEqual(editor.cues.filter { $0.id != id }.map(\.startMs), original.map(\.startMs))
        XCTAssertEqual(editor.qcSummary.overlapCount, 0)
        editor.updateCueTextInline(id: id, sourceText: "A new line.")
        editor.updateCueTextInline(id: id, targetText: "补一句。")
        editor.commitInlineCueEdit()
        XCTAssertTrue(editor.reloadAfterConflict())
        XCTAssertEqual(editor.cues[1].targetText, "补一句。")
        editor.currentTimeMs = 5500
        XCTAssertNotNil(editor.insertBlankCueAtPlayhead())
        XCTAssertEqual(editor.cues.last?.durationMs, 1500)
        editor.currentTimeMs = 7800
        XCTAssertNotNil(editor.insertBlankCueAtPlayhead())
        XCTAssertEqual(editor.cues.last?.endMs, 8000)
        editor.currentTimeMs = 8000
        XCTAssertNil(editor.insertBlankCueAtPlayhead())
    }

    @MainActor func testUndoNeverOverwritesNewDialogueInVacatedSlot() throws {
        let editor = try editor(rows)
        editor.currentTimeMs = 1600
        XCTAssertTrue(editor.deleteCue(id: editor.cues[1].id))
        let id = try XCTUnwrap(editor.insertBlankCueAtPlayhead())
        editor.updateCueTextInline(id: id, sourceText: "Real dialogue")
        XCTAssertFalse(editor.undoLastCueBatchOperation())
        XCTAssertEqual(editor.activeCueAtPlayhead?.sourceText, "Real dialogue")
        XCTAssertTrue(editor.canUndoCueBatchOperation)
        XCTAssertEqual(editor.qcSummary.overlapCount, 0)
    }

    @MainActor func testUndoCanRestorePreexistingOverlapWithoutDroppingNeighbourEdits() throws {
        var data = rows
        data[0].endMs = 1700
        let editor = try editor(data)
        XCTAssertTrue(editor.deleteCue(id: data[1].id))
        editor.updateCueTextInline(id: data[0].id, targetText: "新稿")
        XCTAssertTrue(editor.undoLastCueBatchOperation())
        XCTAssertEqual(editor.cues.first?.targetText, "新稿")
        XCTAssertEqual(editor.qcSummary.overlapCount, 1)
    }

    @MainActor func testStaleEditorCannotDeleteOrInsertAfterPeerSave() throws {
        for insert in [false, true] {
            let state = try editor(rows)
            let id = try XCTUnwrap(state.activeProject?.id)
            let peer = AppState(initialProjectId: id, store: state.store, keyStore: InMemoryAPIKeyStore())
            let original = state.cues
            peer.updateCueTextInline(id: original[0].id, sourceText: "Peer changed this")
            if insert {
                state.currentTimeMs = 5500
                XCTAssertNil(state.insertBlankCueAtPlayhead())
            } else {
                XCTAssertFalse(state.deleteCue(id: original[0].id))
            }
            XCTAssertEqual(state.cues, original)
            XCTAssertNotNil(state.saveProblem)
            XCTAssertFalse(state.canUndoCueBatchOperation)
            XCTAssertEqual(state.store.loadCues(for: id).first?.sourceText, "Peer changed this")
        }
    }

    @MainActor func testNoAutomaticActionsOrPaidCacheEvictionOnEdit() throws {
        let editor = try editor(rows)
        try editor.store.saveASRCache(hash: "old", engine: "mock", modelId: "fixture", cues: editor.cues, words: [], costUSD: 0.01)
        let id = try XCTUnwrap(editor.cues.first?.id)
        editor.isBusy = true
        XCTAssertFalse(editor.deleteCue(id: id))
        XCTAssertNil(editor.insertBlankCueAtPlayhead())
        editor.isBusy = false
        XCTAssertTrue(editor.deleteCue(id: id))
        XCTAssertNotNil(editor.store.lookupASRCache(hash: "old"))
        XCTAssertNil(editor.pendingCostGate)
        XCTAssertTrue(editor.store.loadUsageRecords().isEmpty)
    }

    @MainActor func testSidebarCountsMatchLiveNonCompetingProposalsBeforeOpening() async throws {
        let editor = try editor([
            SubtitleCue(index: 1, startMs: 100, endMs: 500, sourceText: "Take the"),
            SubtitleCue(index: 2, startMs: 550, endMs: 1900, sourceText: "next turn."),
            SubtitleCue(index: 3, startMs: 7200, endMs: 7700, sourceText: "Go!")
        ])
        await editor.reviewWorkspaceIfNeeded()
        XCTAssertFalse(editor.showSmartMergeSheet)
        XCTAssertGreaterThan(editor.smartMergeProposalCount, 0)
        let before = editor.smartMergeProposalCount
        editor.openSmartMergeSheet()
        XCTAssertEqual(editor.smartMergeProposalCount, before)
        editor.showSmartMergeSheet = false
        XCTAssertTrue(editor.deleteCue(id: editor.cues[0].id))
        await editor.reviewWorkspaceIfNeeded()
        XCTAssertEqual(editor.smartMergeProposalCount, 0)
    }
}
#endif
