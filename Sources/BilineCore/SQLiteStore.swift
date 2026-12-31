import Darwin
import Foundation
import SQLite3

private final class SQLiteSessionRegistry: @unchecked Sendable {
    static let shared = SQLiteSessionRegistry()
    private let lock = NSLock()
    private var sessionsByPath: [String: Set<String>] = [:]

    static func normalizePath(_ path: String) -> String {
        guard path != ":memory:" && !path.isEmpty else { return path }
        return URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    func register(dbPath: String, sessionId: String) {
        let key = Self.normalizePath(dbPath)
        guard key != ":memory:" && !key.isEmpty else { return }
        lock.lock()
        sessionsByPath[key, default: []].insert(sessionId)
        lock.unlock()
    }

    func unregister(dbPath: String, sessionId: String) {
        let key = Self.normalizePath(dbPath)
        guard key != ":memory:" && !key.isEmpty else { return }
        lock.lock()
        if var set = sessionsByPath[key] {
            set.remove(sessionId)
            if set.isEmpty {
                sessionsByPath.removeValue(forKey: key)
            } else {
                sessionsByPath[key] = set
            }
        }
        lock.unlock()
    }

    func isLive(dbPath: String, sessionId: String) -> Bool {
        guard !sessionId.isEmpty else { return false }
        let key = Self.normalizePath(dbPath)
        lock.lock()
        let live = sessionsByPath[key]?.contains(sessionId) ?? false
        lock.unlock()
        return live
    }
}

// MARK: - Zero-Dependency SQLite Store (WAL + Atomic Checkpoints + SHA-256 Translation Cache)

public final class SQLiteStore: @unchecked Sendable {
    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "com.dyifoo.biline.sqlite", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let decoder = JSONDecoder()
    private let sessionId = UUID().uuidString
    private let normalizedDatabasePath: String

    public let databasePath: String
    public var isTemporarySession: Bool { databasePath == ":memory:" || databasePath.isEmpty }
    public private(set) var recoveredFromOpenFailure = false

    /// A failed open must be distinguishable from an intentionally temporary test store.
    public static func openWorkspace(at path: String) throws -> SQLiteStore {
        do { return try SQLiteStore(path: path) }
        catch {
            let temporary = try SQLiteStore(path: ":memory:")
            temporary.recoveredFromOpenFailure = true
            return temporary
        }
    }

    public init(path: String) throws {
        self.databasePath = path
        self.normalizedDatabasePath = SQLiteSessionRegistry.normalizePath(path)
        if path != ":memory:" {
            let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(handle)
            throw NSError(domain: "Biline.SQLite", code: 1, userInfo: [NSLocalizedDescriptionKey: "打开数据库失败：\(msg)"])
        }
        self.db = handle
        queue.setSpecific(key: queueKey, value: 1)
        sqlite3_busy_timeout(handle, 2_000)
        if !isTemporarySession {
            SQLiteSessionRegistry.shared.register(dbPath: normalizedDatabasePath, sessionId: sessionId)
        }
        do {
            try setupSchema()
            if !isTemporarySession {
                try transaction {
                    try recoverOrphanedActiveReservationsLocked()
                }
            }
        } catch {
            if !isTemporarySession {
                SQLiteSessionRegistry.shared.unregister(dbPath: normalizedDatabasePath, sessionId: sessionId)
            }
            throw error
        }
    }

    public static func defaultAppDatabasePath() -> String {
        #if BILINE_OFFLINE_TESTS
        return ":memory:"
        #else
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Biline", isDirectory: true)
        return base.appendingPathComponent("biline.sqlite").path
        #endif
    }

    /// Thread-safe WAL + FULLMUTEX singleton shared across independent Biline workspace windows.
    public static let sharedAppStore: SQLiteStore = {
        let path = defaultAppDatabasePath()
        do { return try openWorkspace(at: path) }
        catch { fatalError("无法初始化工程库或临时会话。") }
    }()

    deinit {
        if !isTemporarySession {
            if let db {
                let sql = """
                UPDATE budget_reservations
                SET status = 'unknown',
                    detail = CASE WHEN detail = '' THEN '持款数据库连接已关闭且未结清预留额度，请核对后台账单后核销' ELSE detail END,
                    updated_at = ?
                WHERE owner_session = ? AND status = 'active'
                """
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                    sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
                    sqlite3_bind_text(stmt, 2, sessionId, -1, SQLITE_TRANSIENT)
                    _ = sqlite3_step(stmt)
                    sqlite3_finalize(stmt)
                }
            }
            SQLiteSessionRegistry.shared.unregister(dbPath: normalizedDatabasePath, sessionId: sessionId)
        }
        if let db { sqlite3_close(db) }
    }

    private func setupSchema() throws {
        try execute("""
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        PRAGMA foreign_keys = ON;

        CREATE TABLE IF NOT EXISTS kv_settings (
            key TEXT PRIMARY KEY,
            json TEXT NOT NULL,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS projects (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            updated_at REAL NOT NULL,
            json TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS trash_items (
            id TEXT PRIMARY KEY,
            deleted_at REAL NOT NULL,
            json TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS project_cues (
            project_id TEXT PRIMARY KEY,
            updated_at REAL NOT NULL,
            json TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS batch_deliveries (
            task_id TEXT PRIMARY KEY,
            project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
            generation INTEGER NOT NULL,
            completed INTEGER NOT NULL,
            json TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS batch_delivery_project
            ON batch_deliveries(project_id, completed);

        CREATE TABLE IF NOT EXISTS translation_cache (
            chunk_hash TEXT PRIMARY KEY,
            provider TEXT NOT NULL,
            model_id TEXT NOT NULL,
            result_json TEXT NOT NULL,
            saved_cost_hint REAL NOT NULL DEFAULT 0,
            created_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS asr_cache (
            chunk_hash TEXT PRIMARY KEY,
            engine TEXT NOT NULL,
            model_id TEXT NOT NULL,
            result_json TEXT NOT NULL,
            saved_cost_hint REAL NOT NULL DEFAULT 0,
            created_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS glossary_packs (
            id TEXT PRIMARY KEY,
            json TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS glossary_entries (
            id TEXT PRIMARY KEY,
            json TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS style_presets (
            id TEXT PRIMARY KEY,
            json TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS task_jobs (
            id TEXT PRIMARY KEY,
            project_id TEXT NOT NULL,
            updated_at REAL NOT NULL,
            json TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS usage_ledger (
            id TEXT PRIMARY KEY,
            created_at REAL NOT NULL,
            json TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS run_logs (
            id TEXT PRIMARY KEY,
            created_at REAL NOT NULL,
            json TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS budget_reservations (
            id TEXT PRIMARY KEY,
            project_id TEXT NOT NULL,
            provider TEXT NOT NULL,
            model_id TEXT NOT NULL,
            scope_key TEXT NOT NULL DEFAULT '',
            reserved_usd REAL NOT NULL,
            status TEXT NOT NULL,
            detail TEXT NOT NULL DEFAULT '',
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            owner_session TEXT NOT NULL DEFAULT '',
            owner_pid INTEGER NOT NULL DEFAULT 0
        );
        """)
        try ensureBudgetReservationColumns()
    }

