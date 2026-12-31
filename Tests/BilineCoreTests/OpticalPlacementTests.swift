import AVFoundation
import XCTest
@testable import BilineCore

final class OpticalPlacementTests: XCTestCase {
    private let pairs = [
        ("不！不！", "No! No!"), ("松手！", "Let go!"), ("蒂姆！", "Tim!"),
        ("太好了。", "Great."), ("主题", "theme")
    ]

    private var cues: [SubtitleCue] {
        pairs.enumerated().map { index, pair in
            SubtitleCue(index: index + 1, startMs: index * 500, endMs: index * 500 + 500,
                        sourceText: pair.1, targetText: pair.0)
        }
    }

    private var preset: SubtitleStylePreset {
        var style = SubtitleStylePreset.warmAmberDefault
        style.originalBottom.fontSizeAt1080p = 32
        return style
    }

    /// Locate the warm and white fills independently in actual pixels, without
    /// using the renderer’s calculated widths, font bearings or line heights.
    private func inkSpans(_ image: CGImage) throws -> (top: CGRect, bottom: CGRect) {
        let w = image.width, h = image.height
        let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let ctx = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: flags))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let bytes = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        var spans: [CGRect] = []
        for y in 0..<h {
            var lo = w, hi = -1
            for x in 0..<w {
                let i = (y * w + x) * 4
                // Chroma subsampling can turn the edges of amber glyphs white
                // on H.264. Segment luminance rows instead of comparing hue.
                guard bytes[i + 2] > 145, bytes[i + 1] > 115 else { continue }
                lo = min(lo, x)
                hi = max(hi, x)
            }
            if hi >= lo { spans.append(CGRect(x: lo, y: y, width: hi - lo + 1, height: 1)) }
        }
        func gap(_ index: Int) -> CGFloat { spans[index].minY - spans[index - 1].maxY }
        let split = try XCTUnwrap(spans.indices.dropFirst().max { gap($0) < gap($1) })
        let top = spans[..<split].reduce(CGRect.null) { $0.union($1) }
        let bottom = spans[split...].reduce(CGRect.null) { $0.union($1) }
        XCTAssertGreaterThan(gap(split), 5)
        XCTAssertGreaterThan(min(top.height, bottom.height), 12)
        return (top, bottom)
    }

    func testOpticalInkCentersMatchForBilingualPunctuation() throws {
        for (w,h) in [(1920,1080), (3840,2160)] {
            let project = BilineProject(title: "ink", width: w, height: h, customStyle: preset)
            let input = WidthInputs(project: project, cues: cues, mode: .bilingual)
            for cue in input.cues {
                let preview = try XCTUnwrap(StylePreviewImage.render(cue, input: input))
                let rows = try inkSpans(preview.image)
                print("INK preview", w, cue.targetText, rows.top.midX, rows.bottom.midX,
                      "delta", rows.top.midX - rows.bottom.midX)
                XCTAssertEqual(rows.top.midX, rows.bottom.midX, accuracy: 1.5, cue.targetText)
                XCTAssertEqual(rows.top.midX, input.canvas.width / 2, accuracy: 1.5)
                XCTAssertEqual(rows.bottom.midX, input.canvas.width / 2, accuracy: 1.5)
            }
        }
    }

    func testInkEdgesFollowAnchorsWithOffsetAndBackground() throws {
        for alignment in SubtitleHorizontalAlignment.allCases {
            var style = preset
            style.horizontalAlignment = alignment
            style.horizontalOffsetAt1080p = alignment == .trailing ? -48 : 48
            style.hasBackgroundBox = true
            style.backgroundOpacity = 0.78
            let cue = cues[0]
            let project = BilineProject(title: "anchor", width: 1080, height: 1920, customStyle: style)
            let input = WidthInputs(project: project, cues: [cue], mode: .bilingual)
            let preview = try XCTUnwrap(StylePreviewImage.render(cue, input: input))
            let rows = try inkSpans(preview.image)
            XCTAssertEqual(preview.tracks.count, 2)
            for (ink, track) in zip([rows.top, rows.bottom], preview.tracks) {
                XCTAssertEqual(ink.minX, track.originX, accuracy: 1.5)
                XCTAssertEqual(ink.maxX, track.originX + track.contentWidth, accuracy: 1.5)
            }
            let bytes = try XCTUnwrap(preview.image.dataProvider?.data) as Data
            let y = Int(preview.centerY - preview.band.minY)
            let xs = (0..<preview.image.width).filter { bytes[y * preview.image.bytesPerRow + $0 * 4 + 3] > 120 }
            XCTAssertEqual(CGFloat(try XCTUnwrap(xs.first)), min(rows.top.minX, rows.bottom.minX) - 14, accuracy: 1.5)
            XCTAssertEqual(CGFloat(try XCTUnwrap(xs.last)) + 1, max(rows.top.maxX, rows.bottom.maxX) + 14, accuracy: 1.5)
        }
    }

    func testInvisiblePunctuationSpaceCannotCauseFalseShrinkOrSplit() async throws {
        var style = preset
        style.sideMarginRatio = 0.45 // 192 px of safe width
        var cue = cues[0]
        cue.endMs = 3_000
        let project = BilineProject(title: "narrow", width: 1920, height: 1080, customStyle: style)
        let input = WidthInputs(project: project, cues: [cue], mode: .bilingual)
        let advance = SegmentationAndQC.measureTextWidth(cue.targetText, style: style.chineseTop,
                                                        videoWidth: 1920, videoHeight: 1080)
        XCTAssertGreaterThan(advance, input.safeWidth)
        let top = try XCTUnwrap(input.measure(cue).first)
        XCTAssertLessThan(top.original, input.safeWidth)
        XCTAssertEqual(top.sizeRatio, 1)
        let audit = try await input.scan()
        XCTAssertTrue(audit.entries.isEmpty)
        XCTAssertEqual(SegmentationAndQC.evaluateQC(cues: [cue], preset: style).summary.zhTooLongCount, 0)
        let parts = SegmentationAndQC.splitAllOverlongCues([cue], preset: style, videoWidth: 1920, videoHeight: 1080)
        XCTAssertEqual(parts.count, 1)
    }

    func testEmptyAndWhitespaceOnlyLinesUseTheTypographicFallback() {
        for text in ["", "   ", "　"] {
            let line = SubtitleFrameRenderer.lineLayout(text, style: preset.chineseTop, scale: 1,
                                                         maxWidth: 1920, fit: false)
            XCTAssertTrue(line.opticalWidth.isFinite)
            XCTAssertEqual(line.opticalMinX, 0)
            XCTAssertEqual(line.opticalWidth, line.typographicWidth)
        }
    }

    func testMergeWidthMatchesReviewWhenTracksAreSwapped() throws {
        let a = SubtitleCue(index: 1, startMs: 0, endMs: 500, sourceText: "Let", targetText: "松")
        let b = SubtitleCue(index: 2, startMs: 540, endMs: 1200, sourceText: "go!", targetText: "手！")
        for swapped in [false, true] {
            var style = preset
            style.swapTrackOrder = swapped
            let candidate = try XCTUnwrap(SmartCueMerger.recommendMerges(cues: [a, b], preset: style).first)
            let project = BilineProject(title: "merge", customStyle: style)
            let merged = SmartCueMerger.mergePair(a, b)
            let input = WidthInputs(project: project, cues: [merged], mode: .bilingual)
            let measured = try XCTUnwrap(input.measure(merged).map(\.original).max())
            XCTAssertEqual(candidate.maxTrackWidthRatio, measured / input.safeWidth, accuracy: 0.0001)
        }
    }

