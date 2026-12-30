#if BILINE_OFFLINE_TESTS
import Darwin
import Foundation
import SQLite3
import XCTest
@testable import BilineCore
@testable import Biline

final class Round7CleanupTests: XCTestCase {
    private struct Offline: HTTPTransport {
        func send(_ request: URLRequest) async throws -> HTTPResponseData {
            XCTFail("Recovery must not restart a paid step")
            throw URLError(.notConnectedToInternet)
        }
    }

    private struct Files: Sendable {
        let root: URL
        var source: URL { root.appendingPathComponent("movie.mp4") }
        var bin: URL { root.appendingPathComponent("bin", isDirectory: true) }
        var movie: URL { root.appendingPathComponent("movie_硬字幕.mp4") }
        var srt: URL { root.appendingPathComponent("movie.srt") }
        var db: String { root.appendingPathComponent("library.sqlite").path }

        init() throws {
            guard SQLiteStore.defaultAppDatabasePath() == ":memory:" else { throw URLError(.badURL) }
            let env = ProcessInfo.processInfo.environment
            if let child = env["BILINE_R7_CHILD_DIRECTORY"] {
                let dir = URL(fileURLWithPath: child, isDirectory: true)
                guard dir.lastPathComponent.hasPrefix("Biline-R7-"),
                      dir.deletingLastPathComponent().standardizedFileURL.path ==
                        URL(fileURLWithPath: try XCTUnwrap(env["BILINE_QA_PRIVATE_ROOT"])).standardizedFileURL.path
                else { throw URLError(.badURL) }
                root = dir
            } else {
                let base = env["BILINE_QA_PRIVATE_ROOT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
                    ?? FileManager.default.temporaryDirectory
                root = base.appendingPathComponent("Biline-R7-" + UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
                try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
            }
        }

        func seed(_ db: SQLiteStore, origin: BatchDeliveryRecord.Origin = .batch) throws -> BatchDeliveryRecord {
            // Only file identity and move/commit are under test here. The separate process test
            // below drives a complete, real video encode through BatchPipelineStore.
            try Data(repeating: 65, count: 4096).write(to: source, options: .withoutOverwriting)
            try Data(repeating: 66, count: 8192).write(to: movie, options: .withoutOverwriting)
            try Data("1\n00:00:00,000 --> 00:00:00,900\n本地字幕\n".utf8).write(to: srt, options: .withoutOverwriting)
            let project = BilineProject(title: "movie", videoPath: source.path)
            var row = SubtitleCue(index: 1, startMs: 0, endMs: 900, sourceText: "Original.", targetText: "本地字幕")
            row.isLocked = true
            let rev = try db.saveProjectSnapshot(project, cues: [row], creating: true)
            let record = BatchDeliveryRecord(
                origin: origin, projectId: project.id, title: project.title, expectedRevision: rev,
                sourceURL: source, sourceStamp: try MediaStamp(source), requestsCleanup: true, costUSD: 0,
                deliveries: try [movie, srt].map { ($0, try MediaStamp($0)) }
            )
            try db.registerBatchDelivery(record)
            return record
        }

        func prepareVideo() async throws {
            if let base = ProcessInfo.processInfo.environment["BILINE_QA_PRIVATE_ROOT"] {
                let input = URL(fileURLWithPath: base).appendingPathComponent("input/blue.mp4")
                if FileManager.default.fileExists(atPath: input.path) {
                    try FileManager.default.copyItem(at: input, to: source)
                    return
                }
            }
            guard let ffmpeg = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("ffmpeg not installed") }
            let result = try await ShellRunner.run(executable: ffmpeg, arguments: [
                "-nostdin", "-v", "error", "-n", "-f", "lavfi", "-i", "color=c=blue:s=640x360:r=24:d=2",
                "-an", "-c:v", "libx264", "-pix_fmt", "yuv420p", source.path
            ])
            XCTAssertEqual(result.exitCode, 0)
        }
    }

    private func makeFiles() throws -> Files {
        let files = try Files()
        if ProcessInfo.processInfo.environment["BILINE_R7_CHILD_DIRECTORY"] == nil {
            let folder = files.root
            addTeardownBlock { try? FileManager.default.trashItem(at: folder, resultingItemURL: nil) }
        }
        return files
    }

