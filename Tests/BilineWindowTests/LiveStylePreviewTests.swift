#if BILINE_OFFLINE_TESTS
import AppKit
import AVFoundation
import XCTest
import BilineCore
@testable import Biline

final class LiveStylePreviewTests: XCTestCase {
    private let line = SubtitleCue(index: 2, startMs: 4_100, endMs: 7_600,
        sourceText: "Watch the warm bounce along the shadow edge.",
        targetText: "注意暗部边缘的暖色回光，它最像实拍。")

    /// Compare in uncompressed output coordinates. Compressed frames are
    /// deliberately not used for an exact pixel comparison.
    private func renderBytes(_ cue: SubtitleCue, input: WidthInputs, preview: StylePreviewImage?) throws -> Data {
        let w = input.width, h = input.height
        let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let ctx = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                           bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.itur_709)!,
                                           bitmapInfo: flags))
        ctx.clear(CGRect(origin: .zero, size: input.canvas))
        if let preview {
            var rect = preview.band
            rect.origin.y = input.canvas.height - preview.band.maxY
            ctx.setBlendMode(.copy)
            ctx.draw(preview.image, in: rect)
        } else {
            SubtitleFrameRenderer.drawCue(cue, in: ctx, canvasSize: input.canvas,
                                          preset: input.preset, mode: input.mode)
        }
        return Data(bytes: try XCTUnwrap(ctx.data), count: h * w * 4)
    }

    func testBandMatchesBurnerForPortraitLandscapeAndTrackVisibility() throws {
        for (w,h) in [(1920,1080), (540,960), (800,450), (322,182)] {
            for mode in [SubtitleExportMode.bilingual, .chineseOnly, .sourceOnly] {
                try autoreleasepool {
                    var p = BilineProject(title: "sample", width: w, height: h)
                    p.customStyle = w > h ? .warmAmberDefault : .verticalShortsPreset
                    p.customStyle.chineseTop.fontSizeAt1080p = 44.1
                    p.customStyle.chineseTop.outlineWidth = 3.7
                    p.customStyle.originalBottom.shadowDepth = 6
                    p.customStyle.lineSpacing = 19
                    p.customStyle.hasBackgroundBox = mode == .bilingual
                    p.customStyle.backgroundOpacity = 0.55
                    let input = WidthInputs(project: p, cues: [], mode: mode)
                    let rendered = try XCTUnwrap(StylePreviewImage.render(line, input: input))
                    XCTAssertEqual(rendered.canvas, input.canvas)
                    XCTAssertEqual(rendered.image.width, w)
                    XCTAssertLessThan(rendered.image.height, h)
                    let expected = try renderBytes(line, input: input, preview: nil)
                    let actual = try renderBytes(line, input: input, preview: rendered)
                    XCTAssertTrue(expected.contains(where: { $0 != 0 }))
                    XCTAssertTrue(actual == expected, "Pixel mismatch for \(w)x\(h) \(mode)")
                }
            }
        }
    }

    @MainActor
    func testSliderPublishesAtEachStepAndWritesOnlyOnRelease() throws {
        let db = try SQLiteStore(path: ":memory:")
        let p = BilineProject(title: "sample", durationSeconds: 18)
        let saved = try db.saveProjectSnapshot(p, cues: [line], creating: true)
        let state = AppState(initialProjectId: p.id, store: db)
        state.seek(toMs: 5_200)
        let before = state.cues
        state.beginStyleAdjustment()
        var sizes = [CGFloat]()
        for size in [44.1, 47.0, 50.0, 57.0] {
            state.editStyle(for: p.id) { $0.chineseTop.fontSizeAt1080p = size }
            let rendered = try XCTUnwrap(state.currentSubtitleImage)
            let metric = try XCTUnwrap(rendered.tracks.first(where: \.isChinese))
            XCTAssertEqual(metric.fontSize, size, accuracy: 0.01)
            sizes.append(metric.rendered)
            XCTAssertEqual(db.cueRevision(for: p.id), saved)
            XCTAssertTrue(rendered.image === state.currentSubtitleImage?.image)
        }
        XCTAssertTrue(zip(sizes, sizes.dropFirst()).allSatisfy { $0 < $1 })
        state.finishStyleAdjustment()
        let revision = db.cueRevision(for: p.id)
        XCTAssertNotEqual(saved, revision)
        state.finishStyleAdjustment()
        XCTAssertEqual(db.cueRevision(for: p.id), revision)
        XCTAssertEqual(try db.projectSnapshot(id: p.id).project.customStyle.chineseTop.fontSizeAt1080p, 57)
        XCTAssertEqual(state.cues, before)
        XCTAssertTrue(db.loadUsageRecords().isEmpty)
    }

    @MainActor
    func testConcurrentWriterWinsWhileDraggingAndLocalStyleCanBeSavedSeparately() throws {
        let db = try SQLiteStore(path: ":memory:")
        let p = BilineProject(title: "fixture")
        try db.saveProjectSnapshot(p, cues: [line], creating: true)
        let left = AppState(initialProjectId: p.id, store: db)
        let right = AppState(initialProjectId: p.id, store: db)
        left.beginStyleAdjustment()
        left.editStyle(for: p.id) { $0.chineseTop.fontSizeAt1080p = 41 }
        right.editStyle(for: p.id) { $0.chineseTop.fontSizeAt1080p = 62 }
        left.finishStyleAdjustment()
        XCTAssertEqual(left.saveProblem, .newer)
        XCTAssertTrue(left.protectsDraft)
        XCTAssertEqual(try db.projectSnapshot(id: p.id).project.customStyle.chineseTop.fontSizeAt1080p, 62)
        XCTAssertTrue(left.saveDraftAsCopy(title: "local"))
        XCTAssertEqual(left.activeProject?.customStyle.chineseTop.fontSizeAt1080p, 41)
        XCTAssertNotEqual(left.activeProject?.id, p.id)
        XCTAssertFalse(left.protectsDraft)
    }

    func testViewportUsesOutputPixelsAndAllowsInspectingTheEdges() {
        for canvas in [CGSize(width: 1920,height: 1080), CGSize(width: 540,height: 960),
                       CGSize(width: 3840,height: 2160)] {
            let viewport = CGSize(width: 412, height: 159)
            let full = StyleViewport(canvas: canvas, view: viewport, centerY: 480, zoom: .picture, displayScale: 2)
            XCTAssertLessThanOrEqual(full.picture.width, viewport.width + 0.001)
            XCTAssertLessThanOrEqual(full.picture.height, viewport.height + 0.001)
            let normal = StyleViewport(canvas: canvas, view: viewport, centerY: 480, zoom: .actual, displayScale: 2)
            XCTAssertEqual(normal.scale, 0.5)
            let zoomed = StyleViewport(canvas: canvas, view: viewport, centerY: 480, zoom: .double,
                                        displayScale: 2, pan: CGSize(width: 9999, height: -9999))
            XCTAssertEqual(zoomed.scale, 1)
            XCTAssertEqual(zoomed.picture.minX, 0, accuracy: 0.01)
            XCTAssertEqual(zoomed.picture.maxY, viewport.height, accuracy: 0.01)
            let first = StyleViewport(canvas: canvas, view: viewport, centerY: 320, zoom: .captions, displayScale: 1)
            let second = StyleViewport(canvas: canvas, view: viewport, centerY: 360, zoom: .captions, displayScale: 1)
            XCTAssertEqual(first.scale, second.scale)
            XCTAssertGreaterThanOrEqual(first.scale, full.scale)
            XCTAssertEqual(first.picture.midX, viewport.width / 2, accuracy: 0.001)
        }
    }

    @MainActor
    func testNoSubtitleInGapOrSampleTextCanChangeTheRealProject() throws {
        let db = try SQLiteStore(path: ":memory:")
        let p = BilineProject(title: "fixture", width: 1_000, height: 1_000, durationSeconds: 18)
        try db.saveProjectSnapshot(p, cues: [line], creating: true)
        let state = AppState(initialProjectId: p.id, store: db)
        let before = try db.projectSnapshot(id: p.id)
        state.seek(toMs: 2_000)
        XCTAssertEqual(StylePreviewSubject(state: state, sample: false).label, "选中 #1")
        state.seek(toMs: 5_200)
        XCTAssertEqual(StylePreviewSubject(state: state, sample: false).label, "当前 #1")
        let sample = StylePreviewSubject(state: state, sample: true)
        XCTAssertEqual(sample.label, "示例文字")
        XCTAssertNotEqual(sample.cue.id, line.id)
        XCTAssertEqual(state.videoPreviewAspect, 1)
        XCTAssertEqual(state.activeCueAtPlayhead?.id, line.id)
        XCTAssertEqual(try db.projectSnapshot(id: p.id).revision, before.revision)
        XCTAssertEqual(try db.projectSnapshot(id: p.id).cues, before.cues)
        state.cues = []
        XCTAssertEqual(StylePreviewSubject(state: state, sample: false).label, "示例文字")
    }

    func testFontAndWeightMenuChangeTheRealFaceWithoutChangingSize() throws {
        let style = SubtitleStylePreset.warmAmberDefault.chineseTop
        let family = try XCTUnwrap(StyleTypeface.chinese.first { $0.contains(style.fontName) })
        let regular = family.applying(to: style, weight: 400)
        XCTAssertEqual(regular.fontName, "PingFangSC-Regular")
        XCTAssertEqual(regular.fontWeight, 400)
        XCTAssertEqual(regular.fontSizeAt1080p, style.fontSizeAt1080p)
        XCTAssertEqual(family.applying(to: regular, weight: 600), style)
        for face in StyleTypeface.chinese + StyleTypeface.original {
            for value in face.availableWeights {
                let applied = face.applying(to: style, weight: value)
                XCTAssertEqual(face.weight(for: applied), value)
                XCTAssertEqual(applied.fontName, face.faces[value])
            }
        }
        var p = BilineProject(title: "font")
        let boldImage = try XCTUnwrap(StylePreviewImage.render(line, input: WidthInputs(project: p, cues: [], mode: .chineseOnly)))
        p.customStyle.chineseTop = regular
        let thinImage = try XCTUnwrap(StylePreviewImage.render(line, input: WidthInputs(project: p, cues: [], mode: .chineseOnly)))
        XCTAssertNotEqual(boldImage.image.dataProvider?.data as Data?, thinImage.image.dataProvider?.data as Data?)
    }

    @MainActor
    func testPreviewWindowStaysInsideScreenAndLeavesRoomForInspector() {
        for x in [-2000, 0, 1200] {
            let screen = CGRect(x: x, y: 25, width: 1440, height: 810)
            let owner = CGRect(x: x + 10, y: -12, width: 1300, height: 880)
            let result = StylePreviewWindow.placement(parent: owner, screen: screen)
            XCTAssertTrue(screen.contains(result))
            XCTAssertLessThanOrEqual(result.maxX, owner.maxX - 316)
        }
    }

    @MainActor
    func testHiddenPanelClosesAndReattachesWithoutTakingKeyboardOrSharingWindows() throws {
        _ = NSApplication.shared
        let db = try SQLiteStore(path: ":memory:")
        let state = AppState(store: db)
        let parent = NSWindow(contentRect: CGRect(x: 32, y: 32, width: 1280, height: 800),
                              styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: true)
        parent.isReleasedWhenClosed = false
        let window = StylePreviewWindow()
        defer { window.close() }
        XCTAssertFalse(parent.isVisible)
        window.detach(from: parent, state: state)
        let first = try XCTUnwrap(window.panel)
        XCTAssertFalse(first.isVisible)
        XCTAssertFalse(first.canBecomeKey)
        XCTAssertFalse(first.canBecomeMain)
        XCTAssertTrue(first.styleMask.contains(.resizable))
        XCTAssertTrue(first.parent === parent)
        window.detach(from: parent, state: state)
        XCTAssertTrue(window.panel === first)
        first.close()
        XCTAssertNil(first.parent)
        XCTAssertNil(first.contentView)
        XCTAssertFalse(window.detached)
        window.detach(from: parent, state: state)
        XCTAssertFalse(first === window.panel)
        window.close()
        XCTAssertTrue(parent.childWindows?.isEmpty ?? true)
        XCTAssertNil(window.panel)
        window.detach(from: parent, state: state)
        parent.close()
        XCTAssertFalse(window.detached)
        XCTAssertNil(window.panel)
    }

    @MainActor
    func testSwitchWhileDraggingCommitsOnlyOriginalProject() throws {
        let db = try SQLiteStore(path: ":memory:")
        let first = BilineProject(title: "first")
        let second = BilineProject(title: "second")
        try db.saveProjectSnapshot(first, cues: [line], creating: true)
        let untouched = try db.saveProjectSnapshot(second, cues: [line], creating: true)
        let state = AppState(initialProjectId: first.id, store: db)
        state.beginStyleAdjustment()
        state.editStyle(for: first.id) { $0.lineSpacing = 22 }
        XCTAssertTrue(state.openProject(second))
        state.editStyle(for: first.id) { $0.lineSpacing = 11 }
        state.finishStyleAdjustment()
        XCTAssertEqual(try db.projectSnapshot(id: first.id).project.customStyle.lineSpacing, 22)
        XCTAssertEqual(db.cueRevision(for: second.id), untouched)
        XCTAssertEqual(state.activeProject?.customStyle, second.customStyle)
        XCTAssertTrue(db.loadUsageRecords().isEmpty)
    }

    @MainActor
    func testSampledFrameDoesNotChangeWithStyleOrMovePlayhead() async throws {
        guard let ffmpeg = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("ffmpeg unavailable") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BilinePreview-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let clip = dir.appendingPathComponent("fixture.mp4")
        let result = try await ShellRunner.run(executable: ffmpeg, arguments: [
            "-n", "-nostdin", "-f", "lavfi", "-i", "testsrc2=s=320x180:r=24:d=8",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", clip.path
        ])
        XCTAssertEqual(result.exitCode, 0)
        let db = try SQLiteStore(path: ":memory:")
        let p = BilineProject(title: "sample", videoPath: clip.path, durationSeconds: 8)
        try db.saveProjectSnapshot(p, cues: [line], creating: true)
        let state = AppState(initialProjectId: p.id, store: db)
        for _ in 0..<100 where state.inspection == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        state.currentTimeMs = 5_200
        let a = try XCTUnwrap(StylePreviewSubject(state: state, sample: false).request)
        XCTAssertEqual(a.timeMs, 5_200)
        state.beginStyleAdjustment()
        state.editStyle(for: p.id) { $0.chineseTop.fontSizeAt1080p = 65 }
        XCTAssertEqual(a, StylePreviewSubject(state: state, sample: false).request)
        state.finishStyleAdjustment()
        let wasPlaying = state.player.rate
        let frame = try await a.read()
        XCTAssertEqual(frame.width, 320)
        XCTAssertEqual(frame.height, 180)
        XCTAssertEqual(state.player.rate, wasPlaying)
        XCTAssertTrue(state.player.isMuted)
        state.isPlaying = true
        state.currentTimeMs = 5_300
        let mid = StylePreviewSubject(state: state, sample: false)
        XCTAssertEqual(mid.request?.timeMs, 5_850)
        state.currentTimeMs = 6_400
        XCTAssertEqual(mid.request, StylePreviewSubject(state: state, sample: false).request)
        state.isPlaying = false
        state.currentTimeMs = 2_000
        XCTAssertNil(state.currentSubtitleImage)
        XCTAssertEqual(StylePreviewSubject(state: state, sample: false).label, "选中 #1")
        state.previewBackdrop = "dark"
        XCTAssertNil(StylePreviewSubject(state: state, sample: false).request)
        XCTAssertTrue(db.loadUsageRecords().isEmpty)
    }
}
#endif
