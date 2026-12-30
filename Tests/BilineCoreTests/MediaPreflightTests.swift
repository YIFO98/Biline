import Foundation
import XCTest
import AVFoundation
@testable import BilineCore

final class MediaPreflightTests: XCTestCase {
    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BilineDecode-\(UUID())")
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        addTeardownBlock { try? FileManager.default.trashItem(at:dir,resultingItemURL:nil) }
        return dir
    }

    private func generate(_ args: [String], _ url: URL) async throws {
        guard let path = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("Requires ffmpeg") }
        let result = try await ShellRunner.run(executable:path,arguments:["-n","-nostdin","-loglevel","error"]+args+[url.path])
        guard result.exitCode == 0 else { throw NSError(domain:"Fixture",code:Int(result.exitCode),userInfo:[
            NSLocalizedDescriptionKey: String(result.stderr.prefix(150))
        ]) }
    }

    func testTaggedPQAndP3RequireFreshConsentForEverySource() async throws {
        let dir = try folder()
        let input = dir.appendingPathComponent("main.mp4")
        let p3 = dir.appendingPathComponent("p3.mov")
        let pq = dir.appendingPathComponent("pq.mp4")
        let target = dir.appendingPathComponent("deliver.mp4")
        try await generate(["-f","lavfi","-i","smptehdbars=size=480x270:r=24:d=1","-c:v","libx264","-pix_fmt","yuv420p"],input)
        for (url,primary,transfer,matrix) in [(p3,"smpte432","iec61966-2-1","bt709"),(pq,"bt2020","smpte2084","bt2020nc")] {
            try await generate(["-i",input.path,"-c:v","copy","-color_primaries",primary,"-color_trc",transfer,
                                "-colorspace",matrix,"-movflags","+write_colr"],url)
        }
        let standard = try await MediaPreflight.inspect(input)
        XCTAssertTrue(standard.canBurn)
        XCTAssertNil(standard.audioChannels)
        XCTAssertFalse(standard.signal.requiresSDRConsent)
        let report = try await MediaPreflight.inspect(pq)
        let p3Report = try await MediaPreflight.inspect(p3)
        XCTAssertTrue(report.signal.isHDR)
        XCTAssertTrue(p3Report.signal.isWideGamut)
        XCTAssertFalse(p3Report.signal.isHDR)
        XCTAssertThrowsError(try report.validate(for:pq,consent:p3Report.consent))
        XCTAssertThrowsError(try report.validate(for:pq,consent:nil))
        try report.validate(for:pq,consent:report.consent)
        let sentinel = Data("preserve existing".utf8)
        try sentinel.write(to:target)
        do {
            _ = try await SubtitleBurner.burnHardSubtitlesNative(sourceVideoURL:pq,outputVideoURL:target,
                                                               cues:[],preset:.warmAmberDefault)
            XCTFail("Unconfirmed export")
        } catch MediaPreflightError.needsSDRConsent {}
        XCTAssertEqual(try Data(contentsOf:target),sentinel)
        do {
            _ = try await SubtitleBurner.burnHardSubtitlesNative(sourceVideoURL:pq,outputVideoURL:target,
                                                               cues:[],preset:.warmAmberDefault,sdrConsent:report.consent)
            XCTFail("SDR consent alone must never authorize overwriting an existing file")
        } catch ExportDestination.ExportError.existingFileCollision {}
        XCTAssertEqual(try Data(contentsOf:target),sentinel)
        let output = try await SubtitleBurner.burnHardSubtitlesNative(sourceVideoURL:pq,outputVideoURL:target,
                            cues:[],preset:.warmAmberDefault,sdrConsent:report.consent,allowOverwrite:true)
        XCTAssertGreaterThan(output.frameCount,0)
        let delivery = try await MediaPreflight.inspect(target)
        XCTAssertTrue(delivery.signal.label.contains("709"))
        XCTAssertFalse(delivery.signal.isHDR)
        try Data(contentsOf:p3).write(to:pq, options:.atomic)
        XCTAssertThrowsError(try report.validate(for:pq,consent:report.consent))
        let changed = try await MediaPreflight.inspect(pq)
        XCTAssertThrowsError(try changed.validate(for:pq,consent:report.consent))
    }

    func testVP9IsActuallyProbedAndHasActionableFailureIfUnsupported() async throws {
        let dir = try folder()
        let url = dir.appendingPathComponent("trial.mp4")
        let target = dir.appendingPathComponent("out.mp4")
        try await generate(["-f","lavfi","-i","testsrc2=size=480x270:r=24:d=1","-c:v","libvpx-vp9",
                            "-deadline","realtime","-cpu-used","8","-tag:v","vp09"],url)
        let probe = try await MediaProbeService.probeLocalVideo(videoURL:url)
        let result = try XCTUnwrap(probe.inspection)
        XCTAssertEqual(result.codec,"VP9")
        if result.canBurn {
            let r = try await SubtitleBurner.burnHardSubtitlesNative(sourceVideoURL:url,outputVideoURL:target,
                                cues:[],preset:.warmAmberDefault,sdrConsent:result.consent)
            XCTAssertGreaterThan(r.frameCount,0)
        } else {
            XCTAssertTrue(result.videoIssue?.contains("VP9") == true)
            XCTAssertThrowsError(try result.validate(for:url,consent:nil))
            do {
                _ = try await SubtitleBurner.burnHardSubtitlesNative(sourceVideoURL:url,outputVideoURL:target,
                                                                  cues:[],preset:.warmAmberDefault)
                XCTFail("Invalid source should be blocked")
            } catch {
                XCTAssertEqual((error as NSError).code,result.videoCode)
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:dir.path),["trial.mp4"])
        }
    }

    func testAudioOnlyAndNonlocalInputsAreRejected() async throws {
        let dir = try folder()
        let audio = dir.appendingPathComponent("tone.wav")
        try await generate(["-f","lavfi","-i","sine=duration=1"],audio)
        do { _ = try await MediaPreflight.inspect(audio); XCTFail() } catch MediaPreflightError.missingVideo {}
        let noFile = try XCTUnwrap(URL(string:"mock:unavailable"))
        do { _ = try await MediaPreflight.inspect(noFile); XCTFail() } catch let e as CocoaError {
            XCTAssertEqual(e.code,.fileReadUnsupportedScheme)
        }
    }

    func testHLGHighPrecisionAndUnknownMetadataAreDistinct() {
        let hlg = VideoSignal(primaries:"ITU_R_2020",transfer:"ITU_R_2100_HLG",bitDepth:10,hdrFlag:false)
        let high = VideoSignal(primaries:"ITU_R_709_2",transfer:nil,bitDepth:12,hdrFlag:false)
        let unmarked = VideoSignal(primaries:nil,transfer:nil,bitDepth:nil,hdrFlag:false)
        XCTAssertTrue(hlg.isHDR && hlg.requiresSDRConsent && hlg.label.contains("HLG"))
        XCTAssertTrue(high.requiresSDRConsent && !high.isHDR)
        XCTAssertFalse(unmarked.isHDR || unmarked.requiresSDRConsent)
        XCTAssertTrue(unmarked.label.contains("不完整"))
    }
}
