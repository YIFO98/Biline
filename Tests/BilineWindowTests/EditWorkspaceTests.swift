#if BILINE_OFFLINE_TESTS
import AppKit
import XCTest
import BilineCore
@testable import Biline

final class EditWorkspaceTests: XCTestCase {
    @MainActor
    private func hiddenWindow() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 10, y: 20, width: 1000, height: 740),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    @MainActor
    func testWindowActivationReleasesDefaultControlButPreservesTextAndComposition() throws {
        final class FocusableButton: NSButton {
            override var acceptsFirstResponder: Bool { true }
        }
        let window = hiddenWindow()
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        let button = FocusableButton(frame: NSRect(x: 10, y: 10, width: 100, height: 24))
        content.addSubview(button)
        XCTAssertTrue(window.makeFirstResponder(button))
        XCTAssertTrue(window.firstResponder === button)
        WorkspaceAnchor.clearAutomaticFocus(in: window)
        XCTAssertTrue(window.firstResponder === window)

        let editor = NSTextView(frame: NSRect(x: 10, y: 50, width: 140, height: 32))
        content.addSubview(editor)
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.setMarkedText("zi", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        WorkspaceAnchor.clearAutomaticFocus(in: window)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertTrue(editor.hasMarkedText())
        editor.unmarkText()
        WorkspaceAnchor.clearAutomaticFocus(in: window)
        XCTAssertTrue(window.firstResponder === editor)
    }

    @MainActor
    func testTypingMarkedTextAndExplicitExitRoute() throws {
        let window = hiddenWindow()
        defer { window.close() }
        let editor = NSTextView(frame: CGRect(x: 10, y: 20, width: 280, height: 36))
        let focus = StudioFocus()
        try XCTUnwrap(window.contentView).addSubview(editor)
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertTrue(window.firstResponder === editor)
        for key: UInt16 in [49,38,40,37,8,35,123,124,45] {
            XCTAssertEqual(focus.route(in: window, key: key, modifiers: [], repeating: false), .editor)
        }
        editor.setMarkedText("zhong", selectedRange: NSRange(location: 5,length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        for key: UInt16 in [36,53] {
            XCTAssertEqual(focus.route(in: window, key: key, modifiers: [], repeating: false), .editor)
            XCTAssertTrue(window.firstResponder === editor)
        }
        editor.unmarkText()
        for key: UInt16 in [36,76,53] {
            XCTAssertTrue(window.makeFirstResponder(editor))
            XCTAssertEqual(focus.route(in: window, key: key, modifiers: [.command], repeating: false), .editor)
            XCTAssertEqual(focus.route(in: window, key: key, modifiers: [], repeating: false), .consumed)
            XCTAssertFalse(StudioFocus.editing(window.firstResponder))
            XCTAssertEqual(focus.route(in: window, key: 45, modifiers: [], repeating: false), .shortcuts)
        }
    }

    @MainActor
    func testSearchAndCueEditorReleaseOnlyInsideTheOwnersCanvas() throws {
        let focus = StudioFocus()
        let window = hiddenWindow(), other = hiddenWindow()
        defer { window.close(); other.close() }
        let content = try XCTUnwrap(window.contentView)
        let target = NSView(frame: CGRect(x: 300,y: 40,width: 600,height: 250))
        content.addSubview(target)
        focus.register(target)
        let local = target.convert(NSPoint(x: 26,y: 48), to: nil)
        for field in [NSSearchField(frame: .zero), NSTextField(frame: .zero)] {
            field.frame = NSRect(x: 10,y: 380,width: 270,height: 24)
            content.addSubview(field)
            field.stringValue = "text"
            XCTAssertTrue(window.makeFirstResponder(field))
            XCTAssertTrue(StudioFocus.editing(window.firstResponder))
            focus.click(in: other, at: local)
            XCTAssertTrue(StudioFocus.editing(window.firstResponder), "other")
            let outside = field.convert(CGPoint(x: 5,y: 5), to: nil)
            focus.click(in: window, at: local, cinema: true)
            XCTAssertTrue(StudioFocus.editing(window.firstResponder))
            focus.click(in: window, at: outside)
            XCTAssertTrue(StudioFocus.editing(window.firstResponder))
            focus.click(in: window, at: local)
            XCTAssertFalse(StudioFocus.editing(window.firstResponder))
            XCTAssertEqual(field.stringValue, "text")
            field.removeFromSuperview()
        }
        focus.unregister(target)
    }

    @MainActor
    func testNoVideoGapsClearPrimaryCaptionAndCurrentBadgeOnly() throws {
        let store = try SQLiteStore(path: ":memory:")
        let state = AppState(store: store)
        let demo = try XCTUnwrap(state.cues.first(where: { $0.index == 3 }))
        state.selectedCueId = demo.id
        state.seek(toMs: 0)
        XCTAssertNil(state.activeCueAtPlayhead)
        XCTAssertNil(state.currentSubtitleImage)
        XCTAssertEqual(state.selectedCueId,demo.id)
        XCTAssertEqual(StylePreviewSubject(state: state, sample: false).label, "选中 #3")
        let parsed = SubtitleCodec.parseSRT("1\n00:00:00,250 --> 00:00:02,650\nCaption\n\n")
        let p = BilineProject(title: "SRT", durationSeconds: 3)
        try store.saveProjectSnapshot(p, cues: parsed.cues, creating: true)
        XCTAssertTrue(state.openProject(p))
        let cue = try XCTUnwrap(state.cues.first)
        for time in [0,249,250,2649,2650,2999] {
            state.seek(toMs: time)
            let inside = time >= 250 && time < 2650
            XCTAssertEqual(state.activeCueAtPlayhead?.id, inside ? cue.id : nil)
            XCTAssertEqual(state.currentSubtitleImage != nil,inside)
            XCTAssertEqual(state.selectedCueId,cue.id)
        }
    }

    func testLayoutKeepsFullTimelineAndBoundsEverySplit() {
        for size in [CGSize(width: 1080,height: 580), CGSize(width: 1599,height: 815)] {
            var model = EditLayout()
            let initial = model.dimensions(in: size, inspector: false)
            XCTAssertEqual(model.indexWidth, 340)
            XCTAssertEqual(model.fraction, 0.66)
            XCTAssertEqual(initial.upper + initial.lower + EditLayout.horizontalGrip, size.height)
            XCTAssertEqual(initial.viewer, size.width - 346)
            model.resizeIndex(to: -200)
            XCTAssertEqual(model.indexWidth, 280)
            model.resizeStage(to: -1)
            XCTAssertEqual(model.fraction, 0.45)
            model.resizeIndex(to: 2000)
            model.resizeStage(to: 1)
            XCTAssertEqual(model.indexWidth, 440)
            XCTAssertEqual(model.fraction, 0.78)
            XCTAssertGreaterThanOrEqual(model.dimensions(in: size, inspector: true).viewer, 330)
            model.indexVisible = false
            XCTAssertEqual(model.dimensions(in: size, inspector: false).viewer, size.width)
            XCTAssertEqual(model.dimensions(in: size, inspector: true).viewer, size.width-300)
            model.resizeStage(to: .nan)
            XCTAssertEqual(model.fraction, 0.78)
        }
    }
}

extension EditWorkspaceTests {
    func testExplicitSameProjectRequestsHaveIndependentSceneValues() throws {
        let id = UUID()
        let a = WorkspaceTarget(projectID:id)
        let b = WorkspaceTarget(projectID:id)
        XCTAssertNotEqual(a,b)
        XCTAssertEqual(a.projectID,b.projectID)
        XCTAssertEqual(Set([a,b]).count,2)
        XCTAssertNotEqual(WorkspaceTarget(),WorkspaceTarget())
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceTarget.self,from:JSONEncoder().encode(a)),a)
    }

    @MainActor
    func testExternalOpenBeforeMountAndRepeatPreservesDraftAndTitles() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BilineExternal-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.trashItem(at:dir,resultingItemURL:nil) }
        let srt = dir.appendingPathComponent("纯字幕.srt")
        try "1\n00:00:00,250 --> 00:00:02,650\nCaption\n\n".write(to:srt,atomically:true,encoding:.utf8)
        var hits = [ObjectIdentifier]()
        let router = WorkspaceFiles { window in hits.append(ObjectIdentifier(window)) }
        router.enqueue([srt,srt])
        let db = try SQLiteStore(path:":memory:")
        let owner = hiddenWindow(), other = hiddenWindow()
        defer { owner.close(); other.close() }
        let state = AppState(store:db)
        let demo = try XCTUnwrap(state.activeProject)
        let anchor = WorkspaceAnchor(files:router)
        anchor.state = state
        var newIDs = [UUID]()
        anchor.openProject = { newIDs.append($0) }
        owner.contentView?.addSubview(anchor)
        for _ in 0..<30 where state.activeProject?.id == demo.id {
            try await Task.sleep(nanoseconds:10_000_000)
        }
        let loaded = try XCTUnwrap(state.activeProject)
        XCTAssertNotEqual(demo.id,loaded.id)
        XCTAssertEqual(loaded.title,"纯字幕")
        XCTAssertEqual(owner.title,"纯字幕 — Biline · 字轨")
        XCTAssertEqual(owner.tab.title,"纯字幕")
        XCTAssertNil(state.currentSubtitleImage)
        XCTAssertEqual(db.loadProjects().count,2)
        let second = AppState(initialProjectId: demo.id,store:db)
        let secondAnchor = WorkspaceAnchor(files:router)
        secondAnchor.state = second
        other.contentView?.addSubview(secondAnchor)
        XCTAssertEqual(other.tab.title,demo.title)
        state.cues[0].targetText = "未保存"
        router.enqueue([srt])
        for _ in 0..<30 where hits.isEmpty { try await Task.sleep(nanoseconds:5_000_000) }
        XCTAssertEqual(hits,[ObjectIdentifier(owner)])
        XCTAssertEqual(state.cues.first?.targetText,"未保存")
        XCTAssertEqual(db.loadProjects().count,2)
        XCTAssertTrue(newIDs.isEmpty)
        XCTAssertEqual(other.title, "\(demo.title) — Biline · 字轨")
        XCTAssertTrue(second.openProject(loaded))
        secondAnchor.refresh()
        XCTAssertEqual(other.tab.title,loaded.title)
        XCTAssertEqual(other.title,owner.title)
        XCTAssertFalse(other.isVisible || owner.isVisible)
    }

    @MainActor
    func testBurstOfExternalVideoOpensCreatesOnlyOnePendingWindow() async throws {
        guard let tool = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("ffmpeg unavailable") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BilineOpen-\(UUID())")
        try FileManager.default.createDirectory(at:dir, withIntermediateDirectories:false)
        defer { try? FileManager.default.trashItem(at:dir,resultingItemURL:nil) }
        let clip = dir.appendingPathComponent("test.mp4")
        let made = try await ShellRunner.run(executable:tool,arguments:[
            "-nostdin","-n","-f","lavfi","-i","color=s=320x180:d=1","-c:v","libx264","-an",clip.path
        ])
        XCTAssertEqual(made.exitCode,0)
        let db = try SQLiteStore(path:":memory:")
        let original = BilineProject(title:"first")
        try db.saveProjectSnapshot(original,cues:[],creating:true)
        let window = hiddenWindow()
        defer { window.close() }
        let state = AppState(initialProjectId:original.id,store:db)
        let router = WorkspaceFiles { _ in XCTFail("No matching window yet") }
        let anchor = WorkspaceAnchor(files:router)
        anchor.state = state
        var ids = [UUID]()
        anchor.openProject = { ids.append($0) }
        window.contentView?.addSubview(anchor)
        for _ in 0..<5 { router.enqueue([clip]) }
        for _ in 0..<150 where ids.isEmpty { try await Task.sleep(nanoseconds:10_000_000) }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(ids.count,1)
        XCTAssertEqual(db.loadProjects().filter { $0.videoPath == clip.path }.count,1)
        XCTAssertEqual(state.activeProject?.id,original.id)
        XCTAssertEqual(window.tab.title,original.title)
    }

    @MainActor
    func testMutedAudioClockUnlocksOnlyAfterPlaybackOfGeneratedSilence() async throws {
        var wav = Data()
        func add(_ s:String) { wav.append(contentsOf:s.utf8) }
        func number<T:FixedWidthInteger>(_ n:T) {
            var le = n.littleEndian
            withUnsafeBytes(of:&le) { wav.append(contentsOf:$0) }
        }
        add("RIFF"); number(UInt32(32_036)); add("WAVEfmt "); number(UInt32(16))
        number(UInt16(1)); number(UInt16(1)); number(UInt32(16_000)); number(UInt32(32_000))
        number(UInt16(2)); number(UInt16(16)); add("data"); number(UInt32(32_000))
        wav.append(Data(repeating:0,count:32_000))
        let state = AppState(store:try SQLiteStore(path:":memory:"))
        let view = state.introAudition
        let proposal = IntroOffer(audio:wav,startMs:0,endMs:1000,provider:.gemini,model:"mock",
                                  endpointHost:"offline",estimateUSD:0,cached:true,enhanced:false,
                                  glossaryTerms:0,includesTitle:false)
        XCTAssertTrue(state.isMuted)
        let decision = Task { await view.ask(proposal, muted:state.isMuted, volume:state.volume) }
        defer { view.skipPending() }
        for _ in 0..<40 where view.offer == nil { await Task.yield() }
        XCTAssertTrue(view.isMuted)
        XCTAssertFalse(view.heard)
        view.end(proposal.id, approve:true)
        XCTAssertNotNil(view.offer)
        view.playOrPause(proposal.id)
        XCTAssertEqual(view.playbackVolume,0)
        for _ in 0..<120 where !view.heard && view.issue == nil {
            try await Task.sleep(nanoseconds:10_000_000)
        }
        XCTAssertNil(view.issue)
        XCTAssertTrue(view.heard)
        XCTAssertGreaterThan(view.fraction,0)
        XCTAssertEqual(view.playbackVolume,0)
        view.end(proposal.id,approve:true)
        guard view.offer == nil else { view.skipPending(); return XCTFail("Clock did not advance") }
        let resolved = await decision.value
        XCTAssertEqual(resolved,.approve(proposal.id))
        XCTAssertNil(view.playbackVolume)
        XCTAssertTrue(state.isMuted)
        XCTAssertTrue(state.store.loadUsageRecords().isEmpty)
    }

    @MainActor
    func testXDragStepsUsesOneCheckpointAndBothPreviewAndASSReadIt() throws {
        let db = try SQLiteStore(path: ":memory:")
        let state = AppState(store:db)
        let p = try XCTUnwrap(state.activeProject)
        let another = AppState(initialProjectId:p.id,store:db)
        let old = try XCTUnwrap(db.cueRevision(for:p.id))
        let text = state.cues.map(\.targetText)
        state.seek(toMs:5200)
        XCTAssertEqual(EditLayout.snappedOffset(-388),-300)
        XCTAssertEqual(EditLayout.snappedOffset(301),300)
        XCTAssertEqual(EditLayout.snappedOffset(1.7),2)
        XCTAssertEqual(EditLayout.snappedOffset(-47.8),-48)
        state.beginStyleAdjustment()
        let original = try XCTUnwrap(state.currentSubtitleImage)
        for x in stride(from:-48, through:48, by:2) {
            state.editStyle(for:p.id) { $0.horizontalOffsetAt1080p = EditLayout.snappedOffset(Double(x)) }
            let current = try XCTUnwrap(state.currentSubtitleImage)
            let panelCue = StylePreviewSubject(state:state,sample:false).cue
            let panel = try XCTUnwrap(state.styleImages.image(panelCue,input:try XCTUnwrap(state.stylePreviewInput)))
            XCTAssertTrue(current.image === panel.image)
            XCTAssertEqual(current.centerX,original.centerX+CGFloat(x),accuracy:0.01)
            XCTAssertEqual(db.cueRevision(for:p.id),old)
            XCTAssertEqual(another.activeProject?.customStyle.horizontalOffsetAt1080p,0)
        }
        state.finishStyleAdjustment()
        let new = try db.projectSnapshot(id:p.id)
        XCTAssertNotEqual(new.revision,old)
        XCTAssertEqual(new.project.customStyle.horizontalOffsetAt1080p,48)
        XCTAssertEqual(new.cues.map(\.targetText),text)
        XCTAssertTrue(db.loadUsageRecords().isEmpty)
        let ass = SubtitleCodec.exportASS(cues:new.cues,preset:new.project.customStyle)
        XCTAssertTrue(ass.contains(",2,163,67,"))
        state.editStyle(for:p.id) { $0.horizontalOffsetAt1080p=0 }
        XCTAssertEqual(try db.projectSnapshot(id:p.id).project.customStyle.horizontalOffsetAt1080p,0)
    }

    @MainActor
    func testPlayheadOutsideTheScrolledViewportIsNotDrawn() {
        let scale: CGFloat = 240
        XCTAssertNil(WaveformTimelineView.playheadX(milliseconds:2390,start:2.40,scale:scale,width:1080))
        XCTAssertEqual(WaveformTimelineView.playheadX(milliseconds:2400,start:2.40,scale:scale,width:1080),0)
        XCTAssertEqual(WaveformTimelineView.playheadX(milliseconds:3400,start:2.40,scale:scale,width:1080),240)
        XCTAssertNil(WaveformTimelineView.playheadX(milliseconds:6910,start:2.40,scale:scale,width:1080))
    }
}
#endif
