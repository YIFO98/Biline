#if BILINE_OFFLINE_TESTS
import Foundation
import XCTest
@testable import BilineCore
@testable import Biline

final class Round8BatchRecoveryTests: XCTestCase {
    private struct Offline: HTTPTransport {
        func send(_ request: URLRequest) async throws -> HTTPResponseData {
            XCTFail("Receipt recovery cannot start a paid request")
            throw URLError(.notConnectedToInternet)
        }
    }

    /// Use independent handles on an isolated library. The byte fixtures only exercise
    /// local publication identity; the fresh job exports real SRT without encoding video.
    private struct Fixture {
        let root: URL
        let store: SQLiteStore
        let peer: SQLiteStore
        let project: BilineProject
        let receipt: BatchDeliveryRecord
        let source: URL
        let bin: URL
        let srt: URL
        var id: UUID { receipt.id }

        init(root: URL, unified: Bool, move: Bool, realVideo: Bool = false) throws {
            self.root = root
            let library = root.appendingPathComponent("test.sqlite")
            store = try SQLiteStore(path: library.path)
            peer = try SQLiteStore(path: library.path)
            let out = unified ? root.appendingPathComponent("delivered", isDirectory: true) : root
            if unified { try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false) }
            source = root.appendingPathComponent("clip.mp4")
            bin = root.appendingPathComponent("bin", isDirectory: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
            let movie = out.appendingPathComponent("clip_硬字幕.mp4")
            srt = out.appendingPathComponent("clip.srt")
            if !realVideo {
                try Data(repeating: 11, count: 4096).write(to: source, options: .withoutOverwriting)
                try Data(repeating: 22, count: 8192).write(to: movie, options: .withoutOverwriting)
            }
            try Data("1\n00:00:00,000 --> 00:00:01,000\n旧稿\n".utf8).write(to: srt, options: .withoutOverwriting)
            project = BilineProject(title: "clip", videoPath: source.path, width: 640, height: 360, fps: 24,
                                    durationSeconds: 2, selectedGlossaryPackId: GlossaryPack.noPackId)
            let row = SubtitleCue(index: 1, startMs: 0, endMs: 1000, sourceText: "One.", targetText: "旧稿")
            let revision = try store.saveProjectSnapshot(project, cues: [row], creating: true)
            let original = BatchDeliveryRecord(
                projectId: project.id, title: project.title, expectedRevision: revision,
                sourceURL: source, sourceStamp: try MediaStamp(source), requestsCleanup: true, costUSD: 0,
                deliveries: try [movie, srt].map { ($0, try MediaStamp($0)) })
            try store.registerBatchDelivery(original)
            receipt = move ? try store.moveBatchOriginal(id: original.id, bin: bin) : original
        }

        @discardableResult func revise(_ text: String = "新稿已定") throws -> Double {
            var snap = try peer.projectSnapshot(id: project.id)
            snap.cues[0].targetText = text
            snap.cues[0].isLocked = true
            return try peer.saveCues(snap.cues, for: project.id, expectedRevision: snap.revision)
        }

        func mediaEvidence() throws -> [MediaStamp] {
            var urls = receipt.outputPaths.map { URL(fileURLWithPath: $0) }
            if let backup = receipt.originalInBin { urls.append(backup) }
            if !receipt.movedOriginal { urls.append(source) }
            return try urls.map { try MediaStamp($0) }
        }

        func rebind() throws {
            let other = root.appendingPathComponent("peer.mov")
            try Data(repeating: 9, count: 2048).write(to: other, options: .withoutOverwriting)
            var updated = try peer.projectSnapshot(id: project.id).project
            updated.videoPath = other.path
            try peer.saveProject(updated, existingOnly: true)
        }
    }

