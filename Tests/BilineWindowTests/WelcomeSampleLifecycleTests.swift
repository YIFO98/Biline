#if BILINE_OFFLINE_TESTS
import XCTest
import Foundation
import SQLite3
import BilineCore
@testable import Biline

final class WelcomeSampleLifecycleTests: XCTestCase {

    private func makeTempDBPath() throws -> (dir: URL, dbPath: String) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("biline-welcome-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, dir.appendingPathComponent("biline.sqlite").path)
    }

    @MainActor
    func testFreshInstallSeedsSampleOnceAndPersistsOnboardingMarker() throws {
        let (dir, dbPath) = try makeTempDBPath()
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }

        let store = try SQLiteStore(path: dbPath)
        XCTAssertEqual(store.resolveWelcomeSampleBootstrap(), .shouldSeedInitialSample)

        let state = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        let sample = try XCTUnwrap(state.activeProject)
        XCTAssertTrue(AppState.isBuiltInWelcomeSample(sample))
        XCTAssertEqual(state.projects.count, 1)
        XCTAssertEqual(state.cues.count, 4)
        XCTAssertNotNil(state.waveform)

        let onboarding = try XCTUnwrap(try store.loadWelcomeSampleOnboarding())
        XCTAssertTrue(onboarding.completed)
        XCTAssertEqual(onboarding.sampleProjectId, sample.id)

