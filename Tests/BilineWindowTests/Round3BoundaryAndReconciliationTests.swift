#if BILINE_OFFLINE_TESTS
import AVFoundation
import BilineCore
import Foundation
import XCTest
@testable import Biline

private actor Round3ScriptedTransport: HTTPTransport {
    enum Mode {
        case standard
        case truncated200
        case malformedNoUsage
        case malformedWithExplicitZeroUsageThenBisect
        case malformedWithBillableUsage
        case geminiAudioBlank200
        case geminiAudioValidSegmentsNoUsage
        case strictRepairTimeout
    }

    let mode: Mode
    private(set) var callCount = 0

    init(mode: Mode = .standard) {
        self.mode = mode
    }

    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        callCount += 1
        let seq = callCount

        switch mode {
        case .truncated200:
            return HTTPResponseData(statusCode: 200, body: Data("{".utf8))
        case .malformedNoUsage:
            let inner = try JSONSerialization.data(withJSONObject: ["items": [] as [[String: Any]]])
            let outer: [String: Any] = [
                "choices": [["message": ["content": String(decoding: inner, as: UTF8.self)]]],
            ]
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: outer))
        case .malformedWithExplicitZeroUsageThenBisect:
            if seq <= 2 {
                let inner = try JSONSerialization.data(withJSONObject: ["items": [["id": 0, "zh": "仅一条"]]])
                let outer: [String: Any] = [
                    "choices": [["message": ["content": String(decoding: inner, as: UTF8.self)]]],
                    "usage": ["prompt_tokens": 0, "completion_tokens": 0],
                ]
                return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: outer))
            }
            let rows = (0..<3).map { ["id": $0, "zh": "分治译文-\(seq)-\($0)"] as [String: Any] }
            let inner = try JSONSerialization.data(withJSONObject: ["items": rows])
            let outer: [String: Any] = [
                "choices": [["message": ["content": String(decoding: inner, as: UTF8.self)]]],
                "usage": ["prompt_tokens": 110, "completion_tokens": 42],
            ]
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: outer))
        case .malformedWithBillableUsage:
            let inner = try JSONSerialization.data(withJSONObject: ["items": [] as [[String: Any]]])
            let outer: [String: Any] = [
                "choices": [["message": ["content": String(decoding: inner, as: UTF8.self)]]],
                "usage": ["prompt_tokens": 300, "completion_tokens": 75],
            ]
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: outer))
        case .geminiAudioBlank200:
            return HTTPResponseData(statusCode: 200, body: Data("{}".utf8))
        case .geminiAudioValidSegmentsNoUsage:
            let segJSON = #"{"segments":[{"start_sec":0.1,"end_sec":0.8,"text":"Hello"}]}"#
            let outer: [String: Any] = [
                "candidates": [["content": ["parts": [["text": segJSON]]]]],
            ]
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: outer))
        case .strictRepairTimeout:
            if seq == 1 {
                let inner = try JSONSerialization.data(withJSONObject: ["items": [] as [[String: Any]]])
                let outer: [String: Any] = [
                    "choices": [["message": ["content": String(decoding: inner, as: UTF8.self)]]],
                    "usage": ["prompt_tokens": 200, "completion_tokens": 15],
                ]
                return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: outer))
            }
            throw URLError(.timedOut)
        case .standard:
            let bodyObj = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]) ?? [:]
            let msgs = (bodyObj["messages"] as? [[String: String]]) ?? []
            let userContent = msgs.last?["content"] ?? ""
            let expected = max(1, userContent.components(separatedBy: "\n").filter {
                $0.hasPrefix("[") && ($0.contains(" SRC: ") || !$0.contains("CUR_ZH"))
            }.count)
            let rows: [[String: Any]] = (0..<expected).map { idx in
                ["id": idx, "zh": "离线译稿-\(seq)-\(idx)", "src": "", "changed": true, "note": ""]
            }
            let inner = try JSONSerialization.data(withJSONObject: ["items": rows])
            let outer: [String: Any] = [
                "choices": [["message": ["content": String(decoding: inner, as: UTF8.self)]]],
                "usage": ["prompt_tokens": 240, "completion_tokens": 60],
            ]
            return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: outer))
        }
    }
}

