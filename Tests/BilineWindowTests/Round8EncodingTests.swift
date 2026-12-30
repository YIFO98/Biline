#if BILINE_OFFLINE_TESTS
import Darwin
import Foundation
import XCTest
@testable import BilineCore
@testable import Biline

final class Round8EncodingTests: XCTestCase {
    private struct Offline: HTTPTransport {
        func send(_ request: URLRequest) async throws -> HTTPResponseData {
            XCTFail("No request is allowed for an already translated local delivery")
            throw URLError(.notConnectedToInternet)
        }
    }

    @MainActor private final class Fixture {
        let root: URL
        let clips: URL
        let output: URL
        let project: BilineProject
        let store: SQLiteStore
        let editor: AppState
        let original: MediaStamp

        init(root: URL, seconds: Int) throws {
            self.root = root
            clips = root.appendingPathComponent("source.mp4")
            output = root.appendingPathComponent("out", isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            original = try MediaStamp(clips)
            store = try SQLiteStore(path: root.appendingPathComponent("snapshot.sqlite").path)
            project = BilineProject(title: "Synthetic", videoPath: clips.path,
                width: 1920, height: 1080, fps: 24, durationSeconds: Double(seconds),
                selectedGlossaryPackId: GlossaryPack.noPackId)
            let row = SubtitleCue(index: 1, startMs: 0, endMs: seconds * 1000 - 200,
                                  sourceText: "Visible throughout", targetText: "每一段都能安全暂停")
            try store.saveProjectSnapshot(project, cues: [row], creating: true)
            editor = AppState(initialProjectId: project.id, store: store,
                              keyStore: InMemoryAPIKeyStore(), transport: Offline())
            editor.player.isMuted = true
        }

        func start(_ name: String) throws {
            let pair = try editor.prepareSubtitleDeliveries(to: output, baseName: name,
                includeASS: true, includeSRT: true, includesVideo: true, mode: .bilingual)
            editor.startBurnHardSubtitles(to: output.appendingPathComponent(name + ".mp4"),
                mode: .bilingual, preset: .universalMP4, reviewedCues: editor.cues,
                companionSubtitles: pair, requiresCompanionSubtitles: true, revealInFinder: false)
        }

        func files() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: output.path).sorted()
        }

