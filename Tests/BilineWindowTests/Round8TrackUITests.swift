#if BILINE_OFFLINE_TESTS
import Foundation
import XCTest
@testable import BilineCore
@testable import Biline

/// The sheet must count the rows it will deliver, not raw manuscript rows or
/// unreviewed width measurements. All fixtures are synthetic, with no media I/O.
final class Round8TrackUITests: XCTestCase {
    private static func rows() -> [SubtitleCue] {
        (1...7).map { i in
            SubtitleCue(index: i, startMs: (i - 1) * 1100, endMs: i * 1100 - 100,
                        sourceText: "Source \(i)", targetText: i <= 5 ? "译文 \(i)" : "")
        }
    }

    private static func resolve(_ cues: [SubtitleCue], project: BilineProject, mode: SubtitleExportMode,
                                video: Bool, ass: Bool) -> TaskLifecycleGuards.SubtitleDelivery {
        TaskLifecycleGuards.resolveDelivery(
            cues: cues, preset: project.customStyle, mode: mode, includesVideo: video, includeASS: ass,
            mediaDurationSeconds: project.durationSeconds, mediaFPS: project.fps
        )
    }

    private static func checkSheet(
        _ output: TaskLifecycleGuards.SubtitleDelivery, project: BilineProject, input: [SubtitleCue],
        count: Int, lines: Int, label: String, video: Bool, ass: Bool,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let report = ExportPreflightInspector.evaluate(
            project: project, cues: input, mode: output.mode, media: nil, widthOverflowCount: 0,
            trashOriginalAfterBurn: false, delivery: output
        )
        XCTAssertEqual(report.renderedVisibleCueCount, count, file: file, line: line)
        XCTAssertEqual(output.cues.count, count, file: file, line: line)
        XCTAssertEqual(output.widthCheckTitle, "整片宽度预检 · \(count) 句 · \(lines) 行", file: file, line: line)
        XCTAssertEqual(output.subtitleButtonTitle, "立即导出字幕（\(count) 句 · $0）", file: file, line: line)
        XCTAssertEqual(output.savePanelSummary, "\(label) · \(count) 句", file: file, line: line)
        let formats = SubtitleCodec.OutputFormat.selected(ass: ass, srt: true, vtt: true, txt: true)
        let shown = output.descriptors(videoFileName: video ? "movie.mp4" : nil, formats: formats, subtitleBaseName: "movie")
        let publicPlan = TaskLifecycleGuards.describeExportDeliverables(
            includesVideo: video, videoFileName: video ? "movie.mp4" : nil, includeASS: ass,
            includeSRT: true, includeVTT: true, includeTXT: true, subtitleBaseName: "movie",
            cues: input, preset: project.customStyle, mode: output.mode,
            mediaDurationSeconds: project.durationSeconds, mediaFPS: project.fps
        )
        XCTAssertEqual(shown, publicPlan, file: file, line: line)
        XCTAssertEqual(shown.count, formats.count + (video ? 1 : 0), file: file, line: line)
        for item in shown {
            XCTAssertEqual(item.displayTrackLabel, label, file: file, line: line)
            XCTAssertEqual(item.summaryText, "\(item.fileName)（\(label) · \(count) 条）", file: file, line: line)
        }
        for format in [SubtitleCodec.OutputFormat.srt, .vtt] {
            let rendered = SubtitleCodec.serialize(format, delivery: output, project: project)
            XCTAssertEqual(rendered.components(separatedBy: " --> ").count - 1, count, file: file, line: line)
        }
    }

