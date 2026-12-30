#if BILINE_OFFLINE_TESTS
import Foundation
import XCTest
@testable import BilineCore
@testable import Biline

final class Round7OwnershipTests: XCTestCase {
    private struct Offline: HTTPTransport {
        func send(_ request: URLRequest) async throws -> HTTPResponseData {
            XCTFail("A local delivery cannot perform a network request")
            throw URLError(.notConnectedToInternet)
        }
    }

    @MainActor private final class Fixture {
        let root: URL
        let db: SQLiteStore
        let project: BilineProject
        let row: SubtitleCue
        let queue = BatchPipelineStore()
        let editor: AppState
        var source: URL { root.appendingPathComponent("test.mp4") }
        var movie: URL { root.appendingPathComponent("finished.mp4") }
        var bin: URL { root.appendingPathComponent("archive", isDirectory: true) }

        init(_ root: URL) throws {
            self.root = root
            db = try SQLiteStore(path: root.appendingPathComponent("test.sqlite").path)
            project = BilineProject(title: "Local", videoPath: root.appendingPathComponent("test.mp4").path,
                                    width: 640, height: 360, fps: 24, durationSeconds: 2,
                                    selectedGlossaryPackId: GlossaryPack.noPackId)
            var cue = SubtitleCue(index: 1, startMs: 0, endMs: 1800, sourceText: "A short line", targetText: "已人工确认")
            cue.reviewStateOverride = .humanConfirmed
            row = cue
            try db.saveProjectSnapshot(project, cues: [cue], creating: true)
            editor = AppState(initialProjectId: project.id, store: db, keyStore: InMemoryAPIKeyStore(), transport: Offline())
            queue.recipe = BatchWorkflowRecipe(
                flowMode: .bilingualFull, enableEditorialPolish: false,
                deliveryMode: .subtitlesAndVideo, outputDestination: .unifiedFolder,
                unifiedOutputDirPath: root.appendingPathComponent("out").path,
                sourceVideoAction: .trashOriginalAndKeepName, autoCleanTempCache: false)
        }

        func quote() -> BatchPipelineStore.BatchApproval {
            queue.batchApproval(settings: editor.settings, stylePresets: editor.stylePresets,
                                glossary: [], store: db, translator: editor.translationPipeline,
                                editorial: editor.editorialPipeline)
        }

        func begin(_ sheet: BatchPipelineStore.BatchApproval) {
            let local = root
            queue.startBatch(settings: editor.settings, stylePresets: editor.stylePresets,
                             glossary: [], store: db, keyStore: InMemoryAPIKeyStore(), transport: Offline(),
                             approval: sheet, workRootResolver: { _ in local.appendingPathComponent("work") },
                             bilineTrashDir: bin, onProjectsUpdated: {})
        }
    }

    @MainActor private func fixture(movie: Bool = false) async throws -> Fixture {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("BilineOwnership-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.trashItem(at: folder, resultingItemURL: nil) }
        let source = folder.appendingPathComponent("test.mp4")
        if movie {
            guard let ffmpeg = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("Requires ffmpeg") }
            let result = try await ShellRunner.run(executable: ffmpeg, arguments: [
                "-nostdin", "-v", "error", "-n", "-f", "lavfi", "-i", "color=c=blue:s=640x360:r=24:d=2",
                "-an", "-c:v", "libx264", "-pix_fmt", "yuv420p", source.path
            ])
            XCTAssertEqual(result.exitCode, 0)
        } else {
            try Data(repeating: 51, count: 4096).write(to: source, options: .withoutOverwriting)
        }
        return try Fixture(folder)
    }

    @MainActor func testAnotherWindowCannotStartAnOldApprovalAfterCancelOrAStyleChange() async throws {
        let f = try await fixture()
        XCTAssertEqual(f.queue.enqueue(projects: [f.project], store: f.db), 1)
        let prior = f.quote(), otherWindow = f.quote()
        f.begin(prior)
        XCTAssertTrue(f.queue.isRunning)
        f.queue.cancelBatch()
        f.begin(otherWindow)
        XCTAssertFalse(f.queue.isRunning)
        let next = f.quote()
        f.queue.setCustomStyleOverride(for: try XCTUnwrap(f.queue.items.first).id, preset: .warmAmberDefault)
        f.begin(next)
        XCTAssertFalse(f.queue.isRunning)
        XCTAssertTrue(f.queue.lastSummaryBanner?.contains("重新确认") == true)
    }

