import Foundation
import XCTest
@testable import BilineCore

final class Round7ReceiptLineageTests: XCTestCase {
    private func sentence(_ i: Int = 1) -> SubtitleCue {
        SubtitleCue(index: i, startMs: (i - 1) * 5_000, endMs: i * 5_000 - 180,
                    sourceText: "A quiet room with an open window.")
    }

    private func reserve(_ db: SQLiteStore, _ project: UUID, _ rows: [SubtitleCue]) throws -> UUID {
        let key = ReceiptScope(cues: rows).batchKey(hash: "scope", part: "refresh")
        let hold = try db.reserveBudget(limitUSD: 5, amountUSD: 0.01, projectId: project,
                                        provider: "offline", modelId: "unit", scopeKey: key)
        return try XCTUnwrap(hold)
    }

    func testImportEditMergeSplitPersistsPendingOriginAndReleasesWithReceipt() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BilineLineage-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let path = dir.appendingPathComponent("offline.sqlite").path
        let project = BilineProject(title: "Receipt tracking", durationSeconds: 20)
        let old = [sentence(), sentence(2)]
        let db = try SQLiteStore(path: path)
        try db.saveProjectSnapshot(project, cues: old, creating: true)
        let receipt = try reserve(db, project.id, [old[1]])
        var imported = try db.linkingImportedCues([sentence(), sentence(2)], to: project.id)
        XCTAssertNotEqual(old[1].id, imported[1].id)
        // A text/timing edit changes the visible span even before the next split.
        imported[1].startMs += 130
        imported[1].sourceText += " This is a manual correction."
        XCTAssertTrue(db.hasUnresolvedBudgetReceipt(projectId: project.id, cues: [imported[1]]))
        XCTAssertFalse(db.hasUnresolvedBudgetReceipt(projectId: project.id, cues: [imported[0]]))
        let combined = SmartCueMerger.mergePair(imported[0], imported[1])
        let parts = SegmentationAndQC.splitCue(combined)
        XCTAssertEqual(parts.count, 2)
        db.markBudgetReservationUnknown(receipt, detail: "simulated timeout")
        try db.saveProjectSnapshot(project, cues: parts, expectedCueRevision: db.cueRevision(for: project.id))
        try db.clearAllCaches()
        let reopened = try SQLiteStore(path: path)
        let stored = try reopened.projectSnapshot(id: project.id).cues
        XCTAssertEqual(stored, parts)
        for part in stored {
            XCTAssertTrue(part.receiptSpanKeys.contains(old[1].contentSpanKey))
            XCTAssertTrue(reopened.hasUnresolvedBudgetReceipt(projectId: project.id, cues: [part]))
            XCTAssertThrowsError(try reserve(reopened, project.id, [part])) { error in
                guard case TranslationError.pendingReceiptRequiresReconciliation = error else {
                    return XCTFail("Expected the unresolved ancestor to block")
                }
            }
        }
        XCTAssertEqual(reopened.loadPendingBudgetReceipts().map(\.id), [receipt])
        try reopened.reconcilePendingBudgetReceipt(id: receipt, verifiedCostUSD: 0)
        XCTAssertFalse(db.hasUnresolvedBudgetReceipt(projectId: project.id, cues: parts))
        db.releaseBudgetReservation(try reserve(db, project.id, parts))
        XCTAssertEqual(try db.heldBudgetUSD(), 0, accuracy: 1e-10)
    }

    func testDerivedReceiptReachesReparsedParentsButNotUnrelatedOccurrences() throws {
        for merge in [false, true] {
            let db = try SQLiteStore(path: ":memory:")
            let id = UUID()
            let p = sentence(2)
            let derived = merge ? SmartCueMerger.mergePair(sentence(), p) : SegmentationAndQC.splitCue(p)[1]
            let active = try reserve(db, id, [derived])
            XCTAssertTrue(db.hasUnresolvedBudgetReceipt(projectId: id, cues: [sentence(2)]))
            XCTAssertThrowsError(try reserve(db, id, [sentence(2)])) { error in
                guard case TranslationError.duplicateRequestInFlight = error else {
                    return XCTFail("Expected the active derived request to block")
                }
            }
            var unrelated = sentence(2)
            unrelated.sourceText = "The sky is clear."
            for other in [sentence(3), unrelated] {
                XCTAssertFalse(db.hasUnresolvedBudgetReceipt(projectId: id, cues: [other]))
                db.releaseBudgetReservation(try reserve(db, id, [other]))
            }
            // Two projects may be copies, including their cue UUIDs and request text.
            let projectB = UUID()
            XCTAssertFalse(db.hasUnresolvedBudgetReceipt(projectId: projectB, cues: [derived]))
            db.releaseBudgetReservation(try reserve(db, projectB, [derived]))
            db.releaseBudgetReservation(active)
        }
    }

    func testExistingCueAndReceiptFormatRemainReadableAndPartialRangesStayLocal() throws {
        let old = Data(#"{"index":1,"startMs":0,"endMs":4200,"sourceText":"before"}"#.utf8)
        let cue = try JSONDecoder().decode(SubtitleCue.self, from: old)
        XCTAssertNil(cue.originContentSpans)
        let prior = ReceiptScope(key: "batch|old|part|cues:\(cue.id.uuidString)")
        let split = SegmentationAndQC.splitCue(cue)
        XCTAssertTrue(prior.overlaps(ReceiptScope(cues: split), compareSpans: true))
        let request = split + [sentence(3)]
        let part = ReceiptScope(cues: request.prefix(1))
        let roundTrip = ReceiptScope(key: part.batchKey(hash: "root", part: "part"))
        XCTAssertEqual(roundTrip.ids, part.ids)
        XCTAssertEqual(roundTrip.spans, part.spans)
        XCTAssertFalse(roundTrip.spans.contains(request[2].contentSpanKey))
        XCTAssertFalse(roundTrip.ids.contains(request[1].id.uuidString))
        XCTAssertTrue(roundTrip.spans.contains(cue.contentSpanKey))
    }
}
