#if BILINE_OFFLINE_TESTS
import Foundation
import XCTest
@testable import BilineCore
@testable import Biline

private struct PublishOfflineWire: HTTPTransport {
    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        throw URLError(.unsupportedURL)
    }
}

final class Round7PublishTests: XCTestCase {
    private func makeWorkspace() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BilineRound7Publish-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        return root
    }

    private static func sampleMovie(in root: URL) async throws -> URL {
        guard let encoder = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("Requires ffmpeg") }
        let url = root.appendingPathComponent("input.mp4")
        let run = try await ShellRunner.run(executable: encoder, arguments: [
            "-nostdin", "-n", "-v", "error", "-f", "lavfi", "-i", "color=c=blue:s=640x360:r=24:d=5",
            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", url.path
        ])
        XCTAssertEqual(run.exitCode, 0, run.stderr)
        return url
    }

    private func stage(_ name: String, in root: URL, replacing: Bool = false) throws -> ExportDestination.StagedItem {
        let url = root.appendingPathComponent(name + ".srt")
        if replacing { try Data("prior".utf8).write(to: url, options: .withoutOverwriting) }
        let temp = root.appendingPathComponent(name + ".stage")
        let data = Data("1\n00:00:00,000 --> 00:00:01,000\nReview\n\n".utf8)
        try data.write(to: temp, options: .withoutOverwriting)
        return try ExportDestination.StagedItem(destination: ExportDestination(url: url, protecting: []),
            stagedURL: temp, allowOverwrite: replacing, expectedStagedStamp: MediaStamp(temp))
    }

    func testPublicationRechecksSnapshotAfterOnDiskVerification() async throws {
        for change in ["none", "revision", "source", "path", "deleted", "stage"] {
            let folder = try makeWorkspace()
            let db = try SQLiteStore(path: folder.appendingPathComponent("store.sqlite").path)
            let peer = try SQLiteStore(path: db.databasePath)
            let source = folder.appendingPathComponent("local.source")
            let other = folder.appendingPathComponent("other.source")
            try Data("input".utf8).write(to: source)
            try Data("other".utf8).write(to: other)
            let stamp = try MediaStamp(source)
            let p = BilineProject(title: "Publish", videoPath: source.path)
            let cue = SubtitleCue(index: 1, startMs: 0, endMs: 1_000, sourceText: "Review")
            let rev = try db.saveProjectSnapshot(p, cues: [cue], creating: true)
            let item = try stage("Edit", in: folder)
            try TaskLifecycleGuards.verifyPreBurnOrPublishSnapshot(projectId: p.id, expectedRevision: rev,
                expectedSourceURL: source, expectedSourceStamp: stamp, store: db)
            try await TaskLifecycleGuards.verifyStagedDeliverablesOnDisk([item])
            switch change {
            case "revision":
                var updated = cue
                updated.isLocked = true
                try peer.saveCues([updated], for: p.id, expectedRevision: rev)
            case "deleted":
                _ = try peer.trashProjectsAtomically(ids: [p.id], kind: .project)
            case "source":
                try Data("other".utf8).write(to: source, options: .atomic)
            case "path":
                XCTAssertTrue(try peer.repairProjectVideoPathIfMatching(
                    projectId: p.id, expectedOldPath: source.path, newPath: other.path))
                XCTAssertEqual(peer.cueRevision(for: p.id), rev)
            case "stage":
                try Data("1\n00:00:00,000 --> 00:00:01,000\nDifferent\n\n".utf8)
                    .write(to: item.stagedURL, options: .atomic)
            default: break
            }
            let publish = {
                try TaskLifecycleGuards.publishVerifiedGroup([item],
                    rollbackBackupDir: folder.appendingPathComponent("rollback"), projectId: p.id,
                    expectedRevision: rev, expectedSourceURL: source, expectedSourceStamp: stamp, store: db)
            }
            if change == "none" {
                XCTAssertEqual(try publish().count, 1)
            } else {
                XCTAssertThrowsError(try publish(), "Missed change: \(change)")
            }
            XCTAssertEqual(FileManager.default.fileExists(atPath: item.destination.url.path), change == "none")
        }
    }

    func testValidSubtitleSubstitutedBeforeFirstStampIsNotTheApprovedText() async throws {
        let folder = try makeWorkspace()
        let actual = try stage("Text", in: folder)
        let approved = ExportDestination.StagedItem(destination: actual.destination,
            stagedURL: actual.stagedURL, allowOverwrite: false,
            expectedStagedStamp: actual.expectedStagedStamp,
            expectedSubtitleText: "1\n00:00:00,000 --> 00:00:01,000\nApproved draft\n\n")
        do {
            try await TaskLifecycleGuards.verifyStagedDeliverablesOnDisk([approved])
            XCTFail("An otherwise valid SRT with different text must not pass")
        } catch ExportDestination.ExportError.stagedArtifactChanged { }
        XCTAssertThrowsError(try ExportDestination.publishStagedGroup(
            [approved], rollbackBackupDir: folder.appendingPathComponent("backup")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: actual.destination.url.path))
    }

    func testValidationFailureAtEndOfCommitRollsBackTheEntireGroup() throws {
        let folder = try makeWorkspace()
        let old = try stage("Replace", in: folder, replacing: true)
        let fresh = try stage("New", in: folder)
        let store = try SQLiteStore(path: folder.appendingPathComponent("rollback.sqlite").path)
        var checks = 0
        XCTAssertThrowsError(try ExportDestination.publishChecked(
            [old, fresh], rollbackBackupDir: folder.appendingPathComponent("backups"),
            store: store, verify: {
                checks += 1
                if checks == 2 { throw MediaPreflightError.sourceChanged }
            }))
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(try Data(contentsOf: old.destination.url), Data("prior".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.destination.url.path))
    }

    func testReceiptFailureRestoresOnlyOwnedPaths() throws {
        for externalWriter in [false, true] {
            let folder = try makeWorkspace()
            let db = try SQLiteStore(path: folder.appendingPathComponent("store.sqlite").path)
            let p = BilineProject(title: "Records")
            let rev = try db.saveProjectSnapshot(p, cues: [], creating: true)
            let replaced = try stage("Replace", in: folder, replacing: true)
            let added = try stage("Add", in: folder)
            let independent = try stage("Rollback", in: folder)
            let marker = Data("late owner".utf8)
            var registered = false
            XCTAssertThrowsError(try TaskLifecycleGuards.publishVerifiedGroup(
                [replaced, added, independent], rollbackBackupDir: folder.appendingPathComponent("backup"),
                projectId: p.id, expectedRevision: rev, expectedSourceURL: nil, expectedSourceStamp: nil, store: db
            ) { files in
                registered = true
                XCTAssertEqual(files.count, 3)
                if externalWriter {
                    try marker.write(to: replaced.destination.url, options: .atomic)
                    try marker.write(to: added.destination.url, options: .atomic)
                }
                throw CocoaError(.fileWriteOutOfSpace)
            })
            XCTAssertTrue(registered)
            XCTAssertFalse(FileManager.default.fileExists(atPath: independent.destination.url.path))
            XCTAssertEqual(try Data(contentsOf: replaced.destination.url), externalWriter ? marker : Data("prior".utf8))
            XCTAssertEqual(try? Data(contentsOf: added.destination.url), externalWriter ? marker : nil)
        }
    }

    func testEncoderSealMatchesOnlyItsOwnHandoff() async throws {
        let folder = try makeWorkspace()
        let src = try await Self.sampleMovie(in: folder)
        let dst = folder.appendingPathComponent("film.mp4")
        let stage = folder.appendingPathComponent("encoded.mp4")
        let row = SubtitleCue(index: 1, startMs: 0, endMs: 1_900, sourceText: "Frame", targetText: "镜头")
        let result = try await SubtitleBurner.burnHardSubtitlesNative(
            sourceVideoURL: src, outputVideoURL: dst, cues: [row], preset: .warmAmberDefault,
            deferPublishToStagingURL: stage, requireVisibleCues: true)
        let seal = try XCTUnwrap(result.stagedStamp)
        XCTAssertEqual(try MediaStamp(stage), seal)
        let item = try ExportDestination.StagedItem(destination: ExportDestination(url: dst, protecting: [src]),
            stagedURL: stage, allowOverwrite: false, expectedStagedStamp: seal)
        try await TaskLifecycleGuards.verifyStagedDeliverablesOnDisk([item], encodedVideo: result)
        try Data(contentsOf: src).write(to: stage, options: .atomic)
        do {
            try await TaskLifecycleGuards.verifyStagedDeliverablesOnDisk([item], encodedVideo: result)
            XCTFail("A replacement with a valid codec must still fail the encoder seal")
        } catch ExportDestination.ExportError.stagedArtifactChanged { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst.path))
    }

    @MainActor
    func testPauseBeforeDiskReadRetiresClosedStageBeforeReportingIdle() async throws {
        let folder = try makeWorkspace()
        let source = try await Self.sampleMovie(in: folder)
        let output = folder.appendingPathComponent("out", isDirectory: true)
        let store = try SQLiteStore(path: folder.appendingPathComponent("pause.sqlite").path)
        let project = BilineProject(title: "Pause", videoPath: source.path, width: 640, height: 360, durationSeconds: 5)
        let row = SubtitleCue(index: 1, startMs: 0, endMs: 1_500, sourceText: "Hello", targetText: "你好")
        try store.saveProjectSnapshot(project, cues: [row], creating: true)
        let queue = BatchPipelineStore()
        queue.recipe = BatchWorkflowRecipe(flowMode: .bilingualFull, enableEditorialPolish: false,
            deliveryMode: .subtitlesAndVideo, outputDestination: .unifiedFolder,
            unifiedOutputDirPath: output.path, sourceVideoAction: .keepOriginal, autoCleanTempCache: false,
            includeASSFile: true)
        XCTAssertEqual(queue.enqueue(projects: [project], store: store), 1)
        queue.startBatch(settings: AppSettings(), stylePresets: SubtitleStylePreset.builtInPresets,
            glossary: [], store: store, keyStore: InMemoryAPIKeyStore(), transport: PublishOfflineWire(),
            workRootResolver: { _ in folder.appendingPathComponent("work") },
            bilineTrashDir: folder.appendingPathComponent("bin"),
            lifecycleCheckpointHook: { _, phase in
                guard phase == .duringBurnBeforePrePublish else { return }
                await MainActor.run {
                    let before = (try? FileManager.default.contentsOfDirectory(atPath: output.path)) ?? []
                    XCTAssertEqual(before.count, 1)
                    XCTAssertTrue(before.first?.hasPrefix(".biline-batch-stage-") == true)
                    queue.cancelBatch()
                    // Deliberately inspect before the suspended worker gets another actor turn.
                    let after = try? FileManager.default.contentsOfDirectory(atPath: output.path)
                    XCTAssertFalse(queue.isRunning)
                    XCTAssertEqual(after, [], "A closed staging directory outlived the pause acknowledgement")
                }
            }, onProjectsUpdated: {})
        for _ in 0..<3_000 where queue.isRunning { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(queue.items.first?.phase, .queued)
        XCTAssertTrue(queue.items.first?.outputPaths.isEmpty == true)
        XCTAssertFalse(queue.isRunning)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    @MainActor
    func testWidthReviewDeliveryNeverBecomesTheManuscriptAcrossOutputsAndUndo() async throws {
        let folder = try makeWorkspace()
        let url = try await Self.sampleMovie(in: folder)
        let sql = folder.appendingPathComponent("master.sqlite").path
        let db = try SQLiteStore(path: sql)
        let p = BilineProject(title: "Master", videoPath: url.path, width: 640, height: 360, fps: 24, durationSeconds: 5)
        var approved = SubtitleCue(index: 1, startMs: 0, endMs: 1_960,
                                   sourceText: "First half and second half", targetText: "")
        approved.reviewStateOverride = .humanConfirmed
        approved.verticalOffsetAt1080p = 42
        for count in 4...14 {
            approved.targetText = String(repeating: "原稿不要变", count: count)
            let audit = try await WidthInputs(project: p, cues: [approved], mode: .bilingual).scan()
            if audit.entries.first?.canSplit == true { break }
        }
        var locked = SubtitleCue(index: 2, startMs: 2_100, endMs: 3_240, sourceText: "Stop.", targetText: "暂停")
        locked.isLocked = true
        let short = SubtitleCue(index: 3, startMs: 3_600, endMs: 4_050, sourceText: "End", targetText: "结束")
        try db.saveProjectSnapshot(p, cues: [approved, locked, short], creating: true)
        let editor = AppState(initialProjectId: p.id, store: db,
                              keyStore: InMemoryAPIKeyStore(), transport: PublishOfflineWire())
        XCTAssertEqual(editor.extendShortCuesIntoSafeTrailingSilence(), 1)
        let master = try db.projectSnapshot(id: p.id)
        XCTAssertEqual(master.project.batchUndoHistory.count, 1)
        let review = ExportWidthReview()
        let input = WidthInputs(project: master.project, cues: master.cues, mode: .bilingual)
        await review.scan(input)
        let choice = try XCTUnwrap(review.audit?.entries.first { $0.id == approved.id && $0.canSplit })
        review.accept(.split, for: choice)
        let temporary = try XCTUnwrap(review.reviewed(input))
        XCTAssertEqual(temporary.cues.count, 4)
        let text = try editor.exportSubtitles(to: folder, baseName: "text", includeASS: false,
            includeSRT: true, mode: .bilingual, reviewedCues: temporary.cues, revealInFinder: false)
        XCTAssertEqual(try SubtitleCodec.parse(fileURL: XCTUnwrap(text.first)).cues.count, 4)
        XCTAssertEqual(db.loadCues(for: p.id), master.cues)

        for mode in ["video", "bundle", "saveAs"] {
            let movie = folder.appendingPathComponent(mode + ".mp4")
            let replace = mode == "saveAs"
            let includeText = mode != "video"
            if replace { try Data("replacement authorised".utf8).write(to: movie, options: .withoutOverwriting) }
            let destination = try ExportDestination(url: movie, protecting: [url])
            let subtitles = try editor.prepareSubtitleDeliveries(to: folder, baseName: mode,
                includeASS: includeText, includeSRT: includeText, includesVideo: true, mode: .bilingual,
                reviewedCues: temporary.cues)
            let previous = Set(editor.jobs.map(\.id))
            editor.startBurnHardSubtitles(to: movie, mode: .bilingual, preset: .universalMP4,
                reviewedCues: temporary.cues, companionSubtitles: subtitles,
                requiresCompanionSubtitles: includeText, allowOverwrite: replace, confirmedDestination: destination,
                trashOriginalAfterBurn: false, revealInFinder: false)
            for _ in 0..<3_000 {
                if !editor.isBusy && editor.jobs.contains(where: { !previous.contains($0.id) }) { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            let job = try XCTUnwrap(editor.jobs.first { !previous.contains($0.id) })
            XCTAssertEqual(job.status, .completed, "\(mode) \(job.errorMessage ?? "")")
            XCTAssertTrue(FileManager.default.fileExists(atPath: movie.path))
            if includeText {
                let srt = try SubtitleCodec.parse(fileURL: folder.appendingPathComponent(mode + ".srt"))
                XCTAssertEqual(srt.cues.count, 4)
            }
            let connection = try SQLiteStore(path: sql)
            let snap = try connection.projectSnapshot(id: p.id)
            let peer = AppState(initialProjectId: p.id, store: connection,
                                keyStore: InMemoryAPIKeyStore(), transport: PublishOfflineWire())
            XCTAssertEqual(snap.revision, master.revision)
            XCTAssertEqual(snap.cues, master.cues)
            XCTAssertEqual(snap.project.customStyle, master.project.customStyle)
            XCTAssertEqual(snap.project.batchUndoHistory, master.project.batchUndoHistory)
            XCTAssertEqual(peer.cues.map(\.id), master.cues.map(\.id))
            XCTAssertEqual(editor.cues.map(\.id), master.cues.map(\.id))
            XCTAssertFalse(editor.hasUnsavedDraft)
            XCTAssertTrue(peer.cues[1].isLocked)
            XCTAssertEqual(peer.cues[0].effectiveReviewState, .humanConfirmed)
        }

        editor.updateCueTextInline(id: approved.id, targetText: "导出之后的新定稿")
        editor.commitInlineCueEdit()
        XCTAssertTrue(editor.undoLastCueBatchOperation())
        let final = try SQLiteStore(path: sql).projectSnapshot(id: p.id)
        XCTAssertEqual(final.cues.map(\.id), [approved.id, locked.id, short.id])
        XCTAssertEqual(final.cues.first?.targetText, "导出之后的新定稿")
        XCTAssertEqual(final.cues.first?.effectiveReviewState, .humanConfirmed)
        XCTAssertEqual(final.cues.last?.endMs, short.endMs)
        XCTAssertTrue(final.project.batchUndoHistory.isEmpty)
    }
}
#endif
