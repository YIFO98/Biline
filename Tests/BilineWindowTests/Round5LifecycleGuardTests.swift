#if BILINE_OFFLINE_TESTS
import Foundation
import XCTest
@testable import BilineCore
@testable import Biline

/// Round-5 deterministic controllable-waitpoint cross-tests covering the three final delivery checkpoints
/// (① burn dequeue, ② pre-publish, ③ pre-source-move + post-move CAS recovery & cleanup-only retry),
/// production `preset:`-aware tail sync (`#25`), and unified storage/quote/billing invariants.
final class Round5LifecycleGuardTests: XCTestCase {

    private final class OfflineDenyTransport: HTTPTransport {
        func send(_ request: URLRequest) async throws -> HTTPResponseData {
            throw NSError(domain: "Biline.R5OfflineTest", code: 99, userInfo: [
                NSLocalizedDescriptionKey: "Offline test must not invoke cloud network"
            ])
        }
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BilineR5-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func generateSyntheticMP4(at url: URL, color: String = "0x182848", durationSec: Double = 1.5) async throws {
        guard let ffmpeg = ShellRunner.locateBinary("ffmpeg") else {
            throw XCTSkip("ffmpeg unavailable")
        }
        let res = try await ShellRunner.run(executable: ffmpeg, arguments: [
            "-nostdin", "-y",
            "-f", "lavfi", "-i", "color=c=\(color):s=320x180:r=24:d=\(durationSec)",
            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=\(durationSec)",
            "-shortest",
            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-b:a", "64k",
            url.path
        ])
        XCTAssertEqual(res.exitCode, 0, "ffmpeg failed: \(res.stderr)")
    }

    private func makeReadyProject(
        title: String,
        videoURL: URL,
        targetText: String = "初始译文",
        sourceText: String = "Initial line."
    ) -> (BilineProject, [SubtitleCue]) {
        var project = BilineProject(
            title: title,
            videoPath: videoURL.path,
            width: 320,
            height: 180,
            durationSeconds: 1.5,
            selectedGlossaryPackId: GlossaryPack.noPackId,
            workflowMode: .bilingual
        )
        project.plan[.transcribe] = .completed(summary: "ready")
        project.plan[.translate] = .completed(summary: "ready")
        let cue = SubtitleCue(
            index: 1,
            startMs: 100,
            endMs: 1_200,
            sourceText: sourceText,
            targetText: targetText
        )
        return (project, [cue])
    }

    private func makeBatchRecipe(
        outputDir: URL,
        sourceAction: BatchSourceVideoAction
    ) -> BatchWorkflowRecipe {
        BatchWorkflowRecipe(
            flowMode: .bilingualFull,
            enableEditorialPolish: false,
            deliveryMode: .subtitlesAndVideo,
            outputDestination: .unifiedFolder,
            unifiedOutputDirPath: outputDir.path,
            burnPreset: .universalMP4,
            autoSkipTranslationForChinese: false,
            sourceVideoAction: sourceAction,
            autoCleanTempCache: false,
            includeASSFile: true
        )
    }