    private static func recipe(_ files: Files) -> BatchWorkflowRecipe {
        BatchWorkflowRecipe(
            flowMode: .bilingualFull, enableEditorialPolish: false, deliveryMode: .subtitlesAndVideo,
            outputDestination: .unifiedFolder, unifiedOutputDirPath: files.root.path,
            sourceVideoAction: .trashOriginalAndKeepName, autoCleanTempCache: false, includeASSFile: true
        )
    }

    @MainActor private static func run(
        _ queue: BatchPipelineStore, files: Files, db: SQLiteStore,
        onCheckpoint: (@Sendable (UUID, BatchDeliveryCheckpoint) async -> Void)? = nil
    ) async throws -> BatchQueueItem {
        queue.startBatch(settings: AppSettings(), stylePresets: SubtitleStylePreset.builtInPresets,
                         glossary: [], store: db, keyStore: InMemoryAPIKeyStore(), transport: Offline(),
                         workRootResolver: { _ in files.root.appendingPathComponent("work") },
                         bilineTrashDir: files.bin, lifecycleCheckpointHook: onCheckpoint, onProjectsUpdated: {})
        for _ in 0..<4000 {
            if !queue.isRunning { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard !queue.isRunning else { throw URLError(.timedOut) }
        let item = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(item.actualCostUSD, 0)
        return item
    }

    @MainActor func testExplicitRecoveryDefaultsToKeepEvenWithAnOldTrashRecipe() async throws {
        let f = try makeFiles()
        let old = try SQLiteStore(path: f.db)
        let row = try f.seed(old)
        let prior = try old.projectSnapshot(id: row.projectId)
        let session = try SQLiteStore(path: f.db)
        let queue = BatchPipelineStore()
        queue.recipe = Self.recipe(f)
        let receipt = try XCTUnwrap(queue.pendingRecoveries(store: session).first)
        try queue.enqueueRecovery(receipt, store: session)
        let item = try XCTUnwrap(queue.items.first)
        XCTAssertFalse(queue.recoveryWillMoveSource(for: item.id))
        XCTAssertThrowsError(try queue.enqueueRecovery(receipt, store: session))
        let result = try await Self.run(queue, files: f, db: session) { _, _ in
            XCTFail("Default recovery must not reopen a burn or move checkpoint")
        }
        XCTAssertEqual(result.phase, .completed)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.bin.path).count, 0)
        XCTAssertEqual(try MediaStamp(f.source), receipt.sourceStamp)
        let live = try session.projectSnapshot(id: row.projectId)
        XCTAssertEqual(live.revision, prior.revision)
        XCTAssertEqual(live.cues, prior.cues)
        XCTAssertTrue(live.project.plan[.exportBurn].isCompleted)
        XCTAssertTrue(try session.pendingBatchDeliveries().isEmpty)
        XCTAssertTrue(try old.finishBatchDelivery(id: receipt.id).isCompleted)
        XCTAssertThrowsError(try old.moveBatchOriginal(id: receipt.id, bin: f.bin))
    }

    @MainActor func testExplicitMoveNeedsBothNewAcknowledgmentAndCurrentVideoRecipe() async throws {
        for burn in [false, true] {
            let f = try makeFiles()
            let db = try SQLiteStore(path: f.db)
            let row = try f.seed(db)
            let queue = BatchPipelineStore()
            queue.recipe = Self.recipe(f)
            if !burn { queue.recipe.deliveryMode = .subtitlesOnly }
            try queue.enqueueRecovery(row, store: db, allowSourceMove: true)
            XCTAssertEqual(queue.recoveryWillMoveSource(for: try XCTUnwrap(queue.items.first).id), burn)
            let item = try await Self.run(queue, files: f, db: db) { _, stage in
                XCTAssertNotEqual(stage, .afterBurnDequeue)
            }
            XCTAssertEqual(item.phase, .completed)
            let count = try FileManager.default.contentsOfDirectory(atPath: f.bin.path).count
            XCTAssertEqual(count, burn ? 1 : 0)
            XCTAssertEqual(try db.batchDelivery(id: row.id).movedOriginal, burn)
            XCTAssertEqual(item.outputPaths.filter { FileManager.default.fileExists(atPath: $0) }.count, 2)
        }
    }