        func awaitEncoder() async throws -> pid_t {
            for _ in 0..<800 {
                if let pid = editor.burnEncoder?.processID, pid > 1, kill(pid, 0) == 0 { return pid }
                if !editor.isBusy && editor.jobs.contains(where: { $0.status == .pausedResumable }) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("No active child encoder: \(editor.liveTask?.errorReason ?? "")")
            throw CocoaError(.executableNotLoadable)
        }

        func waitForJobs(_ count: Int) async throws {
            for _ in 0..<2000 {
                if !editor.isBusy && editor.jobs.filter({ $0.kind == "burn" }).count >= count { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("Timed out waiting for \(count) terminal jobs")
        }
    }

    @MainActor private func fixture(_ seconds: Int = 15) async throws -> Fixture {
        guard let ffmpeg = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("Requires ffmpeg") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BilineFrameRun-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let r = try await ShellRunner.run(executable: ffmpeg, arguments: ["-nostdin","-v","error","-n","-f","lavfi",
            "-i","color=c=0x24314a:s=1920x1080:r=24:d=\(seconds)","-an","-c:v","libx264","-preset","ultrafast",
            "-pix_fmt","yuv420p",root.appendingPathComponent("source.mp4").path])
        XCTAssertEqual(r.exitCode, 0)
        return try Fixture(root: root, seconds: seconds)
    }

    /// The workers feed only a null muxer and expire independently. Hardware-only
    /// encoding is explicit. Eight-core CPU load alone does not reproduce the stall.
    @MainActor
    func testCancelWithThreeLive4KHardwareEncoders() async throws {
        let f = try await fixture(90)
        let binary = try XCTUnwrap(ShellRunner.locateBinary("ffmpeg"))
        var loads: [Process] = []
        var monitors: [URL] = []
        defer {
            for p in loads where p.isRunning { p.terminate() }
            for p in loads { p.waitUntilExit() }
        }
        for i in 0..<3 {
            let probe = f.root.appendingPathComponent("frames-\(i).log")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: binary)
            p.arguments = ["-nostdin","-nostats","-loglevel","error","-stats_period","0.3","-progress",probe.path,
                "-re","-f","lavfi","-i","color=c=0x263840:s=3840x2160:r=30,format=nv12","-an",
                "-c:v","h264_videotoolbox","-allow_sw","0","-realtime","1","-b:v","24M",
                "-t","32","-f","null","-"]
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            monitors.append(probe)
            loads.append(p)
        }
        func frames() -> [Int] {
            monitors.map { url in
                let report = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                return report.split(separator: "\n").filter { $0.hasPrefix("frame=") }
                    .compactMap { Int($0.dropFirst(6)) }.last ?? 0
            }
        }
        for _ in 0..<120 {
            if frames().allSatisfy({ $0 >= 5 }) || loads.contains(where: { !$0.isRunning }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let before = frames()
        guard loads.allSatisfy(\.isRunning), before.allSatisfy({ $0 > 0 }) else {
            throw XCTSkip("Three hardware-only 4K H.264 sessions are unavailable on this host")
        }
        try f.start("studio")
        let pid = try await f.awaitEncoder()
        try await Task.sleep(for: .milliseconds(5100))
        let progress = f.editor.busyProgress
        let warning = f.editor.busyLabel == BurnEncodingSession.waitNotice
        if progress <= 0.03 { XCTAssertTrue(warning, "A stalled encoder must be explained in the window") }
        XCTAssertTrue(f.editor.isBusy)
        let started = DispatchTime.now().uptimeNanoseconds
        f.editor.cancelRunningTask()
        for _ in 0..<240 where f.editor.isBusy { try await Task.sleep(for: .milliseconds(10)) }
        let delay = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
        let stopped = kill(pid, 0) == -1 && errno == ESRCH
        let after = frames()
        let files = try f.files()
        print("R8_VT studio seconds=\(delay) progress=\(progress) waitNotice=\(warning) exited=\(stopped) files=\(files.count) before=\(before) after=\(after)")
        XCTAssertTrue(zip(before, after).allSatisfy { $0 < $1 })
        XCTAssertTrue(loads.allSatisfy(\.isRunning))
        XCTAssertLessThan(delay, 2)
        XCTAssertTrue(stopped)
        XCTAssertFalse(f.editor.isBusy)
        XCTAssertEqual(f.editor.jobs.first?.status, .cancelled)
        XCTAssertTrue(files.isEmpty)
        XCTAssertEqual(try MediaStamp(f.clips), f.original)
        XCTAssertTrue(try f.store.pendingBatchDeliveries().isEmpty)

        let batch = BatchPipelineStore()
        batch.recipe = BatchWorkflowRecipe(flowMode: .bilingualFull, enableEditorialPolish: false,
            deliveryMode: .subtitlesAndVideo, outputDestination: .unifiedFolder, unifiedOutputDirPath: f.output.path,
            sourceVideoAction: .keepOriginal, autoCleanTempCache: false, includeASSFile: true)
        XCTAssertEqual(batch.enqueue(projects: [f.project], store: f.store), 1)
        let root = f.root
        batch.startBatch(settings: AppSettings(), stylePresets: SubtitleStylePreset.builtInPresets,
            glossary: [], store: f.store, keyStore: InMemoryAPIKeyStore(), transport: Offline(),
            workRootResolver: { _ in root.appendingPathComponent("work") },
            bilineTrashDir: root.appendingPathComponent("bin"), onProjectsUpdated: {})
        for _ in 0..<400 {
            if try f.files().contains(where: { $0.hasPrefix(".biline-encode-") }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertTrue(try f.files().contains(where: { $0.hasPrefix(".biline-encode-") }))
        let batchStarted = DispatchTime.now().uptimeNanoseconds
        batch.cancelBatch()
        for _ in 0..<240 {
            if try f.files().isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let batchDelay = Double(DispatchTime.now().uptimeNanoseconds - batchStarted) / 1e9
        print("R8_VT batch seconds=\(batchDelay) files=\(try f.files().count) slotsActive=\(loads.filter(\.isRunning).count)")
        XCTAssertTrue(loads.allSatisfy(\.isRunning))
        XCTAssertLessThan(batchDelay, 2)
        XCTAssertFalse(batch.isRunning)
        XCTAssertEqual(batch.items.first?.phase, .queued)
        XCTAssertTrue(try f.files().isEmpty)
        XCTAssertEqual(try MediaStamp(f.clips), f.original)
        XCTAssertTrue(try f.store.pendingBatchDeliveries().isEmpty)
    }

    @MainActor func testCancelThenRestartInSameActorTurn() async throws {
        let f = try await fixture()
        try f.start("discard")
        let oldPID = try await f.awaitEncoder()
        f.editor.cancelRunningTask()
        try f.start("keep")
        try await f.waitForJobs(2)
        XCTAssertEqual(kill(oldPID, 0), -1)
        XCTAssertEqual(f.editor.jobs.filter { $0.status == .cancelled }.count, 1)
        XCTAssertEqual(f.editor.jobs.filter { $0.status == .completed }.count, 1)
        XCTAssertEqual(try f.files(), ["keep.ass","keep.mp4","keep.srt"])
        XCTAssertEqual(try MediaStamp(f.clips), f.original)
    }

    @MainActor func testWaitingRestartPreservesNewArrivalAtConfirmedPath() async throws {
        let f = try await fixture()
        try f.start("name")
        _ = try await f.awaitEncoder()
        f.editor.cancelRunningTask()
        try f.start("name")
        let other = Data("arrived after confirmation".utf8)
        let destination = f.output.appendingPathComponent("name.mp4")
        try other.write(to: destination, options: .withoutOverwriting)
        try await f.waitForJobs(2)
        XCTAssertEqual(try Data(contentsOf: destination), other)
        XCTAssertEqual(try f.files(), ["name.mp4"])
        XCTAssertFalse(f.editor.jobs.contains(where: { $0.status == .completed }))
    }

    @MainActor func testSecondCancelAlsoRetractsQueuedRestart() async throws {
        let f = try await fixture()
        try f.start("first")
        _ = try await f.awaitEncoder()
        f.editor.cancelRunningTask()
        try f.start("withdrawn")
        f.editor.cancelRunningTask()
        try await f.waitForJobs(1)
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertTrue(try f.files().isEmpty)
        XCTAssertEqual(f.editor.jobs.map(\.status), [.cancelled])
    }

    @MainActor func testReplacedStagingDirectoryIsNotClaimedDuringCleanup() async throws {
        let f = try await fixture(2)
        let stage = try EncodingStage(parent: f.output)
        let prior = f.root.appendingPathComponent("owned")
        try FileManager.default.moveItem(at: stage.folder, to: prior)
        try FileManager.default.createDirectory(at: stage.folder, withIntermediateDirectories: false)
        let substitute = stage.folder.appendingPathComponent("foreign")
        try Data("new occupant".utf8).write(to: substitute)
        XCTAssertThrowsError(try stage.retire())
        XCTAssertEqual(try Data(contentsOf: substitute), Data("new occupant".utf8))
    }
}
#endif