    private func ensureBudgetReservationColumns() throws {
        try serialized {
            var existingColumns: Set<String> = []
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "PRAGMA table_info(budget_reservations)", -1, &stmt, nil) == SQLITE_OK else {
                throw lastError()
            }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let colPtr = sqlite3_column_text(stmt, 1) {
                    existingColumns.insert(String(cString: colPtr))
                }
            }
            if !existingColumns.contains("owner_session") {
                try execute("ALTER TABLE budget_reservations ADD COLUMN owner_session TEXT NOT NULL DEFAULT '';")
            }
            if !existingColumns.contains("owner_pid") {
                try execute("ALTER TABLE budget_reservations ADD COLUMN owner_pid INTEGER NOT NULL DEFAULT 0;")
            }
        }
    }

    private func isReservationOwnerAlive(ownerSession: String, ownerPID: Int32) -> Bool {
        if isTemporarySession {
            return ownerSession == sessionId || ownerSession.isEmpty
        }
        guard !ownerSession.isEmpty, ownerPID > 0 else { return false }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        if ownerPID == currentPID {
            return SQLiteSessionRegistry.shared.isLive(dbPath: normalizedDatabasePath, sessionId: ownerSession)
        }
        if Darwin.kill(pid_t(ownerPID), 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    private func recoverOrphanedActiveReservationsLocked() throws {
        guard !isTemporarySession else { return }
        let sql = "SELECT id, owner_session, owner_pid, detail FROM budget_reservations WHERE status = 'active'"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
        var orphaned: [(id: String, detail: String)] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                guard let idPtr = sqlite3_column_text(stmt, 0) else { continue }
                let rowId = String(cString: idPtr)
                let ownerSess = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                let ownerPID = sqlite3_column_int(stmt, 2)
                let curDetail = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
                if !isReservationOwnerAlive(ownerSession: ownerSess, ownerPID: ownerPID) {
                    orphaned.append((rowId, curDetail))
                }
            } else if rc == SQLITE_DONE {
                break
            } else {
                sqlite3_finalize(stmt)
                throw lastError()
            }
        }
        sqlite3_finalize(stmt)

        guard !orphaned.isEmpty else { return }
        let nowTs = Date().timeIntervalSince1970
        let updSQL = "UPDATE budget_reservations SET status = 'unknown', detail = ?, updated_at = ? WHERE id = ? AND status = 'active'"
        for entry in orphaned {
            var upd: OpaquePointer?
            guard sqlite3_prepare_v2(db, updSQL, -1, &upd, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(upd) }
            let msg = entry.detail.isEmpty ? "上次会话异常退出遗留的预留额度，请核对后台账单后核销" : entry.detail
            bindText(upd, 1, msg)
            sqlite3_bind_double(upd, 2, nowTs)
            bindText(upd, 3, entry.id)
            guard sqlite3_step(upd) == SQLITE_DONE else { throw lastError() }
        }
    }

    // Nested writes are only used by the synchronous checkpoint operations below.
    private func serialized<T>(_ work: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return try work() }
        return try queue.sync(execute: work)
    }

    func transaction(_ work: () throws -> Void) throws {
        try serialized {
            try execute("BEGIN IMMEDIATE")
            do {
                try work()
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }
    }

    private func execute(_ sql: String) throws {
        try serialized {
            var errMsg: UnsafeMutablePointer<CChar>?
            let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
            if rc != SQLITE_OK {
                let text = errMsg.map { String(cString: $0) } ?? "rc=\(rc)"
                sqlite3_free(errMsg)
                throw NSError(domain: "Biline.SQLite", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: text])
            }
        }
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT)
    }

    private func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let data = try JSONEncoder().encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    private func decodeJSON<T: Decodable>(_ text: String, as type: T.Type) throws -> T {
        try decoder.decode(type, from: Data(text.utf8))
    }

    // MARK: Welcome Sample Initial Onboarding Persistence

    public struct WelcomeSampleOnboardingState: Codable, Equatable, Sendable {
        public var completed: Bool
        public var sampleProjectId: UUID?
        public var seededAt: Date?

        public init(completed: Bool = false, sampleProjectId: UUID? = nil, seededAt: Date? = nil) {
            self.completed = completed
            self.sampleProjectId = sampleProjectId
            self.seededAt = seededAt
        }
    }

    public enum WelcomeSampleBootstrapDecision: Equatable, Sendable {
        case shouldSeedInitialSample
        case alreadyCompleted(WelcomeSampleOnboardingState)
        case readUnavailable(String)
    }

    public static let welcomeSampleOnboardingKey = "welcome_sample_onboarding_v1"

    /// Strictly checks whether a database is a genuine brand-new install, an existing/upgraded store,
    /// or unreadable. Must be called BEFORE seeding default glossaries or logs so upgraded empty
    /// databases are never mistaken for first-ever launches.
    public func resolveWelcomeSampleBootstrap() -> WelcomeSampleBootstrapDecision {
        if recoveredFromOpenFailure {
            return .readUnavailable("数据库打开失败，当前处于临时恢复会话")
        }
        return serialized {
            do {
                if let existing = try loadWelcomeSampleOnboardingLocked() {
                    if existing.completed {
                        return .alreadyCompleted(existing)
                    }
                    // Explicit incomplete marker only permits seeding when store has no prior data.
                }
                let priorRowCount = try countPriorFootprintRowsLocked()
                if priorRowCount > 0 {
                    let migrated = WelcomeSampleOnboardingState(completed: true, sampleProjectId: nil, seededAt: nil)
                    try saveWelcomeSampleOnboardingLocked(migrated)
                    return .alreadyCompleted(migrated)
                }
                return .shouldSeedInitialSample
            } catch {
                return .readUnavailable(error.localizedDescription)
            }
        }
    }

    /// Atomically seeds the built-in welcome sample ONCE on a genuine fresh store.
    /// Returns the persisted sample if seeded by this call, or `nil` if another window or prior launch
    /// already completed initial onboarding.
    @discardableResult
    public func claimInitialWelcomeSampleSeed(project: BilineProject, cues: [SubtitleCue]) throws -> BilineProject? {
        guard !recoveredFromOpenFailure else { return nil }
        var seeded: BilineProject?
        try transaction {
            if let existing = try loadWelcomeSampleOnboardingLocked(), existing.completed {
                return
            }
            let priorRowCount = try countPriorFootprintRowsLocked()
            if priorRowCount > 0 {
                let migrated = WelcomeSampleOnboardingState(completed: true, sampleProjectId: nil, seededAt: nil)
                try saveWelcomeSampleOnboardingLocked(migrated)
                return
            }
            try saveProject(project)
            try saveCues(cues, for: project.id)
            let state = WelcomeSampleOnboardingState(completed: true, sampleProjectId: project.id, seededAt: Date())
            try saveWelcomeSampleOnboardingLocked(state)
            seeded = project
        }
        return seeded
    }

    public func loadWelcomeSampleOnboarding() throws -> WelcomeSampleOnboardingState? {
        try serialized {
            try loadWelcomeSampleOnboardingLocked()
        }
    }

    public func saveWelcomeSampleOnboarding(_ state: WelcomeSampleOnboardingState) throws {
        try serialized {
            try saveWelcomeSampleOnboardingLocked(state)
        }
    }

    private func loadWelcomeSampleOnboardingLocked() throws -> WelcomeSampleOnboardingState? {
        let sql = "SELECT json FROM kv_settings WHERE key = ? LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, Self.welcomeSampleOnboardingKey)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW {
            guard let ptr = sqlite3_column_text(stmt, 0) else {
                throw NSError(domain: "Biline.SQLite", code: 3, userInfo: [NSLocalizedDescriptionKey: "首次引导状态为空"])
            }
            return try decodeJSON(String(cString: ptr), as: WelcomeSampleOnboardingState.self)
        }
        if rc == SQLITE_DONE {
            return nil
        }
        throw lastError()
    }

    private func saveWelcomeSampleOnboardingLocked(_ state: WelcomeSampleOnboardingState) throws {
        let json = try encodeJSON(state)
        let sql = "INSERT OR REPLACE INTO kv_settings (key, json, updated_at) VALUES (?, ?, ?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, Self.welcomeSampleOnboardingKey)
        bindText(stmt, 2, json)
        sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
    }

    private func countPriorFootprintRowsLocked() throws -> Int {
        // Check all workspace data tables (excluding kv_settings so pre-window appearance writes
        // before first launch don't block genuine first-time onboarding; every prior v0.1/v0.2 launch
        // always persisted at least glossary_packs/entries and/or run_logs/projects/trash/caches).
        let tables = [
            "projects",
            "trash_items",
            "project_cues",
            "glossary_packs",
            "glossary_entries",
            "style_presets",
            "task_jobs",
            "usage_ledger",
            "run_logs",
            "translation_cache",
            "asr_cache",
        ]
        var total = 0
        for table in tables {
            let sql = "SELECT COUNT(*) FROM \(table)"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_ROW else { throw lastError() }
            total += Int(sqlite3_column_int(stmt, 0))
            if total > 0 { return total }
        }
        return total
    }

    // MARK: Settings

    public func saveSettings(_ settings: AppSettings) throws {
        let json = try encodeJSON(settings)
        try serialized {
            let sql = "INSERT OR REPLACE INTO kv_settings (key, json, updated_at) VALUES (?, ?, ?)"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, "app_settings")
            bindText(stmt, 2, json)
            sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
        }
    }

    public func loadSettings() -> AppSettings {
        serialized {
            let sql = "SELECT json FROM kv_settings WHERE key = 'app_settings' LIMIT 1"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return AppSettings() }
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) {
                let text = String(cString: ptr)
                if let parsed = try? decodeJSON(text, as: AppSettings.self) {
                    return parsed
                }
            }
            return AppSettings()
        }
    }

    // MARK: Projects & Cues (Atomic Checkpoints)

    public enum ProjectWriteError: LocalizedError {
        case deleted, conflict
        public var errorDescription: String? {
            switch self {
            case .deleted: return "该工程已被其他窗口删除，已停止写入。"
            case .conflict: return "此工程已有新内容，未覆盖。请重新打开工程后再试。"
            }
        }
    }

    public func saveProject(_ project: BilineProject, existingOnly: Bool = false) throws {
        var copy = project
        copy.updatedAt = Date()
        let json = try encodeJSON(copy)
        try serialized {
            let sql = existingOnly
                ? "UPDATE projects SET title=?2, updated_at=?3, json=?4 WHERE id=?1"
                : """
                INSERT INTO projects (id, title, updated_at, json) VALUES (?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET title=excluded.title, updated_at=excluded.updated_at, json=excluded.json
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, copy.id.uuidString)
            bindText(stmt, 2, copy.title)
            sqlite3_bind_double(stmt, 3, copy.updatedAt.timeIntervalSince1970)
            bindText(stmt, 4, json)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
            if existingOnly && sqlite3_changes(db) != 1 { throw ProjectWriteError.deleted }
        }
    }

    /// Atomically repairs `project.videoPath` to `newPath` ONLY if the project still exists
    /// AND its live `videoPath` still points to `expectedOldPath` (canonical path match).
    /// Never overwrites another window's valid media relink (`F05` / `F11`).
    @discardableResult
    public func repairProjectVideoPathIfMatching(
        projectId: UUID,
        expectedOldPath: String,
        newPath: String
    ) throws -> Bool {
        let expectedCanon = URL(fileURLWithPath: expectedOldPath).resolvingSymlinksInPath().standardizedFileURL.path
        var repaired = false
        try transaction {
            var sel: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT json FROM projects WHERE id = ? LIMIT 1", -1, &sel, nil) == SQLITE_OK else {
                throw lastError()
            }
            defer { sqlite3_finalize(sel) }
            bindText(sel, 1, projectId.uuidString)
            guard sqlite3_step(sel) == SQLITE_ROW, let ptr = sqlite3_column_text(sel, 0) else {
                return
            }
            var project = try decodeJSON(String(cString: ptr), as: BilineProject.self)
            guard let livePath = project.videoPath, !livePath.isEmpty else { return }
            let liveCanon = URL(fileURLWithPath: livePath).resolvingSymlinksInPath().standardizedFileURL.path
            guard liveCanon == expectedCanon else { return }
            project.videoPath = newPath
            try saveProject(project, existingOnly: true)
            repaired = true
        }
        return repaired
    }

    @discardableResult
    public func saveProjectSnapshot(_ project: BilineProject, cues: [SubtitleCue], creating: Bool = false,
                                    expectedCueRevision: Double? = nil, checkingMediaAgainst baseline: BilineProject? = nil,
                                    expectedMediaStamp: MediaStamp? = nil, checkingTextInputs: Bool = false) throws -> Double {
        var revision = 0.0
        try transaction {
            // Repairing a media link does not modify subtitles. Check the prior
            // binding under the same write lock, even for a metadata-only change.
            if let baseline {
                guard !creating, baseline.id == project.id else { throw ProjectWriteError.conflict }
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "SELECT json FROM projects WHERE id=?", -1, &stmt, nil) == SQLITE_OK else {
                    throw lastError()
                }
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, project.id.uuidString)
                guard sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) else {
                    throw ProjectWriteError.deleted
                }
                let stored = try decodeJSON(String(cString: ptr), as: BilineProject.self)
                guard stored.videoPath == baseline.videoPath else { throw ProjectWriteError.conflict }
                if checkingTextInputs && !TaskLifecycleGuards.sameTextProject(stored, baseline) {
                    throw ProjectWriteError.conflict
                }
            }
            if let expectedMediaStamp {
                guard let path = baseline?.videoPath, project.videoPath == path,
                      (try? MediaStamp(URL(fileURLWithPath: path))) == expectedMediaStamp else {
                    throw MediaPreflightError.sourceChanged
                }
            }
            try saveProject(project, existingOnly: !creating)
            revision = try saveCues(cues, for: project.id, expectedRevision: expectedCueRevision)
        }
        return revision
    }

    /// Fetch metadata, cues and their compare-and-swap revision in the same read.
    public func projectSnapshot(id: UUID) throws -> (project: BilineProject, cues: [SubtitleCue], revision: Double) {
        try serialized {
            let sql = """
                SELECT p.json, c.json, c.updated_at FROM projects p
                LEFT JOIN project_cues c ON p.id=c.project_id WHERE p.id=?
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, id.uuidString)
            let status = sqlite3_step(stmt)
            if status == SQLITE_DONE { throw ProjectWriteError.deleted }
            guard status == SQLITE_ROW else { throw lastError() }
            guard let project = sqlite3_column_text(stmt, 0), let cues = sqlite3_column_text(stmt, 1),
                  sqlite3_column_type(stmt, 2) != SQLITE_NULL else { throw CocoaError(.fileReadCorruptFile) }
            return (try decodeJSON(String(cString: project), as: BilineProject.self),
                    try decodeJSON(String(cString: cues), as: [SubtitleCue].self), sqlite3_column_double(stmt, 2))
        }
    }

    /// Copy the in-memory draft, not the winner's newer disk rows. References to
    /// source media are shared, but project terms, tasks and billing stay separate.
    public func saveDraftCopy(_ draft: BilineProject, cues: [SubtitleCue],
                              glossary: [GlossaryEntry], title: String) throws -> BilineProject {
        var copy = draft
        copy.id = UUID()
        copy.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !copy.title.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        copy.createdAt = Date()
        copy.updatedAt = copy.createdAt
        copy.plan[.exportBurn] = .pending
        if case .failed = copy.plan[.translate] { copy.plan[.translate] = .pending }
        if case .failed = copy.plan[.transcribe] { copy.plan[.transcribe] = .pending }
        try transaction {
            try saveProject(copy)
            try saveCues(cues, for: copy.id)
            for var term in glossary where term.scope == .project && term.projectId == draft.id {
                term.id = UUID()
                term.projectId = copy.id
                try saveGlossaryEntry(term)
            }
        }
        return copy
    }

    public func loadProjectsChecked() throws -> [BilineProject] {
        try serialized {
            let sql = "SELECT json FROM projects ORDER BY updated_at DESC"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            var out: [BilineProject] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_ROW {
                    if let ptr = sqlite3_column_text(stmt, 0),
                       let item = try? decodeJSON(String(cString: ptr), as: BilineProject.self) {
                        out.append(item)
                    }
                } else if rc == SQLITE_DONE {
                    break
                } else {
                    throw lastError()
                }
            }
            return out
        }
    }

    public func loadProjects() -> [BilineProject] {
        (try? loadProjectsChecked()) ?? []
    }

    public func deleteProject(id: UUID) throws {
        try transaction {
            for sql in [
                "DELETE FROM projects WHERE id = ?",
                "DELETE FROM project_cues WHERE project_id = ?",
                "DELETE FROM task_jobs WHERE project_id = ?",
            ] {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, id.uuidString)
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
            }
        }
    }

    /// Atomically verifies live project/cue revisions for ALL target IDs inside a single `BEGIN IMMEDIATE`
    /// transaction before permanently deleting ANY of them (`P0-A`).
    /// Prevents a stale permanent-delete confirmation sheet from erasing newer manual saves made in another window.
    @discardableResult
    public func permanentlyDeleteProjectsAtomically(
        ids: [UUID],
        expectedCueRevisions: [UUID: Double] = [:],
        expectedUpdatedAt: [UUID: Date] = [:]
    ) throws -> [UUID] {
        var seen: Set<UUID> = []
        let uniqueIds = ids.filter { seen.insert($0).inserted }
        guard !uniqueIds.isEmpty else { return [] }

        var deletedIds: [UUID] = []
        try transaction {
            let checkSQL = """
            SELECT p.updated_at, c.updated_at
            FROM projects p
            LEFT JOIN project_cues c ON p.id = c.project_id
            WHERE p.id = ?
            LIMIT 1
            """
            var existingToDelete: [UUID] = []
            for id in uniqueIds {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, checkSQL, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, id.uuidString)
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE {
                    continue
                }
                guard rc == SQLITE_ROW else { throw lastError() }
                let liveProjectUpdatedAt = sqlite3_column_double(stmt, 0)
                let liveCueRevision: Double? = (sqlite3_column_type(stmt, 1) != SQLITE_NULL)
                    ? sqlite3_column_double(stmt, 1)
                    : nil

                if let expectedRev = expectedCueRevisions[id] {
                    guard let liveCueRevision, abs(liveCueRevision - expectedRev) < 1e-6 else {
                        throw ProjectWriteError.conflict
                    }
                } else if let expectedDate = expectedUpdatedAt[id] {
                    let expectedTs = expectedDate.timeIntervalSince1970
                    if liveProjectUpdatedAt > expectedTs + 1e-4 {
                        throw ProjectWriteError.conflict
                    }
                    if let liveCueRevision, liveCueRevision > expectedTs + 0.5 {
                        throw ProjectWriteError.conflict
                    }
                }
                existingToDelete.append(id)
            }

            for id in existingToDelete {
                for sql in [
                    "DELETE FROM projects WHERE id = ?",
                    "DELETE FROM project_cues WHERE project_id = ?",
                    "DELETE FROM task_jobs WHERE project_id = ?",
                ] {
                    var delStmt: OpaquePointer?
                    guard sqlite3_prepare_v2(db, sql, -1, &delStmt, nil) == SQLITE_OK else { throw lastError() }
                    defer { sqlite3_finalize(delStmt) }
                    bindText(delStmt, 1, id.uuidString)
                    guard sqlite3_step(delStmt) == SQLITE_DONE else { throw lastError() }
                }
                deletedIds.append(id)
            }
        }
        return deletedIds
    }

    public func deleteAllProjects() throws {
        try transaction {
            try execute("""
            DELETE FROM projects;
            DELETE FROM project_cues;
            DELETE FROM task_jobs;
            """)
        }
    }

    // MARK: - Biline Two-Step Trash Bin Persistence

    /// Atomically verifies existence, cue revision (when supplied by an editing window), and full live SQLite snapshot
    /// (`projects` + `project_cues`) for each target project ID inside a single `BEGIN IMMEDIATE` transaction before
    /// saving a `BilineTrashItem` and deleting from `projects`.
    /// - Duplicate deletion of an already-deleted UUID never creates an empty 0-cue trash item (`P0-A`).
    /// - If `expectedCueRevisions[id]` mismatches the live `project_cues.updated_at`, throws `ProjectWriteError.conflict`
    ///   without deleting or modifying anything (`P0-A`).
    public func trashProjectsAtomically(
        ids: [UUID],
        expectedCueRevisions: [UUID: Double] = [:],
        kind: TrashItemKind,
        title: String? = nil
    ) throws -> (projects: [BilineProject], trashItem: BilineTrashItem, skippedMissingCount: Int)? {
        var seen: Set<UUID> = []
        let uniqueIds = ids.filter { seen.insert($0).inserted }
        guard !uniqueIds.isEmpty else { return nil }

        var result: (projects: [BilineProject], trashItem: BilineTrashItem, skippedMissingCount: Int)?
        try transaction {
            var liveProjects: [BilineProject] = []
            var cuesMap: [String: [SubtitleCue]] = [:]
            var skippedMissing = 0

            let snapSQL = """
            SELECT p.json, c.json, c.updated_at
            FROM projects p
            LEFT JOIN project_cues c ON p.id = c.project_id
            WHERE p.id = ?
            LIMIT 1
            """
            for id in uniqueIds {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, snapSQL, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, id.uuidString)
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE {
                    skippedMissing += 1
                    continue
                }
                guard rc == SQLITE_ROW else { throw lastError() }
                guard let pPtr = sqlite3_column_text(stmt, 0),
                      let cPtr = sqlite3_column_text(stmt, 1),
                      sqlite3_column_type(stmt, 2) != SQLITE_NULL else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let liveRev = sqlite3_column_double(stmt, 2)
                if let expectedRev = expectedCueRevisions[id], liveRev != expectedRev {
                    throw ProjectWriteError.conflict
                }
                let liveProj = try decodeJSON(String(cString: pPtr), as: BilineProject.self)
                let liveCues = try decodeJSON(String(cString: cPtr), as: [SubtitleCue].self)
                liveProjects.append(liveProj)
                cuesMap[id.uuidString] = liveCues
            }

            guard !liveProjects.isEmpty else { return }

            let totalCues = cuesMap.values.reduce(0) { $0 + $1.count }
            let resolvedTitle: String = {
                if let t = title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                    if kind == .project && liveProjects.count == 1 {
                        return liveProjects[0].title
                    }
                    return t
                }
                return liveProjects.count == 1 ? liveProjects[0].title : "批量组合（\(liveProjects.count) 个工程）"
            }()
            let resolvedDetail = (kind == .batchGroup)
                ? "\(liveProjects.count) 条视频 · 共 \(totalCues) 句字幕"
                : "\(totalCues) 句字幕"

            let item = BilineTrashItem(
                kind: kind,
                title: resolvedTitle,
                detail: resolvedDetail,
                deletedAt: Date(),
                projects: liveProjects,
                cuesByProjectId: cuesMap,
                movedFiles: []
            )
            try saveTrashItem(item)

            for p in liveProjects {
                for sql in [
                    "DELETE FROM projects WHERE id = ?",
                    "DELETE FROM project_cues WHERE project_id = ?",
                    "DELETE FROM task_jobs WHERE project_id = ?",
                ] {
                    var delStmt: OpaquePointer?
                    guard sqlite3_prepare_v2(db, sql, -1, &delStmt, nil) == SQLITE_OK else { throw lastError() }
                    defer { sqlite3_finalize(delStmt) }
                    bindText(delStmt, 1, p.id.uuidString)
                    guard sqlite3_step(delStmt) == SQLITE_DONE else { throw lastError() }
                }
            }
            result = (liveProjects, item, skippedMissing)
        }
        return result
    }

    /// Atomically snapshots ALL live projects & cues currently stored in SQLite into `trash_items`
    /// and deletes only those snapshotted projects inside a single `BEGIN IMMEDIATE` transaction,
    /// preventing a stale window from wiping projects created in another window without backup (`P0-B`).
    public func clearAllProjectsToTrashAtomically() throws -> (projects: [BilineProject], trashItem: BilineTrashItem)? {
        var result: (projects: [BilineProject], trashItem: BilineTrashItem)?
        try transaction {
            let liveProjects = try loadProjectsChecked()
            guard !liveProjects.isEmpty else { return }
            var cuesMap: [String: [SubtitleCue]] = [:]
            for p in liveProjects {
                cuesMap[p.id.uuidString] = loadCues(for: p.id)
            }
            let totalCues = cuesMap.values.reduce(0) { $0 + $1.count }
            let item = BilineTrashItem(
                kind: liveProjects.count > 1 ? .batchGroup : .project,
                title: liveProjects.count > 1 ? "全部历史清空（\(liveProjects.count) 个工程）" : liveProjects[0].title,
                detail: "\(liveProjects.count) 个工程 · 共 \(totalCues) 句字幕",
                deletedAt: Date(),
                projects: liveProjects,
                cuesByProjectId: cuesMap,
                movedFiles: []
            )
            try saveTrashItem(item)
            for p in liveProjects {
                for sql in [
                    "DELETE FROM projects WHERE id = ?",
                    "DELETE FROM project_cues WHERE project_id = ?",
                    "DELETE FROM task_jobs WHERE project_id = ?",
                ] {
                    var stmt: OpaquePointer?
                    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
                    defer { sqlite3_finalize(stmt) }
                    bindText(stmt, 1, p.id.uuidString)
                    guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
                }
            }
            result = (liveProjects, item)
        }
        return result
    }

    /// Atomically restores a `trash_items` record if and only if it still exists in SQLite:
    /// - Restores projects whose IDs are NOT currently live in `projects`.
    /// - Never overwrites a live project with the same UUID (`P0-B`).
    /// - If a skipped project has a non-empty backup whose cues differ from the live manuscript,
    ///   preserves that conflicting backup inside `trash_items` instead of silently deleting it (`P0-A`).
    public func restoreTrashItemAtomically(id: UUID) throws -> (item: BilineTrashItem, restoredProjects: [BilineProject], skippedExistingCount: Int)? {
        var outcome: (item: BilineTrashItem, restoredProjects: [BilineProject], skippedExistingCount: Int)?
        try transaction {
            var sel: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT json FROM trash_items WHERE id = ? LIMIT 1", -1, &sel, nil) == SQLITE_OK else {
                throw lastError()
            }
            defer { sqlite3_finalize(sel) }
            bindText(sel, 1, id.uuidString)
            guard sqlite3_step(sel) == SQLITE_ROW, let ptr = sqlite3_column_text(sel, 0) else {
                return
            }
            let item = try decodeJSON(String(cString: ptr), as: BilineTrashItem.self)

            var restored: [BilineProject] = []
            var skipped = 0
            var retainedConflictProjects: [BilineProject] = []
            var retainedConflictCues: [String: [SubtitleCue]] = [:]

            for proj in item.projects {
                var chk: OpaquePointer?
                guard sqlite3_prepare_v2(db, "SELECT 1 FROM projects WHERE id = ? LIMIT 1", -1, &chk, nil) == SQLITE_OK else {
                    throw lastError()
                }
                defer { sqlite3_finalize(chk) }
                bindText(chk, 1, proj.id.uuidString)
                if sqlite3_step(chk) == SQLITE_ROW {
                    skipped += 1
                    let backupCues = item.cuesByProjectId[proj.id.uuidString] ?? []
                    let liveCues = loadCues(for: proj.id)
                    if !backupCues.isEmpty && backupCues != liveCues {
                        retainedConflictProjects.append(proj)
                        retainedConflictCues[proj.id.uuidString] = backupCues
                    }
                    continue
                }
                let cues = item.cuesByProjectId[proj.id.uuidString] ?? []
                try saveProject(proj, existingOnly: false)
                _ = try saveCues(cues, for: proj.id)
                restored.append(proj)
            }

            if retainedConflictProjects.isEmpty {
                try deleteTrashItem(id: id)
            } else {
                var remaining = item
                remaining.projects = retainedConflictProjects
                remaining.cuesByProjectId = retainedConflictCues
                if !restored.isEmpty {
                    remaining.movedFiles = []
                }
                let conflictCueTotal = retainedConflictCues.values.reduce(0) { $0 + $1.count }
                remaining.detail = "同 ID 工程已存在，保留冲突备份（\(retainedConflictProjects.count) 个工程 · \(conflictCueTotal) 句字幕）"
                try saveTrashItem(remaining)
            }
            outcome = (item, restored, skipped)
        }
        return outcome
    }

    /// Restores a retained conflicting `trash_items` record as new-UUID project copy/copies so neither the live
    /// manuscript nor the historical backup is ever lost (`P0-A`).
    public func restoreConflictingTrashItemAsCopy(id: UUID) throws -> [BilineProject] {
        var restoredCopies: [BilineProject] = []
        try transaction {
            var sel: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT json FROM trash_items WHERE id = ? LIMIT 1", -1, &sel, nil) == SQLITE_OK else {
                throw lastError()
            }
            defer { sqlite3_finalize(sel) }
            bindText(sel, 1, id.uuidString)
            guard sqlite3_step(sel) == SQLITE_ROW, let ptr = sqlite3_column_text(sel, 0) else {
                return
            }
            let item = try decodeJSON(String(cString: ptr), as: BilineTrashItem.self)
            for var proj in item.projects {
                let oldKey = proj.id.uuidString
                let cues = item.cuesByProjectId[oldKey] ?? []
                proj.id = UUID()
                proj.title = "\(proj.title)（回收站备份副本）"
                proj.createdAt = Date()
                proj.updatedAt = proj.createdAt
                try saveProject(proj, existingOnly: false)
                _ = try saveCues(cues, for: proj.id)
                restoredCopies.append(proj)
            }
            try deleteTrashItem(id: id)
        }
        return restoredCopies
    }

    /// Recovery can complete a filesystem move before the window receives its callback.
    /// Both writers share this idempotent registration, keyed by the real backup path.
    public func ensureSourceVideoTrashRecord(
        title: String, originalPath: String, trashedPath: String, byteSize: Int64
    ) throws {
        try transaction {
            try recordSourceVideoTrashLocked(
                title: title, originalPath: originalPath, trashedPath: trashedPath, byteSize: byteSize
            )
        }
    }

    func recordSourceVideoTrashLocked(
        title: String, originalPath: String, trashedPath: String, byteSize: Int64
    ) throws {
        let backup = URL(fileURLWithPath: trashedPath)
        if loadTrashItems().contains(where: { item in
            item.kind == .sourceVideo && item.movedFiles.contains {
                MediaStamp.samePath(URL(fileURLWithPath: $0.trashedPath), backup)
            }
        }) { return }
        let entry = TrashedFileEntry(originalPath: originalPath, trashedPath: trashedPath, byteSize: byteSize)
        let size = ByteCountFormatter.string(fromByteCount: byteSize, countStyle: .file)
        try saveTrashItem(BilineTrashItem(
            kind: .sourceVideo, title: title, detail: "烧录成片替换后的原视频 · \(size)", movedFiles: [entry]
        ))
    }

    public func saveTrashItem(_ item: BilineTrashItem) throws {
        let json = try encodeJSON(item)
        try serialized {
            let sql = "INSERT OR REPLACE INTO trash_items (id, deleted_at, json) VALUES (?, ?, ?)"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, item.id.uuidString)
            sqlite3_bind_double(stmt, 2, item.deletedAt.timeIntervalSince1970)
            bindText(stmt, 3, json)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
        }
    }

    public func loadTrashItems() -> [BilineTrashItem] {
        serialized {
            let sql = "SELECT json FROM trash_items ORDER BY deleted_at DESC"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            var out: [BilineTrashItem] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let ptr = sqlite3_column_text(stmt, 0),
                   let item = try? decodeJSON(String(cString: ptr), as: BilineTrashItem.self) {
                    out.append(item)
                }
            }
            return out
        }
    }

    public func deleteTrashItem(id: UUID) throws {
        try serialized {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM trash_items WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, id.uuidString)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
        }
    }

    public func deleteAllTrashItems() throws {
        try serialized {
            try execute("DELETE FROM trash_items;")
        }
    }

    /// Atomically empties ONLY the user-confirmed trash item IDs inside a single `BEGIN IMMEDIATE` transaction.
    /// If another connection added any unseen trash backup not present in `expectedIds`, throws `ProjectWriteError.conflict`
    /// without deleting a single record so unseen backups are NEVER silently wiped (`R5 #03`).
    public func emptyConfirmedTrashItemsAtomically(expectedIds: Set<UUID>) throws -> [BilineTrashItem] {
        var deleted: [BilineTrashItem] = []
        try transaction {
            let liveItems = loadTrashItems()
            let liveIds = Set(liveItems.map(\.id))
            guard liveIds.isSubset(of: expectedIds) else {
                throw ProjectWriteError.conflict
            }
            for item in liveItems where expectedIds.contains(item.id) {
                try deleteTrashItem(id: item.id)
                deleted.append(item)
            }
        }
        return deleted
    }

    public func cueRevision(for projectId: UUID) -> Double? {
        serialized {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT updated_at FROM project_cues WHERE project_id=?", -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, projectId.uuidString)
            return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_double(stmt, 0) : nil
        }
    }

    @discardableResult
    public func saveCues(_ cues: [SubtitleCue], for projectId: UUID, expectedRevision: Double? = nil) throws -> Double {
        let json = try encodeJSON(cues)
        return try serialized {
            let stamp = max(Date().timeIntervalSince1970, (expectedRevision ?? 0).nextUp)
            let sql = """
            INSERT OR REPLACE INTO project_cues (project_id, updated_at, json)
            SELECT ?1, ?2, ?3 WHERE EXISTS (SELECT 1 FROM projects WHERE id=?1)
            AND (?4 IS NULL OR EXISTS (SELECT 1 FROM project_cues WHERE project_id=?1 AND updated_at=?4))
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, projectId.uuidString)
            sqlite3_bind_double(stmt, 2, stamp)
            bindText(stmt, 3, json)
            if let expectedRevision { sqlite3_bind_double(stmt, 4, expectedRevision) }
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
            if sqlite3_changes(db) != 1 {
                throw cueRevision(for: projectId) == nil ? ProjectWriteError.deleted : ProjectWriteError.conflict
            }
            return stamp
        }
    }

    public func loadCues(for projectId: UUID) -> [SubtitleCue] {
        loadCueSnapshot(for: projectId).cues
    }

    public func loadCueSnapshot(for projectId: UUID) -> (cues: [SubtitleCue], revision: Double?) {
        serialized {
            let sql = "SELECT json, updated_at FROM project_cues WHERE project_id=? LIMIT 1"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return ([], nil) }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, projectId.uuidString)
            guard sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0),
                  let cues = try? decodeJSON(String(cString: ptr), as: [SubtitleCue].self)
            else { return ([], nil) }
            return (cues, sqlite3_column_double(stmt, 1))
        }
    }

    // MARK: SHA-256 Chunk Idempotent Translation Cache

    public struct CachedTranslationChunk: Codable, Sendable {
        public var translations: [String]
        public var savedCostHintUSD: Double

        public init(translations: [String], savedCostHintUSD: Double) {
            self.translations = translations
            self.savedCostHintUSD = savedCostHintUSD
        }
    }

    public func saveTranslationCache(hash: String, provider: TranslationProvider, modelId: String, translations: [String], costUSD: Double) throws {
        let payload = try encodeJSON(CachedTranslationChunk(translations: translations, savedCostHintUSD: costUSD))
        try serialized {
            let sql = "INSERT OR REPLACE INTO translation_cache (chunk_hash, provider, model_id, result_json, saved_cost_hint, created_at) VALUES (?, ?, ?, ?, ?, ?)"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, hash)
            bindText(stmt, 2, provider.rawValue)
            bindText(stmt, 3, modelId)
            bindText(stmt, 4, payload)
            sqlite3_bind_double(stmt, 5, costUSD)
            sqlite3_bind_double(stmt, 6, Date().timeIntervalSince1970)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
        }
    }

    public func lookupTranslationCache(hash: String) -> CachedTranslationChunk? {
        serialized {
            let sql = "SELECT result_json FROM translation_cache WHERE chunk_hash = ? LIMIT 1"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, hash)
            if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) {
                return try? decodeJSON(String(cString: ptr), as: CachedTranslationChunk.self)
            }
            return nil
        }
    }

    // MARK: SHA-256 Cloud ASR Chunk Cache ($0 Resume & Anti-Double-Billing)

    public struct CachedASRChunk: Codable, Sendable {
        public let cues: [SubtitleCue]
        public let words: [WordTiming]
        public let savedCostHintUSD: Double
        public let screening: ASRScreeningReport?

        public init(cues: [SubtitleCue], words: [WordTiming], savedCostHintUSD: Double, screening: ASRScreeningReport? = nil) {
            self.screening = screening
            self.cues = cues
            self.words = words
            self.savedCostHintUSD = savedCostHintUSD
        }
    }

    public func saveASRCache(hash: String, engine: String, modelId: String, cues: [SubtitleCue], words: [WordTiming], costUSD: Double,
                             screening: ASRScreeningReport? = nil) throws {
        let payload = try encodeJSON(CachedASRChunk(cues: cues, words: words, savedCostHintUSD: costUSD, screening: screening))
        try serialized {
            let sql = "INSERT OR REPLACE INTO asr_cache (chunk_hash, engine, model_id, result_json, saved_cost_hint, created_at) VALUES (?, ?, ?, ?, ?, ?)"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, hash)
            bindText(stmt, 2, engine)
            bindText(stmt, 3, modelId)
            bindText(stmt, 4, payload)
            sqlite3_bind_double(stmt, 5, costUSD)
            sqlite3_bind_double(stmt, 6, Date().timeIntervalSince1970)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
        }
    }

    public func lookupASRCache(hash: String) -> CachedASRChunk? {
        serialized {
            let sql = "SELECT result_json FROM asr_cache WHERE chunk_hash = ? LIMIT 1"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, hash)
            if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) {
                return try? decodeJSON(String(cString: ptr), as: CachedASRChunk.self)
            }
            return nil
        }
    }

    // MARK: Glossary Packs & Entries

    public func saveGlossaryPack(_ pack: GlossaryPack) throws {
        let json = try encodeJSON(pack)
        try serialized {
            let sql = "INSERT OR REPLACE INTO glossary_packs (id, json) VALUES (?, ?)"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, pack.id)
            bindText(stmt, 2, json)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
        }
    }

    public func deleteGlossaryPack(id: String) throws {
        try serialized {
            let sql = "DELETE FROM glossary_packs WHERE id = ?"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, id)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
        }
    }

    public func loadGlossaryPacks() -> [GlossaryPack] {
        serialized {
            let sql = "SELECT json FROM glossary_packs"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            var out: [GlossaryPack] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let ptr = sqlite3_column_text(stmt, 0),
                   let pack = try? decodeJSON(String(cString: ptr), as: GlossaryPack.self) {
                    out.append(pack)
                }
            }
            return out.sorted {
                if $0.isBuiltIn != $1.isBuiltIn { return $0.isBuiltIn }
                return $0.createdAt < $1.createdAt
            }
        }
    }

    public func saveGlossaryEntry(_ entry: GlossaryEntry) throws {
        let json = try encodeJSON(entry)
        try serialized {
            let sql = "INSERT OR REPLACE INTO glossary_entries (id, json) VALUES (?, ?)"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, entry.id.uuidString)
            bindText(stmt, 2, json)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
        }
    }

    public func deleteGlossaryEntry(id: UUID) throws {
        try serialized {
            let sql = "DELETE FROM glossary_entries WHERE id = ?"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, id.uuidString)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
        }
    }

    public func loadGlossaryEntries() -> [GlossaryEntry] {
        serialized {
            let sql = "SELECT json FROM glossary_entries"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            var out: [GlossaryEntry] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let ptr = sqlite3_column_text(stmt, 0),
                   let entry = try? decodeJSON(String(cString: ptr), as: GlossaryEntry.self) {
                    out.append(entry)
                }
            }
            return out.sorted { $0.sourceTerm.lowercased() < $1.sourceTerm.lowercased() }
        }
    }

    // MARK: Style Presets

    public func saveStylePreset(_ preset: SubtitleStylePreset) throws {
        let json = try encodeJSON(preset)
        try serialized {
            let sql = "INSERT OR REPLACE INTO style_presets (id, json) VALUES (?, ?)"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, preset.id)
            bindText(stmt, 2, json)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
        }
    }

    public func deleteStylePreset(id: String) throws {
        try serialized {
            let sql = "DELETE FROM style_presets WHERE id = ?"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, id)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
        }
    }

    public func loadCustomStylePresets() -> [SubtitleStylePreset] {
        serialized {
            let sql = "SELECT json FROM style_presets"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            var out: [SubtitleStylePreset] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let ptr = sqlite3_column_text(stmt, 0),
                   let p = try? decodeJSON(String(cString: ptr), as: SubtitleStylePreset.self) {
                    out.append(p)
                }
            }
            return out
        }
    }

    // MARK: Jobs, Usage Ledger & Logs

    public func saveJob(_ job: TaskJob) throws {
        let json = try encodeJSON(job)
        try serialized {
            let sql = """
            INSERT OR REPLACE INTO task_jobs (id, project_id, updated_at, json)
            SELECT ?1, ?2, ?3, ?4 WHERE EXISTS (SELECT 1 FROM projects WHERE id=?2)
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, job.id.uuidString)
            bindText(stmt, 2, job.projectId.uuidString)
            sqlite3_bind_double(stmt, 3, job.updatedAt.timeIntervalSince1970)
            bindText(stmt, 4, json)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
            guard sqlite3_changes(db) == 1 else { throw ProjectWriteError.deleted }
        }
    }

    public func loadJobs() -> [TaskJob] {
        serialized {
            let sql = "SELECT json FROM task_jobs ORDER BY updated_at DESC LIMIT 80"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            var out: [TaskJob] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let ptr = sqlite3_column_text(stmt, 0),
                   let item = try? decodeJSON(String(cString: ptr), as: TaskJob.self) {
                    out.append(item)
                }
            }
            return out
        }
    }

    public func appendUsage(_ record: UsageRecord) throws {
        let json = try encodeJSON(record)
        try serialized {
            let sql = "INSERT OR REPLACE INTO usage_ledger (id, created_at, json) VALUES (?, ?, ?)"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, record.id.uuidString)
            sqlite3_bind_double(stmt, 2, record.createdAt.timeIntervalSince1970)
            bindText(stmt, 3, json)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
        }
    }

    /// The activity list is capped at 500 rows. Billing checks must cover the entire Pacific month.
    public func monthSpendUSD(at date: Date = Date()) throws -> Double {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        guard let month = calendar.dateInterval(of: .month, for: date) else { throw CocoaError(.coderInvalidValue) }
        return try serialized {
            var stmt: OpaquePointer?
            let sql = "SELECT json FROM usage_ledger WHERE created_at >= ? AND created_at < ?"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, month.start.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 2, month.end.timeIntervalSince1970)
            var sum = 0.0
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { return sum }
                guard rc == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) else { throw lastError() }
                sum += try decodeJSON(String(cString: ptr), as: UsageRecord.self).costUSD
            }
        }
    }

    /// Returns active in-flight + unresolved (`unknown`) budget holds for the Pacific billing month.
    public func heldBudgetUSD(at date: Date = Date()) throws -> Double {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        guard let month = calendar.dateInterval(of: .month, for: date) else { throw CocoaError(.coderInvalidValue) }
        return try serialized {
            var stmt: OpaquePointer?
            let sql = """
            SELECT COALESCE(SUM(reserved_usd), 0)
            FROM budget_reservations
            WHERE created_at >= ? AND created_at < ? AND status IN ('active', 'unknown')
            """
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, month.start.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 2, month.end.timeIntervalSince1970)
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw lastError() }
            return max(0, sqlite3_column_double(stmt, 0))
        }
    }

    private func loadSavedMonthlyBudgetLimitLocked() -> Double? {
        let sql = "SELECT json FROM kv_settings WHERE key = 'app_settings' LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0),
              let parsed = try? decodeJSON(String(cString: ptr), as: AppSettings.self) else {
            return nil
        }
        return parsed.monthlyBudgetLimitUSD
    }

    /// Effective monthly budget cap combining caller snapshot and the live persisted SQLite setting.
    /// Ensures that lowering `monthlyBudgetLimitUSD` from any window immediately constrains all subsequent attempts (`R5 #08`).
    public func effectiveMonthlyBudgetLimit(callerLimit: Double) -> Double {
        serialized {
            effectiveMonthlyBudgetLimitLocked(callerLimit: callerLimit)
        }
    }

    private func effectiveMonthlyBudgetLimitLocked(callerLimit: Double) -> Double {
        guard let saved = loadSavedMonthlyBudgetLimitLocked(), saved > 0 else {
            return callerLimit
        }
        if callerLimit > 0 {
            return min(callerLimit, saved)
        }
        return saved
    }

    /// Call from the serialized reader or the reservation write transaction.
    /// Non-text operations still use their global exact key. A text operation
    /// belongs to one project, including when two projects share copied cue IDs.
    private func openReceiptScopesLocked(
        projectId: UUID?, exactKey: String? = nil
    ) throws -> [(key: String, unknown: Bool)] {
        let condition = exactKey != nil ? " AND scope_key = ?" : (projectId == nil ? "" : " AND project_id = ?")
        let sql = """
        SELECT scope_key, status FROM budget_reservations
        WHERE status IN ('active', 'unknown')\(condition)
        ORDER BY CASE WHEN status = 'unknown' THEN 0 ELSE 1 END
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
        defer { sqlite3_finalize(stmt) }
        if let value = exactKey ?? projectId?.uuidString { bindText(stmt, 1, value) }
        var rows: [(String, Bool)] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return rows
            case SQLITE_ROW:
                let key = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                let status = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
                if !key.isEmpty { rows.append((key, status == "unknown")) }
            default: throw lastError()
            }
        }
    }

    /// Keep a match across a reimport followed by changes to the text or timing.
    /// No source text or charge is copied to the cue. Only active and unresolved
    /// records participate, so reconciliation releases the block immediately.
    public func linkingImportedCues(_ cues: [SubtitleCue], to projectId: UUID) throws -> [SubtitleCue] {
        let pending = try serialized {
            try openReceiptScopesLocked(projectId: projectId).reduce(into: Set<String>()) {
                $0.formUnion(ReceiptScope(key: $1.key).spans)
            }
        }
        guard !pending.isEmpty else { return cues }
        return cues.map { cue in
            let span = cue.contentSpanKey
            guard pending.contains(span) else { return cue }
            var linked = cue
            linked.originContentSpans = Array(Set((cue.originContentSpans ?? []) + [span])).sorted()
            return linked
        }
    }

    private func hasOpenReceipt(projectId: UUID?, coverage: ReceiptScope) -> Bool {
        guard !coverage.isEmpty else { return false }
        do {
            return try serialized {
                if !isTemporarySession { try recoverOrphanedActiveReservationsLocked() }
                return try openReceiptScopesLocked(projectId: projectId).contains {
                    coverage.overlaps(ReceiptScope(key: $0.key), compareSpans: projectId != nil)
                }
            }
        } catch {
            // A failed read is not a clearance to send. The final reservation
            // transaction independently checks the same coverage and propagates errors.
            return true
        }
    }

    func isAwaitingASRReceipt(for key: String) -> Bool {
        serialized {
            do {
                return try openReceiptScopesLocked(projectId: nil, exactKey: key).contains { $0.unknown }
            } catch { return true }
        }
    }

    public func hasUnresolvedBudgetReceipt(projectId: UUID?, cueIds: [UUID], spans: [String] = []) -> Bool {
        hasOpenReceipt(projectId: projectId, coverage: ReceiptScope(ids: cueIds, spans: spans))
    }

    public func hasUnresolvedBudgetReceipt(projectId: UUID?, cues: [SubtitleCue]) -> Bool {
        hasOpenReceipt(projectId: projectId, coverage: ReceiptScope(cues: cues))
    }

    /// Durable settled spend recorded in `usage_ledger` for a specific project (optionally since `since`).
    public func projectSpendUSD(projectId: UUID, since: Date? = nil) throws -> Double {
        try serialized {
            let sql = since != nil
                ? "SELECT json FROM usage_ledger WHERE created_at >= ?"
                : "SELECT json FROM usage_ledger"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            if let since {
                sqlite3_bind_double(stmt, 1, since.timeIntervalSince1970)
            }
            var sum = 0.0
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let ptr = sqlite3_column_text(stmt, 0),
                   let rec = try? decodeJSON(String(cString: ptr), as: UsageRecord.self),
                   rec.projectId == projectId {
                    sum += rec.costUSD
                }
            }
            return sum
        }
    }

    func checkBudget(_ limit: Double, reserving nextCostUSD: Double = 0) throws {
        let effectiveLimit = effectiveMonthlyBudgetLimit(callerLimit: limit)
        guard effectiveLimit > 0 else { return }
        let spend = try monthSpendUSD()
        let held = try heldBudgetUSD()
        let committed = spend + held
        let projected = committed + max(0, nextCostUSD)
        if committed >= effectiveLimit || projected > effectiveLimit + 1e-9 {
            throw TranslationError.budgetExceeded(currentUSD: committed, limitUSD: effectiveLimit)
        }
    }

    private static func extractScopeBatchRoot(from scopeKey: String) -> String? {
        guard scopeKey.hasPrefix("batch|") else { return nil }
        let parts = scopeKey.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 2, !parts[1].isEmpty else { return nil }
        return String(parts[1])
    }

    /// Atomically checks `monthSpendUSD + heldBudgetUSD + amountUSD <= limitUSD` across all windows/connections
    /// and inserts an `'active'` budget hold inside a single `BEGIN IMMEDIATE` transaction (`P0-D`).
    public func reserveBudget(
        limitUSD: Double,
        amountUSD: Double,
        projectId: UUID?,
        provider: String,
        modelId: String,
        scopeKey: String = "",
        previousScopeKey: String? = nil,
        at date: Date = Date()
    ) throws -> UUID? {
        let safeAmount = max(0, amountUSD)
        var reservationId: UUID?
        try transaction {
            if !isTemporarySession {
                try recoverOrphanedActiveReservationsLocked()
            }

            if let previousScopeKey, !previousScopeKey.isEmpty, previousScopeKey != scopeKey,
               let previous = try openReceiptScopesLocked(projectId: projectId, exactKey: previousScopeKey).first {
                if previous.unknown { throw TranslationError.pendingReceiptRequiresReconciliation(scopeKey: previous.key) }
                throw TranslationError.duplicateRequestInFlight(scopeKey: previous.key)
            }
            if !scopeKey.isEmpty {
                let incoming = ReceiptScope(key: scopeKey)
                let root = Self.extractScopeBatchRoot(from: scopeKey)
                let exact = incoming.isEmpty && root == nil ? scopeKey : nil
                let open = try openReceiptScopesLocked(projectId: projectId, exactKey: exact)
                for hold in open {
                    let prior = ReceiptScope(key: hold.key)
                    let legacyMatch = root != nil && root == Self.extractScopeBatchRoot(from: hold.key)
                        && (incoming.ids.isEmpty || prior.ids.isEmpty)
                        && (incoming.spans.isEmpty || prior.spans.isEmpty)
                    if hold.key == scopeKey || legacyMatch || incoming.overlaps(prior, compareSpans: projectId != nil) {
                        if hold.unknown {
                            throw TranslationError.pendingReceiptRequiresReconciliation(scopeKey: hold.key)
                        }
                        throw TranslationError.duplicateRequestInFlight(scopeKey: hold.key)
                    }
                }
            }

            let effectiveLimit = effectiveMonthlyBudgetLimitLocked(callerLimit: limitUSD)
            if effectiveLimit > 0 {
                let spend = try monthSpendUSD(at: date)
                let held = try heldBudgetUSD(at: date)
                let committed = spend + held
                let projected = committed + safeAmount
                if committed >= effectiveLimit || projected > effectiveLimit + 1e-9 {
                    throw TranslationError.budgetExceeded(currentUSD: committed, limitUSD: effectiveLimit)
                }
            }

            guard safeAmount > 0 || effectiveLimit > 0 || !scopeKey.isEmpty else { return }
            let newId = UUID()
            let nowTs = date.timeIntervalSince1970
            let currentPID = Int64(ProcessInfo.processInfo.processIdentifier)
            let sql = """
            INSERT INTO budget_reservations (id, project_id, provider, model_id, scope_key, reserved_usd, status, detail, created_at, updated_at, owner_session, owner_pid)
            VALUES (?, ?, ?, ?, ?, ?, 'active', '', ?, ?, ?, ?)
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, newId.uuidString)
            bindText(stmt, 2, projectId?.uuidString ?? "")
            bindText(stmt, 3, provider)
            bindText(stmt, 4, modelId)
            bindText(stmt, 5, scopeKey)
            sqlite3_bind_double(stmt, 6, safeAmount)
            sqlite3_bind_double(stmt, 7, nowTs)
            sqlite3_bind_double(stmt, 8, nowTs)
            bindText(stmt, 9, sessionId)
            sqlite3_bind_int64(stmt, 10, currentPID)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
            reservationId = newId
        }
        return reservationId
    }

    public func settleBudgetReservation(_ reservationId: UUID?, usage: UsageRecord? = nil) throws {
        try transaction {
            if let reservationId {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "DELETE FROM budget_reservations WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else {
                    throw lastError()
                }
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, reservationId.uuidString)
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
            }
            if let usage {
                try appendUsage(usage)
            }
        }
    }

    public func releaseBudgetReservation(_ reservationId: UUID?) {
        guard let reservationId else { return }
        serialized {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM budget_reservations WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, reservationId.uuidString)
            _ = sqlite3_step(stmt)
        }
    }

    public func markBudgetReservationUnknown(_ reservationId: UUID?, detail: String) {
        guard let reservationId else { return }
        let redacted = LogRedactor.redact(detail)
        serialized {
            let sql = "UPDATE budget_reservations SET status = 'unknown', detail = ?, updated_at = ? WHERE id = ?"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, redacted)
            sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
            bindText(stmt, 3, reservationId.uuidString)
            _ = sqlite3_step(stmt)
        }
    }

    public func settleOrFlagReservationOnError(_ reservationId: UUID?, error: Error) {
        guard let reservationId else { return }
        if Self.isDefinitelyUnchargedError(error) {
            releaseBudgetReservation(reservationId)
        } else {
            markBudgetReservationUnknown(reservationId, detail: error.localizedDescription)
        }
    }

    public static func isDefinitelyUnchargedError(_ error: Error) -> Bool {
        if error is TranscriptionService.UnsentRequest { return true }
        #if BILINE_OFFLINE_TESTS
        if error is TrialError {
            return true
        }
        #endif
        if let urlErr = error as? URLError {
            switch urlErr.code {
            case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost,
                 .dnsLookupFailed, .badURL, .unsupportedURL, .internationalRoamingOff,
                 .dataNotAllowed, .secureConnectionFailed, .fileDoesNotExist:
                return true
            default:
                return false
            }
        }
        if let transErr = error as? TranslationError {
            switch transErr {
            case .missingAPIKey, .budgetExceeded, .cacheInvalidatedRequiresApproval,
                 .pendingReceiptRequiresReconciliation, .duplicateRequestInFlight, .rateLimited:
                return true
            case .httpFailure(let code, _, _):
                return code == 0 || (400..<500).contains(code)
            case .malformedJSON:
                return false
            }
        }
        return false
    }

    public func loadPendingBudgetReceipts(limit: Int? = nil) -> [PendingBudgetReceipt] {
        serialized {
            if !isTemporarySession {
                try? recoverOrphanedActiveReservationsLocked()
            }
            var sql = """
            SELECT id, project_id, provider, model_id, scope_key, reserved_usd, status, detail, created_at
            FROM budget_reservations
            WHERE status = 'unknown'
            ORDER BY created_at DESC
            """
            if let limit, limit > 0 {
                sql += "\nLIMIT \(limit)"
            }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            var out: [PendingBudgetReceipt] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idPtr = sqlite3_column_text(stmt, 0),
                      let id = UUID(uuidString: String(cString: idPtr)) else { continue }
                let pidStr = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                let prov = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
                let mod = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
                let scope = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? ""
                let usd = sqlite3_column_double(stmt, 5)
                let st = sqlite3_column_text(stmt, 6).map { String(cString: $0) } ?? "unknown"
                let det = sqlite3_column_text(stmt, 7).map { String(cString: $0) } ?? ""
                let created = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8))
                out.append(PendingBudgetReceipt(
                    id: id,
                    projectId: UUID(uuidString: pidStr),
                    provider: prov,
                    modelId: mod,
                    scopeKey: scope,
                    reservedUSD: usd,
                    status: st,
                    detail: det,
                    createdAt: created
                ))
            }
            return out
        }
    }

    public func reconcilePendingBudgetReceipt(id: UUID, verifiedCostUSD: Double, projectTitle: String = "待核回执核销") throws {
        let safeVerifiedCost = max(0, verifiedCostUSD)
        try transaction {
            if !isTemporarySession {
                try recoverOrphanedActiveReservationsLocked()
            }
            var sel: OpaquePointer?
            let selSQL = """
            SELECT project_id, provider, model_id, created_at
            FROM budget_reservations
            WHERE id = ? AND status = 'unknown'
            LIMIT 1
            """
            guard sqlite3_prepare_v2(db, selSQL, -1, &sel, nil) == SQLITE_OK else {
                throw lastError()
            }
            defer { sqlite3_finalize(sel) }
            bindText(sel, 1, id.uuidString)
            guard sqlite3_step(sel) == SQLITE_ROW else {
                return
            }
            let pidStr = sqlite3_column_text(sel, 0).map { String(cString: $0) } ?? ""
            let provider = sqlite3_column_text(sel, 1).map { String(cString: $0) } ?? ""
            let modelId = sqlite3_column_text(sel, 2).map { String(cString: $0) } ?? ""
            let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(sel, 3))

            var del: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM budget_reservations WHERE id = ? AND status = 'unknown'", -1, &del, nil) == SQLITE_OK else {
                throw lastError()
            }
            defer { sqlite3_finalize(del) }
            bindText(del, 1, id.uuidString)
            guard sqlite3_step(del) == SQLITE_DONE else { throw lastError() }

            if safeVerifiedCost > 0 {
                try appendUsage(UsageRecord(
                    projectId: UUID(uuidString: pidStr),
                    projectTitle: projectTitle,
                    provider: provider,
                    modelId: modelId,
                    costUSD: safeVerifiedCost,
                    createdAt: createdAt
                ))
            }
        }
    }

    func saveASRCheckpoint(hash: String, engine: String, modelId: String, cues: [SubtitleCue],
                           words: [WordTiming], costUSD: Double, usage: UsageRecord?,
                           reservationId: UUID? = nil, screening: ASRScreeningReport? = nil) throws {
        try transaction {
            try saveASRCache(hash: hash, engine: engine, modelId: modelId, cues: cues, words: words, costUSD: costUSD, screening: screening)
            if let reservationId {
                var del: OpaquePointer?
                guard sqlite3_prepare_v2(db, "DELETE FROM budget_reservations WHERE id = ?", -1, &del, nil) == SQLITE_OK else {
                    throw lastError()
                }
                defer { sqlite3_finalize(del) }
                bindText(del, 1, reservationId.uuidString)
                guard sqlite3_step(del) == SQLITE_DONE else { throw lastError() }
            }
            if let usage { try appendUsage(usage) }
        }
    }

    func savePartialBatch(hash: String, provider: TranslationProvider, modelId: String,
                          encoded: String, usage: UsageRecord?, reservationId: UUID? = nil,
                          markReservationUnknownDetail: String? = nil) throws {
        try transaction {
            try saveTranslationCache(hash: hash, provider: provider, modelId: modelId,
                                     translations: [encoded], costUSD: usage?.costUSD ?? 0)
            if let reservationId {
                if let unknownDetail = markReservationUnknownDetail {
                    let redacted = LogRedactor.redact(unknownDetail)
                    let updSQL = "UPDATE budget_reservations SET status = 'unknown', detail = ?, updated_at = ? WHERE id = ?"
                    var upd: OpaquePointer?
                    guard sqlite3_prepare_v2(db, updSQL, -1, &upd, nil) == SQLITE_OK else { throw lastError() }
                    defer { sqlite3_finalize(upd) }
                    bindText(upd, 1, redacted)
                    sqlite3_bind_double(upd, 2, Date().timeIntervalSince1970)
                    bindText(upd, 3, reservationId.uuidString)
                    guard sqlite3_step(upd) == SQLITE_DONE else { throw lastError() }
                } else {
                    var del: OpaquePointer?
                    guard sqlite3_prepare_v2(db, "DELETE FROM budget_reservations WHERE id = ?", -1, &del, nil) == SQLITE_OK else {
                        throw lastError()
                    }
                    defer { sqlite3_finalize(del) }
                    bindText(del, 1, reservationId.uuidString)
                    guard sqlite3_step(del) == SQLITE_DONE else { throw lastError() }
                }
            }
            if markReservationUnknownDetail == nil, let usage {
                try appendUsage(usage)
            }
        }
    }

    private func advancePendingResumeCheckpointLocked(projectId: UUID, completedCueIds: [UUID]) throws {
        guard !completedCueIds.isEmpty else { return }
        var sel: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT json FROM projects WHERE id = ? LIMIT 1", -1, &sel, nil) == SQLITE_OK else {
            throw lastError()
        }
        defer { sqlite3_finalize(sel) }
        bindText(sel, 1, projectId.uuidString)
        guard sqlite3_step(sel) == SQLITE_ROW,
              let ptr = sqlite3_column_text(sel, 0),
              var project = try? decodeJSON(String(cString: ptr), as: BilineProject.self),
              var checkpoint = project.pendingResumeCheckpoint else {
            return
        }
        let doneSet = Set(completedCueIds)
        let remaining = checkpoint.remainingCueIds.filter { !doneSet.contains($0) }
        if remaining.count == checkpoint.remainingCueIds.count { return }
        if remaining.isEmpty {
            project.pendingResumeCheckpoint = nil
        } else {
            checkpoint.remainingCueIds = remaining
            checkpoint.updatedAt = Date()
            project.pendingResumeCheckpoint = checkpoint
        }
        try saveProject(project, existingOnly: true)
    }

    @discardableResult
    public func saveCuesAdvancingCheckpoint(
        _ cues: [SubtitleCue],
        for projectId: UUID,
        expectedRevision: Double?,
        completedCueIds: [UUID]
    ) throws -> Double {
        var nextRevision = 0.0
        try transaction {
            nextRevision = try saveCues(cues, for: projectId, expectedRevision: expectedRevision)
            try advancePendingResumeCheckpointLocked(projectId: projectId, completedCueIds: completedCueIds)
        }
        return nextRevision
    }

    func saveTranslationCheckpoint(hash: String, provider: TranslationProvider, modelId: String,
                                   translations: [String], costUSD: Double, cues: [SubtitleCue],
                                   projectId: UUID, revision: Double?, usage: UsageRecord?,
                                   reservationId: UUID? = nil,
                                   markReservationUnknownDetail: String? = nil,
                                   completedCueIds: [UUID] = []) throws -> Double {
        var nextRevision = 0.0
        var conflict: ProjectWriteError?
        try transaction {
            try saveTranslationCache(hash: hash, provider: provider, modelId: modelId, translations: translations, costUSD: costUSD)
            if let reservationId {
                if let unknownDetail = markReservationUnknownDetail {
                    let redacted = LogRedactor.redact(unknownDetail)
                    let updSQL = "UPDATE budget_reservations SET status = 'unknown', detail = ?, updated_at = ? WHERE id = ?"
                    var upd: OpaquePointer?
                    guard sqlite3_prepare_v2(db, updSQL, -1, &upd, nil) == SQLITE_OK else { throw lastError() }
                    defer { sqlite3_finalize(upd) }
                    bindText(upd, 1, redacted)
                    sqlite3_bind_double(upd, 2, Date().timeIntervalSince1970)
                    bindText(upd, 3, reservationId.uuidString)
                    guard sqlite3_step(upd) == SQLITE_DONE else { throw lastError() }
                } else {
                    var del: OpaquePointer?
                    guard sqlite3_prepare_v2(db, "DELETE FROM budget_reservations WHERE id = ?", -1, &del, nil) == SQLITE_OK else {
                        throw lastError()
                    }
                    defer { sqlite3_finalize(del) }
                    bindText(del, 1, reservationId.uuidString)
                    guard sqlite3_step(del) == SQLITE_DONE else { throw lastError() }
                }
            }
            if markReservationUnknownDetail == nil, let usage { try appendUsage(usage) }
            do {
                nextRevision = try saveCues(cues, for: projectId, expectedRevision: revision)
                try advancePendingResumeCheckpointLocked(projectId: projectId, completedCueIds: completedCueIds)
            } catch let error as ProjectWriteError {
                // Preserve a paid response, without overwriting a newer edit or reviving a deleted project.
                conflict = error
            }
        }
        if let conflict { throw conflict }
        return nextRevision
    }

    public func loadUsageRecords() -> [UsageRecord] {
        serialized {
            let sql = "SELECT json FROM usage_ledger ORDER BY created_at DESC LIMIT 500"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            var out: [UsageRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let ptr = sqlite3_column_text(stmt, 0),
                   let item = try? decodeJSON(String(cString: ptr), as: UsageRecord.self) {
                    out.append(item)
                }
            }
            return out
        }
    }

    public func appendLog(_ entry: RunLogEntry) throws {
        let json = try encodeJSON(entry)
        try serialized {
            let sql = "INSERT OR REPLACE INTO run_logs (id, created_at, json) VALUES (?, ?, ?)"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, entry.id.uuidString)
            sqlite3_bind_double(stmt, 2, entry.createdAt.timeIntervalSince1970)
            bindText(stmt, 3, json)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
        }
    }

    public func loadLogs(limit: Int = 200) -> [RunLogEntry] {
        serialized {
            let sql = "SELECT json FROM run_logs ORDER BY created_at DESC LIMIT ?"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(limit))
            var out: [RunLogEntry] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let ptr = sqlite3_column_text(stmt, 0),
                   let item = try? decodeJSON(String(cString: ptr), as: RunLogEntry.self) {
                    out.append(item)
                }
            }
            return out.reversed()
        }
    }

    // MARK: History & Cache Cleanup

    public func deleteJob(id: UUID) throws {
        try serialized {
            let sql = "DELETE FROM task_jobs WHERE id = ?"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, id.uuidString)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
        }
    }

    public func clearCompletedJobs() throws {
        let all = loadJobs()
        for job in all where job.status == .completed || job.status == .cancelled {
            try deleteJob(id: job.id)
        }
    }

    public func clearAllJobs() throws {
        try execute("DELETE FROM task_jobs;")
    }

    public func clearUsageLedger() throws {
        try transaction {
            try execute("DELETE FROM usage_ledger;")
        }
    }

    public func clearRunLogs() throws {
        try execute("DELETE FROM run_logs;")
    }

    public func clearAllCaches() throws {
        try transaction {
            try clearTranslationCache()
            try clearASRCache()
        }
    }

    public func clearTranslationCache() throws {
        try execute("DELETE FROM translation_cache;")
    }

    public func clearASRCache() throws {
        try execute("DELETE FROM asr_cache;")
    }

    public func cacheCounts() -> (translationChunks: Int, asrChunks: Int) {
        serialized {
            func count(_ table: String) -> Int {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM \(table)", -1, &stmt, nil) == SQLITE_OK else { return 0 }
                defer { sqlite3_finalize(stmt) }
                if sqlite3_step(stmt) == SQLITE_ROW {
                    return Int(sqlite3_column_int(stmt, 0))
                }
                return 0
            }
            return (count("translation_cache"), count("asr_cache"))
        }
    }

    private func lastError() -> Error {
        let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "SQLite error"
        return NSError(domain: "Biline.SQLite", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
    }
}