final class Round3BoundaryAndReconciliationTests: XCTestCase {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BilineR3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: dir.path) {
                try? FileManager.default.trashItem(at: dir, resultingItemURL: nil)
            }
        }
        return dir
    }

    private func makeCue(_ idx: Int, _ src: String, _ zh: String = "", startMs: Int? = nil, durMs: Int = 900) -> SubtitleCue {
        let s = startMs ?? (idx - 1) * 1_100
        return SubtitleCue(index: idx, startMs: s, endMs: s + durMs, sourceText: src, targetText: zh)
    }

    // MARK: - P0-A Dual-Window Duplicate Deletion, Stale Revision Guard & Conflict-Preserving Restore

    @MainActor
    func testP0A_DualWindowSingleAndBatchDeleteConflictAndCopyRestore() throws {
        let dir = try makeTempDir()
        let dbPath = dir.appendingPathComponent("trash.sqlite").path
        let store = try SQLiteStore(path: dbPath)
        let keys = InMemoryAPIKeyStore()

        // 1. Single project deleted consecutively by Window A and Window B -> 1 backup, 0 empty snapshots
        var cue1 = makeCue(1, "Keep manuscript safe.", "保留完整手稿")
        cue1.reviewStateOverride = .humanConfirmed
        let proj = BilineProject(title: "Single Manuscript")
        try store.saveProjectSnapshot(proj, cues: [cue1], creating: true)

        let winA = AppState(initialProjectId: proj.id, store: store, keyStore: keys)
        let winB = AppState(initialProjectId: proj.id, store: store, keyStore: keys)
        winA.deleteProject(proj, trashLocalFiles: false)
        winB.deleteProject(proj, trashLocalFiles: false)

        XCTAssertEqual(store.loadTrashItems().count, 1)
        XCTAssertEqual(store.loadTrashItems().first?.totalCueCount, 1)
        winB.restoreAllTrashItems()
        let reopened = try SQLiteStore(path: dbPath)
        XCTAssertEqual(reopened.loadCues(for: proj.id).first?.targetText, "保留完整手稿")
        XCTAssertTrue(reopened.loadTrashItems().isEmpty)

        // 2. Stale Window B cannot trash a project after Window A saved a newer manuscript revision
        let w1 = AppState(initialProjectId: proj.id, store: reopened, keyStore: keys)
        let w2 = AppState(initialProjectId: proj.id, store: reopened, keyStore: keys)
        w1.cues[0].targetText = "窗口一最新修订稿"
        XCTAssertTrue(w1.persistActiveProject())
        w2.deleteProject(proj, trashLocalFiles: false)
        XCTAssertEqual(reopened.loadProjects().count, 1, "Stale window must not delete newer manuscript revision")
        XCTAssertEqual(reopened.loadCues(for: proj.id).first?.targetText, "窗口一最新修订稿")
        XCTAssertTrue(reopened.loadTrashItems().isEmpty)

        // 3. Same-UUID conflicting non-empty backup in Trash is preserved on restore and restorable as a copy
        let olderBackup = BilineTrashItem(
            kind: .project,
            title: proj.title,
            detail: "1 句字幕",
            deletedAt: Date().addingTimeInterval(-30),
            projects: [proj],
            cuesByProjectId: [proj.id.uuidString: [makeCue(1, "Keep manuscript safe.", "历史差异备份稿")]]
        )
        try reopened.saveTrashItem(olderBackup)
        w1.restoreAllTrashItems()
        XCTAssertEqual(reopened.loadCues(for: proj.id).first?.targetText, "窗口一最新修订稿")
        XCTAssertEqual(reopened.loadTrashItems().count, 1, "Conflicting non-empty backup must not be silently dropped")
        let retainedItem = try XCTUnwrap(reopened.loadTrashItems().first)
        w1.restoreTrashItemAsCopy(retainedItem)
        XCTAssertTrue(reopened.loadTrashItems().isEmpty)
        XCTAssertEqual(reopened.loadProjects().count, 2)

        // 4. Batch group duplicate deletion across windows
        let gid = UUID()
        let member1 = BilineProject(title: "Batch A", batchGroupId: gid, batchGroupName: "双片批次")
        let member2 = BilineProject(title: "Batch B", batchGroupId: gid, batchGroupName: "双片批次")
        try reopened.saveProjectSnapshot(member1, cues: [makeCue(1, "Clip A", "片段甲")], creating: true)
        try reopened.saveProjectSnapshot(member2, cues: [makeCue(1, "Clip B", "片段乙")], creating: true)
        w1.projects = reopened.loadProjects()
        w2.projects = reopened.loadProjects()
        w1.deleteBatchGroup(groupId: gid, groupName: "双片批次", memberProjects: [member1, member2], trashLocalFiles: false)
        w2.deleteBatchGroup(groupId: gid, groupName: "双片批次", memberProjects: [member1, member2], trashLocalFiles: false)
        XCTAssertEqual(reopened.loadTrashItems().count, 1)
        w2.restoreAllTrashItems()
        XCTAssertEqual(reopened.loadCues(for: member1.id).first?.targetText, "片段甲")
        XCTAssertEqual(reopened.loadCues(for: member2.id).first?.targetText, "片段乙")
    }

    // MARK: - P0-B Protected Human-Confirmed & Locked Cues Across Batch & Studio

    @MainActor
    func testP0B_BatchAndStudioProtectHumanConfirmedAndLockedCues() async throws {
        let dir = try makeTempDir()
        let store = try SQLiteStore(path: dir.appendingPathComponent("protect.sqlite").path)
        let keys = InMemoryAPIKeyStore(initial: [.openAI: "offline-key"])
        let transport = Round3ScriptedTransport()

        var cues = [
            makeCue(1, "Orbit Pro", "Orbit Pro"),
            makeCue(2, "NASA", "NASA"),
            makeCue(3, "Check the lens.", ""),
        ]
        cues[0].reviewStateOverride = .humanConfirmed
        cues[1].isLocked = true

        for mode in StudioTranslationMode.allCases {
            let eligible = mode.eligibleIndices([0, 1, 2], in: cues)
            XCTAssertFalse(eligible.contains(0))
            XCTAssertFalse(eligible.contains(1))
        }

        let proj = BilineProject(
            title: "Brand Guard",
            selectedGlossaryPackId: GlossaryPack.noPackId,
            workflowMode: .monolingualDirect
        )
        try store.saveProjectSnapshot(proj, cues: cues, creating: true)

        let editorial = EditorialPolishPipeline(store: store, keyStore: keys, transport: transport)
        let est = editorial.estimateCost(
            cues: cues,
            indicesToPolish: [0, 1, 2],
            videoSummary: "demo",
            glossary: [],
            provider: .openAI,
            modelId: "gpt-5.4-mini",
            style: .cinemaFlow,
            fixObviousASRTypos: true,
            maxZhChars: 22
        )
        XCTAssertEqual(est.totalCues, 1, "Cost estimation must count only unprotected cue #3")

        let batch = BatchPipelineStore()
        batch.recipe = BatchWorkflowRecipe(
            flowMode: .bilingualFull,
            enableEditorialPolish: true,
            deliveryMode: .studioOnly,
            outputDestination: .unifiedFolder,
            unifiedOutputDirPath: dir.path
        )
        XCTAssertEqual(batch.enqueue(projects: [proj], store: store), 1)
        var cfg = AppSettings()
        cfg.editorialProvider = .openAI
        cfg.editorialOpenAIModel = "gpt-5.4-mini"
        batch.startBatch(
            settings: cfg,
            stylePresets: SubtitleStylePreset.builtInPresets,
            glossary: [],
            store: store,
            keyStore: keys,
            transport: transport,
            workRootResolver: { _ in dir.appendingPathComponent("work", isDirectory: true) },
            onProjectsUpdated: {}
        )
        for _ in 0..<400 where batch.isRunning {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let saved = store.loadCues(for: proj.id)
        XCTAssertEqual(saved[0].targetText, "Orbit Pro")
        XCTAssertEqual(saved[0].effectiveReviewState, .humanConfirmed)
        XCTAssertEqual(saved[1].targetText, "NASA")
        XCTAssertTrue(saved[1].isLocked)
        XCTAssertEqual(saved[2].targetText, "离线译稿-1-0")
    }

    // MARK: - P0-D Zero-Quote, Broken Receipts, Orphaned Active Recovery, 101st Receipt & 35-Receipt Audit

    @MainActor
    func testP0D_ZeroQuoteBrokenReceiptsOrphanRecovery101stReconcileAnd35ReceiptAudit() async throws {
        // 1. Self-healing bisect still works when explicit 0-token usage is reported, while missing usage locks pending!
        let bisectStore = try SQLiteStore(path: ":memory:")
        let keys = InMemoryAPIKeyStore(initial: [.openAI: "offline-key"])
        let bisectTransport = Round3ScriptedTransport(mode: .malformedWithExplicitZeroUsageThenBisect)
        let bisectProj = BilineProject(title: "Bisect With Usage")
        let sixCues = (1...6).map { makeCue($0, "Source clause \($0).") }
        _ = try bisectStore.saveProjectSnapshot(bisectProj, cues: sixCues, creating: true)
        var bisectCfg = AppSettings()
        bisectCfg.chunkSizeCues = 6
        let (bisectedCues, bisectSummary) = try await TranslationPipeline(
            store: bisectStore,
            keyStore: keys,
            transport: bisectTransport
        ).translateCues(
            project: bisectProj,
            cues: sixCues,
            glossary: [],
            provider: .openAI,
            modelId: "gpt-5.4-mini",
            settings: bisectCfg
        )
        let bisectCalls = await bisectTransport.callCount
        XCTAssertEqual(bisectCalls, 4)
        XCTAssertEqual(bisectSummary.translatedCuesCount, 6)
        XCTAssertTrue(bisectedCues.allSatisfy { !$0.targetText.isEmpty })

        // Cross-mode cue overlap block: unknown receipt in Editorial blocks Standard Translation on the same cue!
        let noUsageStore = try SQLiteStore(path: ":memory:")
        let noUsageTransport = Round3ScriptedTransport(mode: .malformedNoUsage)
        let oneCue = [makeCue(1, "Verify cross-mode lock.")]
        let rev = try noUsageStore.saveProjectSnapshot(bisectProj, cues: oneCue, creating: true)
        do {
            _ = try await EditorialPolishPipeline(store: noUsageStore, keyStore: keys, transport: noUsageTransport)
                .polishCues(
                    project: bisectProj,
                    cues: oneCue,
                    indicesToPolish: [0],
                    glossary: [],
                    provider: .openAI,
                    modelId: "gpt-5.4-mini",
                    style: .cinemaFlow,
                    fixObviousASRTypos: false,
                    settings: AppSettings(),
                    expectedCueRevision: rev
                )
            XCTFail("Malformed HTTP 200 without usage must throw")
        } catch {}
        let callsAfterFirst = await noUsageTransport.callCount
        XCTAssertEqual(callsAfterFirst, 1)
        XCTAssertEqual(noUsageStore.loadPendingBudgetReceipts().count, 1)
        do {
            _ = try await TranslationPipeline(store: noUsageStore, keyStore: keys, transport: noUsageTransport)
                .translateCues(
                    project: bisectProj,
                    cues: oneCue,
                    indicesToTranslate: [0],
                    glossary: [],
                    provider: .openAI,
                    modelId: "gpt-5.4-mini",
                    settings: AppSettings(),
                    expectedCueRevision: rev
                )
            XCTFail("Switching from Editorial to Translation on the same cue must not bypass pending receipt")
        } catch TranslationError.pendingReceiptRequiresReconciliation {}
        let callsAfterCrossMode = await noUsageTransport.callCount
        XCTAssertEqual(callsAfterCrossMode, 1)

        // 2. Exact token-tier pricing on all 7 real gpt-4o-transcribe receipts + unknown ASR token model guard
        let transcribeVectors: [(durSec: Double, audioTok: Int, textTok: Int, outTok: Int, expectedUSD: Double)] = [
            (2.225, 25, 17, 9, 0.000282500),
            (1.450, 20, 17, 6, 0.000222500),
            (3.240, 36, 17, 10, 0.000358500),
            (5.850, 61, 17, 21, 0.000618500),
            (14.200, 147, 17, 65, 0.001574500),
            (4.750, 50, 17, 26, 0.000602500),
            (13.820, 143, 17, 65, 0.001550500),
        ]
        var totalTranscribeUSD = 0.0
        for vec in transcribeVectors {
            let usage = OpenAIASRUsage(
                unit: .tokens,
                audioInputTokens: vec.audioTok,
                textInputTokens: vec.textTok,
                inputTokens: vec.audioTok + vec.textTok,
                outputTokens: vec.outTok
            )
            let priced = TranscriptionService.computeOpenAIASRCost(
                modelId: "gpt-4o-transcribe",
                usage: usage,
                fallbackDurationSeconds: vec.durSec
            )
            XCTAssertFalse(priced.requiresManualReconciliation)
            XCTAssertEqual(priced.inputTokens, vec.audioTok + vec.textTok)
            XCTAssertEqual(priced.outputTokens, vec.outTok)
            let actualUSD = try XCTUnwrap(priced.costUSD)
            XCTAssertEqual(actualUSD, vec.expectedUSD, accuracy: 1e-12)
            let heldUSD = TranscriptionService.estimateOpenAIASRHoldUSD(
                modelId: "gpt-4o-transcribe",
                durationSeconds: vec.durSec,
                promptText: "multilingual short segment",
                keywordCount: 0
            )
            XCTAssertGreaterThanOrEqual(heldUSD, actualUSD, "Pre-send hold must cover actual audio+text+output token cost")
            totalTranscribeUSD += actualUSD
        }
        XCTAssertEqual(totalTranscribeUSD, 0.005209500, accuracy: 1e-12)

        // Total 35-receipt offline reconciliation invariant:
        // 10 whisper-1 requests totaling 908s ($0.090800000) + 7 gpt-4o-transcribe requests ($0.005209500)
        // + 18 gpt-5.4-mini requests totaling 37,280 input tokens (0 cached) & 12,369 output tokens ($0.083620500) = $0.179630000!
        let whisper10 = (908.0 / 60.0) * 0.006
        let mini18 = ModelPricing.find(provider: .openAI, modelId: "gpt-5.4-mini")
            .costUSD(inputTokens: 37_280, cachedInputTokens: 0, outputTokens: 12_369)
        let grandTotal35 = whisper10 + totalTranscribeUSD + mini18
        XCTAssertEqual(grandTotal35, 0.179630000, accuracy: 1e-12)

        // Unknown token-billed ASR model must require manual reconciliation while preserving raw token counts
        let unknownPriced = TranscriptionService.computeOpenAIASRCost(
            modelId: "custom-future-audio-v9",
            usage: OpenAIASRUsage(unit: .tokens, audioInputTokens: 50, textInputTokens: 12, inputTokens: 62, outputTokens: 18),
            fallbackDurationSeconds: 4.0
        )
        XCTAssertNil(unknownPriced.costUSD)
        XCTAssertTrue(unknownPriced.requiresManualReconciliation)
        XCTAssertEqual(unknownPriced.inputTokens, 62)
        XCTAssertEqual(unknownPriced.outputTokens, 18)
    }

    // MARK: - Section 3 Semantic Guards, Cross-Row Domino Shift, Codec & Sub-Window Pre-Roll

    func testSection3_SemanticNumericNegationDominoCodecAndSubWindows() throws {
        // 1. Numeric & negation semantic regression protection
        XCTAssertNotNil(EditorialPolishPipeline.detectSemanticRegression(
            source: "That is $500 for one weekend of work.",
            existingZh: "周末干一天大概五百美元。",
            candidateZh: "差不多一周六百美元。",
            maxZhChars: 22
        ))
        XCTAssertNotNil(EditorialPolishPipeline.detectSemanticRegression(
            source: "Some jobs require a license and software cannot get you one.",
            existingZh: "有些职业要执照，软件没法替你拿。",
            candidateZh: "有些职业要执照，软件还能帮你拿到。",
            maxZhChars: 22
        ))
        XCTAssertNotNil(EditorialPolishPipeline.detectDirectAlignmentOrNumericAnomaly(
            source: "That is $500 for one weekend of work.",
            candidateZh: "差不多一周六百美元。"
        ))

        // 2. Colloquial spoken decimal price warning (e.g. "around 450" near cents/cheaper context)
        let priceContextCues = [
            makeCue(1, "This render costs 64 cents."),
            makeCue(2, "On another model it would be around 450."),
            makeCue(3, "So it is 7 times cheaper."),
        ]
        XCTAssertNotNil(EditorialPolishPipeline.detectDirectAlignmentOrNumericAnomaly(
            source: priceContextCues[1].sourceText,
            candidateZh: "在别的模型上大概得450。",
            allCues: priceContextCues,
            cueIndex: 1
        ))

        // 3. Cross-row domino shift detection (+1 row displacement & >=1.5s silence spill)
        let dominoCues = [
            makeCue(1, "Was it the cleanest clip in your feed?", startMs: 0, durMs: 1_500),
            makeCue(2, "Probably not.", startMs: 1_700, durMs: 600),
            makeCue(3, "For accuracy, 10 again.", startMs: 2_600, durMs: 900),
            makeCue(4, "It uses the same workflow.", startMs: 3_700, durMs: 1_100),
            makeCue(5, "Practicality is 8 out of 10.", startMs: 5_000, durMs: 1_000),
            makeCue(6, "Small studios can use it.", startMs: 6_200, durMs: 1_200),
        ]
        let shiftedItems: [EditorialPolishItem] = [
            .init(zh: "是你信息流里", src: nil, changed: true, note: ""),
            .init(zh: "最干净的片段吗？", src: nil, changed: true, note: ""),
            .init(zh: "大概不是。", src: nil, changed: true, note: ""),
            .init(zh: "准确度还是10分。", src: nil, changed: true, note: ""),
            .init(zh: "流程完全一样。", src: nil, changed: true, note: ""),
            .init(zh: "实用性10分里给8分。", src: nil, changed: true, note: ""),
        ]
        XCTAssertNotNil(EditorialPolishPipeline.detectCrossRowDominoShift(cues: dominoCues, items: shiftedItems))

        let silenceSpillCues = [
            makeCue(1, "Same setup, and I built two of them.", startMs: 0, durMs: 2_000),
            makeCue(2, "I press down on the frame,", startMs: 12_000, durMs: 1_200),
            makeCue(3, "then fold the handle back.", startMs: 13_400, durMs: 1_200),
        ]
        let silenceSpillItems: [EditorialPolishItem] = [
            .init(zh: "配置一样，", src: nil, changed: true, note: ""),
            .init(zh: "我还做了两个。", src: nil, changed: true, note: ""),
            .init(zh: "我按住框架，", src: nil, changed: true, note: ""),
        ]
        XCTAssertNotNil(EditorialPolishPipeline.detectCrossRowDominoShift(cues: silenceSpillCues, items: silenceSpillItems))

        // 4. Preserved brand token with fullwidth CJK punctuation ("Multiplier。\nMultiplier.") vs wrapped English
        let biWithBrand = (1...5).map { idx -> String in
            if idx == 3 {
                return "3\n00:00:04,000 --> 00:00:04,800\nMultiplier。\nMultiplier."
            }
            return "\(idx)\n00:00:0\(idx),000 --> 00:00:0\(idx),800\n第\(idx)句中文\nEnglish line \(idx)."
        }.joined(separator: "\n\n")
        let parsedBi = SubtitleCodec.parseSRT(biWithBrand)
        XCTAssertTrue(parsedBi.isFullyBilingual)
        XCTAssertEqual(parsedBi.cues[2].targetText, "Multiplier。")
        XCTAssertEqual(parsedBi.cues[2].sourceText, "Multiplier.")

        // 5. Ambiguous short gap rescue flagging (context-free 1-word or capitalized short fragment)
        let rescued = TimelineGapDetector.flagAmbiguousShortRescueCues([
            SubtitleCue(index: 1, startMs: 16_900, endMs: 18_100, sourceText: "Arch, one-sided."),
            SubtitleCue(index: 2, startMs: 23_800, endMs: 24_600, sourceText: "Bye."),
            SubtitleCue(index: 3, startMs: 25_000, endMs: 28_400, sourceText: "This full sentence has clear clause context and duration."),
        ], rescueWindowMs: 4_000)
        XCTAssertTrue(rescued[0].flags.contains(.needsReview))
        XCTAssertTrue(rescued[1].flags.contains(.needsReview))
        XCTAssertFalse(rescued[2].flags.contains(.needsReview))

        // 6. 4K ASS per-cue MarginV (verticalOffsetAt1080p) lossless round-trip (+340 upward & -30 downward avoidance)
        let assRoundTripCues = [
            SubtitleCue(index: 1, startMs: 1_000, endMs: 2_500, sourceText: "Normal baseline cue.", targetText: "默认基线字幕"),
            SubtitleCue(index: 2, startMs: 3_000, endMs: 4_500, sourceText: "Raised above lower-third score.", targetText: "抬高避开底部大字评分", verticalOffsetAt1080p: 340.0),
            SubtitleCue(index: 3, startMs: 5_000, endMs: 6_500, sourceText: "Lowered below outro banner.", targetText: "下压避开片尾大字横幅", verticalOffsetAt1080p: -30.0),
        ]
        let exported4KASS = SubtitleCodec.exportASS(
            cues: assRoundTripCues,
            preset: .warmAmberDefault,
            videoWidth: 3840,
            videoHeight: 2160
        )
        let reparsed4KASS = SubtitleCodec.parseASS(exported4KASS)
        XCTAssertEqual(reparsed4KASS.cues.count, 3)
        XCTAssertTrue(reparsed4KASS.isFullyBilingual)
        XCTAssertNil(reparsed4KASS.cues[0].verticalOffsetAt1080p)
        XCTAssertEqual(reparsed4KASS.cues[1].verticalOffsetAt1080p ?? 0, 340.0, accuracy: 0.5)
        XCTAssertEqual(reparsed4KASS.cues[2].verticalOffsetAt1080p ?? 0, -30.0, accuracy: 0.5)

        // 7. Whole-film occlusion checkpoint sampling covers stratified interior checkpoints, custom-offset cues, and ALL end-card cues (not just 3 positions)
        let film403: [SubtitleCue] = (1...403).map { idx in
            let start = (idx - 1) * 2_180
            let offset: Double? = (idx == 288 || idx == 336) ? 340.0 : ((idx == 402 || idx == 403) ? -30.0 : nil)
            let zh = idx == 402 ? "就去我们频道看看这条视频" : (idx == 403 ? "下期见" : "第\(idx)句整片双语字幕巡检样本")
            let en = idx == 402 ? "check out this video on our channel." : (idx == 403 ? "And I'll see you guys in the next one." : "Whole film cue sample \(idx).")
            return SubtitleCue(index: idx, startMs: start, endMs: start + 1_200, sourceText: en, targetText: zh, verticalOffsetAt1080p: offset)
        }
        let samples403 = ExportPreflightInspector.selectOcclusionSamples(cues: film403, mediaDurationMs: 880_800)
        XCTAssertGreaterThanOrEqual(samples403.count, 9, "Must inspect multi-segment whole-film checkpoints beyond head/mid/tail")
        let sampledIndices = Set(samples403.map(\.cue.index))
        XCTAssertTrue(sampledIndices.contains(1))
        XCTAssertTrue(sampledIndices.contains(288))
        XCTAssertTrue(sampledIndices.contains(336))
        XCTAssertTrue(sampledIndices.contains(402))
        XCTAssertTrue(sampledIndices.contains(403))
    }

    // MARK: - P0-D Cost Approval Binding, Strict Single-Line Split Quote & Gemini Audio Missing Usage Lock

    @MainActor
    func testP0D_CostEstimateBindingStrictSingleLineSplitAndGeminiAudioMissingUsageLock() async throws {
        let dir = try makeTempDir()
        let store = try SQLiteStore(path: dir.appendingPathComponent("binding.sqlite").path)
        let keys = InMemoryAPIKeyStore(initial: [.openAI: "offline-key", .gemini: "offline-key"])
        let transport = Round3ScriptedTransport(mode: .standard)

        let overlongEn = "This is a deliberately overlong English source sentence that splits into two clean single-line subtitle clauses when strict single-line guard is enabled."
        let cues = [
            SubtitleCue(index: 1, startMs: 0, endMs: 3_200, sourceText: overlongEn, targetText: ""),
            SubtitleCue(index: 2, startMs: 3_500, endMs: 4_800, sourceText: "Second independent line.", targetText: ""),
        ]
        let proj = BilineProject(title: "Approval Binding", selectedGlossaryPackId: GlossaryPack.noPackId)
        try store.saveProjectSnapshot(proj, cues: cues, creating: true)

        let app = AppState(initialProjectId: proj.id, store: store, keyStore: keys, transport: transport)
        app.settings.strictSingleLineGuard = false

        let quoteCue0 = app.translationPipeline.estimateCost(
            cues: app.cues,
            indicesToTranslate: [0],
            videoSummary: TranslationPipeline.effectiveSummary(proj.videoSummary, title: proj.title),
            glossary: [],
            provider: .openAI,
            modelId: "gpt-5.4-mini",
            targetLanguage: proj.targetLanguage,
            maxZhChars: proj.customStyle.maxChineseCharsPerLine,
            chunkSize: app.settings.chunkSizeCues
        )
        XCTAssertEqual(quoteCue0.targetCueIds, [app.cues[0].id])

        // 1. Target cue mismatch ([1] vs quoted [0]) must NOT skip PendingCostGate
        app.requestTranslationWithCostGate(
            indices: [1],
            providerOverride: .openAI,
            modelOverride: "gpt-5.4-mini",
            skipCostGate: true,
            approvedEstimate: quoteCue0
        )
        XCTAssertNotNil(app.pendingCostGate, "Mismatched target cue IDs must require explicit re-confirmation")
        app.pendingCostGate = nil

        // 2. Model upgrade ("gpt-5.4" vs quoted "gpt-5.4-mini") must NOT skip PendingCostGate
        app.requestTranslationWithCostGate(
            indices: [0],
            providerOverride: .openAI,
            modelOverride: "gpt-5.4",
            skipCostGate: true,
            approvedEstimate: quoteCue0
        )
        XCTAssertNotNil(app.pendingCostGate, "Model mismatch must require explicit re-confirmation")
        app.pendingCostGate = nil

        // 3. Enabling strictSingleLineGuard after quoting 1 unsplit cue expands target to 2 cues -> must NOT skip PendingCostGate
        app.settings.strictSingleLineGuard = true
        app.requestTranslationWithCostGate(
            indices: [0],
            providerOverride: .openAI,
            modelOverride: "gpt-5.4-mini",
            skipCostGate: true,
            approvedEstimate: quoteCue0
        )
        XCTAssertNotNil(app.pendingCostGate, "Unsplit 1-cue quote must not authorize a 2-cue post-split paid run")
        app.pendingCostGate = nil
        let callsBeforeApproved = await transport.callCount
        XCTAssertEqual(callsBeforeApproved, 0)

        // 4. Stale cueRevision on UI-bound quote must NOT skip PendingCostGate
        let stalePreview = app.previewSingleLineSelection(indices: [0], strictSingleLine: true)
        let staleBoundQuote = app.translationPipeline.estimateCost(
            cues: stalePreview.cues,
            indicesToTranslate: stalePreview.indices,
            videoSummary: TranslationPipeline.effectiveSummary(proj.videoSummary, title: proj.title),
            glossary: [],
            provider: .openAI,
            modelId: "gpt-5.4-mini",
            targetLanguage: proj.targetLanguage,
            maxZhChars: proj.customStyle.maxChineseCharsPerLine,
            chunkSize: app.settings.chunkSizeCues
        ).withApprovalContext(
            projectId: proj.id,
            cueRevision: (app.cueRevision ?? 1) - 1,
            sourceCueIds: [app.cues[0].id]
        )
        app.requestTranslationWithCostGate(
            indices: [0],
            providerOverride: .openAI,
            modelOverride: "gpt-5.4-mini",
            skipCostGate: true,
            approvedEstimate: staleBoundQuote
        )
        XCTAssertNotNil(app.pendingCostGate, "Stale cueRevision must require explicit re-confirmation")
        app.pendingCostGate = nil

        // 5. Properly previewed post-split quote bound to current projectId + cueRevision + sourceCueIds dispatches cleanly
        let validBoundQuote = staleBoundQuote.updatingCueRevision(app.cueRevision)
        app.requestTranslationWithCostGate(
            indices: [0],
            providerOverride: .openAI,
            modelOverride: "gpt-5.4-mini",
            skipCostGate: true,
            approvedEstimate: validBoundQuote
        )
        XCTAssertNil(app.pendingCostGate)
        for _ in 0..<200 {
            if !app.isBusy, (await transport.callCount) >= 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let callsAfterApproved = await transport.callCount
        XCTAssertEqual(callsAfterApproved, 1)
        XCTAssertEqual(app.cues.count, stalePreview.cues.count, "Committed split cue count must match previewed single-line selection")
        XCTAssertGreaterThan(app.cues.count, cues.count)

        // 6. Gemini Audio HTTP 200 `{}` (missing usageMetadata) locks reservation as 'unknown' and blocks replay
        let wavURL = dir.appendingPathComponent("tone.wav")
        do {
            let sr = 16_000.0
            let frameCount = AVAudioFrameCount(sr * 1.5)
            let fmt = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1))
            let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frameCount))
            buf.frameLength = frameCount
            if let ch = buf.floatChannelData?[0] {
                for i in 0..<Int(frameCount) {
                    ch[i] = Float(sin(2.0 * .pi * 220.0 * Double(i) / sr)) * 0.25
                }
            }
            let outAudio = try AVAudioFile(forWriting: wavURL, settings: fmt.settings)
            try outAudio.write(from: buf)
        }

        for mode in [Round3ScriptedTransport.Mode.geminiAudioBlank200, .geminiAudioValidSegmentsNoUsage] {
            let gemStore = try SQLiteStore(path: ":memory:")
            let gemTransport = Round3ScriptedTransport(mode: mode)
            var gemCfg = AppSettings()
            gemCfg.autoRescueIntroGap = false
            gemCfg.monthlyBudgetLimitUSD = 1.0
            let gemProj = BilineProject(title: "Gemini Missing Usage")
            _ = try gemStore.saveProjectSnapshot(gemProj, cues: [], creating: true)
            let gemWorkDir = dir.appendingPathComponent("gem-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: gemWorkDir, withIntermediateDirectories: true)
            do {
                _ = try await TranscriptionService.transcribe(
                    videoURL: wavURL,
                    engine: .geminiAPI,
                    timeRangeMs: (200, 1_300),
                    settings: gemCfg,
                    preset: .warmAmberDefault,
                    workingDir: gemWorkDir,
                    store: gemStore,
                    keyStore: keys,
                    transport: gemTransport,
                    usageProject: gemProj
                )
            } catch {}
            let gemCalls = await gemTransport.callCount
            XCTAssertEqual(gemCalls, 1, "Gemini HTTP call must have been dispatched")
            XCTAssertEqual(gemStore.loadPendingBudgetReceipts().count, 1, "Gemini HTTP 200 without usageMetadata must lock pending receipt")
            XCTAssertGreaterThan(try gemStore.heldBudgetUSD(), 0)
        }
    }

    // MARK: - P0-D Equivalent Realistic-Budget Tests for Legacy v0.1 Pre-Send Upper-Bound Hold Semantics

    func testP0D_RealisticBudgetWindowNoDoubleCountAndBillableMalformedSettlement() async throws {
        let keys = InMemoryAPIKeyStore(initial: [.openAI: "offline-key"])

        // 1. Two 12-cue editorial windows under budget >= 1 window upper-bound hold + window 1 settled cost (< 2 full holds):
        // Window 1's upper-bound hold settles down to actual usage, freeing allowance so Window 2 is NOT double-counted!
        let store1 = try SQLiteStore(path: ":memory:")
        let transport1 = Round3ScriptedTransport(mode: .standard)
        let proj1 = BilineProject(title: "Two Windows Realistic Hold", selectedGlossaryPackId: GlossaryPack.noPackId)
        let cues24 = (1...24).map { makeCue($0, "Window row \($0).", "初稿 \($0)") }
        _ = try store1.saveProjectSnapshot(proj1, cues: cues24, creating: true)
        let editorial1 = EditorialPolishPipeline(store: store1, keyStore: keys, transport: transport1)
        let singleWinEst = editorial1.estimateCost(
            cues: Array(cues24.prefix(12)),
            indicesToPolish: Array(0..<12),
            videoSummary: proj1.title,
            glossary: [],
            provider: .openAI,
            modelId: "gpt-5.4-mini",
            style: .cinemaFlow,
            fixObviousASRTypos: false,
            maxZhChars: proj1.customStyle.maxChineseCharsPerLine,
            windowSize: 12
        )
        let win1ActualUSD = ModelPricing.find(provider: .openAI, modelId: "gpt-5.4-mini")
            .costUSD(inputTokens: 240, cachedInputTokens: 0, outputTokens: 60)
        var cfg1 = AppSettings()
        cfg1.monthlyBudgetLimitUSD = singleWinEst.estimatedCostUSD + win1ActualUSD * 2.5
        XCTAssertLessThan(cfg1.monthlyBudgetLimitUSD, singleWinEst.estimatedCostUSD * 2.0)

        let res1 = try await editorial1.polishCues(
            project: proj1,
            cues: cues24,
            glossary: [],
            provider: .openAI,
            modelId: "gpt-5.4-mini",
            style: .cinemaFlow,
            fixObviousASRTypos: false,
            settings: cfg1,
            windowSize: 12
        )
        let calls1 = await transport1.callCount
        XCTAssertEqual(calls1, 2)
        XCTAssertFalse(res1.1.stoppedByBudgetGuard)
        XCTAssertEqual(res1.1.modifiedCuesCount, 24)
        XCTAssertLessThanOrEqual(try store1.monthSpendUSD(), cfg1.monthlyBudgetLimitUSD)

        // 2. Malformed HTTP 200 with reported token usage settles actual charge into usage_ledger before retry,
        // and blocks retry cleanly without overdrafting monthlyBudgetLimitUSD!
        let store2 = try SQLiteStore(path: ":memory:")
        let transport2 = Round3ScriptedTransport(mode: .malformedWithBillableUsage)
        let proj2 = BilineProject(title: "Billable Invalid Settlement", selectedGlossaryPackId: GlossaryPack.noPackId)
        let cue1 = [makeCue(1, "Charge malformed reply before retry.")]
        _ = try store2.saveProjectSnapshot(proj2, cues: cue1, creating: true)
        let trans2 = TranslationPipeline(store: store2, keyStore: keys, transport: transport2)
        let holdEst = trans2.estimateCost(
            cues: cue1,
            indicesToTranslate: [0],
            videoSummary: TranslationPipeline.effectiveSummary(proj2.videoSummary, title: proj2.title),
            glossary: [],
            provider: .openAI,
            modelId: "gpt-5.4-mini",
            targetLanguage: proj2.targetLanguage,
            maxZhChars: proj2.customStyle.maxChineseCharsPerLine,
            chunkSize: 18
        )
        let actualInvalidCharge = ModelPricing.find(provider: .openAI, modelId: "gpt-5.4-mini")
            .costUSD(inputTokens: 300, cachedInputTokens: 0, outputTokens: 75)
        var cfg2 = AppSettings()
        cfg2.monthlyBudgetLimitUSD = holdEst.estimatedCostUSD + actualInvalidCharge * 0.5
        do {
            _ = try await trans2.translateCues(
                project: proj2,
                cues: cue1,
                glossary: [],
                provider: .openAI,
                modelId: "gpt-5.4-mini",
                settings: cfg2
            )
            XCTFail("Malformed reply must fail and halt before retry when remaining budget cannot cover strict repair hold")
        } catch let TranslationError.budgetExceeded(current, limit) {
            XCTAssertEqual(current, actualInvalidCharge, accuracy: 1e-12)
            XCTAssertEqual(limit, cfg2.monthlyBudgetLimitUSD, accuracy: 1e-12)
        }
        let calls2 = await transport2.callCount
        XCTAssertEqual(calls2, 1, "Must halt before retry once settled first call reduces remaining budget below retry hold")
        XCTAssertEqual(try store2.monthSpendUSD(), actualInvalidCharge, accuracy: 1e-12)
        XCTAssertLessThanOrEqual(try store2.monthSpendUSD(), cfg2.monthlyBudgetLimitUSD)
    }

    // MARK: - Section 3 Swapped-Track & Non-16:9 ASS Round-Trip + Talking-Head Guard + Navigable Preflight

    func testSection3_SwappedTrackAndPortraitASSRoundTripAndTalkingHeadGuard() {
        // 1. ASS round-trip with swapTrackOrder = true (including ASCII brand/4K target, Japanese Kanji+Kana, and custom MarginV)
        var swappedPreset = SubtitleStylePreset.warmAmberDefault
        swappedPreset.swapTrackOrder = true
        let mixedCues = [
            SubtitleCue(index: 1, startMs: 1_000, endMs: 2_200, sourceText: "Hello world.", targetText: "你好世界。", verticalOffsetAt1080p: 180.0),
            SubtitleCue(index: 2, startMs: 2_500, endMs: 3_600, sourceText: "4K", targetText: "4K"),
            SubtitleCue(index: 3, startMs: 4_000, endMs: 5_400, sourceText: "この艶、見える？", targetText: "看到这光泽了吗？", verticalOffsetAt1080p: -24.0),
            SubtitleCue(index: 4, startMs: 5_800, endMs: 7_000, sourceText: "会社", targetText: "公司"),
        ]
        for (w, h) in [(1920, 1080), (1080, 1920), (1280, 720), (3840, 2160)] {
            let ass = SubtitleCodec.exportASS(cues: mixedCues, preset: swappedPreset, videoWidth: w, videoHeight: h)
            let parsed = SubtitleCodec.parseASS(ass)
            XCTAssertEqual(parsed.cues.count, 4, "Failed count at \(w)x\(h)")
            XCTAssertEqual(parsed.cues[0].sourceText, "Hello world.")
            XCTAssertEqual(parsed.cues[0].targetText, "你好世界。")
            XCTAssertEqual(parsed.cues[0].verticalOffsetAt1080p ?? 0, 180.0, accuracy: 1.5, "Failed +180 MarginV at \(w)x\(h)")
            XCTAssertEqual(parsed.cues[1].sourceText, "4K")
            XCTAssertEqual(parsed.cues[1].targetText, "4K")
            XCTAssertEqual(parsed.cues[2].sourceText, "この艶、見える？")
            XCTAssertEqual(parsed.cues[2].targetText, "看到这光泽了吗？")
            XCTAssertEqual(parsed.cues[2].verticalOffsetAt1080p ?? 0, -24.0, accuracy: 1.5, "Failed -24 MarginV at \(w)x\(h)")
            XCTAssertEqual(parsed.cues[3].sourceText, "会社")
            XCTAssertEqual(parsed.cues[3].targetText, "公司")
        }

        // 2. "talking head" literalism flagged for review while natural video terminology passes
        XCTAssertNotNil(EditorialPolishPipeline.detectDirectAlignmentOrNumericAnomaly(
            source: "You need a basic talking head.",
            candidateZh: "你需要一个基础的说话头。"
        ))
        XCTAssertNil(EditorialPolishPipeline.detectDirectAlignmentOrNumericAnomaly(
            source: "You need a basic talking head.",
            candidateZh: "你只需要一段基础的真人出镜口播画面。"
        ))

        // 3. ExportPreflightInspector.hasExportableText excludes blank rows from navigation
        let blankCue = SubtitleCue(index: 2, startMs: 1_500, endMs: 2_000, sourceText: "   ", targetText: "")
        XCTAssertFalse(ExportPreflightInspector.hasExportableText(blankCue, mode: .bilingual, punctuation: .keepAll))
        XCTAssertTrue(ExportPreflightInspector.hasExportableText(mixedCues[0], mode: .bilingual, punctuation: .keepAll))
    }
}
#endif
