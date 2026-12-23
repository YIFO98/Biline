#if BILINE_OFFLINE_TESTS
import XCTest
import Foundation
import BilineCore
@testable import Biline

private actor SimulatedEditorial: HTTPTransport {
    var calls = 0
    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        calls += 1
        if calls == 2 { return HTTPResponseData(statusCode: 429, body: Data()) }
        let count = calls == 1 ? 32 : 1
        let rows = (0..<count).map { ["id": $0, "zh": "翻译-\(calls)-\($0)", "src": "", "changed": true, "note": "fixture"] as [String: Any] }
        let body = try JSONSerialization.data(withJSONObject: ["items": rows])
        let response: [String: Any] = [
            "choices":[["message":["content":String(decoding: body, as: UTF8.self)]]],
            "usage":["prompt_tokens":100, "completion_tokens":100]
        ]
        return HTTPResponseData(statusCode: 200, body: try JSONSerialization.data(withJSONObject: response))
    }
}

final class WindowStateTests: XCTestCase {
    @MainActor
    func testOtherWindowCannotResurrectDeletedProjectAndTeardownReleasesState() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let keys = InMemoryAPIKeyStore()
        let owner = AppState(store: store, keyStore: keys)
        let p = try XCTUnwrap(owner.activeProject)
        weak var released: AppState?
        weak var releasedPlayer: AnyObject?
        do {
            let other = AppState(initialProjectId: p.id, store: store, keyStore: keys)
            released = other
            releasedPlayer = other.player
            var cue = try XCTUnwrap(owner.cues.first)
            cue.targetText = "新窗口文字"
            owner.updateCue(cue)
            XCTAssertFalse(other.persistActiveProject())
            XCTAssertEqual(store.loadCues(for: p.id).first?.targetText, "新窗口文字")
            owner.deleteProject(p)
            XCTAssertFalse(other.persistActiveProject())
            for _ in 0..<20 where other.activeProject != nil { await Task.yield() }
            XCTAssertNil(other.activeProject)
            XCTAssertNil(other.player.currentItem)
            XCTAssertTrue(other.cues.isEmpty)
            XCTAssertTrue(store.loadProjects().isEmpty)
        }
        for _ in 0..<20 where released != nil || releasedPlayer != nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNil(released)
        XCTAssertNil(releasedPlayer)
    }

    @MainActor
    func testResumeAfterAlreadyTranslatedEditorialChunkUsesRemainingIDs() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let project = BilineProject(title: "33 edited", activeProvider: .openAI, videoSummary: "demo")
        let cues = (0..<33).map { i in
            SubtitleCue(index:i+1, startMs:i*2_000, endMs:i*2_000+1_500, sourceText:"Row \(i)", targetText:"旧译 \(i)")
        }
        try store.saveProjectSnapshot(project, cues: cues, creating: true)
        let mock = SimulatedEditorial()
        let state = AppState(initialProjectId: project.id, store: store,
                             keyStore: InMemoryAPIKeyStore(initial: [.openAI: "mock"]), transport: mock)
        state.requestEditorialPolish(indices: Array(cues.indices), providerOverride: .openAI,
            modelOverride: "gpt-5.4-mini", skipCostGate: true, onlyExisting: true)
        for _ in 0..<150 where state.liveTask?.phase != .failed { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(state.liveTask?.phase, .failed)
        XCTAssertEqual(state.cues[31].targetText, "翻译-1-31")
        XCTAssertEqual(state.cues[32].targetText, "旧译 32")
        state.resumeLastTask()
        let gate = try XCTUnwrap(state.pendingCostGate)
        XCTAssertEqual(gate.estimate.totalCues, 1)
        state.pendingCostGate = nil
        gate.onConfirm()
        for _ in 0..<150 where state.liveTask?.phase != .completed { try await Task.sleep(nanoseconds: 10_000_000) }
        let calls = await mock.calls
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(state.liveTask?.phase, .completed)
        XCTAssertEqual(state.cues[31].targetText, "翻译-1-31")
        XCTAssertEqual(state.cues[32].targetText, "翻译-3-0")
        XCTAssertEqual(state.cues.map(\.startMs), cues.map(\.startMs))
        state.revertAllPolishedCues()
        XCTAssertEqual(state.cues.map(\.targetText), cues.map(\.targetText))
    }

    @MainActor
    func testConcurrentDropsCreateOneProjectPerVideoAndNoDuplicateWindow() async throws {
        guard let ffmpeg = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("ffmpeg unavailable") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("biline-drop-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let first = dir.appendingPathComponent("one.mp4")
        let second = dir.appendingPathComponent("two.mp4")
        let subtitle = dir.appendingPathComponent("two.srt")
        let clip = try await ShellRunner.run(executable: ffmpeg, arguments: [
            "-n", "-nostdin", "-f", "lavfi", "-i", "color=s=320x180:d=2", "-c:v", "libx264", first.path
        ])
        XCTAssertEqual(clip.exitCode, 0)
        try FileManager.default.copyItem(at: first, to: second)
        try "1\n00:00:00,000 --> 00:00:01,000\nHello\n\n".write(to: subtitle, atomically: true, encoding: .utf8)
        let store = try SQLiteStore(path: ":memory:")
        let state = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        state.player.isMuted = true
        let originalWaveform = try XCTUnwrap(state.waveform)
        var windows: [UUID] = []
        let a = Task { @MainActor in await state.handleDroppedFileURLs([first,first]) { windows.append($0) } }
        let b = Task { @MainActor in await state.handleDroppedFileURLs([second,subtitle]) { windows.append($0) } }
        await a.value
        await b.value
        let saved = store.loadProjects().filter { $0.videoPath != nil }
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(windows.count, 1)
        XCTAssertNotEqual(windows.first, state.activeProject?.id)
        let paired = try XCTUnwrap(saved.first { $0.title == "two" })
        XCTAssertEqual(store.loadCues(for: paired.id).first?.sourceText, "Hello")
        let stale = try XCTUnwrap(store.loadProjects().first { $0.videoPath == nil })
        state.openProject(stale)
        let expected = state.mediaDurationMs
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(state.mediaDurationMs, expected)
        // The stale media task must not overwrite the reopened example.
        XCTAssertTrue(state.waveform == originalWaveform)
    }
}
#endif