    @MainActor func testRecoveryConfirmationDoesNotGrantANewRender() async throws {
        let f = try await fixture()
        try Data(repeating: 52, count: 4096).write(to: f.movie)
        let record = BatchDeliveryRecord(
            projectId: f.project.id, title: f.project.title,
            expectedRevision: try XCTUnwrap(f.db.cueRevision(for: f.project.id)),
            sourceURL: f.source, sourceStamp: try MediaStamp(f.source), requestsCleanup: true, costUSD: 0,
            deliveries: [(f.movie, try MediaStamp(f.movie))])
        try f.db.registerBatchDelivery(record)
        try f.queue.enqueueRecovery(record, store: f.db)
        let old = f.quote()
        XCTAssertTrue(old.recoverySummary?.contains("保留原片") == true)
        XCTAssertEqual(old.summary.totalEstimatedCostUSD, 0)
        XCTAssertEqual(f.queue.costSummary(settings: f.editor.settings).totalEstimatedCostUSD, 0)
        f.queue.requeueItemForReburn(id: try XCTUnwrap(f.queue.items.first).id)
        f.begin(old)
        XCTAssertFalse(f.queue.isRunning)
        XCTAssertEqual(try f.db.pendingBatchDeliveries().count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.source.path))
    }

    @MainActor func testSourceReplacedBetweenSheetAndDispatchDoesNotBecomeANewApproval() async throws {
        let f = try await fixture(movie: true)
        XCTAssertEqual(f.queue.enqueue(projects: [f.project], store: f.db), 1)
        let shown = f.quote()
        let bytes = try Data(contentsOf: f.source)
        // Same-path, identical-content replacement with a new file identity.
        try bytes.write(to: f.source, options: .atomic)
        f.begin(shown)
        for _ in 0..<2000 where f.queue.isRunning { try await Task.sleep(nanoseconds: 3_000_000) }
        XCTAssertFalse(f.queue.isRunning)
        XCTAssertEqual(f.queue.failedCount, 1)
        XCTAssertEqual(f.queue.items.first?.outputPaths, [])
        XCTAssertTrue(f.db.loadTrashItems().isEmpty)
        XCTAssertEqual(try Data(contentsOf: f.source), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.movie.path))
    }

    @MainActor func testStaleWindowCannotRevertMetadataOnlyRepairOnInlineSave() async throws {
        let f = try await fixture()
        let peer = try SQLiteStore(path: f.db.databasePath)
        let next = f.root.appendingPathComponent("peer.mp4")
        try Data(repeating: 50, count: 4096).write(to: next)
        XCTAssertTrue(try peer.repairProjectVideoPathIfMatching(projectId: f.project.id, expectedOldPath: f.source.path, newPath: next.path))
        f.editor.updateCueTextInline(id: f.row.id, targetText: "本窗新草稿")
        XCTAssertNotNil(f.editor.saveProblem)
        XCTAssertEqual(f.editor.cues.first?.targetText, "本窗新草稿")
        let live = try peer.projectSnapshot(id: f.project.id)
        XCTAssertEqual(live.project.videoPath, next.path)
        XCTAssertEqual(live.cues.first?.targetText, f.row.targetText)
    }

    @MainActor func testWorkbenchMoveAndFailedArchiveUseOneRecoverablePublication() async throws {
        for refuseArchive in [false, true] {
            let f = try await fixture(movie: true)
            let original = try Data(contentsOf: f.source)
            let before = try f.db.projectSnapshot(id: f.project.id)
            if refuseArchive { try Data("busy".utf8).write(to: f.bin) }
            let companions = try f.editor.prepareSubtitleDeliveries(
                to: f.root, baseName: "finished", includeASS: true, includeSRT: true, includesVideo: true, mode: .bilingual)
            await f.editor.burnHardSubtitles(
                to: f.movie, mode: .bilingual, codec: .h264, expectedSourceStamp: try MediaStamp(f.source),
                companionSubtitles: companions, trashOriginalAfterBurn: true, revealInFinder: false,
                confirmedArchive: f.bin, boundProjectId: f.project.id, boundMediaPath: f.source.path,
                boundExpectedRevision: before.revision)
            let pending = try f.db.pendingBatchDeliveries()
            if refuseArchive {
                let recorded = try XCTUnwrap(pending.first)
                XCTAssertEqual(recorded.origin, .workbench)
                XCTAssertFalse(recorded.canRequestSourceMove)
                XCTAssertEqual(recorded.outputPaths.count, 3)
                let stamp = try MediaStamp(f.movie)
                try f.queue.enqueueRecovery(recorded, store: f.db)
                let quote = f.quote()
                XCTAssertEqual(quote.summary.totalEstimatedCostUSD, 0)
                f.begin(quote)
                for _ in 0..<2000 where f.queue.isRunning { try await Task.sleep(nanoseconds: 3_000_000) }
                XCTAssertEqual(f.queue.completedCount, 1)
                XCTAssertEqual(try MediaStamp(f.movie), stamp)
                XCTAssertEqual(try Data(contentsOf: f.source), original)
                XCTAssertTrue(f.db.loadTrashItems().isEmpty)
            } else {
                XCTAssertTrue(pending.isEmpty)
                XCTAssertEqual(f.editor.jobs.first?.status, .completed)
                let archives = try FileManager.default.contentsOfDirectory(at: f.bin, includingPropertiesForKeys: nil)
                XCTAssertEqual(archives.count, 1)
                XCTAssertEqual(try Data(contentsOf: XCTUnwrap(archives.first)), original)
                XCTAssertEqual(f.db.loadTrashItems().filter { $0.kind == .sourceVideo }.count, 1)
            }
            let after = try f.db.projectSnapshot(id: f.project.id)
            XCTAssertEqual(after.revision, before.revision)
            XCTAssertEqual(after.cues, before.cues)
            // A successful same-directory transfer puts the MOVIE at the old
            // filename. A rejected archive leaves BOTH the source and the movie.
            XCTAssertEqual(after.project.videoPath, f.source.path)
            XCTAssertEqual(FileManager.default.fileExists(atPath: f.movie.path), refuseArchive)
            let sourceNow = try Data(contentsOf: f.source)
            XCTAssertEqual(sourceNow == original, refuseArchive)
            let receipt = try f.db.batchDelivery(id: XCTUnwrap(f.editor.jobs.first?.id))
            XCTAssertEqual(receipt.deliveredVideoURL?.standardizedFileURL.path, (refuseArchive ? f.movie : f.source).standardizedFileURL.path)
            XCTAssertTrue(receipt.isCompleted)
            XCTAssertTrue(try f.db.pendingBatchDeliveries().isEmpty)
        }
    }
}
#endif
