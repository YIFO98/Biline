#if BILINE_OFFLINE_TESTS
import AVFoundation
import Foundation
import XCTest
@testable import BilineCore
@testable import Biline

final class Round7TracksTests: XCTestCase {
    private struct LocalOnly: HTTPTransport {
        func send(_ request: URLRequest) async throws -> HTTPResponseData {
            XCTFail("Local subtitle export attempted to send a request")
            throw URLError(.notConnectedToInternet)
        }
    }

    private static func preview(_ rows: [SubtitleCue], _ style: SubtitleStylePreset, _ mode: SubtitleExportMode,
                                video: Bool, ass: Bool, media: MediaInspection? = nil) -> [TaskLifecycleGuards.ExportDeliverableDescriptor] {
        TaskLifecycleGuards.describeExportDeliverables(
            includesVideo: video, videoFileName: video ? "clip.mp4" : nil,
            includeASS: ass, includeSRT: true, includeVTT: true, includeTXT: true,
            subtitleBaseName: "clip", cues: rows, preset: style, mode: mode,
            mediaDurationSeconds: media?.videoDurationSeconds, mediaFPS: media?.fps, media: media
        )
    }

    private static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("BilineTracks-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private static func discard(_ folder: URL) {
        let trash = Process()
        trash.executableURL = URL(fileURLWithPath: "/usr/bin/trash")
        trash.arguments = [folder.path]
        do {
            try trash.run()
            trash.waitUntilExit()
            XCTAssertEqual(trash.terminationStatus, 0)
        } catch {
            XCTFail("Failed to dispose of the synthetic fixture: \(error)")
        }
    }

    private static func syntheticVideo(in folder: URL, fps: Int = 24) async throws -> URL {
        let ffmpeg = try XCTUnwrap(ShellRunner.locateBinary("ffmpeg"))
        let url = folder.appendingPathComponent("source-\(fps).mp4")
        let made = try await ShellRunner.run(executable: ffmpeg, arguments: [
            "-nostdin", "-n", "-v", "error", "-f", "lavfi", "-i", "color=c=blue:s=640x360:d=2:r=\(fps)",
            "-an", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", url.path
        ])
        XCTAssertEqual(made.exitCode, 0, made.stderr)
        return url
    }