    @MainActor func testInterruptedMoveBetweenRenameAndDatabaseCommitRecoversSameDirectoryExactlyOnce() throws {
        let f = try makeFiles()
        let db = try SQLiteStore(path: f.db)
        let row = try f.seed(db)
        let sourceBytes = try Data(contentsOf: f.source)
        let movieBytes = try Data(contentsOf: f.movie)
        var handle: OpaquePointer?
        guard sqlite3_open_v2(f.db, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let handle else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { _ = sqlite3_close(handle) }
        let sql = """
            CREATE TABLE allow_move_commit(ok INTEGER);
            CREATE TRIGGER stop_move_commit BEFORE UPDATE ON batch_deliveries
            WHEN NEW.generation = 2 AND NOT EXISTS(SELECT ok FROM allow_move_commit)
            BEGIN SELECT RAISE(ABORT,'stop after rename'); END;
            """
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try db.moveBatchOriginal(id: row.id, bin: f.bin))
        XCTAssertTrue(try Data(contentsOf: f.source) == movieBytes)
        XCTAssertEqual(sqlite3_exec(handle, "INSERT INTO allow_move_commit VALUES(1)", nil, nil, nil), SQLITE_OK)
        let reopened = try SQLiteStore(path: f.db)
        let current = try reopened.batchDelivery(id: row.id)
        XCTAssertTrue(current.movedOriginal)
        XCTAssertTrue(try Data(contentsOf: XCTUnwrap(current.originalInBin)) == sourceBytes)
        let records = reopened.loadTrashItems().filter { $0.kind == .sourceVideo }
        XCTAssertEqual(records.count, 1)
        try db.ensureSourceVideoTrashRecord(
            title: row.title, originalPath: f.source.path,
            trashedPath: try XCTUnwrap(current.originalInBin).path, byteSize: Int64(sourceBytes.count)
        )
        XCTAssertEqual(db.loadTrashItems().filter { $0.kind == .sourceVideo }.count, 1)
        XCTAssertThrowsError(try reopened.moveBatchOriginal(id: row.id, bin: f.bin))
        XCTAssertTrue(try reopened.finishBatchDelivery(id: row.id).isCompleted)
        XCTAssertTrue(try db.finishBatchDelivery(id: row.id).isCompleted)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.bin.path).count, 1)
        XCTAssertEqual(try db.projectSnapshot(id: row.projectId).revision, row.expectedRevision)
    }

    @MainActor func testProjectUpsertDoesNotCascadeReceiptsOrOverwriteNewStyle() throws {
        let f = try makeFiles()
        let db = try SQLiteStore(path: f.db)
        let receipt = try f.seed(db)
        let peer = try SQLiteStore(path: f.db)
        let original = try peer.projectSnapshot(id: receipt.projectId)
        var revised = original.project
        revised.title = "另窗更新的标题"
        revised.videoSummary = "仅改项目，保留字幕版本"
        revised.customStyle.originalBottom.enabled.toggle()
        try peer.saveProject(revised)
        XCTAssertEqual(try db.pendingBatchDeliveries().map(\.id), [receipt.id])
        let completed = try db.finishBatchDelivery(id: receipt.id)
        XCTAssertTrue(completed.isCompleted)
        let saved = try peer.projectSnapshot(id: receipt.projectId)
        XCTAssertEqual(saved.project.title, revised.title)
        XCTAssertEqual(saved.project.videoSummary, revised.videoSummary)
        XCTAssertEqual(saved.project.customStyle, revised.customStyle)
        XCTAssertEqual(saved.cues, original.cues)
        XCTAssertEqual(saved.revision, original.revision)
    }

    @MainActor func testWorkbenchRecoveryDoesNotBorrowBatchMoveApproval() async throws {
        let f = try makeFiles()
        let db = try SQLiteStore(path: f.db)
        let record = try f.seed(db, origin: .workbench)
        XCTAssertFalse(record.canRequestSourceMove)
        let queue = BatchPipelineStore()
        queue.recipe = Self.recipe(f)
        try queue.enqueueRecovery(record, store: db, allowSourceMove: true)
        XCTAssertFalse(queue.recoveryWillMoveSource(for: try XCTUnwrap(queue.items.first).id))
        let item = try await Self.run(queue, files: f, db: db) { _, _ in
            XCTFail("A batch setting cannot move a workbench source")
        }
        XCTAssertEqual(item.phase, .completed)
        XCTAssertTrue(try db.batchDelivery(id: record.id).isCompleted)
        XCTAssertEqual(try MediaStamp(f.source), record.sourceStamp)
        XCTAssertTrue(db.loadTrashItems().isEmpty)
    }

    @MainActor func testWorkbenchMoveHasOneArchiveAndCannotAutoJoinANewBatch() throws {
        let f = try makeFiles()
        let db = try SQLiteStore(path: f.db)
        let row = try f.seed(db, origin: .workbench)
        let moved = try db.moveBatchOriginal(id: row.id, bin: f.bin)
        let peer = try SQLiteStore(path: f.db)
        let opened = try peer.projectSnapshot(id: row.projectId)
        XCTAssertNil(try peer.orphanedBatchDelivery(for: opened.project))
        XCTAssertEqual(peer.loadTrashItems().count, 1)
        try peer.ensureSourceVideoTrashRecord(
            title: opened.project.title, originalPath: f.source.path,
            trashedPath: try XCTUnwrap(moved.originalInBin).path, byteSize: 4096
        )
        XCTAssertEqual(db.loadTrashItems().count, 1)
        let done = try peer.finishBatchDelivery(id: moved.id, summary: "工作台单片")
        XCTAssertTrue(done.isCompleted)
        let snap = try db.projectSnapshot(id: row.projectId)
        XCTAssertEqual(snap.project.plan[.exportBurn], .completed(summary: "工作台单片"))
        XCTAssertEqual(snap.revision, row.expectedRevision)
    }

    @MainActor func testPublicationRollsBackWhenItsReceiptCannotBeRecorded() throws {
        let f = try makeFiles()
        let db = try SQLiteStore(path: f.db)
        let earlier = try f.seed(db)
        let original = try Data(contentsOf: f.source)
        let targets = [f.root.appendingPathComponent("new.ass"), f.root.appendingPathComponent("new.srt")]
        let items = try targets.map { target -> ExportDestination.StagedItem in
            let stage = target.appendingPathExtension("stage")
            try Data("new delivery".utf8).write(to: stage, options: .withoutOverwriting)
            return ExportDestination.StagedItem(
                destination: try ExportDestination(url: target, protecting: [f.source]), stagedURL: stage,
                allowOverwrite: false, expectedStagedStamp: try MediaStamp(stage)
            )
        }
        var reached = false
        XCTAssertThrowsError(try TaskLifecycleGuards.publishVerifiedGroup(
            items, rollbackBackupDir: f.root.appendingPathComponent("backup"), projectId: earlier.projectId,
            expectedRevision: earlier.expectedRevision, expectedSourceURL: f.source,
            expectedSourceStamp: earlier.sourceStamp, store: db
        ) { result in
            reached = result.count == 2 && targets.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
            // A duplicate task ID makes SQLite refuse the receipt after both file installs.
            try db.registerBatchDelivery(earlier)
        })
        XCTAssertTrue(reached)
        XCTAssertTrue(targets.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(try Data(contentsOf: f.source) == original)
        XCTAssertEqual(try db.pendingBatchDeliveries().map(\.id), [earlier.id])
    }

    @MainActor func testFreshProcessRecoversRealPublicationBeforeAndAfterSameNameMove() async throws {
        let env = ProcessInfo.processInfo.environment
        if let stop = env["BILINE_R7_CHILD_STOP"], env["BILINE_R7_CHILD_DIRECTORY"] != nil {
            let f = try makeFiles()
            let db = try SQLiteStore(path: f.db)
            let p = BilineProject(title: "movie", videoPath: f.source.path, width: 640, height: 360,
                                  fps: 24, durationSeconds: 2, selectedGlossaryPackId: GlossaryPack.noPackId)
            let row = SubtitleCue(index: 1, startMs: 0, endMs: 1100, sourceText: "Line.", targetText: "测试句。")
            try db.saveProjectSnapshot(p, cues: [row], creating: true)
            let queue = BatchPipelineStore()
            queue.recipe = Self.recipe(f)
            XCTAssertEqual(queue.enqueue(projects: [p], store: db), 1)
            _ = try await Self.run(queue, files: f, db: db) { _, point in
                if point.rawValue == stop {
                    // The isolated child process exits before SQLiteStore.deinit or queue teardown.
                    Darwin._exit(73)
                }
            }
            XCTFail("The child never reached the requested checkpoint")
            return
        }

        for stop in [BatchDeliveryCheckpoint.afterPublishBeforeSourceCleanup, .afterSourceCleanupBeforeDBWrite] {
            let f = try makeFiles()
            try await f.prepareVideo()
            let original = try Data(contentsOf: f.source)
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            child.arguments = [
                "xctest", "-XCTest",
                "BilineWindowTests.Round7CleanupTests/testFreshProcessRecoversRealPublicationBeforeAndAfterSameNameMove",
                Bundle(for: Round7CleanupTests.self).bundleURL.path
            ]
            child.environment = [
                "PATH": "/usr/bin:/bin:/opt/homebrew/bin", "HOME": f.root.path,
                "TMPDIR": f.root.path + "/", "BILINE_QA_PRIVATE_ROOT": f.root.deletingLastPathComponent().path,
                "BILINE_R7_CHILD_DIRECTORY": f.root.path, "BILINE_R7_CHILD_STOP": stop.rawValue
            ]
            let pipe = Pipe()
            child.standardOutput = pipe
            child.standardError = pipe
            try child.run()
            for _ in 0..<3000 {
                if !child.isRunning { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            if child.isRunning {
                child.terminate()
                throw URLError(.timedOut)
            }
            guard child.terminationStatus == 73 else {
                let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                XCTFail("Expected isolated exit 73. Actual exit \(child.terminationStatus) \(text.suffix(2000))")
                return
            }
            let postMove = stop == .afterSourceCleanupBeforeDBWrite
            let db = try SQLiteStore(path: f.db)
            let receipt = try XCTUnwrap(db.pendingBatchDeliveries().first)
            XCTAssertEqual(receipt.movedOriginal, postMove)
            XCTAssertEqual(receipt.outputPaths.filter { FileManager.default.fileExists(atPath: $0) }.count, 3)
            let queue = BatchPipelineStore()
            queue.recipe = Self.recipe(f)
            if postMove {
                let live = try db.projectSnapshot(id: receipt.projectId)
                XCTAssertEqual(queue.enqueue(projects: [live.project], store: db), 1)
                let row = try XCTUnwrap(queue.items.first)
                XCTAssertEqual(queue.pendingDelivery(for: row.id)?.id, receipt.id)
            } else {
                try queue.enqueueRecovery(receipt, store: db)
            }
            let item = try await Self.run(queue, files: f, db: db) { _, stage in
                XCTFail("Reopened delivery re-entered \(stage.rawValue)")
            }
            let archived = try FileManager.default.contentsOfDirectory(at: f.bin, includingPropertiesForKeys: nil)
            XCTAssertEqual(item.phase, .completed)
            XCTAssertEqual(archived.count, postMove ? 1 : 0)
            XCTAssertEqual(db.loadTrashItems().filter { $0.kind == .sourceVideo }.count, archived.count)
            XCTAssertEqual(item.outputPaths.count, 3)
            XCTAssertTrue(try db.pendingBatchDeliveries().isEmpty)
            let knownOriginal = postMove ? try XCTUnwrap(archived.first) : f.source
            XCTAssertTrue(try Data(contentsOf: knownOriginal) == original)
            XCTAssertEqual(try db.projectSnapshot(id: receipt.projectId).revision, receipt.expectedRevision)
            print("R7-CLEAN child exit 73 at \(stop.rawValue) reopened files=\(item.outputPaths.count) archived=\(archived.count)")
        }
    }
}
#endif
