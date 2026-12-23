#if BILINE_OFFLINE_TESTS
import XCTest
import BilineCore
@testable import Biline

final class WidthDeliveryTests: XCTestCase {
    @MainActor
    func testOnlyApprovedEditsExportAndUndoIsProjectNeutral() async throws {
        let db = try SQLiteStore(path:":memory:")
        let p = BilineProject(title:"delivery",width:1080,height:1920)
        let cue = SubtitleCue(index:1,startMs:0,endMs:4000,sourceText:"First half and second half",
                              targetText:String(repeating:"字幕需要保留",count:5))
        let revision = try db.saveProjectSnapshot(p,cues:[cue],creating:true)
        let state = AppState(initialProjectId:p.id,store:db)
        let review = ExportWidthReview()
        let input = WidthInputs(project:p,cues:state.cues,mode:.bilingual)
        await review.scan(input)
        let row = try XCTUnwrap(review.audit?.entries.first)
        review.accept(.split,for:row)
        let selected = try XCTUnwrap(review.reviewed(input))
        XCTAssertEqual(selected.splitCount,1)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("BilineSRT-\(UUID())")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer { try? FileManager.default.trashItem(at:folder,resultingItemURL:nil) }
        let files = try state.exportSubtitles(to:folder,includeASS:false,includeSRT:true,mode:.bilingual,
                                               reviewedCues:selected.cues,revealInFinder:false)
        let parsed = try SubtitleCodec.parse(fileURL:XCTUnwrap(files.first))
        XCTAssertEqual(parsed.cues.count,2)
        XCTAssertEqual(parsed.cues.map(\.targetText).joined(),cue.targetText)
        XCTAssertEqual(db.cueRevision(for:p.id),revision)
        XCTAssertEqual(db.loadCues(for:p.id),[cue])
        XCTAssertTrue(db.loadUsageRecords().isEmpty)
        review.accept(.original,for:row)
        XCTAssertEqual(review.reviewed(input)?.cues,state.cues)
        let newInput = WidthInputs(project:p,cues:state.cues,mode:.sourceOnly)
        XCTAssertNil(review.reviewed(newInput))
        await review.scan(newInput)
        XCTAssertTrue(review.choices.isEmpty)
        XCTAssertEqual(review.audit?.overflowCount,0)
    }
}
#endif