    /// Derive the cue count from decoded pictures on an otherwise solid blue plate.
    private static func scan(_ url: URL) async throws -> (stamps: [Int], ink: [Int]) {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let reader = try AVAssetReader(asset: asset)
        let stream = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(stream)
        guard reader.startReading() else { throw URLError(.cannotDecodeContentData) }
        var stamps: [Int] = [], ink: [Int] = []
        while let sample = stream.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            let ms = Int((CMSampleBufferGetPresentationTimeStamp(sample).seconds * 1000).rounded())
            stamps.append(ms)
            guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
                throw URLError(.cannotDecodeContentData)
            }
            defer { _ = CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let data = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let width = CVPixelBufferGetWidth(buffer)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            var hits = 0
            scan: for y in 0..<CVPixelBufferGetHeight(buffer) {
                let row = data.advanced(by: stride * y)
                for x in 0..<width where row[4*x + 2] > 140 && row[4*x + 1] > 110 {
                    hits += 1
                    if hits > 10 { ink.append(ms); break scan }
                }
            }
        }
        XCTAssertEqual(reader.status, .completed)
        return (stamps.sorted(), ink.sorted())
    }

    func testSummaryNamesOnlyEmittedLanguagesAfterSwappingOrRemovingPunctuation() {
        let pair = SubtitleCue(index: 1, startMs: 0, endMs: 950, sourceText: "Speaker", targetText: "发言人")
        var noTarget = pair
        noTarget.targetText = "！？"
        for swap in [false, true] {
            var p = SubtitleStylePreset.warmAmberDefault
            p.swapTrackOrder = swap
            p.punctuationStyle = .stripAll
            let cases: [(SubtitleExportMode, SubtitleCue, String)] = [
                (.sourceOnly, pair, "仅可见原文下轨"),
                (.chineseOnly, pair, "仅可见译文上轨"),
                (.bilingual, noTarget, swap ? "仅可见原文上轨" : "仅可见原文下轨")
            ]
            for (mode, row, expected) in cases {
                let plan = Self.preview([row], p, mode, video: true, ass: true)
                XCTAssertEqual(plan.count, 5)
                XCTAssertTrue(plan.allSatisfy { $0.entryCount == 1 && $0.trackLabel == expected })
            }
            p.chineseTop.enabled = false
            p.originalBottom.enabled = false
            XCTAssertTrue(Self.preview([pair], p, .bilingual, video: true, ass: false).allSatisfy { $0.entryCount == 0 })
            let backup = Self.preview([pair], p, .chineseOnly, video: false, ass: false)
            XCTAssertTrue(backup.allSatisfy { $0.entryCount == 1 && $0.trackLabel.contains("仅译文") })
        }
    }

    func testFrameWindowsMatchDiscretePresentationAtIntegerAndFractionalRates() {
        for (n,d,count) in [(24,1,48),(25,1,50),(30,1,60),(50,1,100),(60,1,120),
                             (24_000,1_001,48),(30_000,1_001,60),(60_000,1_001,120)] {
            let grid = SubtitleBurner.FrameWindow(media: nil, duration: 2, fps: Double(n) / Double(d))
            let stamps = (0..<count).map { Int((Double($0 * d * 1000) / Double(n)).rounded()) }
            for lower in stride(from: 0, through: 2010, by: 7) {
                for width in [1, 19, 41, 70] {
                    let expected = stamps.contains { $0 >= lower && $0 < lower + width }
                    XCTAssertEqual(grid.hasFrame(from: lower, until: lower + width), expected,
                                   "fps=\(n)/\(d) interval=\(lower)..<\(lower + width)")
                }
            }
        }
    }

    func testVideoPlanAndAllCompanionsExcludeOffClipCueButTextBackupRetainsIt() async throws {
        let dir = try Self.folder()
        defer { Self.discard(dir) }
        let source = try await Self.syntheticVideo(in: dir)
        let media = try await MediaPreflight.inspect(source)
        let p = SubtitleStylePreset.warmAmberDefault
        let rows = [SubtitleCue(index: 1, startMs: 100, endMs: 800, sourceText: "Inside", targetText: "片内"),
                    SubtitleCue(index: 2, startMs: 2900, endMs: 3700, sourceText: "After", targetText: "片外")]
        let plan = Self.preview(rows, p, .bilingual, video: true, ass: true, media: media)
        XCTAssertEqual(plan.map(\.entryCount), [1, 1, 1, 1, 1])
        let project = BilineProject(title: "clip", width: 640, height: 360, durationSeconds: 2)
        let visual = TaskLifecycleGuards.resolveDelivery(cues: rows, preset: p, mode: .bilingual,
                                                         includesVideo: true, includeASS: true, media: media)
        for format in SubtitleCodec.OutputFormat.selected(ass: true, srt: true, vtt: true, txt: true) {
            let content = SubtitleCodec.serialize(format, delivery: visual, project: project, media: media)
            XCTAssertTrue(content.contains("Inside"))
            XCTAssertFalse(content.contains("After"))
        }
        let backup = Self.preview(rows, p, .bilingual, video: false, ass: false, media: media)
        XCTAssertEqual(backup.map(\.entryCount), [2, 2, 2])
        let destination = dir.appendingPathComponent("clip.mp4")
        _ = try await SubtitleBurner.burnHardSubtitlesNative(sourceVideoURL: source, outputVideoURL: destination,
            cues: rows, preset: p, expectedSourceStamp: media.stamp, requireVisibleCues: true)
        let scan = try await Self.scan(destination)
        let visible = rows.filter { c in scan.ink.contains { $0 >= c.startMs && $0 < c.endMs } }
        XCTAssertEqual(scan.stamps.count, 48)
        XCTAssertEqual(visible.map(\.id), [rows[0].id])
        XCTAssertEqual(plan.last?.entryCount, visible.count)
        XCTAssertTrue(media.isCurrent(source))
        print("R7_TRACKS duration=\(media.videoDurationSeconds ?? -1) fps=\(media.fps) mp4=\(visible.count) frames=\(scan.stamps.count) ink=\(scan.ink.count) backup=\(backup.first?.entryCount ?? -1)")
    }

    func testLateCueWithNoFrameIsRefusedButAtHigherFPSItCanLand() async throws {
        let dir = try Self.folder()
        defer { Self.discard(dir) }
        let late = SubtitleCue(index: 1, startMs: 1980, endMs: 2450, sourceText: "Late", targetText: "片尾")
        for fps in [24, 60] {
            let source = try await Self.syntheticVideo(in: dir, fps: fps)
            let media = try await MediaPreflight.inspect(source)
            let dest = dir.appendingPathComponent("late-\(fps).mp4")
            let validation = TaskLifecycleGuards.validateExportPlan(
                includesVideo: true, includesSubtitles: false, selectedSubtitleExtensions: [],
                hasVideo: true, sourceAllowsBurn: true, hasSaveProblem: false, isBusy: false,
                hasDelivery: true, cues: [late], preset: .warmAmberDefault, mode: .bilingual, media: media
            )
            XCTAssertEqual(validation.canExecute, fps == 60)
            do {
                _ = try await SubtitleBurner.burnHardSubtitlesNative(sourceVideoURL: source, outputVideoURL: dest,
                    cues: [late], preset: .warmAmberDefault, expectedSourceStamp: media.stamp, requireVisibleCues: true)
                let scanned = try await Self.scan(dest)
                XCTAssertEqual(fps, 60)
                XCTAssertEqual(scanned.ink, [1983])
                print("R7_TRACKS late fps=\(fps) visibleFrames=\(scanned.ink)")
            } catch {
                XCTAssertEqual(fps, 24, error.localizedDescription)
                XCTAssertTrue(error.localizedDescription.contains("字幕"))
                XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
                print("R7_TRACKS late fps=\(fps) refused=\(error.localizedDescription)")
            }
            XCTAssertTrue(media.isCurrent(source))
        }
    }

    @MainActor
    func testChildOffsetsRespectCurrentWordingAndEquivalentCachedAlternative() throws {
        let p = BilineProject(title: "split", width: 1080, height: 1920, durationSeconds: 4)
        let oldText = String(repeating: "前一段的字幕", count: 5)
        let replacement = String(repeating: "重新确认的稿", count: 5)
        let row = SubtitleCue(index: 1, startMs: 0, endMs: 4000, sourceText: "This half and that half",
                              targetText: oldText, altTranslations: ["same":oldText, "new":replacement],
                              splitPartOffsetsAt1080p: [0:-30, 1:268])
        let store = try SQLiteStore(path: ":memory:")
        try store.saveProjectSnapshot(p, cues: [row], creating: true)
        let app = AppState(initialProjectId: p.id, store: store, keyStore: InMemoryAPIKeyStore(), transport: LocalOnly())
        app.adoptAlternateTranslation(cueId: row.id, engineKey: "same")
        let before = try XCTUnwrap(app.cues.first)
        XCTAssertEqual(before.splitPartOffsetsAt1080p, row.splitPartOffsetsAt1080p)
        let input = WidthInputs(project: p, cues: [row], mode: .bilingual)
        var retired = try XCTUnwrap(input.proposedSplit(before)?.last)
        app.adoptAlternateTranslation(cueId: row.id, engineKey: "new")
        let replacementSnapshot = try store.projectSnapshot(id: p.id)
        let current = try XCTUnwrap(replacementSnapshot.cues.first)
        XCTAssertNil(current.splitPartOffsetsAt1080p)
        retired.verticalOffsetAt1080p = 110
        app.updateCue(retired)
        let after = try store.projectSnapshot(id: p.id)
        XCTAssertEqual(after.revision, replacementSnapshot.revision)
        XCTAssertEqual(after.cues, replacementSnapshot.cues)
        var valid = try XCTUnwrap(input.proposedSplit(current)?.last)
        XCTAssertNotEqual(retired.id, valid.id)
        valid.verticalOffsetAt1080p = 90
        app.updateCue(valid)
        let saved = try XCTUnwrap(store.projectSnapshot(id: p.id).cues.first)
        XCTAssertEqual(saved.targetText, replacement)
        XCTAssertEqual(saved.splitPartOffsetsAt1080p, [1:90])
        XCTAssertEqual(input.proposedSplit(saved)?.last?.id, valid.id)
    }

    @MainActor
    func testPublishedASSAndTextAreRebuiltFromTheSameReviewedSplit() async throws {
        let dir = try Self.folder()
        defer { Self.discard(dir) }
        let source = try await Self.syntheticVideo(in: dir)
        let media = try await MediaPreflight.inspect(source)
        var style = SubtitleStylePreset.warmAmberDefault
        style.originalBottom.enabled = false
        let project = BilineProject(title: "clip", videoPath: source.path, width: 640, height: 360,
                                    fps: 24, durationSeconds: 2, customStyle: style)
        let row = SubtitleCue(index: 1, startMs: 0, endMs: 2000, sourceText: "Hidden draft Hidden draft",
                              targetText: String(repeating: "实测拆句字幕", count: 8))
        let db = try SQLiteStore(path: ":memory:")
        try db.saveProjectSnapshot(project, cues: [row], creating: true)
        let app = AppState(initialProjectId: project.id, store: db, keyStore: InMemoryAPIKeyStore(), transport: LocalOnly())
        app.player.isMuted = true
        let old = try app.prepareSubtitleDeliveries(
            to: dir, includeASS: true, includeSRT: true, includeVTT: true, includeTXT: true,
            includesVideo: true, mode: .bilingual
        )
        let before = try XCTUnwrap(old.first { $0.destination.url.pathExtension == "ass" })
        XCTAssertEqual(SubtitleCodec.parseASS(before.text).cues.count, 1)
        let audit = try await WidthInputs(project: project, cues: [row], mode: .bilingual, media: media).scan()
        let entry = try XCTUnwrap(audit.entries.first { $0.canSplit })
        let reviewed = audit.delivery(choices: [entry.id: .split])
        XCTAssertEqual(reviewed.cues.count, 2)
        let out = dir.appendingPathComponent("clip.mp4")
        await app.burnHardSubtitles(to: out, mode: .bilingual, codec: .h264, expectedSourceStamp: media.stamp,
                                   reviewedCues: reviewed.cues, companionSubtitles: old, revealInFinder: false)
        let job = try XCTUnwrap(app.jobs.first)
        XCTAssertEqual(job.status, .completed, job.errorMessage ?? "Missing output")
        let video = try await Self.scan(out)
        for c in reviewed.cues {
            XCTAssertTrue(video.ink.contains { $0 >= c.startMs && $0 < c.endMs })
        }
        for attachment in old {
            let url = attachment.destination.url
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(text.contains("Hidden"))
            switch url.pathExtension {
            case "ass":
                XCTAssertEqual(SubtitleCodec.parseASS(text).cues.map(\.startMs), reviewed.cues.map { $0.startMs / 10 * 10 })
            case "srt":
                XCTAssertEqual(SubtitleCodec.parseSRT(text).cues.map(\.startMs), reviewed.cues.map(\.startMs))
            case "vtt":
                // The importer merges adjacent repeated captions for rolling WebVTT feeds.
                // Count the exported timing blocks directly when both emitted lines are identical.
                let stamps = text.components(separatedBy: "\n").compactMap { SubtitleCodec.parseArrowTimecode($0)?.0 }
                XCTAssertEqual(stamps, reviewed.cues.map(\.startMs))
            case "txt":
                XCTAssertEqual(text.split(separator: "\n").map(String.init), reviewed.cues.map(\.targetText))
            default: XCTFail("Unexpected output")
            }
        }
        XCTAssertTrue(media.isCurrent(source))
    }
}
#endif
