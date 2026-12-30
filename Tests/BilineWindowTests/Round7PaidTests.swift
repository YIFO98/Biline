#if BILINE_OFFLINE_TESTS
import Foundation
import XCTest
import BilineCore
@testable import Biline

/// Start through the same quote and AppState entry points as the confirmation sheet.
final class Round7PaidTests: XCTestCase {
    private actor Wire: HTTPTransport {
        enum Behavior { case normal, evict, malformed, hold }
        let store: SQLiteStore
        private var behavior: Behavior = .normal
        private(set) var targets: [[String]] = []
        init(_ store: SQLiteStore) { self.store = store }
        func reset(_ choice: Behavior) {
            targets = []
            behavior = choice
        }
        func release() { behavior = .normal }

        func send(_ request: URLRequest) async throws -> HTTPResponseData {
            let payload = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            let messages = payload?["messages"] as? [[String: String]]
            let body = messages?.last?["content"] ?? ""
            let rows = body.components(separatedBy: "\n").filter { $0.hasPrefix("[") }
            guard !rows.isEmpty else { throw URLError(.badServerResponse) }
            targets.append(rows)
            if behavior == .evict && targets.count == 1 { try store.clearTranslationCache() }
            for _ in 0..<1000 where behavior == .hold {
                try await Task.sleep(nanoseconds: 3_000_000)
            }
            let count = behavior == .malformed ? 0 : rows.count
            let items: [[String: Any]] = (0..<count).map {
                ["id": $0, "zh": "请关窗。", "src": "", "changed": true, "note": ""]
            }
            let inner = try JSONSerialization.data(withJSONObject: ["items": items])
            let outer: [String: Any] = [
                "choices": [["message": ["content": String(decoding: inner, as: UTF8.self)]]],
                "usage": ["prompt_tokens": 130, "completion_tokens": 25, "total_tokens": 155]
            ]
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: outer))
        }
    }

    @MainActor private final class Fixture {
        let db: SQLiteStore
        let wire: Wire
        let state: AppState
        let batch = BatchPipelineStore()
        let project = BilineProject(title: "Window", durationSeconds: 60,
                                    selectedGlossaryPackId: GlossaryPack.noPackId, videoSummary: "Room A")
        let rows: [SubtitleCue]
        init(count: Int = 1) throws {
            db = try SQLiteStore(path: ":memory:")
            wire = Wire(db)
            rows = (0..<count).map { i in
                SubtitleCue(index: i + 1, startMs: 1700 * i, endMs: 1700 * i + 1400,
                            sourceText: "Close the window in room \(i).")
            }
            try db.saveProjectSnapshot(project, cues: rows, creating: true)
            state = AppState(initialProjectId: project.id, store: db,
                             keyStore: InMemoryAPIKeyStore(initial: [.openAI: "offline-only"]), transport: wire)
            state.settings.defaultProvider = .openAI
            state.settings.defaultOpenAIModel = "gpt-5.4-mini"
            state.settings.editorialProvider = .openAI
            state.settings.editorialOpenAIModel = state.settings.defaultOpenAIModel
            state.settings.chunkSizeCues = 10
            state.glossary = []
            batch.recipe = BatchWorkflowRecipe(flowMode: .bilingualFull, enableEditorialPolish: false,
                deliveryMode: .studioOnly, asrEngine: .localWhisper, autoCleanTempCache: false)
            batch.enqueue(projects: [project], store: db)
        }
        func receipt() -> BatchPipelineStore.BatchApproval {
            batch.batchApproval(settings: state.settings, stylePresets: state.stylePresets,
                                glossary: state.glossary, store: db, translator: state.translationPipeline,
                                editorial: state.editorialPipeline)
        }
        func run(_ quote: BatchPipelineStore.BatchApproval) async throws {
            state.startBatchPipelineRun(on: batch, approval: quote)
            for _ in 0..<1600 where batch.isRunning { try await Task.sleep(nanoseconds: 3_000_000) }
            XCTAssertFalse(batch.isRunning)
        }
        func seed(_ indices: [Int], style: SubtitleStylePreset? = nil) async throws {
            var donor = project
            donor.id = UUID()
            if let style { donor.customStyle = style }
            let revision = try db.saveProjectSnapshot(donor, cues: rows, creating: true)
            _ = try await state.translationPipeline.translateCues(
                project: donor, cues: rows, indicesToTranslate: indices, glossary: [],
                provider: .openAI, modelId: state.settings.defaultOpenAIModel,
                settings: state.settings, expectedCueRevision: revision)
            await wire.reset(.normal)
        }
    }

    @MainActor func testPresentedQuoteBindsContextEvenWhenPriceIsUnchanged() async throws {
        let f = try Fixture()
        let displayed = f.receipt()
        var next = f.project
        next.videoSummary = "Room B"
        try f.db.saveProjectSnapshot(next, cues: f.rows, expectedCueRevision: f.db.cueRevision(for: next.id))
        let revised = f.receipt()
        XCTAssertEqual(displayed.summary.totalEstimatedCostUSD, revised.summary.totalEstimatedCostUSD, accuracy: 1e-10)
        try await f.run(displayed)
        let first = await f.wire.targets
        XCTAssertTrue(first.isEmpty)
        XCTAssertTrue(f.batch.items.first?.statusDetail.contains("重新确认") == true)
        f.batch.resetFailedToQueued()
        try await f.run(f.receipt())
        let last = await f.wire.targets
        XCTAssertEqual(last.map(\.count), [1])
        XCTAssertEqual(f.batch.completedCount, 1)
    }

    @MainActor func testSelectionStyleCacheAndRepricingShareTheEffectiveLimit() async throws {
        let f = try Fixture(count: 2)
        var chosen = f.project.customStyle
        chosen.maxChineseCharsPerLine += 4
        f.batch.setCustomStyleOverride(for: try XCTUnwrap(f.batch.items.first?.id), preset: chosen)
        try await f.seed([0, 1], style: chosen)
        let free = f.receipt()
        XCTAssertEqual(free.summary.totalEstimatedCostUSD, 0, accuracy: 1e-10)
        try f.db.clearTranslationCache()
        try await f.run(free)
        let seen = await f.wire.targets
        XCTAssertTrue(seen.isEmpty)
        XCTAssertEqual(f.batch.failedCount, 1)
        f.batch.resetFailedToQueued()
        let revised = f.receipt()
        XCTAssertGreaterThan(revised.summary.estimatedTranslationCostUSD, 0)
        try await f.run(revised)
        let after = await f.wire.targets
        XCTAssertEqual(after.map(\.count), [2])
        XCTAssertEqual(try f.db.projectSnapshot(id: f.project.id).project.customStyle.maxChineseCharsPerLine,
                       chosen.maxChineseCharsPerLine)
    }

    @MainActor func testEvictedTailStopsAndReapprovalOnlySendsRemainingCue() async throws {
        let f = try Fixture(count: 11)
        try await f.seed([10])
        let first = f.receipt()
        let scope = try XCTUnwrap(first.scopes.values.first)
        XCTAssertEqual(Set(scope.confirmedCachedCueFingerprints.keys), [f.rows[10].id])
        await f.wire.reset(.evict)
        try await f.run(first)
        let sent = await f.wire.targets
        XCTAssertEqual(sent.map(\.count), [10])
        XCTAssertEqual(f.batch.failedCount, 1)
        XCTAssertEqual(try f.db.heldBudgetUSD(), 0, accuracy: 1e-10)
        f.batch.resetFailedToQueued()
        let retry = f.receipt()
        XCTAssertEqual(Set(try XCTUnwrap(retry.scopes.values.first).confirmedPaidCueFingerprints.keys), [f.rows[10].id])
        try await f.run(retry)
        let finished = await f.wire.targets
        XCTAssertEqual(finished.map(\.count), [10, 1])
        XCTAssertEqual(finished.last?.first, "[0] " + f.rows[10].sourceText)
        XCTAssertEqual(f.batch.completedCount, 1)
    }

    @MainActor func testBillableBadResponseCannotSilentlyRaiseRepairCeiling() async throws {
        let f = try Fixture()
        await f.wire.reset(.malformed)
        try await f.run(f.receipt())
        let sent = await f.wire.targets
        XCTAssertEqual(sent.map(\.count), [1])
        let spend = try f.db.projectSpendUSD(projectId: f.project.id)
        XCTAssertGreaterThan(spend, 0)
        XCTAssertEqual(f.batch.items[0].actualCostUSD, spend, accuracy: 1e-10)
        XCTAssertTrue(f.batch.items[0].statusDetail.contains("重新确认"))
        XCTAssertEqual(try f.db.heldBudgetUSD(), 0, accuracy: 1e-10)
        XCTAssertTrue(f.db.loadPendingBudgetReceipts().isEmpty)
    }

    @MainActor func testTypoRetryDoesNotRebillTheAlreadyCorrectedSourceWindow() async throws {
        let f = try Fixture(count: 33)
        f.batch.recipe = BatchWorkflowRecipe(flowMode: .chineseDirect, deliveryMode: .studioOnly,
            asrEngine: .localWhisper, enableChineseTypoProofread: true, autoCleanTempCache: false)
        var input = f.rows
        for i in input.indices {
            input[i].sourceText = "请把房间的窗户关上。"
            input[i].targetText = input[i].sourceText
        }
        try f.db.saveCues(input, for: f.project.id, expectedRevision: f.db.cueRevision(for: f.project.id))
        var donor = f.project
        donor.id = UUID()
        let donorRevision = try f.db.saveProjectSnapshot(donor, cues: input, creating: true)
        _ = try await f.state.editorialPipeline.polishCues(
            project: donor, cues: input, indicesToPolish: [32], glossary: [], provider: .openAI,
            modelId: f.state.settings.editorialOpenAIModel, style: .chineseTypoFix,
            fixObviousASRTypos: true, settings: f.state.settings, expectedCueRevision: donorRevision)
        await f.wire.reset(.normal)
        let confirmed = f.receipt()
        XCTAssertEqual(confirmed.scopes.values.first?.confirmedCachedCueFingerprints.count, 1)
        try await f.run(confirmed)
        XCTAssertEqual(f.batch.failedCount, 1)
        let saved = f.db.loadCues(for: f.project.id)
        XCTAssertEqual(saved.filter { $0.sourceText == "请关窗。" }.count, 32)
        try f.db.clearTranslationCache()
        f.batch.resetFailedToQueued()
        let retry = f.receipt()
        let deferred = try XCTUnwrap(retry.scopes.values.first)
        XCTAssertEqual(Set(deferred.confirmedPaidCueFingerprints.keys), [input[32].id])
        try await f.run(retry)
        let sent = await f.wire.targets
        XCTAssertEqual(sent.map(\.count), [32, 1])
        XCTAssertEqual(f.batch.completedCount, 1)
        let separate = BatchPipelineStore()
        separate.recipe = f.batch.recipe
        separate.enqueue(projects: [f.project], store: f.db)
        try f.db.clearTranslationCache()
        let next = separate.batchApproval(settings: f.state.settings, stylePresets: f.state.stylePresets,
            glossary: [], store: f.db, translator: f.state.translationPipeline, editorial: f.state.editorialPipeline)
        XCTAssertEqual(next.scopes.values.first?.confirmedPaidCueFingerprints.count, 33)
    }

    @MainActor func testDisplayedModelCannotBeReplacedWithAHigherPricedOne() async throws {
        let f = try Fixture()
        let old = f.receipt()
        f.state.settings.defaultOpenAIModel = "gpt-5.4"
        try await f.run(old)
        let stopped = await f.wire.targets
        XCTAssertTrue(stopped.isEmpty)
        XCTAssertTrue(f.batch.items[0].statusDetail.contains("重新确认"))
        f.batch.resetFailedToQueued()
        let current = f.receipt()
        XCTAssertGreaterThan(current.summary.estimatedTranslationCostUSD, old.summary.estimatedTranslationCostUSD)
        try await f.run(current)
        XCTAssertEqual(f.db.loadUsageRecords().map(\.modelId), ["gpt-5.4"])
    }

    @MainActor func testPreTranscriptionReceiptIncludesTheApprovedASRModel() throws {
        let f = try Fixture(count: 0)
        f.batch.recipe.asrEngine = .openAIWhisper
        f.state.settings.openAIASRModel = "whisper-1"
        let first = f.receipt()
        f.state.settings.openAIASRModel = "gpt-4o-mini-transcribe"
        let updated = f.receipt()
        XCTAssertFalse(try XCTUnwrap(first.scopes.values.first).hadInitialCues)
        XCTAssertNotEqual(first.scopes.values.first?.requestContext, updated.scopes.values.first?.requestContext)
        XCTAssertGreaterThan(first.summary.estimatedASRCostUSD, 0)
        XCTAssertGreaterThan(first.summary.estimatedTranslationCostUSD, 0)
        XCTAssertEqual(BatchCostSummary.formattedEstimate(0.0000007), "<$0.0001")
        XCTAssertEqual(BatchCostSummary.formattedEstimate(0), "$0.0000")
    }

    @MainActor func testTwoItemsCannotSpendTheSameRemainingBalance() async throws {
        let f = try Fixture()
        var other = f.project
        other.id = UUID()
        other.videoSummary = "Room C"
        var second = f.rows[0]
        second.id = UUID()
        try f.db.saveProjectSnapshot(other, cues: [second], creating: true)
        f.batch.enqueue(projects: [other], store: f.db)
        let quote = f.receipt()
        let cost = try XCTUnwrap(quote.scopes.values.first?.confirmedCostCeilingUSD)
        XCTAssertGreaterThan(cost, 0)
        f.state.settings.monthlyBudgetLimitUSD = cost + 1e-9
        try f.db.saveSettings(f.state.settings)
        await f.wire.reset(.hold)
        f.state.startBatchPipelineRun(on: f.batch, approval: quote)
        for _ in 0..<700 where f.batch.failedCount == 0 { try await Task.sleep(nanoseconds: 3_000_000) }
        XCTAssertEqual(try f.db.heldBudgetUSD(), cost, accuracy: 1e-9)
        await f.wire.release()
        for _ in 0..<700 where f.batch.isRunning { try await Task.sleep(nanoseconds: 3_000_000) }
        let sent = await f.wire.targets
        XCTAssertFalse(f.batch.isRunning)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(f.batch.failedCount, 1)
        XCTAssertEqual(f.batch.completedCount, 1)
        XCTAssertEqual(try f.db.heldBudgetUSD(), 0, accuracy: 1e-10)
        XCTAssertLessThanOrEqual(try f.db.monthSpendUSD(), f.state.settings.monthlyBudgetLimitUSD)
    }
}
#endif
