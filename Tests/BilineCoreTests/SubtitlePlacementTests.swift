import XCTest
import AVFoundation
import Foundation
@testable import BilineCore

final class SubtitlePlacementTests: XCTestCase {
    private let short = SubtitleCue(index: 1, startMs: 100, endMs: 1_500,
                                    sourceText: "Short", targetText: "水平位置检查")
    private let directions: [SubtitleHorizontalAlignment] = [.leading,.center,.trailing]

    func testLegacyProjectAndPresetDecodeAndClampedRoundTrip() throws {
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        var preset = SubtitleStylePreset.verticalShortsPreset
        preset.name = "自定义旧预设"
        preset.chineseTop.fontSizeAt1080p = 44.1
        let project = BilineProject(title: "old", customStyle: preset)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(project)) as? [String: Any])
        var old = try XCTUnwrap(json["customStyle"] as? [String: Any])
        old.removeValue(forKey: "horizontalAlignment")
        old.removeValue(forKey: "horizontalOffsetAt1080p")
        json["customStyle"] = old
        let loaded = try decoder.decode(BilineProject.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(loaded.customStyle, preset)
        XCTAssertEqual(loaded.customStyle.horizontalAlignment, .center)
        XCTAssertEqual(loaded.customStyle.horizontalOffsetAt1080p, 0)
        old["horizontalAlignment"] = "trailing"
        old["horizontalOffsetAt1080p"] = 1_234.0
        let migrated = try decoder.decode(SubtitleStylePreset.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(migrated.horizontalAlignment, .trailing)
        XCTAssertEqual(migrated.horizontalOffsetAt1080p, 300)
        for alignment in directions {
            for x in [-330.0,-48.0,0.0,188.0,480.0] {
                preset.horizontalAlignment = alignment
                preset.horizontalOffsetAt1080p = x
                XCTAssertEqual(preset.horizontalOffsetAt1080p, min(300,max(-300,x)))
                XCTAssertEqual(try decoder.decode(SubtitleStylePreset.self,from:encoder.encode(preset)),preset)
            }
        }
        preset.horizontalOffsetAt1080p = .infinity
        XCTAssertEqual(preset.horizontalOffsetAt1080p,0)
    }

    func testActualLineOriginsUseSameAnchorForUnequalTracks() throws {
        for size in [(1920,1080),(3840,2160),(540,960)] {
            let (w,h) = size
            var project = BilineProject(title:"test", width:w,height:h)
            for direction in directions {
                for x in [-48.0,0.0,48.0] {
                    project.customStyle.horizontalAlignment = direction
                    project.customStyle.horizontalOffsetAt1080p = x
                    let input = WidthInputs(project:project,cues:[short],mode:.bilingual)
                    let metrics = input.measure(short)
                    XCTAssertEqual(metrics.count,2)
                    let dx = x * Double(min(w,h)) / 1080
                    let side = Double(w) * project.customStyle.sideMarginRatio
                    for row in metrics {
                        let expected: CGFloat
                        switch direction {
                        case .leading: expected = side + dx
                        case .center: expected = (CGFloat(w)-row.contentWidth)/2 + dx
                        case .trailing: expected = CGFloat(w) - side - row.contentWidth + dx
                        }
                        XCTAssertEqual(row.originX, expected, accuracy:0.0001)
                    }
                    let image = try XCTUnwrap(StylePreviewImage.render(short,input:input))
                    let a = try XCTUnwrap(metrics.map(\.originX).min())
                    let b = try XCTUnwrap(metrics.map { $0.originX+$0.contentWidth }.max())
                    XCTAssertEqual(image.centerX,(a+b)/2,accuracy:0.0001)
                }
            }
        }
    }

    func testASSAnchorsNonnegativeMarginsAndExtremeOffsets() throws {
        for (w,h) in [(1920,1080),(540,960)] {
            for (index,dir) in directions.enumerated() {
                for x in [-300.0,-48.0,0,48.0,300.0] {
                    var style = SubtitleStylePreset.warmAmberDefault
                    style.horizontalAlignment = dir
                    style.horizontalOffsetAt1080p = x
                    let ass = SubtitleCodec.exportASS(cues:[short],preset:style,videoWidth:w,videoHeight:h)
                    let styles = ass.components(separatedBy:"\n").filter { $0.hasPrefix("Style: ") }
                    XCTAssertEqual(styles.count,2)
                    let base = Int((Double(w)*style.sideMarginRatio).rounded())
                    let dx = Int((x*Double(min(w,h))/1080).rounded())
                    for line in styles {
                        let cols = line.split(separator:",",omittingEmptySubsequences:false)
                        XCTAssertEqual(cols.count,23)
                        guard cols.count == 23 else { continue }
                        let l = try XCTUnwrap(Int(cols[19])), r = try XCTUnwrap(Int(cols[20]))
                        XCTAssertEqual(Int(cols[18]),index+1)
                        XCTAssertGreaterThanOrEqual(l,0)
                        XCTAssertGreaterThanOrEqual(r,0)
                        switch dir {
                        case .leading: XCTAssertEqual(l,max(0,base+dx))
                        case .center: XCTAssertEqual(l-r,2*dx)
                        case .trailing: XCTAssertEqual(r,max(0,base-dx))
                        }
                        if dx == 0 { XCTAssertEqual(l,base); XCTAssertEqual(r,base) }
                    }
                    let outside = (dir == .leading && base+dx < 0) || (dir == .trailing && base-dx < 0)
                    XCTAssertEqual(ass.contains("\\pos("),outside)
                    if outside {
                        let anchor = dir == .leading ? base+dx : w-base+dx
                        XCTAssertEqual(ass.components(separatedBy:"\\pos(\(anchor),").count,3)
                    }
                    let parsed = try XCTUnwrap(SubtitleCodec.parseASS(ass).cues.first)
                    XCTAssertEqual(parsed.targetText,short.targetText)
                    XCTAssertEqual(parsed.sourceText,short.sourceText)
                }
            }
        }
    }

    func testSingleSideOverflowIncludesShortCuesAndCannotBeFixedByShrinkingAnOutsideAnchor() async throws {
        for dir in directions {
            var p = BilineProject(title:"offset")
            p.customStyle.horizontalAlignment = dir
            let atZero = WidthInputs(project:p,cues:[short],mode:.bilingual)
            let clean = try await atZero.scan()
            XCTAssertEqual(clean.overflowCount,0)
            if dir == .center { continue }
            p.customStyle.horizontalOffsetAt1080p = dir == .leading ? -48 : 48
            let input = WidthInputs(project:p,cues:[short],mode:.bilingual)
            let audit = try await input.scan()
            let problem = try XCTUnwrap(audit.entries.first)
            XCTAssertEqual(audit.overflowCount,1)
            XCTAssertFalse(problem.canFit)
            XCTAssertFalse(problem.canSplit)
            for row in problem.tracks {
                XCTAssertLessThan(row.rendered,row.available)
                XCTAssertEqual(row.leftOverflow,dir == .leading ? 48 : 0,accuracy:0.001)
                XCTAssertEqual(row.rightOverflow,dir == .trailing ? 48 : 0,accuracy:0.001)
            }
            XCTAssertEqual(audit.delivery(choices:[short.id:.fit]).remaining,1)
        }
    }

    func testCenterShiftReducesOnlyExplicitFitAndPreservesOneSidedWarning() async throws {
        var p = BilineProject(title:"center")
        var cue = short
        cue.targetText = String(repeating:"宽",count:25)
        for x in [-300.0,300.0] {
            p.customStyle.horizontalOffsetAt1080p = x
            let input = WidthInputs(project:p,cues:[cue],mode:.chineseOnly)
            let audit = try await input.scan()
            let entry = try XCTUnwrap(audit.entries.first)
            let detail = try XCTUnwrap(entry.tracks.first)
            XCTAssertTrue(entry.overflow)
            XCTAssertLessThan(detail.rendered,detail.available)
            XCTAssertEqual(detail.leftOverflow > 0,x<0)
            XCTAssertEqual(detail.rightOverflow > 0,x>0)
            XCTAssertEqual(detail.sizeRatio,1,accuracy:0.0001)
            XCTAssertTrue(entry.canFit)
            XCTAssertFalse(try XCTUnwrap(entry.fitted.first).overflows)
            XCTAssertEqual(audit.delivery(choices:[cue.id:.fit]).remaining,0)
        }
    }

    func testLoupeFollowsRealPositionAndClampsItsGuideLines() async throws {
        var centers = [CGFloat]()
        for alignment in directions {
            var p = BilineProject(title:"loupe")
            p.customStyle.horizontalAlignment = alignment
            let input = WidthInputs(project:p,cues:[short],mode:.bilingual)
            let preview = try await WidthPreview.render(cue:short,input:input)
            let rect = preview.subtitleCrop(for:input)
            let center = preview.textBounds.midX * CGFloat(preview.image.width) / input.canvas.width
            XCTAssertTrue(rect.minX <= center && center <= rect.maxX)
            XCTAssertLessThanOrEqual(rect.maxX,CGFloat(preview.image.width))
            XCTAssertGreaterThanOrEqual(rect.minX,0)
            XCTAssertTrue(preview.guideFractions(for:input,magnified:true).allSatisfy { (0...1).contains($0) })
            XCTAssertEqual(preview.subtitleRegion(for:input).width,Int(rect.width))
            centers.append(rect.midX)
        }
        XCTAssertTrue(centers[0] < centers[1] && centers[1] < centers[2])
    }
}

