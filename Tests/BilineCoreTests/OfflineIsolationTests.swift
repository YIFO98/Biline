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

    /// Approved A4 negative control: when a 200 OK response omits `"usage"`, both chunks stay pending (`unknown`),
    /// clearing ordinary caches MUST NOT bypass reconciliation or reissue requests, and saved translations stay intact.
    func testRealTranslationPipelineMissingUsageHoldsTwoPendingReceiptsAndBlocksReplayAfterCachePurge() async throws {
        let trial = try BudgetTrial(limitMicros: 50_000)
        let a = try trial.connect()
        let pipelineStore = try SQLiteStore(path: ":memory:")
        let project = BilineProject(title: "模拟缺用量对照", videoSummary: "local test")
        let cues = (0..<4).map { SubtitleCue(index: $0 + 1, startMs: $0 * 2_000, endMs: $0 * 2_000 + 1_800, sourceText: "row \($0)") }
        try pipelineStore.saveProjectSnapshot(project, cues: cues, creating: true)
        let transport = TrialMock(ledger: a, usageMode: .omitted)
        let pipeline = TranslationPipeline(store: pipelineStore, keyStore: InMemoryAPIKeyStore(initial: [.openAI: "fixture"]), transport: transport)
        var settings = AppSettings()
        settings.chunkSizeCues = 2
        func run() async throws -> [SubtitleCue] {
            try await pipeline.translateCues(project: project, cues: cues, glossary: [], provider: .openAI,
                                             modelId: "test-model", settings: settings).cues
        }
        do { _ = try await run(); XCTFail("unknown must block") } catch TrialError.receiptUnknown {}
        let unknown = try XCTUnwrap(a.entries().first(where: { $0.phase == .unknown }))
        try a.reconcile(unknown.id, verifiedChargeMicros: 0)
        let final = try await run()
        XCTAssertEqual(final.map(\.targetText), ["1-A", "1-B", "3-A", "3-B"])
        XCTAssertEqual(pipelineStore.loadPendingBudgetReceipts().count, 2)
        XCTAssertGreaterThan(try pipelineStore.heldBudgetUSD(), 0)
        try pipelineStore.clearAllCaches()
        do {
            _ = try await run()
            XCTFail("Missing usage must remain pending and block replay after cache purge")
        } catch TranslationError.pendingReceiptRequiresReconciliation {}
        let sentCount = await transport.sent
        XCTAssertEqual(sentCount, 3)
        XCTAssertEqual(pipelineStore.loadPendingBudgetReceipts().count, 2)
        XCTAssertEqual(pipelineStore.loadCues(for: project.id).map(\.targetText), ["1-A", "1-B", "3-A", "3-B"])
    }

    /// Approved A4 positive-usage accounting control: replaying an already-settled mock checkpoint response after
    /// clearing ordinary cache must not double-charge the trial ledger or issue a 4th upstream call.
    func testRealTranslationPipelinePositiveUsageReplayAuditsMockLedgerWithoutDoubleCharging() async throws {
        let trial = try BudgetTrial(limitMicros: 50_000)
        let a = try trial.connect()
        let pipelineStore = try SQLiteStore(path: ":memory:")
        let project = BilineProject(title: "模拟正用量核账对照", videoSummary: "local test")
        let cues = (0..<4).map { SubtitleCue(index: $0 + 1, startMs: $0 * 2_000, endMs: $0 * 2_000 + 1_800, sourceText: "row \($0)") }
        try pipelineStore.saveProjectSnapshot(project, cues: cues, creating: true)
        let transport = TrialMock(ledger: a, usageMode: .positiveZeroOnReplay(tokens: 15))
        let pipeline = TranslationPipeline(store: pipelineStore, keyStore: InMemoryAPIKeyStore(initial: [.openAI: "fixture"]), transport: transport)
        var settings = AppSettings()
        settings.chunkSizeCues = 2
        func run() async throws -> [SubtitleCue] {
            try await pipeline.translateCues(project: project, cues: cues, glossary: [], provider: .openAI,
                                             modelId: "gpt-5.4-mini", settings: settings).cues
        }
        do { _ = try await run(); XCTFail("unknown must block") } catch TrialError.receiptUnknown {}
        let unknown = try XCTUnwrap(a.entries().first(where: { $0.phase == .unknown }))
        try a.reconcile(unknown.id, verifiedChargeMicros: 0)
        let final = try await run()
        XCTAssertEqual(final.map(\.targetText), ["1-A", "1-B", "3-A", "3-B"])
        let spendAfterInitial = try pipelineStore.monthSpendUSD()
        XCTAssertGreaterThan(spendAfterInitial, 0)
        XCTAssertEqual(pipelineStore.loadPendingBudgetReceipts().count, 0)
        try pipelineStore.clearAllCaches()
        let replay = try await run()
        XCTAssertEqual(replay.map(\.targetText), final.map(\.targetText))
        let sentCount = await transport.sent
        XCTAssertEqual(sentCount, 3)
        XCTAssertEqual(try a.balance().spent, 16_000)
        XCTAssertEqual(try a.balance().held, 0)
        XCTAssertEqual(try pipelineStore.monthSpendUSD(), spendAfterInitial, accuracy: 1e-12)
    }
}

private actor TrialMock: HTTPTransport {
    enum UsageMode: Sendable {
        case explicitZero
        case omitted
        case positiveZeroOnReplay(tokens: Int)
    }
    let ledger: TrialLedger
    let usageMode: UsageMode
    private(set) var sent = 0

    init(ledger:TrialLedger, usageMode: UsageMode = .explicitZero) {
        self.ledger = ledger
        self.usageMode = usageMode
    }

    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        let body = try XCTUnwrap(request.httpBody)
        let sorted = try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with:body),options:.sortedKeys)
        let fingerprint = TranslationPipeline.sha256Hex(String(decoding:sorted,as:UTF8.self))
        let quote = try TrialRequest(operation:"mock-translate",label:"双语分块",fingerprint:fingerprint,estimateMicros:10_000)
        let sentBefore = sent
        guard let bytes = try await ledger.simulate(quote,send:{ await self.sendMock() }) else {
            return HTTPResponseData(statusCode:429,body:Data())
        }
        if case .positiveZeroOnReplay = usageMode, sent == sentBefore,
           var json = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] {
            // Replayed from TrialLedger checkpoint without a new upstream call -> 0 incremental provider tokens.
            json["usage"] = ["prompt_tokens": 0, "completion_tokens": 0]
            if let rewritten = try? JSONSerialization.data(withJSONObject: json) {
                return HTTPResponseData(statusCode: 200, body: rewritten)
            }
        }
        return HTTPResponseData(statusCode:200,body:bytes)
    }

    private func sendMock() -> TrialReply {
        sent += 1
        if sent == 2 { return .lostReceipt }
        let usagePart: String
        switch usageMode {
        case .explicitZero:
            usagePart = #""usage":{"prompt_tokens":0,"completion_tokens":0},"#
        case .omitted:
            usagePart = ""
        case .positiveZeroOnReplay(let tokens):
            usagePart = #""usage":{"prompt_tokens":\#(tokens),"completion_tokens":\#(tokens)},"#
        }
        let response = #"{\#(usagePart)"choices":[{"message":{"content":"{\"items\":[{\"id\":0,\"zh\":\"\#(sent)-A\"},{\"id\":1,\"zh\":\"\#(sent)-B\"}]}"}}]}"#
        return .completed(data:Data(response.utf8),actualMicros:8_000)
    }
}
#endif
