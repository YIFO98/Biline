#if BILINE_OFFLINE_TESTS
import XCTest
import BilineCore
@testable import Biline

final class AuditionTests: XCTestCase {
    @MainActor
    func testApprovalRequiresPlaybackProgressAndCurrentOffer() async {
        let view = IntroAudition()
        let proposal = IntroOffer(audio:Data([1]),startMs:0,endMs:1_200,provider:.openAI,model:"Mock",
                                  endpointHost:"offline",estimateUSD:0.01,cached:false,enhanced:true,glossaryTerms:0,includesTitle:false)
        let response = Task { await view.ask(proposal) }
        for _ in 0..<30 where view.offer == nil { await Task.yield() }
        defer { view.skipPending() }
        view.observe(UUID(),position:0.3,duration:1.2)
        view.observe(proposal.id,position:0,duration:1.2)
        view.end(proposal.id, approve:true)
        XCTAssertFalse(view.heard)
        XCTAssertEqual(view.offer?.id,proposal.id)
        view.observe(proposal.id,position:0.6,duration:1.2)
        XCTAssertTrue(view.heard)
        XCTAssertEqual(view.fraction,0.5)
        view.end(proposal.id,approve:true)
        let decision = await response.value
        XCTAssertEqual(decision,.approve(proposal.id))
        XCTAssertNil(view.offer)
    }

    @MainActor
    func testCancellingAnOpenAuditionReleasesWaiterAndNeverApproves() async {
        let view = IntroAudition()
        let p = IntroOffer(audio:Data([1]),startMs:0,endMs:1_000,provider:.gemini,model:"Mock",
                           endpointHost:"offline",estimateUSD:0.25,cached:true,enhanced:false,glossaryTerms:0,includesTitle:false)
        let response = Task { await view.ask(p) }
        for _ in 0..<30 where view.offer == nil { await Task.yield() }
        XCTAssertEqual(view.offer?.estimateUSD,0)
        response.cancel()
        let decision = await response.value
        XCTAssertEqual(decision,.skip)
        XCTAssertNil(view.offer)
        view.end(p.id,approve:true)
        XCTAssertFalse(view.playing)
    }
}
#endif