#if BILINE_OFFLINE_TESTS
extension SubtitlePlacementTests {
    func testBackgroundFollowsTheWidestLineAtEachAnchor() throws {
        for direction in directions {
            var p = BilineProject(title:"box")
            p.customStyle.horizontalAlignment = direction
            p.customStyle.horizontalOffsetAt1080p = direction == .trailing ? -48 : 48
            p.customStyle.hasBackgroundBox = true
            p.customStyle.backgroundOpacity = 0.75
            let input = WidthInputs(project:p,cues:[short],mode:.bilingual)
            let frame = try XCTUnwrap(StylePreviewImage.render(short,input:input))
            let image = frame.image
            let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
            let longest = try XCTUnwrap(frame.tracks.max(by: { $0.contentWidth < $1.contentWidth }))
            let y = Int(frame.centerY-frame.band.minY)
            let xs = (0..<image.width).filter { bytes[y * image.bytesPerRow + $0 * 4 + 3] > 120 }
            XCTAssertEqual(CGFloat(try XCTUnwrap(xs.first)),longest.originX-14,accuracy:1.5)
            XCTAssertEqual(CGFloat(try XCTUnwrap(xs.last))+1,longest.originX+longest.contentWidth+14,accuracy:1.5)
        }
    }

    /// Extract the two bright rows from an otherwise black image. Hue alone
    /// is unreliable after 4:2:0 sampling, so separate rows by luminance.
    private func brightRows(in image: CGImage, canvas: CGSize, band: CGRect? = nil) throws -> [CGRect] {
        let w = Int(canvas.width), h = Int(canvas.height)
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let ctx = try XCTUnwrap(CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,
                                          space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:info))
        ctx.setFillColor(CGColor(gray:0,alpha:1))
        ctx.fill(CGRect(origin:.zero,size:canvas))
        var rect = band ?? CGRect(origin:.zero,size:canvas)
        rect.origin.y = canvas.height-rect.maxY
        ctx.draw(image,in:rect)
        let data = try XCTUnwrap(ctx.data).assumingMemoryBound(to:UInt8.self)
        var lines = [CGRect]()
        for y in h/2..<h {
            var low = w, high = -1
            for x in 0..<w {
                let k = (y*w+x)*4
                let luma = Int(data[k+2])*2126 + Int(data[k+1])*7152 + Int(data[k])*722
                if luma > 1_650_000 { low = min(low,x); high = max(high,x) }
            }
            if high < low { continue }
            let segment = CGRect(x:low,y:y,width:high-low+1,height:1)
            if let previous = lines.last, previous.maxY == CGFloat(y) {
                lines[lines.count-1] = previous.union(segment)
            } else {
                lines.append(segment)
            }
        }
        return lines
    }

    func testPreviewAndNativeH264BothTracksAcrossNinePositions() async throws {
        guard let binary = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("ffmpeg unavailable") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("BilineNine-\(UUID())")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer { try? FileManager.default.trashItem(at:folder,resultingItemURL:nil) }
        let source = folder.appendingPathComponent("black.mp4")
        let made = try await ShellRunner.run(executable:binary,arguments:[
            "-nostdin","-n","-f","lavfi","-i","color=black:s=1280x720:r=24:d=1",
            "-an","-c:v","libx264","-threads","2","-pix_fmt","yuv420p",source.path
        ])
        XCTAssertEqual(made.exitCode,0)
        for dir in directions {
            var baseline = [CGRect]()
            for x in [0.0,-48.0,48.0] {
                var p = BilineProject(title:"test",width:1280,height:720)
                p.customStyle.horizontalAlignment = dir
                p.customStyle.horizontalOffsetAt1080p = x
                let input = WidthInputs(project:p,cues:[short],mode:.bilingual)
                let overlay = try XCTUnwrap(StylePreviewImage.render(short,input:input))
                let intended = try brightRows(in:overlay.image,canvas:input.canvas,band:overlay.band)
                let target = folder.appendingPathComponent("\(dir.rawValue)-\(Int(x)).mp4")
                let done = try await SubtitleBurner.burnHardSubtitlesNative(
                    sourceVideoURL:source,outputVideoURL:target,cues:[short],preset:p.customStyle,
                    mode:.bilingual,codec:.h264)
                XCTAssertEqual(done.frameCount,24)
                let reader = AVAssetImageGenerator(asset:AVURLAsset(url:target))
                reader.requestedTimeToleranceAfter = .zero
                reader.requestedTimeToleranceBefore = .zero
                let sample = try await reader.image(at:CMTime(value:12,timescale:24))
                let actual = try brightRows(in:sample.image,canvas:input.canvas)
                XCTAssertEqual(intended.count,2)
                XCTAssertEqual(actual.count,2)
                guard actual.count == 2, intended.count == 2 else { return }
                if x == 0 { baseline = actual }
                var error: CGFloat = 0
                for (i, row) in actual.enumerated() {
                    let target = intended[i]
                    error = max(error,abs(row.minX-target.minX),abs(row.minY-target.minY),
                                abs(row.maxX-target.maxX),abs(row.maxY-target.maxY))
                    XCTAssertEqual(row.minX-baseline[i].minX,CGFloat(x)*720/1080,accuracy:2)
                    XCTAssertEqual(row.minY,baseline[i].minY,accuracy:1)
                }
                XCTAssertLessThanOrEqual(error,2)
                print("PLACEMENT",dir.rawValue,Int(x),"preview",intended,"H264",actual,"maxDelta",error)
            }
        }
    }
}
#endif
