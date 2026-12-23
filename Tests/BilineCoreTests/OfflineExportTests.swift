import XCTest
import AVFoundation
@testable import BilineCore

final class OfflineExportTests: XCTestCase {
    private func fixtureDirectory() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("BilineExport-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.trashItem(at: folder, resultingItemURL: nil) }
        return folder
    }

    func testExportRejectsInputAliasesAndDirectories() throws {
        let fm = FileManager.default
        let base = try fixtureDirectory()
        let original = base.appendingPathComponent("source.srt")
        let link = base.appendingPathComponent("link.srt")
        let alias = base.appendingPathComponent("alias.srt")
        let bytes = Data("original".utf8)
        try bytes.write(to: original)
        try fm.createSymbolicLink(at: link, withDestinationURL: original)
        try fm.linkItem(at: original, to: alias)
        for url in [original, base.appendingPathComponent("./source.srt"), alias, link, base] {
            XCTAssertThrowsError(try ExportDestination(url: url, protecting: [original]))
        }
        XCTAssertEqual(try Data(contentsOf: original), bytes)
    }

    func testRejectsRacingPublishAndPreservesNewerOutput() throws {
        let folder = try fixtureDirectory()
        let dst = folder.appendingPathComponent("out.srt")
        let pending = try ExportDestination(url: dst, protecting: [])
        try pending.writeSubtitle("window A")
        XCTAssertThrowsError(try pending.writeSubtitle("window B"))
        let current = try ExportDestination(url: dst, protecting: [])
        let staging = folder.appendingPathComponent("staging.srt")
        try Data("new".utf8).write(to: staging)
        try current.publish(staging)
        XCTAssertEqual(try String(contentsOf: dst, encoding: .utf8), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testFractionalFrameDurations() {
        for n: Int32 in [24_000, 30_000, 60_000] {
            XCTAssertEqual(SubtitleBurner.deliveryFrameDuration(Double(n) / 1_001), CMTime(value: 1_001, timescale: n))
        }
        XCTAssertEqual(SubtitleBurner.deliveryFrameDuration(24), CMTime(value: 1, timescale: 24))
    }

    func testNativeCancellationAndSameNameNeverDestroyExistingFiles() async throws {
        guard let ffmpeg = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("ffmpeg unavailable") }
        let folder = try fixtureDirectory()
        let input = folder.appendingPathComponent("test.mp4")
        let output = folder.appendingPathComponent("previous.mp4")
        let gen = try await ShellRunner.run(executable: ffmpeg, arguments: [
            "-nostdin", "-n", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=12",
            "-c:v", "libx264", "-preset", "ultrafast", input.path
        ])
        XCTAssertEqual(gen.exitCode, 0)
        let sourceBytes = try Data(contentsOf: input)
        let previous = Data("pre-existing output".utf8)
        try previous.write(to: output)
        do {
            _ = try await SubtitleBurner.burnHardSubtitlesNative(sourceVideoURL: input, outputVideoURL: input,
                                                               cues: [], preset: .warmAmberDefault)
            XCTFail("Cannot export over the source movie")
        } catch ExportDestination.ExportError.sourceCollision {}
        let started = expectation(description: "Writer has actually appended frames")
        started.assertForOverFulfill = false
        let job = Task {
            try await SubtitleBurner.burnHardSubtitlesNative(
                sourceVideoURL: input, outputVideoURL: output, cues: [], preset: .warmAmberDefault,
                onProgress: { _ in started.fulfill() }
            )
        }
        await fulfillment(of: [started], timeout: 10)
        job.cancel()
        do { _ = try await job.value; XCTFail("Cancellation must not publish") } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: input), sourceBytes)
        XCTAssertEqual(try Data(contentsOf: output), previous)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["previous.mp4", "test.mp4"])
    }

    func testVariableFrameSourceHasUniformOutputCadence() async throws {
        guard let ffmpeg = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("ffmpeg unavailable") }
        let folder = try fixtureDirectory()
        let input = folder.appendingPathComponent("vfr.mov")
        let output = folder.appendingPathComponent("cfr.mp4")
        let gen = try await ShellRunner.run(executable: ffmpeg, arguments: [
            "-nostdin", "-n", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=60:duration=4",
            "-vf", "select='if(lt(t,2),not(mod(n,2)),not(mod(n,5)))'", "-fps_mode", "vfr",
            "-c:v", "libx264", "-preset", "ultrafast", input.path
        ])
        XCTAssertEqual(gen.exitCode, 0)
        let result = try await SubtitleBurner.burnHardSubtitlesNative(
            sourceVideoURL: input, outputVideoURL: output, cues: [], preset: .warmAmberDefault
        )
        XCTAssertEqual(result.audioStrategy, "无音轨")
        func frameDeltas(_ url: URL) async throws -> Set<Int> {
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let track = try XCTUnwrap(tracks.first)
            let reader = try AVAssetReader(asset: asset)
            let stream = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            reader.add(stream)
            XCTAssertTrue(reader.startReading())
            var stamps: [Double] = []
            while let sample = stream.copyNextSampleBuffer() {
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                // Compressed tracks may also contain an empty edit marker with no PTS.
                guard pts.isNumeric, CMSampleBufferGetNumSamples(sample) > 0 else { continue }
                stamps.append(pts.seconds)
            }
            stamps.sort()
            XCTAssertGreaterThan(stamps.count, 50)
            return Set(zip(stamps, stamps.dropFirst()).map { Int((($1 - $0) * 1_000_000).rounded()) })
        }
        let source = try await frameDeltas(input)
        let delivery = try await frameDeltas(output)
        XCTAssertGreaterThan(source.count, 1)
        XCTAssertEqual(delivery.count, 1, "Unexpected variable output \(delivery)")
    }
}