    private func directory() throws -> URL {
        guard SQLiteStore.defaultAppDatabasePath() == ":memory:" else { throw URLError(.badURL) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Biline-R8-receipt-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        return root
    }

    private func fixture(unified: Bool = false, move: Bool = true) throws -> Fixture {
        try Fixture(root: directory(), unified: unified, move: move)
    }

    @MainActor private func runLocalExport(_ batch: BatchPipelineStore, _ f: Fixture) async throws -> BatchQueueItem {
        let scratch = f.root.appendingPathComponent("work")
        batch.startBatch(settings: AppSettings(), stylePresets: SubtitleStylePreset.builtInPresets, glossary: [],
                         store: f.store, keyStore: InMemoryAPIKeyStore(), transport: Offline(),
                         workRootResolver: { _ in scratch }, bilineTrashDir: f.bin,
                         lifecycleCheckpointHook: { _, stage in
                             XCTAssertNotEqual(stage, .afterBurnDequeue)
                             XCTAssertNotEqual(stage, .afterPublishBeforeSourceCleanup)
                         }, onProjectsUpdated: {})
        for _ in 0..<2000 {
            if !batch.isRunning { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard !batch.isRunning else { throw URLError(.timedOut) }
        return try XCTUnwrap(batch.items.first)
    }

    @MainActor func testSameDirectoryNewRevisionReenqueuesAndExportsActualNewSubtitle() async throws {
        let f = try fixture()
        let evidence = try f.mediaEvidence()
        try f.revise()
        XCTAssertThrowsError(try f.store.finishBatchDelivery(id: f.id))
        // Pass the old memory model deliberately. A fresh queue must consult SQLite.
        XCTAssertNil(try f.store.orphanedBatchDelivery(for: f.project))
        let queue = BatchPipelineStore()
        queue.recipe = BatchWorkflowRecipe(flowMode: .bilingualFull, enableEditorialPolish: false,
            deliveryMode: .subtitlesOnly, outputDestination: .unifiedFolder,
            unifiedOutputDirPath: f.root.appendingPathComponent("new").path,
            sourceVideoAction: .keepOriginal, autoCleanTempCache: false)
        XCTAssertEqual(queue.enqueue(projects: [f.project], store: f.store), 1)
        let item = try XCTUnwrap(queue.items.first)
        XCTAssertNil(queue.pendingDelivery(for: item.id))
        let completed = try await runLocalExport(queue, f)
        XCTAssertEqual(completed.phase, .completed)
        XCTAssertEqual(completed.outputPaths.count, 1)
        let path = try XCTUnwrap(completed.outputPaths.first)
        let text = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(text.contains("新稿已定") && !text.contains("旧稿"))
        XCTAssertEqual(completed.actualCostUSD, 0)
        let archive = try XCTUnwrap(queue.deliveryReviews(store: f.store).first)
        XCTAssertEqual(archive.action, .archive)
        try queue.archiveSupersededDelivery(archive, store: f.store)
        XCTAssertEqual(queue.items, [completed], "Archiving a prior publication cannot discard the new job")
        XCTAssertTrue(try f.peer.pendingBatchDeliveries().isEmpty)
        XCTAssertEqual(try f.mediaEvidence(), evidence)
        print("R8_RECEIPT same-name queued=fresh newSRT=true stalePending=0")
    }

    @MainActor func testRealSameDirectoryFreshBurnUsesLatestDraftAndProtectsBothPreviousVideos() async throws {
        let root = try directory()
        guard let encoder = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("Requires ffmpeg") }
        for (color, name) in [("blue", "clip.mp4"), ("red", "clip_硬字幕.mp4")] {
            let result = try await ShellRunner.run(executable: encoder, arguments: [
                "-nostdin", "-v", "error", "-n", "-f", "lavfi", "-i", "color=c=\(color):s=640x360:r=24:d=2",
                "-an", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                "-movflags", "+faststart", root.appendingPathComponent(name).path
            ])
            XCTAssertEqual(result.exitCode, 0)
        }
        let f = try Fixture(root: root, unified: false, move: true, realVideo: true)
        let original = try f.mediaEvidence()
        try f.revise()
        XCTAssertThrowsError(try f.store.finishBatchDelivery(id: f.id))
        let queue = BatchPipelineStore()
        queue.recipe = BatchWorkflowRecipe(flowMode: .bilingualFull, enableEditorialPolish: false,
            deliveryMode: .subtitlesAndVideo, outputDestination: .alongsideSource, burnPreset: .universalMP4,
            sourceVideoAction: .keepOriginal, autoCleanTempCache: false, includeASSFile: true)
        XCTAssertEqual(queue.enqueue(projects: [f.project], store: f.peer), 1)
        let row = try XCTUnwrap(queue.items.first)
        XCTAssertNil(queue.pendingDelivery(for: row.id))
        let scratch = root.appendingPathComponent("work")
        queue.startBatch(settings: AppSettings(), stylePresets: SubtitleStylePreset.builtInPresets, glossary: [],
                         store: f.peer, keyStore: InMemoryAPIKeyStore(), transport: Offline(),
                         workRootResolver: { _ in scratch }, bilineTrashDir: f.bin, onProjectsUpdated: {})
        for _ in 0..<6000 {
            if !queue.isRunning { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard !queue.isRunning else { queue.cancelBatch(); throw URLError(.timedOut) }
        let result = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(result.phase, .completed, result.statusDetail)
        XCTAssertEqual(result.actualCostUSD, 0)
        let urls = result.outputPaths.map { URL(fileURLWithPath: $0) }
        XCTAssertEqual(urls.map(\.pathExtension).sorted(), ["ass", "mp4", "srt"])
        let inspected = try await MediaPreflight.inspect(XCTUnwrap(urls.first { $0.pathExtension == "mp4" }))
        XCTAssertTrue(inspected.canBurn)
        XCTAssertEqual(inspected.width, 640)
        XCTAssertEqual(inspected.height, 360)
        for file in urls where file.pathExtension != "mp4" {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertTrue(text.contains("新稿已定") && !text.contains("旧稿"))
        }
        XCTAssertEqual(try f.mediaEvidence(), original)
        XCTAssertEqual(f.store.loadTrashItems().count, 1)
        let before = try f.peer.projectSnapshot(id: f.project.id)
        let review = try XCTUnwrap(queue.deliveryReviews(store: f.peer).first)
        try queue.archiveSupersededDelivery(review, store: f.peer)
        XCTAssertTrue(try f.store.pendingBatchDeliveries().isEmpty)
        XCTAssertEqual(try f.store.projectSnapshot(id: f.project.id).cues, before.cues)
        XCTAssertEqual(try f.store.projectSnapshot(id: f.project.id).project, before.project)
        XCTAssertEqual(queue.items, [result])
        print("R8_RECEIPT new burn 640x360 completed, new SRT and ASS verified, original and earlier movie unchanged")
    }

    @MainActor func testActiveRecoveryVisibleWhenSupersededAndExplicitlyClosedWithoutCompletion() throws {
        let f = try fixture()
        let queue = BatchPipelineStore()
        XCTAssertEqual(queue.enqueue(projects: [f.project], store: f.store), 1)
        XCTAssertEqual(queue.pendingDelivery(for: try XCTUnwrap(queue.items.first).id)?.id, f.id)
        XCTAssertTrue(try queue.deliveryReviews(store: f.store).isEmpty)
        let version = try f.revise()
        let approved = try XCTUnwrap(queue.deliveryReviews(store: f.store).first)
        let before = try f.peer.projectSnapshot(id: f.project.id)
        let evidence = try f.mediaEvidence()
        try queue.archiveSupersededDelivery(approved, store: f.store)
        XCTAssertTrue(queue.items.isEmpty)
        let after = try f.peer.projectSnapshot(id: f.project.id)
        XCTAssertEqual(after.project, before.project)
        XCTAssertEqual(after.cues, before.cues)
        XCTAssertEqual(after.revision, version)
        XCTAssertFalse(after.project.plan[.exportBurn].isCompleted)
        let archived = try f.peer.batchDelivery(id: f.id)
        XCTAssertTrue(archived.isSuperseded && !archived.isCompleted && !archived.canRequestSourceMove)
        XCTAssertThrowsError(try f.store.archiveSupersededDelivery(approved))
        XCTAssertThrowsError(try f.store.finishBatchDelivery(id: f.id))
        XCTAssertThrowsError(try f.store.moveBatchOriginal(id: f.id, bin: f.bin))
        XCTAssertThrowsError(try queue.enqueueRecovery(f.receipt, store: f.store))
        XCTAssertEqual(try f.mediaEvidence(), evidence)
        XCTAssertEqual(try f.peer.projectSnapshot(id: f.project.id).revision, version)
        XCTAssertEqual(queue.enqueue(projects: [f.project], store: f.store), 1)
        XCTAssertNil(queue.pendingDelivery(for: try XCTUnwrap(queue.items.first).id))
    }

    @MainActor func testUnifiedFolderConflictRescuesLinkBeforeAcknowledgment() throws {
        for explicitRepair in [false, true] {
            let f = try fixture(unified: true)
            let queue = BatchPipelineStore()
            let revised = try f.revise()
            let first = try f.store.reviewBatchDelivery(id: f.id)
            XCTAssertEqual(first.action, .repairLink)
            XCTAssertThrowsError(try f.store.archiveSupersededDelivery(first))
            if explicitRepair {
                try queue.repairDeliveredVideoLink(first, store: f.store)
            } else {
                XCTAssertThrowsError(try f.store.finishBatchDelivery(id: f.id))
            }
            XCTAssertThrowsError(try f.store.repairDeliveredVideoLink(first))
            let snap = try f.peer.projectSnapshot(id: f.project.id)
            XCTAssertEqual(snap.project.videoPath, f.receipt.deliveredVideoURL?.path)
            XCTAssertTrue(snap.cues[0].isLocked && snap.cues[0].targetText == "新稿已定")
            XCTAssertEqual(snap.revision, revised)
            let approved = try f.store.reviewBatchDelivery(id: f.id)
            XCTAssertEqual(approved.action, .archive)
            try queue.archiveSupersededDelivery(approved, store: f.store)
            XCTAssertTrue(try f.store.pendingBatchDeliveries().isEmpty)
            XCTAssertEqual(try f.peer.projectSnapshot(id: f.project.id).project, snap.project)
            print("R8_RECEIPT unified manualRepair=\(explicitRepair) retainedDraft=true pending=0")
        }
    }

    @MainActor func testFreshEnqueueCanReplaceAnObsoleteIdleRecoveryButNotAValidOne() throws {
        let f = try fixture()
        let queue = BatchPipelineStore()
        XCTAssertEqual(queue.enqueue(projects: [f.project], store: f.store), 1)
        let old = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(queue.pendingDelivery(for: old.id)?.id, f.id)
        XCTAssertEqual(queue.enqueue(projects: [f.project], store: f.store), 0)
        try f.revise()
        XCTAssertEqual(queue.enqueue(projects: [f.project], store: f.store), 1)
        let current = try XCTUnwrap(queue.items.first)
        XCTAssertNotEqual(old.id, current.id)
        XCTAssertNil(queue.pendingDelivery(for: current.id))
        XCTAssertEqual(try f.store.pendingBatchDeliveries().map(\.id), [f.id])
        let review = try XCTUnwrap(queue.deliveryReviews(store: f.store).first)
        try queue.archiveSupersededDelivery(review, store: f.store)
        XCTAssertEqual(queue.items, [current])
    }

    @MainActor func testOtherControllerArchivedRowDoesNotTrapExistingInMemoryQueue() throws {
        let f = try fixture()
        let left = BatchPipelineStore(), right = BatchPipelineStore()
        XCTAssertEqual(left.enqueue(projects: [f.project], store: f.store), 1)
        let oldID = try XCTUnwrap(left.items.first).id
        XCTAssertNotNil(left.pendingDelivery(for: oldID))
        try f.revise()
        let staleWindow = try f.store.reviewBatchDelivery(id: f.id)
        try right.archiveSupersededDelivery(f.peer.reviewBatchDelivery(id: f.id), store: f.peer)
        XCTAssertThrowsError(try left.archiveSupersededDelivery(staleWindow, store: f.store))
        XCTAssertEqual(left.enqueue(projects: [f.project], store: f.store), 1)
        let fresh = try XCTUnwrap(left.items.first)
        XCTAssertTrue(left.items.count == 1 && oldID != fresh.id && left.pendingDelivery(for: fresh.id) == nil)
        XCTAssertFalse(try f.store.projectSnapshot(id: f.project.id).project.plan[.exportBurn].isCompleted)
    }

    @MainActor func testStaleRepairConfirmationRejectsANewFileAtTheDeliveredTarget() throws {
        let f = try fixture(unified: true)
        try f.revise()
        let repair = try f.store.reviewBatchDelivery(id: f.id)
        XCTAssertEqual(repair.action, .repairLink)
        let movie = try XCTUnwrap(f.receipt.deliveredVideoURL)
        try Data(contentsOf: movie).write(to: movie, options: .atomic)
        let current = try f.peer.projectSnapshot(id: f.project.id)
        XCTAssertThrowsError(try f.store.repairDeliveredVideoLink(repair))
        XCTAssertEqual(try f.store.reviewBatchDelivery(id: f.id).action, .unavailable)
        XCTAssertThrowsError(try f.store.archiveSupersededDelivery(repair))
        XCTAssertEqual(try f.peer.projectSnapshot(id: f.project.id).project, current.project)
        XCTAssertEqual(try f.peer.projectSnapshot(id: f.project.id).revision, current.revision)
        XCTAssertEqual(try f.peer.pendingBatchDeliveries().count, 1)
    }

    @MainActor func testCompatibleCheckpointStillResumesAndCompletedConfirmationIsIdempotent() async throws {
        for unified in [false, true] {
            let f = try fixture(unified: unified)
            let evidence = try f.mediaEvidence()
            let revision = try f.store.projectSnapshot(id: f.project.id).revision
            let review = try f.store.reviewBatchDelivery(id: f.id)
            XCTAssertEqual(review.action, .resume)
            XCTAssertThrowsError(try f.store.archiveSupersededDelivery(review))
            let queue = BatchPipelineStore()
            XCTAssertEqual(queue.enqueue(projects: [f.project], store: f.store), 1)
            let current = try XCTUnwrap(queue.items.first)
            XCTAssertEqual(queue.pendingDelivery(for: current.id)?.id, f.id)
            let done = try await runLocalExport(queue, f)
            XCTAssertEqual(done.phase, .completed)
            XCTAssertEqual(done.outputPaths, f.receipt.outputPaths)
            let recorded = try f.peer.batchDelivery(id: f.id)
            XCTAssertTrue(recorded.isCompleted && !recorded.isSuperseded)
            XCTAssertEqual(try f.peer.finishBatchDelivery(id: f.id), recorded)
            XCTAssertEqual(try f.store.finishBatchDelivery(id: f.id), recorded)
            XCTAssertThrowsError(try f.store.archiveSupersededDelivery(review))
            XCTAssertEqual(try f.store.projectSnapshot(id: f.project.id).revision, revision)
            XCTAssertEqual(try f.mediaEvidence(), evidence)
            XCTAssertEqual(f.store.loadTrashItems().count, 1)
        }
    }

    @MainActor func testStaleConfirmationRejectsRevisionBindingTargetBackupAndDifferentStore() throws {
        for change in ["revision", "binding", "video", "subtitle", "backup", "other-store"] {
            let f = try fixture()
            let queue = BatchPipelineStore()
            try f.revise()
            let review = try f.store.reviewBatchDelivery(id: f.id)
            XCTAssertEqual(review.action, .archive)
            switch change {
            case "revision":
                try f.revise("再次修改")
            case "binding":
                try f.rebind()
            case "video", "subtitle", "backup":
                let url = change == "video" ? f.source : (change == "subtitle" ? f.srt : try XCTUnwrap(f.receipt.originalInBin))
                try Data(contentsOf: url).write(to: url, options: .atomic)
                XCTAssertEqual(try f.store.reviewBatchDelivery(id: f.id).action, .unavailable)
            default:
                break
            }
            let before = try f.peer.projectSnapshot(id: f.project.id)
            let files = try f.mediaEvidence()
            let store = change == "other-store" ? f.peer : f.store
            XCTAssertThrowsError(try queue.archiveSupersededDelivery(review, store: store), change)
            XCTAssertEqual(try f.store.pendingBatchDeliveries().map(\.id), [f.id])
            XCTAssertEqual(try f.peer.projectSnapshot(id: f.project.id).project, before.project)
            XCTAssertEqual(try f.peer.projectSnapshot(id: f.project.id).cues, before.cues)
            XCTAssertEqual(try f.mediaEvidence(), files)
        }
    }

    @MainActor func testOnlyMetadataRelinkStopsOrphanEvenWithOldInMemoryProject() throws {
        let f = try fixture()
        let rev = try f.store.projectSnapshot(id: f.project.id).revision
        try f.rebind()
        let live = try f.store.projectSnapshot(id: f.project.id)
        XCTAssertEqual(live.revision, rev)
        XCTAssertNil(try f.store.orphanedBatchDelivery(for: f.project))
        let queue = BatchPipelineStore()
        XCTAssertEqual(queue.enqueue(projects: [f.project], store: f.store), 1)
        let item = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(item.videoPath, live.project.videoPath)
        XCTAssertNil(queue.pendingDelivery(for: item.id))
        let review = try f.store.reviewBatchDelivery(id: f.id)
        XCTAssertEqual(review.action, .archive)
        try queue.archiveSupersededDelivery(review, store: f.store)
        XCTAssertEqual(try f.peer.projectSnapshot(id: f.project.id).project, live.project)
        XCTAssertEqual(queue.items, [item])
    }

    @MainActor func testArchiveBeforeSourceMoveDoesNotMoveFilesOrPermitAnOlderDialog() throws {
        let f = try fixture(move: false)
        let queue = BatchPipelineStore()
        let prior = try f.store.reviewBatchDelivery(id: f.id)
        XCTAssertEqual(prior.action, .resume)
        let evidence = try f.mediaEvidence()
        try f.revise()
        XCTAssertThrowsError(try queue.enqueueRecovery(f.receipt, store: f.store, allowSourceMove: true, confirmedReview: prior))
        let stale = try f.store.reviewBatchDelivery(id: f.id)
        try queue.archiveSupersededDelivery(stale, store: f.store)
        XCTAssertThrowsError(try f.store.moveBatchOriginal(id: f.id, bin: f.bin))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.bin.path).isEmpty)
        XCTAssertEqual(try f.mediaEvidence(), evidence)
        XCTAssertTrue(f.store.loadTrashItems().isEmpty)
    }

    @MainActor func testOldRepairDialogCannotRedirectReusedPathAndDeletedReceiptCannotReappear() throws {
        let f = try fixture(unified: true)
        let queue = BatchPipelineStore()
        try f.revise()
        let repair = try f.store.reviewBatchDelivery(id: f.id)
        XCTAssertEqual(repair.action, .repairLink)
        let newFile = Data(repeating: 3, count: 4096)
        try newFile.write(to: f.source, options: .withoutOverwriting)
        XCTAssertThrowsError(try queue.repairDeliveredVideoLink(repair, store: f.store))
        let snap = try f.store.projectSnapshot(id: f.project.id)
        XCTAssertEqual(snap.project.videoPath, f.source.path)
        let stale = try f.store.reviewBatchDelivery(id: f.id)
        XCTAssertEqual(stale.action, .archive)
        _ = try f.peer.trashProjectsAtomically(ids: [f.project.id], expectedCueRevisions: [f.project.id: snap.revision], kind: .project)
        XCTAssertThrowsError(try queue.archiveSupersededDelivery(stale, store: f.store))
        XCTAssertThrowsError(try queue.enqueueRecovery(f.receipt, store: f.store))
        XCTAssertTrue(try f.store.pendingBatchDeliveries().isEmpty)
        XCTAssertNil(f.store.cueRevision(for: f.project.id))
        XCTAssertEqual(try Data(contentsOf: f.source), newFile)
    }
}
#endif