#if BILINE_OFFLINE_TESTS
extension WindowStateTests {
    @MainActor
    func testExampleWaveformRestoresInNewAndReopenedWindowsOnlyForTheBuiltInSample() throws {
        let store = try SQLiteStore(path: ":memory:")
        let keys = InMemoryAPIKeyStore()
        let first = AppState(store: store, keyStore: keys)
        var example = try XCTUnwrap(first.activeProject)
        let expected = try XCTUnwrap(first.waveform)
        XCTAssertEqual(expected.peaks.count, 720)
        XCTAssertEqual(expected.samplesPerSecond, 40)
        XCTAssertEqual(expected.durationSeconds, example.durationSeconds)
        XCTAssertEqual(expected.speechRegionsMs.count, first.cues.count)
        XCTAssertGreaterThan(expected.peaks[40], expected.peaks[0])
        let newWindow = AppState(store: store, keyStore: keys)
        XCTAssertEqual(newWindow.activeProject?.id, example.id)
        XCTAssertTrue(newWindow.waveform == expected)
        XCTAssertNil(newWindow.player.currentItem)
        let revision = store.cueRevision(for: example.id)
        example.title = "改名后的演示"
        try store.saveProject(example, existingOnly: true)
        let fromHistory = AppState(initialProjectId: example.id, store: store, keyStore: keys)
        XCTAssertTrue(fromHistory.waveform == expected)
        XCTAssertEqual(fromHistory.currentTimeMs, 0)
        XCTAssertEqual(first.currentTimeMs, 5200)

        var captions = BilineProject(title: "示例 · 普通字幕", sourceSubtitlePath: "fixture.srt", durationSeconds: 18)
        captions.plan = example.plan
        try store.saveProjectSnapshot(captions, cues: first.cues, creating: true)
        XCTAssertTrue(newWindow.openProject(captions))
        XCTAssertNil(newWindow.waveform)
        let plain = BilineProject(title: "示例 · 自建工程", durationSeconds: 18)
        try store.saveProjectSnapshot(plain, cues: [], creating: true)
        XCTAssertTrue(newWindow.openProject(plain))
        XCTAssertNil(newWindow.waveform)
        XCTAssertTrue(newWindow.openProject(example))
        XCTAssertTrue(newWindow.waveform == expected)
        XCTAssertEqual(store.cueRevision(for: example.id), revision)
    }