    @MainActor
    private func runBatchToCompletion(
        batch: BatchPipelineStore,
        store: SQLiteStore,
        workBase: URL,
        trashDir: URL,
        hook: (@Sendable (UUID, BatchDeliveryCheckpoint) async -> Void)? = nil
    ) async {
        var settings = AppSettings()
        settings.defaultProvider = .openAI
        settings.defaultOpenAIModel = "gpt-5.4-mini"
        settings.monthlyBudgetLimitUSD = 10
        batch.startBatch(
            settings: settings,
            stylePresets: SubtitleStylePreset.builtInPresets,
            glossary: [],
            store: store,
            keyStore: InMemoryAPIKeyStore(),
            transport: OfflineDenyTransport(),
            workRootResolver: { p in
                let d = workBase.appendingPathComponent(p.id.uuidString, isDirectory: true)
                try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
                return d
            },
            bilineTrashDir: trashDir,
            lifecycleCheckpointHook: hook,
            onProjectsUpdated: {}
        )
        for _ in 0..<2_400 where batch.isRunning {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: 1. Deterministic Controllable-Waitpoint Tests Across All Three Final Checkpoints

    @MainActor
    func testCheckpoint1And2BurnDequeueAndPrePublishBlockEditLockTrashSourceSwapAndCancel() async throws {
        for sourceAction in [BatchSourceVideoAction.keepOriginal, .trashOriginalAndKeepName] {
            let dir = try makeTempDir("cp12-\(sourceAction.rawValue)")
            defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
            let dbPath = dir.appendingPathComponent("r5.sqlite").path
            let db = try SQLiteStore(path: dbPath)
            let peerDB = try SQLiteStore(path: dbPath)

            let srcControl = dir.appendingPathComponent("control.mp4")
            let srcDequeueEdit = dir.appendingPathComponent("dequeue_edit.mp4")
            let srcDequeueTrash = dir.appendingPathComponent("dequeue_trash.mp4")
            let srcPrePublishEdit = dir.appendingPathComponent("prepub_edit.mp4")
            let srcPrePublishSwap = dir.appendingPathComponent("prepub_swap.mp4")
            let altVideo = dir.appendingPathComponent("alt_video.mp4")

            try await Self.generateSyntheticMP4(at: srcControl, color: "0x182848")
            try FileManager.default.copyItem(at: srcControl, to: srcDequeueEdit)
            try FileManager.default.copyItem(at: srcControl, to: srcDequeueTrash)
            try FileManager.default.copyItem(at: srcControl, to: srcPrePublishEdit)
            try FileManager.default.copyItem(at: srcControl, to: srcPrePublishSwap)
            try await Self.generateSyntheticMP4(at: altVideo, color: "0x802020")
            let altBytes = try Data(contentsOf: altVideo)

            let (pControl, cControl) = makeReadyProject(title: "Control", videoURL: srcControl)
            let (pDequeueEdit, cDequeueEdit) = makeReadyProject(title: "DequeueEdit", videoURL: srcDequeueEdit)
            let (pDequeueTrash, cDequeueTrash) = makeReadyProject(title: "DequeueTrash", videoURL: srcDequeueTrash)
            let (pPrePubEdit, cPrePubEdit) = makeReadyProject(title: "PrePubEdit", videoURL: srcPrePublishEdit)
            let (pPrePubSwap, cPrePubSwap) = makeReadyProject(title: "PrePubSwap", videoURL: srcPrePublishSwap)

            for (p, c) in [(pControl, cControl), (pDequeueEdit, cDequeueEdit), (pDequeueTrash, cDequeueTrash), (pPrePubEdit, cPrePubEdit), (pPrePubSwap, cPrePubSwap)] {
                try db.saveProjectSnapshot(p, cues: c, creating: true)
            }

            let outDir = dir.appendingPathComponent("out", isDirectory: true)
            let workDir = dir.appendingPathComponent("work", isDirectory: true)
            let trashDir = dir.appendingPathComponent("trash", isDirectory: true)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

            let batch = BatchPipelineStore()
            batch.recipe = makeBatchRecipe(outputDir: outDir, sourceAction: sourceAction)
            XCTAssertEqual(batch.enqueue(projects: [pControl, pDequeueEdit, pDequeueTrash, pPrePubEdit, pPrePubSwap], store: db), 5)

            let pidDequeueEdit = pDequeueEdit.id
            let pidDequeueTrash = pDequeueTrash.id
            let pidPrePubEdit = pPrePubEdit.id
            let pidPrePubSwap = pPrePubSwap.id

            await runBatchToCompletion(batch: batch, store: db, workBase: workDir, trashDir: trashDir) { pid, cp in
                if pid == pidDequeueEdit && cp == .afterBurnDequeue {
                    if let snap = try? peerDB.projectSnapshot(id: pid) {
                        var edited = snap.cues
                        edited[0].targetText = "出队前人工锁定稿"
                        edited[0].isLocked = true
                        edited[0].reviewStateOverride = .humanConfirmed
                        _ = try? peerDB.saveCues(edited, for: pid, expectedRevision: snap.revision)
                    }
                } else if pid == pidDequeueTrash && cp == .afterBurnDequeue {
                    if let snap = try? peerDB.projectSnapshot(id: pid) {
                        _ = try? peerDB.trashProjectsAtomically(
                            ids: [pid],
                            expectedCueRevisions: [pid: snap.revision],
                            kind: .project
                        )
                    }
                } else if pid == pidPrePubEdit && cp == .duringBurnBeforePrePublish {
                    if let snap = try? peerDB.projectSnapshot(id: pid) {
                        var edited = snap.cues
                        edited[0].targetText = "烧录中人工定稿"
                        edited[0].isLocked = true
                        edited[0].reviewStateOverride = .humanConfirmed
                        _ = try? peerDB.saveCues(edited, for: pid, expectedRevision: snap.revision)
                    }
                } else if pid == pidPrePubSwap && cp == .duringBurnBeforePrePublish {
                    try? altBytes.write(to: srcPrePublishSwap, options: .atomic)
                }
            }

            let byPid = Dictionary(uniqueKeysWithValues: batch.items.map { ($0.projectId, $0) })
            XCTAssertEqual(byPid[pControl.id]?.phase, .completed)
            XCTAssertEqual(byPid[pControl.id]?.outputPaths.count, 3)

            for blockedId in [pidDequeueEdit, pidDequeueTrash, pidPrePubEdit, pidPrePubSwap] {
                let item = try XCTUnwrap(byPid[blockedId])
                XCTAssertNotEqual(item.phase, .completed, "Stale item must not complete")
                XCTAssertTrue(item.outputPaths.isEmpty, "Stale item must publish 0 files")
            }

            let outFiles = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
            XCTAssertEqual(outFiles.filter { $0.contains("dequeue_edit") || $0.contains("dequeue_trash") || $0.contains("prepub_") }.count, 0)
            XCTAssertTrue(FileManager.default.fileExists(atPath: srcDequeueEdit.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: srcDequeueTrash.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: srcPrePublishEdit.path))
            XCTAssertEqual(try Data(contentsOf: srcPrePublishSwap), altBytes)

            // Reopen database cleanly to audit persisted state
            let reopened = try SQLiteStore(path: dbPath)
            let savedDequeueEdit = try XCTUnwrap(reopened.loadCues(for: pidDequeueEdit).first)
            XCTAssertEqual(savedDequeueEdit.targetText, "出队前人工锁定稿")
            XCTAssertTrue(savedDequeueEdit.isLocked)

            XCTAssertNil(reopened.cueRevision(for: pidDequeueTrash))
            XCTAssertTrue(reopened.loadTrashItems().contains { item in
                item.projects.contains { $0.id == pidDequeueTrash }
            })

            let savedPrePubEdit = try XCTUnwrap(reopened.loadCues(for: pidPrePubEdit).first)
            XCTAssertEqual(savedPrePubEdit.targetText, "烧录中人工定稿")
            XCTAssertTrue(savedPrePubEdit.isLocked)

            let savedControl = try XCTUnwrap(reopened.loadProjects().first { $0.id == pControl.id })
            if sourceAction == .keepOriginal {
                XCTAssertTrue(FileManager.default.fileExists(atPath: srcControl.path))
                XCTAssertEqual(savedControl.videoPath, srcControl.path)
            } else {
                XCTAssertTrue(FileManager.default.fileExists(atPath: savedControl.videoPath ?? ""))
                let trashed = (try? FileManager.default.contentsOfDirectory(atPath: trashDir.path)) ?? []
                XCTAssertEqual(trashed.count, 1)
            }
        }
    }

    @MainActor
    func testCheckpoint3PreTrashSourceSwapDeliverySwapCleanupOnlyRetryAndPostMoveCASRecovery() async throws {
        let dir = try makeTempDir("cp3-suite")
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let dbPath = dir.appendingPathComponent("cp3.sqlite").path
        let db = try SQLiteStore(path: dbPath)
        let peerDB = try SQLiteStore(path: dbPath)

        let baseVideo = dir.appendingPathComponent("base.mp4")
        let altVideo = dir.appendingPathComponent("alt.mp4")
        try await Self.generateSyntheticMP4(at: baseVideo, color: "0x182848")
        try await Self.generateSyntheticMP4(at: altVideo, color: "0x208040")
        let altBytes = try Data(contentsOf: altVideo)

        // Sub-case A: Post-publish source swap -> Checkpoint ③ halts cleanup, preserves 3 deliveries + swapped source
        let srcSwap = dir.appendingPathComponent("cp3_src_swap.mp4")
        try FileManager.default.copyItem(at: baseVideo, to: srcSwap)
        let (pSrcSwap, cSrcSwap) = makeReadyProject(title: "CP3SrcSwap", videoURL: srcSwap)
        try db.saveProjectSnapshot(pSrcSwap, cues: cSrcSwap, creating: true)

        // Sub-case B: Post-publish delivery tamper -> Checkpoint ③ halts cleanup, preserves original source
        let srcDelivSwap = dir.appendingPathComponent("cp3_deliv_swap.mp4")
        try FileManager.default.copyItem(at: baseVideo, to: srcDelivSwap)
        let origDelivBytes = try Data(contentsOf: srcDelivSwap)
        let (pDelivSwap, cDelivSwap) = makeReadyProject(title: "CP3DelivSwap", videoURL: srcDelivSwap)
        try db.saveProjectSnapshot(pDelivSwap, cues: cDelivSwap, creating: true)

        // Sub-case C: Post-move CAS conflict -> NOT marked fake completed, peer manuscript preserved, videoPath safely repaired
        let srcPostMoveCAS = dir.appendingPathComponent("cp3_post_cas.mp4")
        try FileManager.default.copyItem(at: baseVideo, to: srcPostMoveCAS)
        let (pPostCAS, cPostCAS) = makeReadyProject(title: "CP3PostCAS", videoURL: srcPostMoveCAS)
        try db.saveProjectSnapshot(pPostCAS, cues: cPostCAS, creating: true)

        let outDir = dir.appendingPathComponent("out", isDirectory: true)
        let workDir = dir.appendingPathComponent("work", isDirectory: true)
        let trashDir = dir.appendingPathComponent("trash", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let batch = BatchPipelineStore()
        batch.recipe = makeBatchRecipe(outputDir: outDir, sourceAction: .trashOriginalAndKeepName)
        XCTAssertEqual(batch.enqueue(projects: [pSrcSwap, pDelivSwap, pPostCAS], store: db), 3)

        let pidSrcSwap = pSrcSwap.id
        let pidDelivSwap = pDelivSwap.id
        let pidPostCAS = pPostCAS.id

        final class HookAuditBox: @unchecked Sendable { var tamperedDelivery = false }
        let hookAudit = HookAuditBox()

        await runBatchToCompletion(batch: batch, store: db, workBase: workDir, trashDir: trashDir) { pid, cp in
            if pid == pidSrcSwap && cp == .afterPublishBeforeSourceCleanup {
                try? altBytes.write(to: srcSwap, options: .atomic)
            } else if pid == pidDelivSwap && cp == .afterPublishBeforeSourceCleanup {
                if let burned = (try? FileManager.default.contentsOfDirectory(at: outDir, includingPropertiesForKeys: nil))?
                    .first(where: {
                        ($0.lastPathComponent.localizedCaseInsensitiveContains("CP3DelivSwap")
                         || $0.lastPathComponent.localizedCaseInsensitiveContains("cp3_deliv_swap"))
                        && $0.pathExtension.lowercased() == "mp4"
                    }) {
                    try? altBytes.write(to: burned, options: .atomic)
                    hookAudit.tamperedDelivery = true
                }
            } else if pid == pidPostCAS && cp == .afterSourceCleanupBeforeDBWrite {
                if let snap = try? peerDB.projectSnapshot(id: pid) {
                    var edited = snap.cues
                    edited[0].targetText = "清理后并发手稿"
                    edited[0].isLocked = true
                    _ = try? peerDB.saveCues(edited, for: pid, expectedRevision: snap.revision)
                }
            }
        }
        XCTAssertTrue(hookAudit.tamperedDelivery, "Hook must locate and tamper with the published MP4")

        let items = Dictionary(uniqueKeysWithValues: batch.items.map { ($0.projectId, $0) })
        // Sub-case A: source replaced before trash -> failed (cleanup aborted), 3 deliveries recorded, replaced source preserved
        XCTAssertNotEqual(items[pidSrcSwap]?.phase, .completed)
        XCTAssertEqual(items[pidSrcSwap]?.outputPaths.count, 3)
        XCTAssertEqual(try Data(contentsOf: srcSwap), altBytes)

        // Sub-case B: delivery modified before trash -> failed (cleanup aborted), 3 deliveries recorded, original source untouched
        XCTAssertNotEqual(items[pidDelivSwap]?.phase, .completed)
        XCTAssertEqual(items[pidDelivSwap]?.outputPaths.count, 3)
        XCTAssertEqual(try Data(contentsOf: srcDelivSwap), origDelivBytes)

        // Sub-case C: post-move CAS conflict -> failed (no fake completed), peer locked edit preserved, videoPath points to live delivered MP4
        XCTAssertNotEqual(items[pidPostCAS]?.phase, .completed)
        let reopened = try SQLiteStore(path: dbPath)
        let savedCAS = try XCTUnwrap(reopened.loadCues(for: pidPostCAS).first)
        XCTAssertEqual(savedCAS.targetText, "清理后并发手稿")
        XCTAssertTrue(savedCAS.isLocked)
        let repairedProj = try XCTUnwrap(reopened.loadProjects().first { $0.id == pidPostCAS })
        XCTAssertTrue(FileManager.default.fileExists(atPath: repairedProj.videoPath ?? ""))

        // Sub-case D: Cleanup-only retry recovers without re-burning or duplicating 3 files into 6
        let retryDir = try makeTempDir("cp3-retry-only")
        defer { try? FileManager.default.trashItem(at: retryDir, resultingItemURL: nil) }
        let retrySrc = retryDir.appendingPathComponent("retry_only.mp4")
        try FileManager.default.copyItem(at: baseVideo, to: retrySrc)
        let (pRetry, cRetry) = makeReadyProject(title: "RetryOnly", videoURL: retrySrc)
        try db.saveProjectSnapshot(pRetry, cues: cRetry, creating: true)
        let retryOut = retryDir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: retryOut, withIntermediateDirectories: true)
        let blockedTrash = retryDir.appendingPathComponent("blocked_trash")
        try Data("not-a-directory".utf8).write(to: blockedTrash)

        let retryBatch = BatchPipelineStore()
        retryBatch.recipe = makeBatchRecipe(outputDir: retryOut, sourceAction: .trashOriginalAndKeepName)
        XCTAssertEqual(retryBatch.enqueue(projects: [pRetry], store: db), 1)
        await runBatchToCompletion(batch: retryBatch, store: db, workBase: workDir, trashDir: blockedTrash)

        let failedRetryItem = try XCTUnwrap(retryBatch.items.first)
        XCTAssertNotEqual(failedRetryItem.phase, .completed)
        XCTAssertEqual(failedRetryItem.outputPaths.count, 3)

        // Unblock trash folder and retry: MUST NOT trigger burn checkpoint again, MUST stay 3 files total
        try FileManager.default.trashItem(at: blockedTrash, resultingItemURL: nil)
        final class CounterBox: @unchecked Sendable { var burnDequeueCalls = 0 }
        let counter = CounterBox()
        await runBatchToCompletion(batch: retryBatch, store: db, workBase: workDir, trashDir: blockedTrash) { _, cp in
            if cp == .afterBurnDequeue { counter.burnDequeueCalls += 1 }
        }
        XCTAssertEqual(counter.burnDequeueCalls, 0, "Cleanup-only retry must NEVER re-enter burn queue")
        XCTAssertEqual(retryBatch.items.first?.phase, .completed)
        XCTAssertEqual(retryBatch.items.first?.outputPaths.count, 3)
        let finalFiles = try FileManager.default.contentsOfDirectory(atPath: retryOut.path)
        XCTAssertEqual(finalFiles.count, 3, "Retry must NOT duplicate 3 files into 6: \(finalFiles)")
    }

    @MainActor
    func testCancellationAtPrePublishLeavesZeroDeliverablesAndSourceIntact() async throws {
        let dir = try makeTempDir("cancel-prepub")
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let db = try SQLiteStore(path: dir.appendingPathComponent("cancel.sqlite").path)
        let src = dir.appendingPathComponent("cancel_src.mp4")
        try await Self.generateSyntheticMP4(at: src, color: "0x303060")
        let srcBytes = try Data(contentsOf: src)
        let (proj, cues) = makeReadyProject(title: "CancelMe", videoURL: src)
        try db.saveProjectSnapshot(proj, cues: cues, creating: true)

        let outDir = dir.appendingPathComponent("out", isDirectory: true)
        let workDir = dir.appendingPathComponent("work", isDirectory: true)
        let trashDir = dir.appendingPathComponent("trash", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let batch = BatchPipelineStore()
        batch.recipe = makeBatchRecipe(outputDir: outDir, sourceAction: .trashOriginalAndKeepName)
        XCTAssertEqual(batch.enqueue(projects: [proj], store: db), 1)

        await runBatchToCompletion(batch: batch, store: db, workBase: workDir, trashDir: trashDir) { _, cp in
            if cp == .duringBurnBeforePrePublish {
                await MainActor.run { batch.cancelBatch() }
            }
        }
        XCTAssertNotEqual(batch.items.first?.phase, .completed)
        XCTAssertEqual((try FileManager.default.contentsOfDirectory(atPath: outDir.path)).count, 0)
        XCTAssertEqual(try Data(contentsOf: src), srcBytes)
    }

    // MARK: 2. Production `preset:`-Aware Tail Sync (`R5 #25`)

    @MainActor
    func testProductionTailSyncWithPresetExcludesHiddenDisabledTrackRow() throws {
        var style = SubtitleStylePreset.warmAmberDefault
        style.originalBottom.enabled = false
        style.punctuationStyle = .stripAll

        let rows = [
            SubtitleCue(index: 1, startMs: 0, endMs: 700, sourceText: "A", targetText: "甲"),
            SubtitleCue(index: 2, startMs: 800, endMs: 1_500, sourceText: "B", targetText: "乙"),
            SubtitleCue(index: 3, startMs: 1_600, endMs: 2_300, sourceText: "C", targetText: "丙"),
            SubtitleCue(index: 4, startMs: 7_000, endMs: 7_700, sourceText: "D", targetText: "丁"),
            SubtitleCue(index: 5, startMs: 8_000, endMs: 8_700, sourceText: "E", targetText: "再见", verticalOffsetAt1080p: -30),
            SubtitleCue(index: 6, startMs: 9_000, endMs: 9_700, sourceText: "Hidden source", targetText: "！？", verticalOffsetAt1080p: 210),
            SubtitleCue(index: 7, startMs: 9_800, endMs: 10_500, sourceText: "!!!", targetText: "！？")
        ]
        let project = BilineProject(title: "HiddenTailProd", durationSeconds: 11, customStyle: style)
        let db = try SQLiteStore(path: ":memory:")
        try db.saveProjectSnapshot(project, cues: rows, creating: true)
        let state = AppState(initialProjectId: project.id, store: db, keyStore: InMemoryAPIKeyStore())

        let report = ExportPreflightInspector.evaluate(
            project: project,
            cues: state.cues,
            mode: .bilingual,
            media: nil,
            widthOverflowCount: 0,
            trashOriginalAfterBurn: false
        )
        XCTAssertEqual(report.renderedVisibleCueCount, 5)
        XCTAssertFalse(report.samples.contains { $0.cue.id == rows[5].id })

        let sample = try XCTUnwrap(report.samples.first { $0.cue.id == rows[4].id })
        let siblings = ExportPreflightInspector.unsyncedTailSiblings(
            for: sample.cue,
            in: state.cues,
            mode: .bilingual,
            punctuation: style.punctuationStyle,
            targetOffset1080: -30,
            preset: project.customStyle
        )
        XCTAssertEqual(siblings.map(\.index), [4], "Production preset-aware tail sync must ONLY include visible #4 and exclude hidden #6")
        for var other in siblings {
            other.verticalOffsetAt1080p = -30
            state.updateCue(other)
        }
        let persisted = try db.projectSnapshot(id: project.id).cues
        XCTAssertEqual(persisted.first(where: { $0.id == rows[3].id })?.verticalOffsetAt1080p, -30)
        XCTAssertEqual(persisted.first(where: { $0.id == rows[5].id })?.verticalOffsetAt1080p, 210)
    }

    // MARK: 3. Unified Storage, Quote, Chinese Typo, and Billing Contradiction Invariants

    func testRound5StorageQuoteTypoAndBillingInvariants() throws {
        let dir = try makeTempDir("invariants")
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let dbPath = dir.appendingPathComponent("inv.sqlite").path
        let dbA = try SQLiteStore(path: dbPath)
        let dbB = try SQLiteStore(path: dbPath)

        // (a) Atomic confirmed-trash empty rejects unseen item added by peer connection (`#03`)
        let p1 = BilineProject(title: "OldTrash")
        let p2 = BilineProject(title: "NewPeerTrash")
        let rev1 = try dbA.saveProjectSnapshot(p1, cues: [], creating: true)
        let rev2 = try dbB.saveProjectSnapshot(p2, cues: [], creating: true)
        let trash1 = try XCTUnwrap(try dbA.trashProjectsAtomically(ids: [p1.id], expectedCueRevisions: [p1.id: rev1], kind: .project)).trashItem
        let trash2 = try XCTUnwrap(try dbB.trashProjectsAtomically(ids: [p2.id], expectedCueRevisions: [p2.id: rev2], kind: .project)).trashItem
        XCTAssertThrowsError(try dbA.emptyConfirmedTrashItemsAtomically(expectedIds: [trash1.id])) { err in
            XCTAssertEqual(err as? SQLiteStore.ProjectWriteError, .conflict)
        }
        XCTAssertEqual(dbB.loadTrashItems().count, 2, "Aborted empty must delete ZERO trash records")
        let deleted = try dbA.emptyConfirmedTrashItemsAtomically(expectedIds: [trash1.id, trash2.id])
        XCTAssertEqual(deleted.count, 2)
        XCTAssertEqual(dbB.loadTrashItems().count, 0)

        // (b) Lowered shared monthly budget stops next reservation inside atomic transaction (`#08`)
        var lowSettings = AppSettings()
        lowSettings.monthlyBudgetLimitUSD = 0.01
        try dbB.saveSettings(lowSettings)
        XCTAssertThrowsError(try dbA.reserveBudget(
            limitUSD: 50.0, // stale caller limit
            amountUSD: 0.05,
            projectId: nil,
            provider: "openAI",
            modelId: "gpt-5.4-mini",
            scopeKey: "r5-lowered-cap"
        ))

        // (c) Paid/cached swap rejected even when total cost drops (`#09`)
        let idA = UUID(), idB = UUID(), idC = UUID()
        let approved = CostEstimate(
            provider: .openAI, modelId: "gpt-5.4-mini",
            totalCues: 3, cachedCues: 1, cuesToTranslate: 2,
            totalChunks: 1, cachedChunks: 0,
            estimatedInputTokens: 200, estimatedOutputTokens: 100,
            estimatedCostUSD: 0.05, savedByCacheUSD: 0.02,
            targetCueIds: [idA, idB, idC],
            quotedPaidCueIds: [idA, idB],
            quotedCachedCueIds: [idC]
        )
        let swappedCheaper = CostEstimate(
            provider: .openAI, modelId: "gpt-5.4-mini",
            totalCues: 3, cachedCues: 2, cuesToTranslate: 1,
            totalChunks: 1, cachedChunks: 0,
            estimatedInputTokens: 100, estimatedOutputTokens: 50,
            estimatedCostUSD: 0.02, savedByCacheUSD: 0.04,
            targetCueIds: [idA, idB, idC],
            quotedPaidCueIds: [idC], // idC was originally FREE/cached!
            quotedCachedCueIds: [idA, idB]
        )
        XCTAssertFalse(TaskLifecycleGuards.authorizesPaidPreApproval(
            approved: approved,
            current: swappedCheaper,
            projectId: p1.id,
            cueRevision: 1,
            preSplitEligibleIds: [idA, idB, idC],
            postSplitEligibleIds: [idA, idB, idC],
            expectedChunkSize: 25
        ))

        // (d) Contradictory zero-breakdown with positive total rejected (`#34` & `#35`)
        let badOpenAI = BatchUsage(json: [
            "usage": ["prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 22]
        ], provider: .openAI)
        XCTAssertFalse(badOpenAI.isSettleable)
        let badGemini = BatchUsage(json: [
            "usageMetadata": ["promptTokenCount": 0, "candidatesTokenCount": 0, "totalTokenCount": 22]
        ], provider: .gemini)
        XCTAssertFalse(badGemini.isSettleable)
        let badASR = TranscriptionService.parseOpenAIASRUsage(from: [
            "usage": ["type": "tokens", "input_tokens": false, "output_tokens": 10, "total_tokens": 10]
        ])
        XCTAssertFalse(badASR.hasCompleteBillableUnits)
        let overflowASR = TranscriptionService.parseOpenAIASRUsage(from: [
            "usage": [
                "type": "tokens", "input_tokens": 10, "output_tokens": 2, "total_tokens": 12,
                "input_token_details": ["audio_tokens": 12, "text_tokens": 5]
            ]
        ])
        XCTAssertFalse(overflowASR.hasCompleteBillableUnits)
    }
}
#endif
