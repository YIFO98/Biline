#if BILINE_OFFLINE_TESTS
import Foundation
import XCTest
import BilineCore
@testable import Biline

final class Round6LifecycleAndPolicyTests: XCTestCase {
    private static let modelId = "gpt-5.4-mini"

    private actor ControlledWire: HTTPTransport {
        struct Call: Sendable {
            let user: String
            let targets: [String]
            let input: Int
            let output: Int
            var cost: Double {
                ModelPricing.find(provider: .openAI, modelId: Round6LifecycleAndPolicyTests.modelId)
                    .costUSD(inputTokens: input, cachedInputTokens: 0, outputTokens: output)
            }
        }

        private var heldFirst = 0
        private var timeoutFirst = false
        private var omitUsage = false
        private(set) var calls: [Call] = []

        func configure(hold: Int = 0, timeoutFirst: Bool = false, omitUsage: Bool = false) {
            self.heldFirst = hold
            self.timeoutFirst = timeoutFirst
            self.omitUsage = omitUsage
            self.calls = []
        }

        func release() { heldFirst = 0 }

        func send(_ request: URLRequest) async throws -> HTTPResponseData {
            guard let data = request.httpBody,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let messages = obj["messages"] as? [[String: String]],
                  let user = messages.last?["content"] else {
                throw URLError(.badURL)
            }
            let targetRows = user.components(separatedBy: "\n").filter {
                $0.range(of: #"^\[[0-9]+\] "#, options: .regularExpression) != nil
            }
            guard !targetRows.isEmpty else { throw URLError(.badServerResponse) }
            let sources = targetRows.map { row in
                if let src = row.range(of: " SRC: ") {
                    return String(row[src.upperBound...]).components(separatedBy: " || CUR").first ?? ""
                }
                return row.replacingOccurrences(of: #"^\[[0-9]+\] "#, with: "", options: .regularExpression)
            }
            let call = Call(user: user, targets: sources, input: 140 + user.utf8.count / 4, output: 24 * targetRows.count)
            calls.append(call)
            let seq = calls.count
            for _ in 0..<2400 {
                if seq > heldFirst { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            if seq <= heldFirst || (seq == 1 && timeoutFirst) {
                throw URLError(.timedOut)
            }
            let items: [[String: Any]] = targetRows.indices.map {
                ["id": $0, "zh": "模拟合规译文。", "src": "", "changed": false, "note": ""]
            }
            let inner = try JSONSerialization.data(withJSONObject: ["items": items])
            var response: [String: Any] = [
                "choices": [["message": ["content": String(decoding: inner, as: UTF8.self)]]]
            ]
            if !omitUsage {
                response["usage"] = [
                    "prompt_tokens": call.input,
                    "completion_tokens": call.output,
                    "total_tokens": call.input + call.output,
                ]
            }
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: response))
        }
    }

    private func makeSettings() -> AppSettings {
        var s = AppSettings()
        s.defaultProvider = .openAI
        s.defaultOpenAIModel = Self.modelId
        s.editorialProvider = .openAI
        s.editorialOpenAIModel = Self.modelId
        s.editorialPolishStyle = .cinemaFlow
        s.strictSingleLineGuard = false
        s.autoConfirmThresholdUSD = 0
        s.monthlyBudgetLimitUSD = 5.0
        s.chunkSizeCues = 10
        return s
    }

    private func makeCues(_ prefix: String, count: Int, chinese: Bool = false) -> [SubtitleCue] {
        (0..<count).map { i in
            let text = chinese ? "中文原语样本句，保持一致。\(prefix)\(i)" : "\(prefix) cue \(i) in the studio."
            return SubtitleCue(index: i + 1, startMs: i * 1800, endMs: i * 1800 + 1500, sourceText: text)
        }
    }

    @MainActor
    private func drain(_ batch: BatchPipelineStore) async throws {
        for _ in 0..<2400 {
            if !batch.isRunning { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        batch.cancelBatch()
        throw URLError(.timedOut)
    }

    private func tempSandboxDir(_ tag: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("biline-r6-unit-\(tag)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 1. Rule #15 Option B + Free/No-Pending Exception (Positive & Negative Controls)

    @MainActor
    func testRule15OptionBStopsEveryNewPaidDriftAndSendsOnlyNewDraftAfterExplicitReconfirm() async throws {
        let dir = try tempSandboxDir("rule15-matrix")
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let dbPath = dir.appendingPathComponent("r6.sqlite").path
        let db = try SQLiteStore(path: dbPath)
        let peer = try SQLiteStore(path: dbPath)
        let settings = makeSettings()
        try db.saveSettings(settings)
        let keys = InMemoryAPIKeyStore(initial: [.openAI: "mock-only"])

        let driftCases = [
            "equal-1to1",
            "shrink-2to1",
            "partial-growth",
            "old-lock-reused",
            "rewrite-same-id",
            "all-locked-free",
        ]

        for editorial in [false, true] {
            let wire = ControlledWire()
            let batch = BatchPipelineStore()
            batch.recipe = BatchWorkflowRecipe(
                flowMode: .bilingualFull,
                enableEditorialPolish: editorial,
                deliveryMode: .studioOnly,
                asrEngine: .localWhisper,
                autoSkipTranslationForChinese: false,
                autoCleanTempCache: false
            )

            // 2 blocker projects to saturate the 2-way cloud concurrency limiter, plus 6 queued subjects
            var projects: [BilineProject] = []
            for idx in 0..<(driftCases.count + 2) {
                var rows = makeCues("old\(idx)", count: 3)
                rows[2].isLocked = true
                rows[2].targetText = "已锁定旧稿"
                let p = BilineProject(
                    title: "R6-\(editorial)-\(idx)",
                    durationSeconds: 30,
                    selectedGlossaryPackId: GlossaryPack.noPackId,
                    videoSummary: "Sum<\(editorial)-\(idx)>"
                )
                try db.saveProjectSnapshot(p, cues: rows, creating: true)
                projects.append(p)
            }
            XCTAssertEqual(batch.enqueue(projects: projects, store: db), projects.count)
            await wire.configure(hold: 2)
            batch.startBatch(
                settings: settings,
                stylePresets: SubtitleStylePreset.builtInPresets,
                glossary: [],
                store: db,
                keyStore: keys,
                transport: wire,
                workRootResolver: { dir.appendingPathComponent($0.id.uuidString, isDirectory: true) },
                onProjectsUpdated: {}
            )

            var waitingIds: [UUID] = []
            for _ in 0..<1200 {
                let c = await wire.calls.count
                let q = batch.items.filter { $0.phase == .queued }.map(\.projectId)
                if c == 2 && q.count == driftCases.count {
                    waitingIds = q
                    break
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertEqual(waitingIds.count, driftCases.count)

            var expectedNewRows: [UUID: [SubtitleCue]] = [:]
            for (pid, kind) in zip(waitingIds, driftCases) {
                let snap = try peer.projectSnapshot(id: pid)
                var next = makeCues("new-\(kind)", count: 4)
                switch kind {
                case "equal-1to1":
                    next = Array(next.prefix(2))
                case "shrink-2to1":
                    next = Array(next.prefix(1))
                case "partial-growth":
                    next[0] = snap.cues[0]
                case "old-lock-reused":
                    next[0].id = snap.cues[2].id
                case "rewrite-same-id":
                    next = snap.cues
                    next[0].sourceText = "Completely rewritten source text creating a new paid prompt."
                case "all-locked-free":
                    for i in next.indices {
                        next[i].isLocked = true
                        next[i].targetText = "全部人工锁定"
                    }
                default:
                    break
                }
                expectedNewRows[pid] = next
                try peer.saveProjectSnapshot(snap.project, cues: next, expectedCueRevision: snap.revision)
            }

            await wire.release()
            try await drain(batch)

            let firstPassCalls = await wire.calls
            for (pid, kind) in zip(waitingIds, driftCases) {
                let snap = try peer.projectSnapshot(id: pid)
                let item = try XCTUnwrap(batch.items.first { $0.projectId == pid })
                let sentTargets = firstPassCalls.filter { $0.user.contains(snap.project.videoSummary) }.flatMap(\.targets)
                XCTAssertEqual(snap.cues.map(\.id), expectedNewRows[pid]?.map(\.id), kind)
                if kind == "all-locked-free" {
                    XCTAssertEqual(sentTargets.count, 0, kind)
                    XCTAssertEqual(item.phase, .completed, "All-locked free work must proceed without extra prompt")
                    XCTAssertFalse(item.statusDetail.contains("重新确认"), kind)
                } else {
                    XCTAssertEqual(sentTargets.count, 0, "Unconfirmed paid drift \(kind) must send ZERO calls")
                    XCTAssertNotEqual(item.phase, .completed, kind)
                    XCTAssertTrue(item.statusDetail.contains("重新确认"), "Expected re-confirm prompt for \(kind): \(item.statusDetail)")
                }
            }

            // Explicit re-confirm (resetFailedToQueued + startBatch): MUST now send ONLY the new eligible drafts!
            await wire.configure(hold: 0)
            batch.resetFailedToQueued()
            batch.startBatch(
                settings: settings,
                stylePresets: SubtitleStylePreset.builtInPresets,
                glossary: [],
                store: db,
                keyStore: keys,
                transport: wire,
                workRootResolver: { dir.appendingPathComponent($0.id.uuidString, isDirectory: true) },
                onProjectsUpdated: {}
            )
            try await drain(batch)

            let secondPassCalls = await wire.calls
            for (pid, kind) in zip(waitingIds, driftCases) where kind != "all-locked-free" {
                let snap = try peer.projectSnapshot(id: pid)
                let item = try XCTUnwrap(batch.items.first { $0.projectId == pid })
                let expectedEligible = try XCTUnwrap(expectedNewRows[pid]).filter { !$0.isProtectedFromAutomatedOverwrite }
                let sentTargets = secondPassCalls.filter { $0.user.contains(snap.project.videoSummary) }.flatMap(\.targets)
                XCTAssertEqual(item.phase, .completed, "Re-confirmed \(kind) should complete")
                XCTAssertEqual(sentTargets.count, expectedEligible.count, "Re-confirmed \(kind) must send only new eligible cues")
                for cue in expectedEligible {
                    XCTAssertTrue(sentTargets.contains { $0.contains(cue.sourceText) }, kind)
                }
            }
        }
    }

    @MainActor
    func testRule15OptionBMirroredMonolingualCountsAccurate2To2AndCacheEvictionStopsWhileRetainedCacheProceeds() async throws {
        let dir = try tempSandboxDir("rule15-mirror-cache")
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let dbPath = dir.appendingPathComponent("mirror.sqlite").path
        let db = try SQLiteStore(path: dbPath)
        let peer = try SQLiteStore(path: dbPath)
        let settings = makeSettings()
        try db.saveSettings(settings)
        let keys = InMemoryAPIKeyStore(initial: [.openAI: "mock-only"])

        // Part A: Mirrored monolingual 2 cues -> replaced with 2 new cues MUST report "原 2 句 → 现 2 句" (never "0 → 2") and stop!
        do {
            let wire = ControlledWire()
            let batch = BatchPipelineStore()
            batch.recipe = BatchWorkflowRecipe(
                flowMode: .bilingualFull,
                enableEditorialPolish: false,
                deliveryMode: .studioOnly,
                asrEngine: .localWhisper,
                autoSkipTranslationForChinese: false,
                autoCleanTempCache: false
            )
            var projects: [BilineProject] = []
            for i in 0..<3 {
                var rows = makeCues("mirror\(i)", count: 2)
                for j in rows.indices { rows[j].targetText = rows[j].sourceText }
                let p = BilineProject(
                    title: "Mirror \(i)",
                    durationSeconds: 30,
                    selectedGlossaryPackId: GlossaryPack.noPackId,
                    workflowMode: .monolingualDirect,
                    videoSummary: "Mirror<\(i)>"
                )
                try db.saveProjectSnapshot(p, cues: rows, creating: true)
                projects.append(p)
            }
            XCTAssertEqual(batch.enqueue(projects: projects, store: db), 3)
            await wire.configure(hold: 2)
            batch.startBatch(
                settings: settings,
                stylePresets: SubtitleStylePreset.builtInPresets,
                glossary: [],
                store: db,
                keyStore: keys,
                transport: wire,
                workRootResolver: { dir.appendingPathComponent($0.id.uuidString, isDirectory: true) },
                onProjectsUpdated: {}
            )
            var waitingId: UUID?
            for _ in 0..<1200 {
                if await wire.calls.count == 2, let w = batch.items.first(where: { $0.phase == .queued })?.projectId {
                    waitingId = w
                    break
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            let pid = try XCTUnwrap(waitingId)
            let snap = try peer.projectSnapshot(id: pid)
            try peer.saveProjectSnapshot(snap.project, cues: makeCues("replacement", count: 2), expectedCueRevision: snap.revision)
            await wire.release()
            try await drain(batch)

            let item = try XCTUnwrap(batch.items.first { $0.projectId == pid })
            XCTAssertNotEqual(item.phase, .completed)
            XCTAssertTrue(item.statusDetail.contains("原 2 句 → 现 2 句"), "Got: \(item.statusDetail)")
            XCTAssertTrue(item.statusDetail.contains("重新确认"), "Got: \(item.statusDetail)")
            let sentNew = await wire.calls.flatMap(\.targets).filter { $0.hasPrefix("replacement ") }
            XCTAssertEqual(sentNew.count, 0)
        }

        // Part B: Cached tail retained proceeds (10 paid + 1 cached); cache evicted during wait STOPS with 0 sent!
        for evict in [false, true] {
            let wire = ControlledWire()
            let subDB = try SQLiteStore(path: dir.appendingPathComponent("cache-\(evict).sqlite").path)
            let subPeer = try SQLiteStore(path: subDB.databasePath)
            try subDB.saveSettings(settings)
            let batch = BatchPipelineStore()
            batch.recipe = BatchWorkflowRecipe(
                flowMode: .bilingualFull,
                enableEditorialPolish: false,
                deliveryMode: .studioOnly,
                asrEngine: .localWhisper,
                autoSkipTranslationForChinese: false,
                autoCleanTempCache: false
            )
            let pipeline = TranslationPipeline(store: subPeer, keyStore: keys, transport: wire)
            var projects: [BilineProject] = []
            for i in 0..<3 {
                let rows = makeCues("cache\(evict)-\(i)", count: 11)
                let p = BilineProject(title: "Cache \(i)", durationSeconds: 40, selectedGlossaryPackId: GlossaryPack.noPackId, videoSummary: "C<\(i)>")
                try subDB.saveProjectSnapshot(p, cues: rows, creating: true)
                let snap = try subPeer.projectSnapshot(id: p.id)
                _ = try await pipeline.translateCues(
                    project: p, cues: snap.cues, indicesToTranslate: [10], glossary: [],
                    provider: .openAI, modelId: Self.modelId, settings: settings, expectedCueRevision: snap.revision
                )
                let after = try subPeer.projectSnapshot(id: p.id)
                try subPeer.saveProjectSnapshot(after.project, cues: rows, expectedCueRevision: after.revision)
                projects.append(p)
            }
            XCTAssertEqual(batch.enqueue(projects: projects, store: subDB), 3)
            await wire.configure(hold: 2)
            batch.startBatch(
                settings: settings,
                stylePresets: SubtitleStylePreset.builtInPresets,
                glossary: [],
                store: subDB,
                keyStore: keys,
                transport: wire,
                workRootResolver: { dir.appendingPathComponent($0.id.uuidString, isDirectory: true) },
                onProjectsUpdated: {}
            )
            var waitingId: UUID?
            for _ in 0..<1200 {
                if await wire.calls.count == 2, let w = batch.items.first(where: { $0.phase == .queued })?.projectId {
                    waitingId = w
                    break
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            let pid = try XCTUnwrap(waitingId)
            if evict { try subPeer.clearTranslationCache() }
            await wire.release()
            try await drain(batch)

            let item = try XCTUnwrap(batch.items.first { $0.projectId == pid })
            let proj = try subPeer.projectSnapshot(id: pid).project
            let sent = await wire.calls.filter { $0.user.contains(proj.videoSummary) }.flatMap(\.targets)
            if evict {
                XCTAssertEqual(sent.count, 0, "Cache eviction converting free cue to paid must stop for re-confirmation")
                XCTAssertNotEqual(item.phase, .completed)
                XCTAssertTrue(item.statusDetail.contains("重新确认"), item.statusDetail)
            } else {
                XCTAssertEqual(sent.count, 10, "Retained cache should send only the 10 authorized paid cues")
                XCTAssertEqual(item.phase, .completed)
            }
        }
    }

    @MainActor
    func testSameTextAtDifferentTimestampNotFalselyBlockedByPendingReceiptWhileIdenticalSpanIsBlocked() async throws {
        let dir = try tempSandboxDir("span-scope")
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let db = try SQLiteStore(path: dir.appendingPathComponent("span.sqlite").path)
        let settings = makeSettings()
        try db.saveSettings(settings)
        let wire = ControlledWire()
        let keys = InMemoryAPIKeyStore(initial: [.openAI: "mock-only"])

        let cueEarly = SubtitleCue(index: 1, startMs: 0, endMs: 1200, sourceText: "Thank you very much.")
        let cueLate = SubtitleCue(index: 2, startMs: 12_000, endMs: 13_200, sourceText: "Thank you very much.")
        let p = BilineProject(title: "RepeatPhrase", durationSeconds: 20, selectedGlossaryPackId: GlossaryPack.noPackId)
        try db.saveProjectSnapshot(p, cues: [cueEarly, cueLate], creating: true)

        let pipeline = TranslationPipeline(store: db, keyStore: keys, transport: wire)
        await wire.configure(timeoutFirst: true)
        do {
            _ = try await pipeline.translateCues(
                project: p, cues: [cueEarly, cueLate], indicesToTranslate: [0], glossary: [],
                provider: .openAI, modelId: Self.modelId, settings: settings,
                expectedCueRevision: db.cueRevision(for: p.id)
            )
            XCTFail("Expected timeout")
        } catch {}

        XCTAssertEqual(db.loadPendingBudgetReceipts().count, 1)

        // 1. Re-imported identical early cue (fresh UUID, SAME start/end/text) MUST be blocked!
        let reparsedEarly = SubtitleCue(index: 1, startMs: 0, endMs: 1200, sourceText: "Thank you very much.")
        XCTAssertNotEqual(reparsedEarly.id, cueEarly.id)
        XCTAssertTrue(db.hasUnresolvedBudgetReceipt(projectId: p.id, cues: [reparsedEarly]))

        // 2. Distinct later cue with identical text at 12.0s–13.2s MUST NOT be falsely blocked!
        XCTAssertFalse(db.hasUnresolvedBudgetReceipt(projectId: p.id, cues: [cueLate]))
        await wire.configure(timeoutFirst: false)
        let (_, summary) = try await pipeline.translateCues(
            project: p, cues: [cueEarly, cueLate], indicesToTranslate: [1], glossary: [],
            provider: .openAI, modelId: Self.modelId, settings: settings,
            expectedCueRevision: db.cueRevision(for: p.id)
        )
        XCTAssertEqual(summary.apiCalledChunks, 1)
    }

    // MARK: - 2. Rule #28 Option A (Unified File & Track Plan Across Workbench & Batch)

    @MainActor
    func testRule28OptionADeliverablePlanMatchesActualWorkbenchAndStandaloneExports() throws {
        let dir = try tempSandboxDir("rule28")
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        var style = SubtitleStylePreset.warmAmberDefault
        style.chineseTop.enabled = true
        style.originalBottom.enabled = false
        style.swapTrackOrder = true // Top visible track shows sourceText; bottom hidden track holds targetText
        style.punctuationStyle = .stripAll

        let cues = [
            SubtitleCue(index: 1, startMs: 100, endMs: 900, sourceText: "VISIBLE_LINE", targetText: "HIDDEN_A"),
            SubtitleCue(index: 2, startMs: 1100, endMs: 1900, sourceText: "!!!", targetText: "HIDDEN_B"),
        ]
        let project = BilineProject(title: "PlanCheck", durationSeconds: 2, customStyle: style)
        let db = try SQLiteStore(path: ":memory:")
        try db.saveProjectSnapshot(project, cues: cues, creating: true)
        let state = AppState(initialProjectId: project.id, store: db, keyStore: InMemoryAPIKeyStore(), transport: ControlledWire())

        // Case A: With video (`includesVideo: true`) & NO ASS -> SRT/VTT/TXT must all exclude hidden text & hidden-only cue 2!
        let descriptorsWithVideo = TaskLifecycleGuards.describeExportDeliverables(
            includesVideo: true, videoFileName: "PlanCheck.mp4",
            includeASS: false, includeSRT: true, includeVTT: true, includeTXT: true,
            subtitleBaseName: "PlanCheck", cues: cues, preset: style, mode: .bilingual
        )
        XCTAssertEqual(descriptorsWithVideo.map(\.entryCount), [1, 1, 1, 1])

        let withVideoFiles = try state.prepareSubtitleDeliveries(
            to: dir, baseName: "WithVideo", includeASS: false, includeSRT: true,
            includeVTT: true, includeTXT: true, includesVideo: true, mode: .bilingual, reviewedCues: cues
        )
        XCTAssertEqual(withVideoFiles.count, 3)
        for f in withVideoFiles {
            XCTAssertTrue(f.text.contains("VISIBLE_LINE"), f.destination.url.lastPathComponent)
            XCTAssertFalse(f.text.contains("HIDDEN_A"), f.destination.url.lastPathComponent)
            XCTAssertFalse(f.text.contains("HIDDEN_B"), f.destination.url.lastPathComponent)
        }

        // Case B: Standalone plain text (no video, no ASS) -> preserves explicit bilingual backup (#27)!
        let descriptorsStandalone = TaskLifecycleGuards.describeExportDeliverables(
            includesVideo: false, videoFileName: nil,
            includeASS: false, includeSRT: true, includeVTT: true, includeTXT: true,
            subtitleBaseName: "PlanCheck", cues: cues, preset: style, mode: .bilingual
        )
        XCTAssertEqual(descriptorsStandalone.map(\.entryCount), [2, 2, 2])

        let standaloneFiles = try state.prepareSubtitleDeliveries(
            to: dir, baseName: "Standalone", includeASS: false, includeSRT: true,
            includeVTT: true, includeTXT: true, includesVideo: false, mode: .bilingual, reviewedCues: cues
        )
        for f in standaloneFiles {
            XCTAssertTrue(f.text.contains("VISIBLE_LINE"))
            XCTAssertTrue(f.text.contains("HIDDEN_A"))
            XCTAssertTrue(f.text.contains("HIDDEN_B"))
        }
    }

    // MARK: - 3. Conditional Media Path Repair & Deterministic Split Child IDs (F05 / F11 / F37)

    func testConditionalMediaPathRepairNeverOverwritesPeerRelink() throws {
        let dir = try tempSandboxDir("repair-path")
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let db = try SQLiteStore(path: dir.appendingPathComponent("repair.sqlite").path)
        let oldSrc = dir.appendingPathComponent("old.mp4").path
        let delivered = dir.appendingPathComponent("delivered.mp4").path
        let peerNew = dir.appendingPathComponent("peer_new.mp4").path

        let p = BilineProject(title: "Repair", videoPath: oldSrc)
        try db.saveProjectSnapshot(p, cues: [SubtitleCue(index: 1, startMs: 0, endMs: 1000, sourceText: "Hi")], creating: true)

        // When project still points to oldSrc -> repair succeeds!
        XCTAssertTrue(try db.repairProjectVideoPathIfMatching(projectId: p.id, expectedOldPath: oldSrc, newPath: delivered))
        XCTAssertEqual(try db.projectSnapshot(id: p.id).project.videoPath, delivered)

        // Simulate peer relinking to peerNew -> subsequent stale repair expecting oldSrc MUST NOT overwrite!
        var snap = try db.projectSnapshot(id: p.id)
        snap.project.videoPath = peerNew
        try db.saveProject(snap.project, existingOnly: true)
        XCTAssertFalse(try db.repairProjectVideoPathIfMatching(projectId: p.id, expectedOldPath: oldSrc, newPath: delivered))
        XCTAssertEqual(try db.projectSnapshot(id: p.id).project.videoPath, peerNew)
    }

    @MainActor
    func testSplitChildIDsStayStableAcrossOffsetAdjustmentRescansAndInvalidateOnTextChange() async throws {
        let p = BilineProject(title: "StableSplit", width: 1080, height: 1920, durationSeconds: 4)
        let cue = SubtitleCue(
            index: 1, startMs: 0, endMs: 4000,
            sourceText: "First half and second half",
            targetText: String(repeating: "需要保持稳定标识的字幕", count: 4)
        )
        let db = try SQLiteStore(path: ":memory:")
        try db.saveProjectSnapshot(p, cues: [cue], creating: true)
        let state = AppState(initialProjectId: p.id, store: db, keyStore: InMemoryAPIKeyStore(), transport: ControlledWire())
        let review = ExportWidthReview()
        await review.scan(WidthInputs(project: p, cues: state.cues, mode: .bilingual))
        let entry = try XCTUnwrap(review.audit?.entries.first { $0.canSplit })
        review.accept(.split, for: entry)
        let firstIds = try XCTUnwrap(review.delivery?.cues.map(\.id))
        XCTAssertEqual(firstIds.count, 2)

        // Adjust part 0 offset and rescan -> IDs MUST remain identical (zero selection jump!)
        var child0 = try XCTUnwrap(review.delivery?.cues.first { $0.splitPartIndex == 0 })
        child0.verticalOffsetAt1080p = -28
        state.updateCue(child0)
        await review.scan(WidthInputs(project: p, cues: state.cues, mode: .bilingual))
        let rescanned = try XCTUnwrap(review.delivery?.cues)
        XCTAssertEqual(rescanned.map(\.id), firstIds)
        XCTAssertEqual(rescanned.first(where: { $0.splitPartIndex == 0 })?.verticalOffsetAt1080p, -28)

        // Edit parent text inline -> split offsets MUST be cleared (`F36`)
        state.updateCueTextInline(id: cue.id, targetText: String(repeating: "全新替换长字幕文本内容", count: 4))
        state.commitInlineCueEdit(id: cue.id)
        let persisted = try db.projectSnapshot(id: p.id).cues.first
        XCTAssertNil(persisted?.splitPartOffsetsAt1080p)
    }
}
#endif