    @MainActor
    func testHiddenSourceFiveFromSevenAcrossWidthButtonFooterAndSavePanel() async throws {
        var style = SubtitleStylePreset.warmAmberDefault
        style.originalBottom.enabled = false
        let project = BilineProject(title: "counter", durationSeconds: 15, customStyle: style)
        let input = WidthInputs(project: project, cues: Self.rows(), mode: .bilingual, burnsVideo: false)
        let review = ExportWidthReview()
        await review.scan(input)
        let reviewed = try XCTUnwrap(review.reviewed(input))
        XCTAssertEqual(reviewed.cues.count, 7, "The raw review must preserve hidden source rows")
        for video in [false, true] {
            let selected = Self.resolve(reviewed.cues, project: project, mode: .bilingual, video: video, ass: true)
            Self.checkSheet(selected, project: project, input: reviewed.cues, count: 5, lines: 5,
                            label: "仅可见译文上轨", video: video, ass: true)
            let ass = SubtitleCodec.serialize(.ass, delivery: selected, project: project)
            XCTAssertEqual(ass.components(separatedBy: "Dialogue:").count - 1, 5)
            XCTAssertFalse(ass.contains("Source"))
        }
        let backup = Self.resolve(reviewed.cues, project: project, mode: .bilingual, video: false, ass: false)
        Self.checkSheet(backup, project: project, input: reviewed.cues, count: 7, lines: 12,
                        label: "独立纯文本（译文和原文）", video: false, ass: false)
        let txt = SubtitleCodec.serialize(.txt, delivery: backup, project: project)
        XCTAssertEqual(txt.split(separator: "\n").count, 12)
        XCTAssertTrue(txt.contains("Source 7"))
        XCTAssertEqual(input.cues, reviewed.cues)
    }

    func testMonoLabelsFollowProjectOrderWhileRenderingAndTextRemainUnchanged() throws {
        let rows = Self.rows()
        for mode: SubtitleExportMode in [.chineseOnly, .sourceOnly] {
            let translated = mode == .chineseOnly
            let count = translated ? 5 : 7
            var reference: [String] = []
            for swapped in [false, true] {
                var style = SubtitleStylePreset.warmAmberDefault
                style.swapTrackOrder = swapped
                let project = BilineProject(title: "mono", durationSeconds: 15, customStyle: style)
                let selected = Self.resolve(rows, project: project, mode: mode, video: true, ass: true)
                let name = translated ? (swapped ? "译文下轨" : "译文上轨") : (swapped ? "原文上轨" : "原文下轨")
                Self.checkSheet(selected, project: project, input: rows, count: count, lines: count,
                                label: "仅可见" + name, video: true, ass: true)
                let input = WidthInputs(project: project, cues: rows, mode: mode)
                let metrics = try XCTUnwrap(input.measure(rows[0]).first)
                XCTAssertEqual(input.projectTrackName(for: metrics), name)
                let visible = input.displayedLines(rows[0])
                XCTAssertEqual(visible.topText, translated ? "译文 1" : "")
                XCTAssertEqual(visible.bottomText, translated ? "" : "Source 1")
                let formats = SubtitleCodec.OutputFormat.selected(ass: true, srt: true, vtt: true, txt: true)
                let payloads = formats.map { SubtitleCodec.serialize($0, delivery: selected, project: project) }
                if swapped { XCTAssertEqual(payloads, reference) } else { reference = payloads }
                let backup = Self.resolve(rows, project: project, mode: mode, video: false, ass: false)
                XCTAssertEqual(backup.entryCount, count)
                XCTAssertFalse(backup.savePanelSummary.contains("上轨"))
                XCTAssertFalse(backup.savePanelSummary.contains("下轨"))
            }
        }
    }