    @MainActor
    func testApplicationAppearanceNeedsNoFocusAndPreservesSettingsAndDrafts() throws {
        let store = try SQLiteStore(path: ":memory:")
        let separateStore = try SQLiteStore(path: ":memory:")
        let keys = InMemoryAPIKeyStore()
        AppState.setApplicationAppearance(.dark, in: store)
        XCTAssertEqual(store.loadSettings().appearanceMode, .dark)
        let first = AppState(store: store, keyStore: keys)
        let second = AppState(store: store, keyStore: keys)
        let separate = AppState(store: separateStore, keyStore: keys)
        XCTAssertEqual(first.settings.appearanceMode, .dark)
        let project = try XCTUnwrap(first.activeProject)
        let revision = store.cueRevision(for: project.id)
        first.cues[0].targetText = "未保存文字"
        var latest = store.loadSettings()
        latest.monthlyBudgetLimitUSD = 7
        try store.saveSettings(latest)
        second.settings.chunkSizeCues = 19
        for mode: AppAppearanceMode in [.light, .dark, .system, .dark] {
            AppState.setApplicationAppearance(mode, in: store)
            latest.appearanceMode = mode
            XCTAssertEqual(store.loadSettings(), latest)
            XCTAssertEqual(first.settings.appearanceMode, mode)
            XCTAssertEqual(second.settings.appearanceMode, mode)
            XCTAssertEqual(separate.settings.appearanceMode, .system)
        }
        second.setAppearanceMode(.system)
        latest.appearanceMode = .system
        XCTAssertEqual(store.loadSettings(), latest)
        XCTAssertEqual(first.settings.appearanceMode, .system)
        XCTAssertEqual(second.settings.chunkSizeCues, 19)
        XCTAssertEqual(first.cues.first?.targetText, "未保存文字")
        XCTAssertEqual(store.cueRevision(for: project.id), revision)
    }

    @MainActor
    func testCancellingACostGateDoesNotCommitAutomaticSplits() throws {
        let store = try SQLiteStore(path: ":memory:")
        let project = BilineProject(title: "split cancelled")
        let cue = SubtitleCue(index: 1, startMs: 0, endMs: 6_000, sourceText: String(repeating: "a long line ", count: 10))
        let rev = try store.saveProjectSnapshot(project, cues: [cue], creating: true)
        let state = AppState(initialProjectId: project.id, store: store, keyStore: InMemoryAPIKeyStore())
        state.settings.strictSingleLineGuard = true
        for editorial in [true, false] {
            if editorial {
                state.requestEditorialPolish(indices: [0])
            } else {
                state.requestTranslationWithCostGate(indices: [0], allowAutoConfirm: false)
            }
            let gate = try XCTUnwrap(state.pendingCostGate)
            XCTAssertGreaterThan(gate.estimate.totalCues, 1)
            state.pendingCostGate = nil
            XCTAssertEqual(state.cues.map(\.id), [cue.id])
            XCTAssertEqual(store.cueRevision(for: project.id), rev)
            XCTAssertEqual(store.loadCues(for: project.id), [cue])
        }
    }
}
#endif