        // Second launch against the same on-disk DB reopens the existing sample without creating a duplicate
        let reopenedStore = try SQLiteStore(path: dbPath)
        let restarted = AppState(store: reopenedStore, keyStore: InMemoryAPIKeyStore())
        XCTAssertEqual(restarted.projects.count, 1)
        XCTAssertEqual(restarted.activeProject?.id, sample.id)
    }

    @MainActor
    func testMoveSampleToTrashAndRestartStaysEmptyWithoutRecreating() throws {
        let (dir, dbPath) = try makeTempDBPath()
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }

        do {
            let store = try SQLiteStore(path: dbPath)
            let state = AppState(store: store, keyStore: InMemoryAPIKeyStore())
            let sample = try XCTUnwrap(state.activeProject)
            state.deleteProject(sample, trashLocalFiles: false)
            XCTAssertTrue(state.projects.isEmpty)
            XCTAssertNil(state.activeProject)
            XCTAssertEqual(state.trashItems.count, 1)
        }

        // Simulate full app restart with a fresh SQLiteStore + AppState
        let restartedStore = try SQLiteStore(path: dbPath)
        let restarted = AppState(store: restartedStore, keyStore: InMemoryAPIKeyStore())
        XCTAssertTrue(restarted.projects.isEmpty, "Deleting sample to Trash must not auto-recreate it on restart")
        XCTAssertNil(restarted.activeProject)
        XCTAssertEqual(restarted.trashItems.count, 1, "Existing Trash entry must remain intact")
    }

    @MainActor
    func testPermanentDeleteAndEmptyTrashRestartStaysEmpty() throws {
        let (dir, dbPath) = try makeTempDBPath()
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }

        do {
            let store = try SQLiteStore(path: dbPath)
            let state = AppState(store: store, keyStore: InMemoryAPIKeyStore())
            let sample = try XCTUnwrap(state.activeProject)
            state.permanentlyWipeProjects([sample], label: sample.title)
            state.emptyBilineTrash()
            XCTAssertTrue(state.projects.isEmpty)
            XCTAssertTrue(state.trashItems.isEmpty)
            XCTAssertNil(state.activeProject)
        }

        // Simulate full app restart after permanent wipe + empty trash
        let restartedStore = try SQLiteStore(path: dbPath)
        let restarted = AppState(store: restartedStore, keyStore: InMemoryAPIKeyStore())
        XCTAssertTrue(restarted.projects.isEmpty, "Permanently deleting sample must not auto-recreate it on restart")
        XCTAssertTrue(restarted.trashItems.isEmpty)
        XCTAssertNil(restarted.activeProject)
    }

    @MainActor
    func testOpeningNewWindowWhenEmptyDoesNotRecreateSample() throws {
        let (dir, dbPath) = try makeTempDBPath()
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }

        let store = try SQLiteStore(path: dbPath)
        let first = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        let sample = try XCTUnwrap(first.activeProject)
        first.permanentlyWipeProjects([sample], label: sample.title)
        XCTAssertNil(first.activeProject)
        XCTAssertTrue(store.loadProjects().isEmpty)

        // Open 2nd and 3rd independent windows while projects list is empty
        let second = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        let third = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        XCTAssertNil(second.activeProject)
        XCTAssertNil(third.activeProject)
        XCTAssertTrue(store.loadProjects().isEmpty)
    }

    @MainActor
    func testUpgradedExistingUserWithEmptyProjectsNeverReseedsSample() throws {
        let (dir, dbPath) = try makeTempDBPath()
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }

        // Construct a legacy v0.2.0 database: NO welcome_sample_onboarding_v1 key, 0 projects,
        // but retains existing user settings, glossary, cache, or logs from prior usage.
        do {
            let legacyStore = try SQLiteStore(path: dbPath)
            var savedSettings = AppSettings()
            savedSettings.monthlyBudgetLimitUSD = 25.0
            try legacyStore.saveSettings(savedSettings)
            let customPack = GlossaryPack(id: "user-pack", name: "自建专名库", notes: "keep")
            try legacyStore.saveGlossaryPack(customPack)
            try legacyStore.saveGlossaryEntry(GlossaryEntry(packId: customPack.id, sourceTerm: "Kling", targetTerm: "可灵"))
            try legacyStore.appendLog(RunLogEntry(level: .info, tag: "INIT", message: "legacy v0.2.0 launch"))
            XCTAssertNil(try legacyStore.loadWelcomeSampleOnboarding())
            XCTAssertTrue(legacyStore.loadProjects().isEmpty)
        }

        // Launch upgraded version on that legacy empty-projects DB
        let upgradedStore = try SQLiteStore(path: dbPath)
        let state = AppState(store: upgradedStore, keyStore: InMemoryAPIKeyStore())
        XCTAssertTrue(state.projects.isEmpty, "Upgraded existing user with empty project list must NOT get a newly auto-seeded sample")
        XCTAssertNil(state.activeProject)

        // Onboarding flag should now be persisted as completed, and all existing user data intact
        let onboarding = try XCTUnwrap(try upgradedStore.loadWelcomeSampleOnboarding())
        XCTAssertTrue(onboarding.completed)
        XCTAssertEqual(state.settings.monthlyBudgetLimitUSD, 25.0)
        XCTAssertTrue(state.glossary.contains(where: { $0.sourceTerm == "Kling" && $0.targetTerm == "可灵" }))
        XCTAssertTrue(state.glossaryPacks.contains(where: { $0.id == "user-pack" }))
    }

    @MainActor
    func testUpgradedExistingUserWithRealProjectTitledLikeSamplePreservesUserData() throws {
        let (dir, dbPath) = try makeTempDBPath()
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }

        // User's own real project happens to start with "示例" — must NEVER be treated as built-in sample or deleted!
        let realProject = BilineProject(
            title: "示例 · 我的实拍课程",
            sourceKind: "local",
            videoPath: "/tmp/nonexistent-user-video.mp4",
            width: 1920,
            height: 1080,
            durationSeconds: 45
        )
        let realCue = SubtitleCue(index: 1, startMs: 0, endMs: 2500, sourceText: "Hello", targetText: "你好")
        let keptTrash = BilineTrashItem(kind: .project, title: "旧剪辑草稿", detail: "1 条")

        do {
            let legacyStore = try SQLiteStore(path: dbPath)
            try legacyStore.saveProjectSnapshot(realProject, cues: [realCue], creating: true)
            try legacyStore.saveTrashItem(keptTrash)
            XCTAssertNil(try legacyStore.loadWelcomeSampleOnboarding())
        }

        let upgradedStore = try SQLiteStore(path: dbPath)
        let state = AppState(store: upgradedStore, keyStore: InMemoryAPIKeyStore())
        XCTAssertEqual(state.projects.count, 1)
        XCTAssertEqual(state.activeProject?.id, realProject.id)
        XCTAssertEqual(state.cues.first?.targetText, "你好")
        XCTAssertFalse(state.isWelcomeSampleProject, "User project titled '示例…' must never be mistaken for the built-in sample")
        XCTAssertEqual(state.trashItems.count, 1)
        XCTAssertEqual(state.trashItems[0].id, keptTrash.id)
    }

    @MainActor
    func testManualRestoreFromTrashOrPermanentDeleteAndRepeatedRestoreAreIdempotent() throws {
        let (dir, dbPath) = try makeTempDBPath()
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }

        let store = try SQLiteStore(path: dbPath)
        let state = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        let originalSample = try XCTUnwrap(state.activeProject)

        // 1. Move to Trash -> empty -> manual restore brings back original sample cleanly out of Trash
        state.deleteProject(originalSample, trashLocalFiles: false)
        XCTAssertTrue(state.projects.isEmpty)
        XCTAssertEqual(state.trashItems.count, 1)

        XCTAssertTrue(state.restoreWelcomeSampleProject())
        XCTAssertEqual(state.projects.count, 1)
        XCTAssertEqual(state.activeProject?.id, originalSample.id)
        XCTAssertTrue(state.trashItems.isEmpty, "Restoring single-trashed sample should pop it cleanly from Trash")
        XCTAssertNotNil(state.waveform)

        // 2. Repeated restore clicks (same window + second window) must NEVER duplicate
        XCTAssertTrue(state.restoreWelcomeSampleProject())
        XCTAssertTrue(state.restoreWelcomeSampleProject())
        let secondWindow = AppState(store: store, keyStore: InMemoryAPIKeyStore())
        XCTAssertTrue(secondWindow.restoreWelcomeSampleProject())
        XCTAssertEqual(store.loadProjects().count, 1)
        XCTAssertEqual(secondWindow.activeProject?.id, originalSample.id)

        // 3. Permanently wipe -> manual restore creates 1 fresh sample -> repeated clicks stay at 1
        state.permanentlyWipeProjects([originalSample], label: originalSample.title)
        XCTAssertTrue(store.loadProjects().isEmpty)
        XCTAssertTrue(state.restoreWelcomeSampleProject())
        let freshSampleId = try XCTUnwrap(state.activeProject?.id)
        XCTAssertNotEqual(freshSampleId, originalSample.id)
        XCTAssertEqual(store.loadProjects().count, 1)
        XCTAssertEqual(state.cues.count, 4)

        XCTAssertTrue(state.restoreWelcomeSampleProject())
        XCTAssertEqual(store.loadProjects().count, 1)
        XCTAssertEqual(state.activeProject?.id, freshSampleId)

        // 4. Delete restored sample again -> restart stays empty!
        let restoredProj = try XCTUnwrap(state.activeProject)
        state.permanentlyWipeProjects([restoredProj], label: restoredProj.title)
        let afterRestart = AppState(store: try SQLiteStore(path: dbPath), keyStore: InMemoryAPIKeyStore())
        XCTAssertTrue(afterRestart.projects.isEmpty)
        XCTAssertNil(afterRestart.activeProject)
    }

    @MainActor
    func testDatabaseReadErrorsNeverAutoSeedWelcomeSample() throws {
        // Case A: Failed open recovered into temporary session
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("biline-badopen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: folder, resultingItemURL: nil) }

        let recoveredStore = try SQLiteStore.openWorkspace(at: folder.path)
        XCTAssertTrue(recoveredStore.recoveredFromOpenFailure)
        let recoveredState = AppState(store: recoveredStore, keyStore: InMemoryAPIKeyStore())
        XCTAssertNil(recoveredState.activeProject)
        XCTAssertTrue(recoveredState.projects.isEmpty)

        // Case B: Corrupted onboarding metadata JSON in kv_settings
        let corruptPath = folder.appendingPathComponent("corrupt_meta.sqlite").path
        _ = try SQLiteStore(path: corruptPath)
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(corruptPath, &rawDB), SQLITE_OK)
        XCTAssertEqual(
            sqlite3_exec(rawDB, "INSERT OR REPLACE INTO kv_settings (key, json, updated_at) VALUES ('welcome_sample_onboarding_v1', '{broken-json', 1.0);", nil, nil, nil),
            SQLITE_OK
        )
        sqlite3_close(rawDB)

        let corruptStore = try SQLiteStore(path: corruptPath)
        if case .readUnavailable = corruptStore.resolveWelcomeSampleBootstrap() {
            // expected
        } else {
            XCTFail("Corrupted onboarding JSON must resolve as .readUnavailable")
        }
        let corruptState = AppState(store: corruptStore, keyStore: InMemoryAPIKeyStore())
        XCTAssertNil(corruptState.activeProject)
        XCTAssertTrue(corruptState.projects.isEmpty)

        // Case C: Missing/unreadable projects table
        let brokenSchemaPath = folder.appendingPathComponent("missing_projects.sqlite").path
        _ = try SQLiteStore(path: brokenSchemaPath)
        var rawDB2: OpaquePointer?
        XCTAssertEqual(sqlite3_open(brokenSchemaPath, &rawDB2), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(rawDB2, "DROP TABLE projects;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(rawDB2)

        let brokenStore = try SQLiteStore(path: brokenSchemaPath)
        // Re-drop projects after setupSchema recreated it to simulate a runtime read failure on an existing open handle
        var rawDB3: OpaquePointer?
        XCTAssertEqual(sqlite3_open(brokenSchemaPath, &rawDB3), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(rawDB3, "DROP TABLE projects;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(rawDB3)

        XCTAssertThrowsError(try brokenStore.loadProjectsChecked())
        if case .readUnavailable = brokenStore.resolveWelcomeSampleBootstrap() {
            // expected
        } else {
            XCTFail("Unreadable projects table must resolve as .readUnavailable")
        }
        let brokenState = AppState(store: brokenStore, keyStore: InMemoryAPIKeyStore())
        XCTAssertNil(brokenState.activeProject)
        XCTAssertTrue(brokenState.projects.isEmpty)
    }

    @MainActor
    func testEmptyWorkspaceDirectlyImportsSyntheticVideoWithoutAutoSample() async throws {
        guard let ffmpeg = ShellRunner.locateBinary("ffmpeg") else { throw XCTSkip("ffmpeg unavailable") }
        let (dir, dbPath) = try makeTempDBPath()
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }

        // First launch + permanent delete -> empty workspace after restart
        do {
            let store = try SQLiteStore(path: dbPath)
            let initial = AppState(store: store, keyStore: InMemoryAPIKeyStore())
            let sample = try XCTUnwrap(initial.activeProject)
            initial.permanentlyWipeProjects([sample], label: sample.title)
        }

        let clip = dir.appendingPathComponent("synthetic_clip.mp4")
        let res = try await ShellRunner.run(executable: ffmpeg, arguments: [
            "-n", "-nostdin", "-f", "lavfi", "-i", "color=s=320x180:d=2",
            "-c:v", "libx264", "-an", clip.path
        ])
        XCTAssertEqual(res.exitCode, 0)

        let restartedStore = try SQLiteStore(path: dbPath)
        let state = AppState(store: restartedStore, keyStore: InMemoryAPIKeyStore())
        XCTAssertNil(state.activeProject)
        XCTAssertTrue(state.projects.isEmpty)

        var spawnedWindows: [UUID] = []
        await state.handleDroppedFileURLs([clip], allowAutoNewWindow: false) { spawnedWindows.append($0) }

        XCTAssertTrue(spawnedWindows.isEmpty, "Single video drop onto empty workspace must open in-place")
        XCTAssertEqual(state.projects.count, 1)
        XCTAssertEqual(state.activeProject?.title, "synthetic_clip")
        XCTAssertEqual(state.activeProject?.videoPath, clip.path)
        XCTAssertFalse(state.isWelcomeSampleProject)
    }
}
#endif