// A delivery is identified by this export's UUID, independent of the transient queue
// row and run IDs. Only the owning generation may advance it. Never upsert a stale row.
extension SQLiteStore {
    var deliverySession: String { sessionId }

    func batchReceipts(projectId: UUID? = nil, taskId: UUID? = nil) throws -> [BatchDeliveryRecord] {
        try serialized {
            let sql = """
                SELECT task_id, project_id, generation, json FROM batch_deliveries
                WHERE (?1 IS NULL OR project_id=?1)
                  AND ((?2 IS NULL AND completed=0) OR task_id=?2)
                ORDER BY rowid DESC
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            if let projectId { bindText(stmt, 1, projectId.uuidString) }
            if let taskId { bindText(stmt, 2, taskId.uuidString) }
            var results = [BatchDeliveryRecord]()
            while true {
                switch sqlite3_step(stmt) {
                case SQLITE_ROW:
                    guard let rawID = sqlite3_column_text(stmt, 0),
                          let rawProject = sqlite3_column_text(stmt, 1),
                          let text = sqlite3_column_text(stmt, 3) else { throw CocoaError(.fileReadCorruptFile) }
                    let record = try decodeJSON(String(cString: text), as: BatchDeliveryRecord.self)
                    guard record.id.uuidString == String(cString: rawID),
                          record.projectId.uuidString == String(cString: rawProject),
                          record.generation == sqlite3_column_int64(stmt, 2) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    results.append(record)
                case SQLITE_DONE: return results
                default: throw lastError()
                }
            }
        }
    }

    func writeBatchReceipt(_ record: BatchDeliveryRecord) throws {
        try serialized {
            let sql = record.generation == 0
                ? "INSERT INTO batch_deliveries(task_id, project_id, generation, completed, json) VALUES (?1, ?2, ?3, ?4, ?5)"
                : "UPDATE batch_deliveries SET generation=?3, completed=?4, json=?5 WHERE task_id=?1 AND project_id=?2 AND generation=?3-1 AND completed=0"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, record.id.uuidString)
            bindText(stmt, 2, record.projectId.uuidString)
            sqlite3_bind_int64(stmt, 3, record.generation)
            // 0 pending, 1 confirmed delivered, 2 explicitly acknowledged as obsolete.
            sqlite3_bind_int(stmt, 4, record.isSuperseded ? 2 : (record.isCompleted ? 1 : 0))
            bindText(stmt, 5, try encodeJSON(record))
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
            guard sqlite3_changes(db) == 1 else { throw ProjectWriteError.conflict }
        }
    }
}
