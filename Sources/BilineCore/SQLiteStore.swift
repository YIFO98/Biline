import Foundation
import SQLite3

// MARK: - Zero-Dependency SQLite Store (WAL + Atomic Checkpoints + SHA-256 Translation Cache)

public final class SQLiteStore: @unchecked Sendable {
    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "com.dyifoo.biline.sqlite", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let decoder = JSONDecoder()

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
        try setupSchema()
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
        """)
    }

    // Nested writes are only used by the synchronous checkpoint operations below.
    private func serialized<T>(_ work: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return try work() }
        return try queue.sync(execute: work)
    }

    private func transaction(_ work: () throws -> Void) throws {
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
        queue.sync {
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
                : "INSERT OR REPLACE INTO projects (id, title, updated_at, json) VALUES (?, ?, ?, ?)"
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

    @discardableResult
    public func saveProjectSnapshot(_ project: BilineProject, cues: [SubtitleCue], creating: Bool = false,
                                    expectedCueRevision: Double? = nil) throws -> Double {
        var revision = 0.0
        try transaction {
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
        queue.sync {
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
        queue.sync {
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

        public init(cues: [SubtitleCue], words: [WordTiming], savedCostHintUSD: Double) {
            self.cues = cues
            self.words = words
            self.savedCostHintUSD = savedCostHintUSD
        }
    }

    public func saveASRCache(hash: String, engine: String, modelId: String, cues: [SubtitleCue], words: [WordTiming], costUSD: Double) throws {
        let payload = try encodeJSON(CachedASRChunk(cues: cues, words: words, savedCostHintUSD: costUSD))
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
        queue.sync {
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
        queue.sync {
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
        queue.sync {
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
        queue.sync {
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
        queue.sync {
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

    func checkBudget(_ limit: Double) throws {
        let spend = try monthSpendUSD()
        if spend >= limit { throw TranslationError.budgetExceeded(currentUSD: spend, limitUSD: limit) }
    }

    func saveASRCheckpoint(hash: String, engine: String, modelId: String, cues: [SubtitleCue],
                           words: [WordTiming], costUSD: Double, usage: UsageRecord?) throws {
        try transaction {
            try saveASRCache(hash: hash, engine: engine, modelId: modelId, cues: cues, words: words, costUSD: costUSD)
            if let usage { try appendUsage(usage) }
        }
    }

    func savePartialBatch(hash: String, provider: TranslationProvider, modelId: String,
                          encoded: String, usage: UsageRecord) throws {
        try transaction {
            try saveTranslationCache(hash: hash, provider: provider, modelId: modelId,
                                     translations: [encoded], costUSD: usage.costUSD)
            try appendUsage(usage)
        }
    }

    func saveTranslationCheckpoint(hash: String, provider: TranslationProvider, modelId: String,
                                   translations: [String], costUSD: Double, cues: [SubtitleCue],
                                   projectId: UUID, revision: Double?, usage: UsageRecord?) throws -> Double {
        var nextRevision = 0.0
        var conflict: ProjectWriteError?
        try transaction {
            try saveTranslationCache(hash: hash, provider: provider, modelId: modelId, translations: translations, costUSD: costUSD)
            if let usage { try appendUsage(usage) }
            do {
                nextRevision = try saveCues(cues, for: projectId, expectedRevision: revision)
            } catch let error as ProjectWriteError {
                // Preserve a paid response, without overwriting a newer edit or reviving a deleted project.
                conflict = error
            }
        }
        if let conflict { throw conflict }
        return nextRevision
    }

    public func loadUsageRecords() -> [UsageRecord] {
        queue.sync {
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
        queue.sync {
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
        try execute("DELETE FROM usage_ledger;")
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
        queue.sync {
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
