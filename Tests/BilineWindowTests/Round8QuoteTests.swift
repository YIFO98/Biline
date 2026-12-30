#if BILINE_OFFLINE_TESTS
import Foundation
import XCTest
import BilineCore
@testable import Biline

final class Round8QuoteTests: XCTestCase {
    private actor Wire: HTTPTransport {
        private(set) var requests: [String] = []
        private(set) var targets: [[String]] = []
        private var hook: (@Sendable (Int) async throws -> Void)?
        private var malformed = 0
        func configure(reject: Int = 0, hook: (@Sendable (Int) async throws -> Void)? = nil) {
            malformed = reject
            self.hook = hook
        }
        func send(_ request: URLRequest) async throws -> HTTPResponseData {
            let json = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            let messages = json?["messages"] as? [[String: String]]
            let user = messages?.last?["content"] ?? ""
            let lines = user.components(separatedBy: "\n").filter { $0.hasPrefix("[") }
            guard !lines.isEmpty else { throw URLError(.badServerResponse) }
            requests.append(user)
            targets.append(lines)
            let index = requests.count
            try await hook?(index)
            let count = index <= malformed ? 0 : lines.count
            let rows: [[String: Any]] = (0..<count).map {
                ["id": $0, "zh": "请开门。", "src": "", "changed": false, "note": ""]
            }
            let raw = try JSONSerialization.data(withJSONObject: ["items": rows])
            let outer: [String: Any] = [
                "choices": [["message": ["content": String(decoding: raw, as: UTF8.self)]]],
                "usage": ["prompt_tokens": 100, "completion_tokens": 20, "total_tokens": 120]
            ]
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: outer))
        }
    }

    private enum Mode: String, CaseIterable { case direct, editorial, existing, typo, delta }

    @MainActor private final class Session {
        let store: SQLiteStore
        let peer: SQLiteStore
        let wire = Wire()
        let app: AppState
        let project: BilineProject
        let rows: [SubtitleCue]
        let mode: Mode
        init(_ mode: Mode, count: Int = 1, pack: String = GlossaryPack.allPacksId, file: URL? = nil) throws {
            self.mode = mode
            store = try SQLiteStore(path: file?.path ?? ":memory:")
            if let file { peer = try SQLiteStore(path: file.path) } else { peer = store }
            project = BilineProject(title: "Room", selectedGlossaryPackId: pack, videoSummary: "Room A")
            rows = (0..<count).map { i in
                let src = mode == .typo ? "请打开房门。" : "Open door \(i)."
                let tgt = mode == .existing ? "开门。" : (mode == .typo ? src : "")
                return SubtitleCue(index: i + 1, startMs: 1500 * i, endMs: 1500 * i + 1100,
                                   sourceText: src, targetText: tgt)
            }
            try store.saveProjectSnapshot(project, cues: rows, creating: true)
            app = AppState(initialProjectId: project.id, store: store,
                           keyStore: InMemoryAPIKeyStore(initial: [.openAI: "offline"]), transport: wire)
            app.glossary = []
            app.settings.autoConfirmThresholdUSD = 0
            app.settings.strictSingleLineGuard = false
            app.settings.chunkSizeCues = 10
            app.settings.editorialProvider = .openAI
            app.settings.editorialOpenAIModel = "gpt-5.4-mini"
        }
        func request(_ indices: [Int]? = nil, approved: CostEstimate? = nil) {
            let target = indices ?? Array(rows.indices)
            if mode == .direct {
                app.requestTranslationWithCostGate(indices: target, skipCostGate: approved != nil,
                    approvedEstimate: approved, allowAutoConfirm: false)
            } else {
                app.requestEditorialPolish(indices: target, styleOverride: mode == .typo ? .chineseTypoFix : .cinemaFlow,
                    fixObviousASRTypos: false, skipCostGate: approved != nil, approvedEstimate: approved,
                    onlyExisting: mode == .existing, allowSourceResplit: false, isDeltaReviewScope: mode == .delta)
            }
        }
        func take() throws -> PendingCostGate {
            let gate = try XCTUnwrap(app.pendingCostGate)
            app.pendingCostGate = nil
            return gate
        }
        func finish(after jobs: Int = 0) async throws {
            for _ in 0..<1000 {
                try await Task.sleep(nanoseconds: 3_000_000)
                if !app.isBusy && (app.pendingCostGate != nil || app.jobs.count > jobs || app.saveProblem != nil) { return }
            }
            XCTFail("Neither a completed mock task nor a fresh approval was observed")
        }
        func expectUnsent(_ quoted: PendingCostGate) async throws -> PendingCostGate {
            try await finish()
            let count = await wire.requests.count
            XCTAssertEqual(count, 0)
            XCTAssertEqual(try store.projectSpendUSD(projectId: project.id), 0, accuracy: 1e-10)
            XCTAssertEqual(try store.heldBudgetUSD(), 0, accuracy: 1e-10)
            let revised = try take()
            XCTAssertNotEqual(revised.id, quoted.id)
            XCTAssertEqual(revised.estimate.targetCueIds, quoted.estimate.targetCueIds)
            return revised
        }
    }

    @MainActor func testRealGlossaryExpansionRequiresFreshApprovalForAllWorkbenchModes() async throws {
        for mode in Mode.allCases {
            let s = try Session(mode)
            s.request()
            let old = try s.take()
            let revision = s.app.cueRevision
            for n in 0..<250 {
                let term = GlossaryEntry(sourceTerm: "TechnicalTermNumber\(n)_SpecificationModule",
                                         targetTerm: "专有名词术语编号\(n)规范", scope: .global)
                try s.store.saveGlossaryEntry(term)
                s.app.glossary.append(term)
            }
            XCTAssertEqual(revision, s.app.cueRevision)
            old.onConfirm()
            let revised = try await s.expectUnsent(old)
            XCTAssertGreaterThan(revised.estimate.estimatedCostUSD, old.estimate.estimatedCostUSD)
            print("R8_QUOTE glossary mode=\(mode.rawValue) offered=\(old.estimate.estimatedCostUSD) revised=\(revised.estimate.estimatedCostUSD) before=0")
            revised.onConfirm()
            try await s.finish()
            let requests = await s.wire.requests
            XCTAssertEqual(requests.count, 1)
            XCTAssertTrue(requests.first?.contains("TechnicalTermNumber249") == true)
            XCTAssertGreaterThan(try s.store.projectSpendUSD(projectId: s.project.id), 0)
        }
    }

    @MainActor func testPeerMetadataOnlySummaryChangeIsRepricedWithoutOverwritingPeer() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Biline-quote-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            let trash = Process()
            trash.executableURL = URL(fileURLWithPath: "/usr/bin/trash")
            trash.arguments = [folder.path]
            do {
                try trash.run()
                trash.waitUntilExit()
                XCTAssertEqual(trash.terminationStatus, 0)
            } catch { XCTFail("Unable to retire the isolated database") }
        }
        for sync in [false, true] {
            let s = try Session(.direct, pack: GlossaryPack.noPackId, file: folder.appendingPathComponent("\(sync).sqlite"))
            s.request()
            let old = try s.take()
            var p = s.project
            p.videoSummary = String(repeating: "The doorway leads to a garden full of morning light. ", count: 120)
            try s.peer.saveProject(p)
            if sync { s.app.activeProject?.videoSummary = p.videoSummary }
            XCTAssertEqual(s.app.cueRevision, s.peer.cueRevision(for: p.id))
            old.onConfirm()
            let revised = try await s.expectUnsent(old)
            XCTAssertGreaterThan(revised.estimate.estimatedCostUSD, old.estimate.estimatedCostUSD)
            revised.onConfirm()
            try await s.finish()
            let calls = await s.wire.requests
            XCTAssertEqual(calls.count, 1)
            XCTAssertTrue(calls.first?.contains(p.videoSummary) == true)
            XCTAssertEqual(try s.peer.projectSnapshot(id: p.id).project.videoSummary, p.videoSummary)
        }
    }

    @MainActor func testEqualPriceDriftAfterConfirmationAndViaSheetPreapproval() async throws {
        for mode in [Mode.direct, .editorial] {
            for key in ["sheet", "summary", "limit", "term"] {
                let s = try Session(mode, count: 3)
                s.app.glossary = [GlossaryEntry(sourceTerm: "door", targetTerm: "木门")]
                s.request([1])
                let old = try s.take()
                if key != "sheet" { old.onConfirm() }
                switch key {
                case "summary": s.app.activeProject?.videoSummary = "Room B"
                case "limit": s.app.activeProject?.customStyle.maxChineseCharsPerLine += 2
                default: s.app.glossary[0].targetTerm = "铁门"
                }
                if key == "sheet" { s.request([1], approved: old.estimate) }
                let revised = try await s.expectUnsent(old)
                XCTAssertEqual(revised.estimate.estimatedCostUSD, old.estimate.estimatedCostUSD, accuracy: 1e-10, key)
                XCTAssertNotEqual(revised.estimate.requestFingerprint, old.estimate.requestFingerprint, key)
                revised.onConfirm()
                try await s.finish()
                let sent = await s.wire.targets
                XCTAssertEqual(sent.map(\.count), [1])
                XCTAssertTrue(sent.first?.first?.contains("Open door 1.") == true)
            }
        }
    }

    @MainActor func testInFlightPeerChangeStopsNextWindowAndOnlyRequotesRemainingID() async throws {
        for mode in [Mode.direct, .editorial, .typo] {
            for kind in ["summary", "glossary"] {
                let count = mode == .direct ? 10 : 32
                let s = try Session(mode, count: count + 1)
                let peer = s.peer
                let pid = s.project.id
                await s.wire.configure { n in
                    guard n == 1 else { return }
                    if kind == "summary" {
                        var project = try peer.projectSnapshot(id: pid).project
                        project.videoSummary = "Room B"
                        try peer.saveProject(project)
                    } else {
                        try peer.saveGlossaryEntry(GlossaryEntry(sourceTerm: "lamp", targetTerm: "台灯"))
                    }
                }
                s.request()
                try s.take().onConfirm()
                try await s.finish()
                let sent = await s.wire.targets
                XCTAssertEqual(sent.map(\.count), [count])
                XCTAssertEqual(try peer.heldBudgetUSD(), 0, accuracy: 1e-9)
                let paused = try peer.projectSnapshot(id: pid)
                XCTAssertEqual(paused.project.pendingResumeCheckpoint?.remainingCueIds, [s.rows[count].id])
                XCTAssertEqual(try peer.projectSpendUSD(projectId: pid), s.app.jobs[0].actualCostUSD, accuracy: 1e-10)
                let revised = try s.take()
                XCTAssertEqual(revised.estimate.quotedPaidCueIds, [s.rows[count].id])
                let prior = s.app.jobs.count
                revised.onConfirm()
                try await s.finish(after: prior)
                let calls = await s.wire.requests
                XCTAssertEqual(calls.count, 2)
                XCTAssertTrue(calls.last?.contains(kind == "summary" ? "Room B" : "台灯") == true)
                XCTAssertEqual(try peer.projectSnapshot(id: pid).project.videoSummary, kind == "summary" ? "Room B" : "Room A")
                print("R8_QUOTE next-window mode=\(mode.rawValue) change=\(kind) paidBefore=\(count) retry=1")
            }
        }
    }

    @MainActor func testBilledBadReplyStopsBeforeUnapprovedRepairAndKeepsReceipt() async throws {
        for mode in [Mode.direct, .editorial, .typo] {
            let s = try Session(mode)
            await s.wire.configure(reject: 1)
            s.request()
            try s.take().onConfirm()
            try await s.finish()
            let calls = await s.wire.requests
            XCTAssertEqual(calls.count, 1)
            XCTAssertEqual(s.store.loadUsageRecords().filter { $0.costUSD > 0 }.count, 1)
            XCTAssertEqual(try s.store.heldBudgetUSD(), 0, accuracy: 1e-10)
            XCTAssertTrue(s.store.loadPendingBudgetReceipts().isEmpty)
            let renewed = try s.take()
            XCTAssertEqual(renewed.estimate.targetCueIds, [s.rows[0].id])
            renewed.onConfirm()
            try await s.finish(after: 1)
            let retried = await s.wire.requests
            XCTAssertEqual(retried.count, 2)
            XCTAssertNil(s.app.pendingCostGate)
        }
    }

    @MainActor func testDisallowedGlossaryPacksDoNotInvalidateEffectiveInputs() async throws {
        let s = try Session(.direct, pack: GlossaryPack.defaultPack.id)
        s.request()
        let gate = try s.take()
        let outside = [
            GlossaryEntry(packId: "other", sourceTerm: "lamp", targetTerm: "台灯"),
            GlossaryEntry(sourceTerm: "door", targetTerm: "房门", scope: .project, projectId: UUID())
        ]
        for entry in outside { try s.peer.saveGlossaryEntry(entry) }
        s.app.glossary += outside
        gate.onConfirm()
        try await s.finish()
        let calls = await s.wire.requests
        XCTAssertEqual(calls.count, 1)
        XCTAssertFalse(calls.first?.contains("台灯") == true || calls.first?.contains("房门") == true)
        XCTAssertNil(s.app.pendingCostGate)
    }

    @MainActor func testFreshInputThatIsAlreadyCachedRemainsFree() async throws {
        let s = try Session(.direct, pack: GlossaryPack.noPackId)
        s.request()
        let old = try s.take()
        var donor = s.project
        donor.id = UUID()
        donor.videoSummary = "Room B"
        let revision = try s.store.saveProjectSnapshot(donor, cues: s.rows, creating: true)
        _ = try await s.app.translationPipeline.translateCues(project: donor, cues: s.rows,
            glossary: [], provider: .openAI, modelId: s.project.activeModelId,
            settings: s.app.settings, expectedCueRevision: revision)
        s.app.activeProject?.videoSummary = donor.videoSummary
        old.onConfirm()
        try await s.finish()
        let all = await s.wire.requests
        XCTAssertEqual(all.count, 1, "Only the donor's mock request should have been sent")
        XCTAssertNil(s.app.pendingCostGate)
        XCTAssertEqual(try s.store.projectSpendUSD(projectId: s.project.id), 0, accuracy: 1e-10)
        XCTAssertEqual(s.app.cues[0].targetText, "请开门。")
    }
    @MainActor func testPreviouslyDisplayedTermsCannotAuthorizeNewSQLiteContentBeforeWindowSync() async throws {
        let s = try Session(.direct)
        s.request()
        let displayed = try s.take()
        try s.peer.saveGlossaryEntry(GlossaryEntry(sourceTerm: "door", targetTerm: "新词条"))
        XCTAssertTrue(s.app.glossary.isEmpty)
        s.request(approved: displayed.estimate)
        let revised = try await s.expectUnsent(displayed)
        revised.onConfirm()
        try await s.finish()
        let calls = await s.wire.requests
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(calls.first?.contains("新词条") == true)
    }

    @MainActor func testMidBisectDriftStopsBeforeUnapprovedSiblingAndPreservesCharges() async throws {
        let s = try Session(.direct, count: 11)
        let peer = s.peer
        await s.wire.configure(reject: 2) { number in
            if number == 3 {
                try peer.saveGlossaryEntry(GlossaryEntry(sourceTerm: "door", targetTerm: "庭院门"))
            }
        }
        s.request()
        try s.take().onConfirm()
        try await s.finish()
        let calls = await s.wire.targets
        let charged = s.store.loadUsageRecords().filter { $0.costUSD > 0 }
        print("R8_QUOTE bisect targets=\(calls.map(\.count)) settled=\(charged.count) held=\(try s.store.heldBudgetUSD())")
        XCTAssertEqual(calls.map(\.count), [10, 10, 5])
        XCTAssertEqual(charged.count, 3)
        XCTAssertEqual(try s.store.heldBudgetUSD(), 0, accuracy: 1e-10)
        XCTAssertEqual(s.app.jobs.first?.status, .pausedResumable)
        XCTAssertEqual(s.app.jobs.first?.actualCostUSD ?? 0, charged.reduce(0) { $0 + $1.costUSD }, accuracy: 1e-10)
        XCTAssertNotNil(s.app.pendingCostGate)
        XCTAssertTrue(s.store.loadPendingBudgetReceipts().isEmpty)
    }

    @MainActor func testBatchDoesNotSendUnselectedTermsOrIgnoreAnActivePackUpdate() async throws {
        for enabled in [false, true] {
            let s = try Session(.direct, count: 11, pack: enabled ? GlossaryPack.allPacksId : GlossaryPack.noPackId)
            let batch = BatchPipelineStore()
            batch.recipe = BatchWorkflowRecipe(flowMode: .bilingualFull, enableEditorialPolish: false,
                deliveryMode: .studioOnly, asrEngine: .localWhisper, autoCleanTempCache: false)
            batch.enqueue(projects: [s.project], store: s.store)
            s.app.glossary = [GlossaryEntry(sourceTerm: "door", targetTerm: "木门")]
            let approval = batch.batchApproval(settings: s.app.settings, stylePresets: s.app.stylePresets,
                glossary: s.app.glossary, store: s.store, translator: s.app.translationPipeline, editorial: s.app.editorialPipeline)
            let db = s.store
            await s.wire.configure { n in
                if n == 1 { try db.saveGlossaryEntry(GlossaryEntry(sourceTerm: "room", targetTerm: "大堂")) }
            }
            s.app.startBatchPipelineRun(on: batch, approval: approval)
            for _ in 0..<1000 where batch.isRunning { try await Task.sleep(nanoseconds: 3_000_000) }
            XCTAssertFalse(batch.isRunning)
            let calls = await s.wire.requests
            XCTAssertEqual(calls.count, enabled ? 1 : 2)
            XCTAssertEqual(calls.first?.contains("木门"), enabled)
            XCTAssertEqual(batch.failedCount, enabled ? 1 : 0)
            XCTAssertEqual(try s.store.heldBudgetUSD(), 0, accuracy: 1e-10)
        }
    }

    @MainActor func testLockedSelectionAndUpdatedModelNeverExpandTheChoice() async throws {
        let s = try Session(.direct, count: 4)
        s.app.cues[1].isLocked = true
        s.app.cues[2].targetText = "已定稿"
        s.app.cues[2].reviewStateOverride = .humanConfirmed
        XCTAssertTrue(s.app.persistActiveProject())
        s.request([1, 2, 3, 3])
        let old = try s.take()
        XCTAssertEqual(old.estimate.targetCueIds, [s.rows[3].id])
        s.app.activeProject?.activeModelId = "gpt-5.4"
        s.app.selectedCueIds = [s.rows[0].id]
        old.onConfirm()
        let next = try await s.expectUnsent(old)
        XCTAssertEqual(next.estimate.modelId, "gpt-5.4")
        next.onConfirm()
        try await s.finish()
        let sent = await s.wire.targets
        XCTAssertEqual(sent, [["[0] Open door 3."]])
        let stored = s.store.loadCues(for: s.project.id)
        XCTAssertTrue(stored[1].isLocked)
        XCTAssertTrue(stored[0].targetText.isEmpty)
        XCTAssertEqual(stored[2].targetText, "已定稿")
    }

    @MainActor func testLastResponseCannotOverwriteSummarySavedByAnotherWindow() async throws {
        for mode in [Mode.direct, .editorial] {
            let s = try Session(mode, pack: GlossaryPack.noPackId)
            let peer = s.peer
            let id = s.project.id
            await s.wire.configure { _ in
                var project = try peer.projectSnapshot(id: id).project
                project.videoSummary = "Changed by peer"
                try peer.saveProject(project)
            }
            s.request()
            try s.take().onConfirm()
            try await s.finish()
            let current = try peer.projectSnapshot(id: id)
            XCTAssertEqual(current.project.videoSummary, "Changed by peer")
            XCTAssertEqual(s.app.saveProblem, .newer)
            XCTAssertEqual(try peer.projectSpendUSD(projectId: id), s.app.jobs[0].actualCostUSD, accuracy: 1e-10)
            XCTAssertGreaterThan(s.app.jobs[0].actualCostUSD, 0)
        }
    }
}
#endif
