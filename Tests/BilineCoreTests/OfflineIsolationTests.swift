#if BILINE_OFFLINE_TESTS
import XCTest
import Foundation
@testable import BilineCore

/// The underlying branch has no live transport. All URLs below deliberately
/// have a non-network scheme and are never delivered to a service.
final class OfflineIsolationTests: XCTestCase {
    func testShippingPreviewDependenciesAreIsolated() async throws {
        let keys: any APIKeyStore = KeychainAPIKeyStore.shared
        XCTAssertTrue(keys is InMemoryAPIKeyStore)
        XCTAssertEqual(SQLiteStore.defaultAppDatabasePath(),":memory:")
        XCTAssertTrue(SQLiteStore.sharedAppStore.isTemporarySession)
        XCTAssertNil(DefaultGlossaries.defaultSubtitleEditSettingsURL())
        XCTAssertTrue(TranscriptionService.discoverWhisperModels().isEmpty)
        let url = try XCTUnwrap(URL(string:"mock:never-sent"))
        do {
            _ = try await URLSessionHTTPTransport().send(URLRequest(url:url))
            XCTFail("Real HTTP is disabled")
        } catch let error as URLError { XCTAssertEqual(error.code,.notConnectedToInternet) }
        do {
            _ = try await YouTubeService.probeURL(url.absoluteString, ytdlpPath:"__disabled__")
            XCTFail("No external probing")
        } catch let error as URLError { XCTAssertEqual(error.code,.notConnectedToInternet) }
    }

    func testRealTranslationPipelineWithTrialReceiptsNeverReissuesUnverifiedChunk() async throws {
        let trial = try BudgetTrial(limitMicros:50_000)
        let a = try trial.connect()
        let b = try trial.connect()
        let pipelineStore = try SQLiteStore(path:":memory:")
        let project = BilineProject(title:"模拟工程",videoSummary:"local test")
        let cues = (0..<4).map { SubtitleCue(index:$0+1,startMs:$0*2_000,endMs:$0*2_000+1_800,sourceText:"row \($0)") }
        try pipelineStore.saveProjectSnapshot(project,cues:cues,creating:true)
        let transport = TrialMock(ledger:a)
        let pipeline = TranslationPipeline(store:pipelineStore,keyStore:InMemoryAPIKeyStore(initial:[.openAI:"fixture"]),transport:transport)
        var settings = AppSettings()
        settings.chunkSizeCues = 2
        func run() async throws -> [SubtitleCue] {
            try await pipeline.translateCues(project:project,cues:cues,glossary:[],provider:.openAI,
                                             modelId:"test-model",settings:settings).cues
        }
        for _ in 0..<2 {
            do { _ = try await run(); XCTFail("unknown must block") } catch TrialError.receiptUnknown {}
        }
        let count = await transport.sent
        XCTAssertEqual(count,2)
        XCTAssertEqual(pipelineStore.loadCues(for:project.id).map(\.targetText),["1-A","1-B","",""])
        XCTAssertEqual(try b.balance().spent,8_000)
        XCTAssertEqual(try b.balance().held,10_000)
        let unknown = try XCTUnwrap(b.entries().first(where: { $0.phase == .unknown }))
        try b.reconcile(unknown.id,verifiedChargeMicros:0)
        let final = try await run()
        XCTAssertEqual(final.map(\.targetText),["1-A","1-B","3-A","3-B"])
        XCTAssertEqual(try b.balance().spent,16_000)
        // Simulate losing the ordinary translation cache. Both responses
        // remain available in the test-only request checkpoint.
        try pipelineStore.clearAllCaches()
        let replay = try await run()
        XCTAssertEqual(replay.map(\.targetText),final.map(\.targetText))
        let remaining = await transport.sent
        XCTAssertEqual(remaining,3)
        XCTAssertEqual(try a.balance().held,0)
    }
}

private actor TrialMock: HTTPTransport {
    let ledger: TrialLedger
    private(set) var sent = 0

    init(ledger:TrialLedger) { self.ledger = ledger }

    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        let body = try XCTUnwrap(request.httpBody)
        let sorted = try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with:body),options:.sortedKeys)
        let fingerprint = TranslationPipeline.sha256Hex(String(decoding:sorted,as:UTF8.self))
        let quote = try TrialRequest(operation:"mock-translate",label:"双语分块",fingerprint:fingerprint,estimateMicros:10_000)
        guard let bytes = try await ledger.simulate(quote,send:{ await self.sendMock() }) else {
            return HTTPResponseData(statusCode:429,body:Data())
        }
        return HTTPResponseData(statusCode:200,body:bytes)
    }

    private func sendMock() -> TrialReply {
        sent += 1
        if sent == 2 { return .lostReceipt }
        let response = #"{"choices":[{"message":{"content":"{\"items\":[{\"id\":0,\"zh\":\"\#(sent)-A\"},{\"id\":1,\"zh\":\"\#(sent)-B\"}]}"}}]}"#
        return .completed(data:Data(response.utf8),actualMicros:8_000)
    }
}
#endif
