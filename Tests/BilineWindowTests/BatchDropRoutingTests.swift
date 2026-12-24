#if BILINE_OFFLINE_TESTS
import XCTest
import Foundation
import BilineCore
@testable import Biline

final class BatchDropRoutingTests: XCTestCase {

    @MainActor
    func testMultiVideoDropRoutesToBatchPipelineWithZeroExtraWindows() async throws {
        guard let ffmpeg = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("ffmpeg unavailable") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("biline-batchdrop-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }

        let v1 = dir.appendingPathComponent("clip_one.mp4")
        let v2 = dir.appendingPathComponent("clip_two.mp4")
        let res = try await ShellRunner.run(executable: ffmpeg, arguments: [
            "-n", "-nostdin", "-f", "lavfi", "-i", "color=s=320x180:d=1", "-c:v", "libx264", "-an", v1.path
        ])
        XCTAssertEqual(res.exitCode, 0)
        try FileManager.default.copyItem(at: v1, to: v2)

        let store = try SQLiteStore(path: ":memory:")
        let state = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        let batchStore = BatchPipelineStore()
        var spawnedWindows: [UUID] = []

        await state.handleDroppedFileURLs([v1, v2], allowAutoNewWindow: false, batchStore: batchStore) { id in
            spawnedWindows.append(id)
        }

        XCTAssertTrue(spawnedWindows.isEmpty, "Dropping >=2 videos must route to Batch Queue without spawning extra windows")
        XCTAssertEqual(batchStore.items.count, 2)
        XCTAssertEqual(state.selectedSection, .records)
        XCTAssertEqual(state.selectedRecordsTab, .batch)
    }

    @MainActor
    func testSingleUIDropNeverSpawnsExtraWindowAndQueuesWhenUnsavedDraft() async throws {
        guard let ffmpeg = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("ffmpeg unavailable") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("biline-singledrop-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }

        let v1 = dir.appendingPathComponent("solo_one.mp4")
        let v2 = dir.appendingPathComponent("solo_two.mp4")
        let res = try await ShellRunner.run(executable: ffmpeg, arguments: [
            "-n", "-nostdin", "-f", "lavfi", "-i", "color=s=320x180:d=1", "-c:v", "libx264", "-an", v1.path
        ])
        XCTAssertEqual(res.exitCode, 0)
        try FileManager.default.copyItem(at: v1, to: v2)

        let store = try SQLiteStore(path: ":memory:")
        let state = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        let batchStore = BatchPipelineStore()
        var spawnedWindows: [UUID] = []

        // First drop on idle window opens directly in current window
        await state.handleDroppedFileURLs([v1], allowAutoNewWindow: false, batchStore: batchStore) { spawnedWindows.append($0) }
        XCTAssertTrue(spawnedWindows.isEmpty)
        XCTAssertEqual(state.activeProject?.title, "solo_one")

        // Create unsaved local edit -> dropping second video queues to Batch instead of replacing draft or spawning window
        state.cues = [SubtitleCue(index: 1, startMs: 0, endMs: 1000, sourceText: "unsaved edit")]
        XCTAssertTrue(state.hasUnsavedDraft)

        await state.handleDroppedFileURLs([v2], allowAutoNewWindow: false, batchStore: batchStore) { spawnedWindows.append($0) }
        XCTAssertTrue(spawnedWindows.isEmpty)
        XCTAssertEqual(state.activeProject?.title, "solo_one", "Unsaved draft must remain protected")
        XCTAssertEqual(batchStore.items.count, 1)
        XCTAssertEqual(batchStore.items.first?.title, "solo_two")
    }

    @MainActor
    func testWorkflowModeToggleAndPerItemBatchStyleOverride() throws {
        let store = try SQLiteStore(path: ":memory:")
        let p = BilineProject(title: "抖音口播测试", width: 1080, height: 1920)
        let c = [SubtitleCue(index: 1, startMs: 0, endMs: 2000, sourceText: "繁體測試文字")]
        try store.saveProjectSnapshot(p, cues: c, creating: true)

        let state = AppState(initialProjectId: p.id, store: store, keyStore: InMemoryAPIKeyStore())
        state.setWorkflowMode(.monolingualDirect)

        XCTAssertTrue(state.isChineseDirectMode)
        XCTAssertEqual(state.cues.first?.targetText, "繁体测试文字")
        XCTAssertFalse(state.activeProject?.customStyle.originalBottom.enabled ?? true)
        XCTAssertTrue(state.activeProject?.plan[.translate].isSkipped ?? false)

        let batchStore = BatchPipelineStore()
        XCTAssertEqual(batchStore.enqueue(projects: [try XCTUnwrap(state.activeProject)], store: store), 1)
        let itemId = try XCTUnwrap(batchStore.items.first?.id)
        var custom = SubtitleStylePreset.monoChinesePreset
        custom.horizontalAlignment = .leading
        batchStore.setCustomStyleOverride(for: itemId, preset: custom)
        XCTAssertTrue(batchStore.items[0].hasCustomStyleOverride)
        XCTAssertEqual(batchStore.items[0].customStyleOverride?.horizontalAlignment, .leading)

        batchStore.clearCustomStyleOverride(for: itemId)
        XCTAssertFalse(batchStore.items[0].hasCustomStyleOverride)
        XCTAssertNil(batchStore.items[0].customStyleOverride)
    }

    @MainActor
    func testAppNavigationBackForwardAndBatchTrashSync() throws {
        let store = try SQLiteStore(path: ":memory:")
        let state = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        let p1 = BilineProject(title: "Clip A", batchGroupId: UUID(), batchGroupName: "抖加")
        let p2 = BilineProject(title: "Clip B", batchGroupId: p1.batchGroupId, batchGroupName: "抖加")
        try store.saveProjectSnapshot(p1, cues: [], creating: true)
        try store.saveProjectSnapshot(p2, cues: [], creating: true)
        state.projects = store.loadProjects()

        // Navigate: Studio -> Records(Library) -> Batch Group Detail -> Settings
        state.selectedRecordsTab = .library
        state.selectedSection = .records
        state.openedBatchGroupKey = p1.batchGroupId!.uuidString
        state.selectedSection = .settings

        XCTAssertTrue(state.navigateBack())
        XCTAssertEqual(state.selectedSection, .records)
        XCTAssertEqual(state.selectedRecordsTab, .library)
        XCTAssertEqual(state.openedBatchGroupKey, p1.batchGroupId!.uuidString)

        // Next Back inside Batch Group exits to History overview
        XCTAssertTrue(state.navigateBack())
        XCTAssertEqual(state.selectedSection, .records)
        XCTAssertEqual(state.selectedRecordsTab, .library)
        XCTAssertNil(state.openedBatchGroupKey)

        // Next Back returns to Studio
        XCTAssertTrue(state.navigateBack())
        XCTAssertEqual(state.selectedSection, .studio)

        // Forward walks back into History overview -> Batch Group Detail
        XCTAssertTrue(state.navigateForward())
        XCTAssertEqual(state.selectedSection, .records)
        XCTAssertEqual(state.selectedRecordsTab, .library)
        XCTAssertNil(state.openedBatchGroupKey)

        XCTAssertTrue(state.navigateForward())
        XCTAssertEqual(state.openedBatchGroupKey, p1.batchGroupId!.uuidString)

        // Synced batch clear moves both projects into Biline Trash in one step while preserving unrelated projects
        state.trashBatchQueueProjects(projectIds: [p1.id, p2.id], groupName: "抖加")
        XCTAssertFalse(state.projects.contains(where: { $0.id == p1.id || $0.id == p2.id }))
        XCTAssertEqual(state.trashItems.count, 1)
        XCTAssertEqual(state.trashItems[0].projects.count, 2)
    }
}
#endif
