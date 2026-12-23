import Foundation
import XCTest
import AVFoundation
@testable import BilineCore

final class WidthReviewTests: XCTestCase {
    private func wide(locked: Bool = false, end: Int = 4_000) -> SubtitleCue {
        SubtitleCue(index:1,startMs:0,endMs:end,sourceText:"First half and second half",
                    targetText:String(repeating:"字幕需要保留", count:5),
                    isLocked:locked,polishNote:"手工审校",prePolishTargetText:"初译")
    }

    func testVerticalMixedTextMeasuredByBurnerAndOriginalUnchanged() async throws {
        let cue = wide()
        let p = BilineProject(title:"vertical",width:1_081,height:1_921)
        let input = WidthInputs(project:p,cues:[cue],mode:.bilingual)
        let audit = try await input.scan()
        XCTAssertEqual(input.width,1080)
        XCTAssertEqual(input.height,1920)
        XCTAssertEqual(audit.checkedTracks,2)
        let item = try XCTUnwrap(audit.entries.first)
        XCTAssertTrue(item.overflow)
        XCTAssertTrue(item.canFit)
        XCTAssertTrue(item.canSplit)
        XCTAssertEqual(audit.delivery(choices:[:]).remaining,1)
        let fitted = audit.delivery(choices:[cue.id:.fit])
        XCTAssertEqual(fitted.fitIDs,[cue.id])
        XCTAssertEqual(fitted.cues,[cue])
        XCTAssertEqual(fitted.remaining,0)
        let split = audit.delivery(choices:[cue.id:.split])
        XCTAssertEqual(split.cues.count,2)
        XCTAssertEqual(split.cues.map(\.targetText).joined(),cue.targetText)
        XCTAssertEqual(split.cues.map(\.sourceText).joined(separator:" "),cue.sourceText)
        XCTAssertEqual(split.cues.first?.startMs,cue.startMs)
        XCTAssertEqual(split.cues.last?.endMs,cue.endMs)
        XCTAssertTrue(split.fitIDs.isEmpty)
        XCTAssertEqual(audit.delivery(choices:[:]).cues,[cue])
        XCTAssertEqual(input.cues[0].prePolishTargetText,"初译")
    }

    func testLockedShortAndDisabledTracksAreHandledConservatively() async throws {
        let locked = wide(locked:true)
        let short = wide(end:800)
        let p = BilineProject(title:"narrow",width:1080,height:1920)
        let audit = try await WidthInputs(project:p,cues:[locked,short],mode:.chineseOnly).scan()
        XCTAssertEqual(audit.entries.count,2)
        XCTAssertFalse(audit.entries[0].canFit)
        XCTAssertTrue(audit.entries.allSatisfy { !$0.canSplit })
        XCTAssertEqual(audit.delivery(choices:[locked.id:.fit,short.id:.split]).cues,[locked,short])
        let source = try await WidthInputs(project:p,cues:[short],mode:.sourceOnly).scan()
        XCTAssertEqual(source.checkedTracks,1)
        XCTAssertTrue(source.entries.isEmpty)
        var off = p
        off.customStyle.chineseTop.enabled = false
        let hidden = try await WidthInputs(project:off,cues:[locked],mode:.chineseOnly).scan()
        XCTAssertEqual(hidden.checkedTracks,0)
        let subtitleOnly = try await WidthInputs(project:p,cues:[wide()],mode:.bilingual,burnsVideo:false).scan()
        XCTAssertFalse(try XCTUnwrap(subtitleOnly.entries.first).canFit)
    }

    func testLongScanVisitsLastCueAndCountsOncePerCue() async throws {
        let p = BilineProject(title:"long",width:1080,height:1920)
        var chain = (0..<1_000).map { i in
            SubtitleCue(index:i+1,startMs:i*2000,endMs:i*2000+1500,sourceText:"ok",targetText:"好")
        }
        let last = UUID()
        chain[999].id = last
        chain[999].sourceText = String(repeating:"W",count:60)
        chain[999].targetText = String(repeating:"中",count:48)
        let scan = try await WidthInputs(project:p,cues:chain,mode:.bilingual).scan()
        XCTAssertEqual(scan.checkedTracks,2_000)
        XCTAssertEqual(scan.entries.map(\.id),[last])
        XCTAssertEqual(scan.overflowCount,1)
    }

    func testOfflineFrameExtractionAndPlainFallbackAreLabelled() async throws {
        guard let binary = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("Requires ffmpeg") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("BilineWidth-\(UUID())")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer { try? FileManager.default.trashItem(at:folder,resultingItemURL:nil) }
        let src = folder.appendingPathComponent("fixture.mp4")
        let made = try await ShellRunner.run(executable:binary,arguments:[
            "-n","-nostdin","-f","lavfi","-i","color=c=0x283040:s=540x960:d=4:r=24","-c:v","libx264","-preset","ultrafast",src.path
        ])
        XCTAssertEqual(made.exitCode,0)
        let p = BilineProject(title:"native", videoPath:src.path,width:540,height:960)
        let cue = wide()
        let input = WidthInputs(project:p,cues:[cue],mode:.bilingual)
        let current = try await WidthPreview.render(cue:cue,input:input)
        let fitted = try await WidthPreview.render(cue:cue,input:input,fit:true)
        XCTAssertTrue(current.usedSource && fitted.usedSource)
        XCTAssertEqual(current.image.width,540)
        XCTAssertEqual(current.image.height,960)
        XCTAssertNotEqual(current.image.dataProvider?.data as Data?,fitted.image.dataProvider?.data as Data?)
        var other = p
        other.videoPath = nil
        let reference = try await WidthPreview.render(cue:cue,input:WidthInputs(project:other,cues:[cue],mode:.bilingual))
        XCTAssertFalse(reference.usedSource)
        XCTAssertNil(reference.actualTimeMs)
    }
}