    @MainActor
    func testReviewedSplitAndClippedRowsDriveCountsWithoutChangingSource() async throws {
        let p = BilineProject(title: "split", width: 640, height: 360, fps: 24, durationSeconds: 2)
        let row = SubtitleCue(index: 1, startMs: 0, endMs: 1960, sourceText: "Hidden draft Hidden draft",
                              targetText: String(repeating: "实测拆句字幕", count: 8))
        var late = row
        late.id = UUID()
        late.index = 2
        late.startMs = 2900
        late.endMs = 4860
        let rows = [row, late]
        let input = WidthInputs(project: p, cues: rows, mode: .bilingual)
        let review = ExportWidthReview()
        await review.scan(input)
        let audit = try XCTUnwrap(review.audit)
        XCTAssertEqual(audit.entries.map(\.id), [row.id], "Off-clip overflow cannot affect a video export")
        let before = Self.resolve(rows, project: p, mode: .bilingual, video: true, ass: false)
        Self.checkSheet(before, project: p, input: rows, count: 1, lines: 2,
                        label: "可见双轨（译文上/原文下）", video: true, ass: false)
        let parent = try XCTUnwrap(audit.entries.first { $0.canSplit })
        review.accept(.split, for: parent)
        let after = try XCTUnwrap(review.reviewed(input))
        XCTAssertEqual(after.splitCount, 1)
        let selected = Self.resolve(after.cues, project: p, mode: .bilingual, video: true, ass: true)
        Self.checkSheet(selected, project: p, input: after.cues, count: 2, lines: 4,
                        label: "可见双轨（译文上/原文下）", video: true, ass: true)
        XCTAssertEqual(selected.cues.map(\.targetText).joined(), row.targetText)
        XCTAssertTrue(selected.cues.allSatisfy { $0.endMs <= 1960 })
        XCTAssertEqual(input.cues, rows)
        review.accept(.original, for: parent)
        let restored = try XCTUnwrap(review.reviewed(input))
        XCTAssertEqual(restored.cues, rows)
        let backup = Self.resolve(restored.cues, project: p, mode: .bilingual, video: false, ass: false)
        XCTAssertEqual(backup.entryCount, 2)
        XCTAssertEqual(backup.cues.last?.id, late.id)
    }

    func testSwapAndDisabledPhysicalTrackDoNotRevealHiddenTextInWidthReview() async throws {
        let rows = Self.rows()
        for swap in [false, true] {
            for showTop in [false, true] {
                var p = BilineProject(title: "switches", durationSeconds: 15)
                p.customStyle.swapTrackOrder = swap
                p.customStyle.chineseTop.enabled = showTop
                p.customStyle.originalBottom.enabled = !showTop
                let source = swap == showTop
                let name = (source ? "原文" : "译文") + (showTop ? "上轨" : "下轨")
                let input = WidthInputs(project: p, cues: rows, mode: .bilingual)
                let scan = try await input.scan()
                let count = source ? 7 : 5
                XCTAssertEqual(scan.checkedTracks, count)
                let selected = Self.resolve(rows, project: p, mode: .bilingual, video: true, ass: false)
                Self.checkSheet(selected, project: p, input: rows, count: count, lines: count,
                                label: "仅可见" + name, video: true, ass: false)
                let visible = input.displayedLines(rows[0])
                XCTAssertEqual(visible.topText, showTop ? (source ? "Source 1" : "译文 1") : "")
                XCTAssertEqual(visible.bottomText, showTop ? "" : (source ? "Source 1" : "译文 1"))
                XCTAssertEqual(input.projectTrackName(for: try XCTUnwrap(input.measure(rows[0]).first)), name)
            }
        }
    }

    func testNoOutputFrameHasNoRowsInAnyVisualCounter() async throws {
        let project = BilineProject(title: "late", fps: 24, durationSeconds: 2)
        let rows = [SubtitleCue(index: 1, startMs: 1980, endMs: 2200, sourceText: "Tail", targetText: "片尾")]
        let input = WidthInputs(project: project, cues: rows, mode: .bilingual)
        let scan = try await input.scan()
        XCTAssertEqual(scan.checkedTracks, 0)
        let video = Self.resolve(rows, project: project, mode: .bilingual, video: true, ass: false)
        Self.checkSheet(video, project: project, input: rows, count: 0, lines: 0, label: "无可见轨", video: true, ass: false)
        let standalone = Self.resolve(rows, project: project, mode: .bilingual, video: false, ass: true)
        XCTAssertEqual(standalone.entryCount, 1)
        XCTAssertEqual(standalone.visibleLineCount, 2)
    }
}
#endif