#if BILINE_OFFLINE_TESTS
    func testNativeBurnMatchesOpticalPreviewOnEveryPair() async throws {
        guard let binary = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("Requires ffmpeg") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("BilineInk-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.trashItem(at: folder, resultingItemURL: nil) }
        let source = folder.appendingPathComponent("black.mp4")
        let target = folder.appendingPathComponent("burned.mp4")
        let made = try await ShellRunner.run(executable: binary, arguments: [
            "-nostdin", "-n", "-f", "lavfi", "-i", "color=black:s=1920x1080:r=24:d=2.5",
            "-an", "-c:v", "libx264", "-threads", "2", "-pix_fmt", "yuv420p", source.path
        ])
        XCTAssertEqual(made.exitCode, 0)
        let project = BilineProject(title: "burn", width: 1920, height: 1080, customStyle: preset)
        let input = WidthInputs(project: project, cues: cues, mode: .bilingual)
        let encoded = try await SubtitleBurner.burnHardSubtitlesNative(
            sourceVideoURL: source, outputVideoURL: target, cues: input.cues, preset: preset, codec: .h264)
        XCTAssertEqual(encoded.frameCount, 60)
        let reader = AVAssetImageGenerator(asset: AVURLAsset(url: target))
        reader.requestedTimeToleranceBefore = .zero
        reader.requestedTimeToleranceAfter = .zero
        for cue in input.cues {
            let frame = try await reader.image(at: CMTime(value: Int64(cue.startMs + 250), timescale: 1000))
            let preview = try XCTUnwrap(StylePreviewImage.render(cue, input: input))
            let rows = try inkSpans(XCTUnwrap(frame.image.cropping(to: preview.band)))
            let expected = try inkSpans(preview.image)
            print("INK H264", frame.image.width, cue.targetText, rows.top.midX, rows.bottom.midX,
                  "delta", rows.top.midX - rows.bottom.midX)
            XCTAssertEqual(rows.top.midX, rows.bottom.midX, accuracy: 1.5, cue.targetText)
            XCTAssertEqual(rows.top.midX, expected.top.midX, accuracy: 1.5)
            XCTAssertEqual(rows.bottom.midX, expected.bottom.midX, accuracy: 1.5)
        }
    }
#endif
}
