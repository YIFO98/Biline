#if BILINE_OFFLINE_TESTS
import Foundation
import Darwin
import SQLite3

/// Identifies a disposable test database. There is deliberately no initializer
/// taking a database path, production connection, credential, or network client.
public final class BudgetTrial: Sendable {
    fileprivate let file: URL
    public let ceiling: Int64

    public init(limitMicros: Int64) throws {
        guard limitMicros > 0 && limitMicros <= 1_000_000_000_000 else { throw TrialError.invalid }
        ceiling = limitMicros
        // Foundation normalizes /private/var back to the /var alias. SQLite
        // NOFOLLOW requires the physical parent, including all components.
        guard let raw = realpath(FileManager.default.temporaryDirectory.path, nil) else {
            throw TrialError.database
        }
        defer { free(raw) }
        let folder = URL(fileURLWithPath: String(cString:raw), isDirectory:true)
            .appendingPathComponent("BilineBudget-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        file = folder.appendingPathComponent("trial.sqlite")
    }

    public func connect() throws -> TrialLedger { try TrialLedger(trial: self) }
}

public enum TrialError: LocalizedError, Equatable {
    case invalid, database, exhausted, inFlight, receiptUnknown, retryApprovalRequired, stale

    public var errorDescription: String? {
        switch self {
        case .invalid: return "请检查模拟金额或请求编号。"
        case .database: return "临时账本不可用，本次请求未放行。"
        case .exhausted: return "余额不足。已为其他窗口或待核实的请求预留额度。"
        case .inFlight: return "相同请求已在处理，不重复发送。"
        case .receiptUnknown: return "未收到回执，已保留额度。请先核实，暂不重发。"
        case .retryApprovalRequired: return "已扣费但没有结果。再次请求前请单独确认。"
        case .stale: return "该回执已处理或不是本次请求，请刷新。"
        }
    }
}

public struct TrialRequest: Hashable, Sendable {
    public let label: String
    public let key: String
    public let estimate: Int64

    /// Amounts are integer microdollars. A key includes the logical chunk and all
    /// inputs affecting the request, never the raw HTTP body or authentication.
    public init(operation: String, label: String, fingerprint: String, estimateMicros: Int64) throws {
        guard !operation.isEmpty, !fingerprint.isEmpty, !label.isEmpty, estimateMicros > 0,
              estimateMicros <= 1_000_000_000_000 else { throw TrialError.invalid }
        self.label = label
        key = TranslationPipeline.sha256Hex(String(decoding: try JSONEncoder().encode([operation, fingerprint]), as: UTF8.self))
        estimate = estimateMicros
    }
}

public struct TrialEntry: Equatable, Sendable, Identifiable {
    public enum Phase: String, Sendable {
        case held, sent, unknown, complete, released, paidWithoutResult
    }
    public let id: UUID
    public let key: String
    public let label: String
    public let month: Int
    public let estimate: Int64
    public let actual: Int64
    public let phase: Phase
    public let checkpoint: Data?
}

public struct TrialBalance: Equatable, Sendable {
    public let limit: Int64
    public let spent: Int64
    public let held: Int64
    public var available: Int64 { max(0, limit - spent - held) }
}

public enum TrialAdmission: Sendable {
    case cached(Data)
    case reserved(UUID)
}

public enum TrialReply: Sendable {
    case completed(data: Data, actualMicros: Int64)
    case explicitlyNotCharged
    case lostReceipt
}

/// Every window can open a separate connection. Reserve + duplicate check share
/// one BEGIN IMMEDIATE transaction. Network-like work never holds the SQL lock.
public final class TrialLedger: @unchecked Sendable {
    private let queue = DispatchQueue(label: "biline.offline.budget")
    private let db: OpaquePointer
    private let trial: BudgetTrial

    fileprivate init(trial: BudgetTrial) throws {
        self.trial = trial
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(trial.file.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw TrialError.database
        }
        db = handle
        sqlite3_busy_timeout(handle, 2_000)
        try exec("""
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=FULL;
        CREATE TABLE IF NOT EXISTS attempts(
          id TEXT PRIMARY KEY, request_key TEXT NOT NULL, label TEXT NOT NULL, month INTEGER NOT NULL,
          estimate INTEGER NOT NULL CHECK(estimate>0), actual INTEGER NOT NULL DEFAULT 0 CHECK(actual>=0),
          phase TEXT NOT NULL, checkpoint BLOB
        );
        CREATE INDEX IF NOT EXISTS attempts_month ON attempts(month,phase);
        CREATE INDEX IF NOT EXISTS attempts_key ON attempts(request_key);
        CREATE UNIQUE INDEX IF NOT EXISTS one_unresolved ON attempts(request_key)
          WHERE phase IN ('held','sent','unknown');
        """)
    }

    deinit { sqlite3_close(db) }

    static func month(_ now: Date) -> Int {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return cal.component(.year, from: now) * 100 + cal.component(.month, from: now)
    }

    private enum Field { case text(String), number(Int64), bytes(Data), null }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw TrialError.database }
    }

    private func statement<T>(_ sql: String, _ values: [Field], body: (OpaquePointer) throws -> T) throws -> T {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let st else { throw TrialError.database }
        defer { sqlite3_finalize(st) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, value) in values.enumerated() {
            let n = Int32(i+1)
            let status: Int32
            switch value {
            case .text(let t): status = sqlite3_bind_text(st,n,t,-1,transient)
            case .number(let v): status = sqlite3_bind_int64(st,n,v)
            case .bytes(let data):
                status = data.withUnsafeBytes { sqlite3_bind_blob(st,n,$0.baseAddress,Int32($0.count),transient) }
            case .null: status = sqlite3_bind_null(st,n)
            }
            guard status == SQLITE_OK else { throw TrialError.database }
        }
        return try body(st)
    }

    private func transaction<T>(_ operation: () throws -> T) throws -> T {
        try queue.sync {
            try exec("BEGIN IMMEDIATE")
            do {
                let result = try operation()
                try exec("COMMIT")
                return result
            } catch {
                try? exec("ROLLBACK")
                throw error
            }
        }
    }

    private func readBalance(_ month: Int) throws -> TrialBalance {
        let sql = """
        SELECT COALESCE(SUM(actual),0),
               COALESCE(SUM(CASE WHEN phase IN ('held','sent','unknown') THEN estimate ELSE 0 END),0)
        FROM attempts WHERE month=?
        """
        return try statement(sql,[.number(Int64(month))]) { st in
            guard sqlite3_step(st) == SQLITE_ROW else { throw TrialError.database }
            return TrialBalance(limit: trial.ceiling, spent: sqlite3_column_int64(st,0), held: sqlite3_column_int64(st,1))
        }
    }

    public func balance(at date: Date = Date()) throws -> TrialBalance {
        try queue.sync { try readBalance(Self.month(date)) }
    }

    private func readEntries(key: String? = nil) throws -> [TrialEntry] {
        // A released attempt has no result and no charge. Keep it in the
        // history, but never let it hide a previous charge without a result.
        let sql = "SELECT id,request_key,label,month,estimate,actual,phase,checkpoint FROM attempts "
            + (key == nil ? "ORDER BY rowid DESC"
               : "WHERE request_key=? AND phase <> 'released' ORDER BY rowid DESC LIMIT 1")
        return try statement(sql, key.map { [.text($0)] } ?? []) { st in
            var rows = [TrialEntry]()
            while true {
                let rc = sqlite3_step(st)
                if rc == SQLITE_DONE { return rows }
                guard rc == SQLITE_ROW else { throw TrialError.database }
                func text(_ i: Int32) -> String { String(cString: sqlite3_column_text(st, i)) }
                guard let id = UUID(uuidString:text(0)), let phase = TrialEntry.Phase(rawValue:text(6)) else {
                    throw TrialError.database
                }
                let bytes = sqlite3_column_blob(st,7).map { Data(bytes:$0,count:Int(sqlite3_column_bytes(st,7))) }
                rows.append(TrialEntry(id:id, key:text(1), label:text(2), month:Int(sqlite3_column_int(st,3)),
                                       estimate:sqlite3_column_int64(st,4), actual:sqlite3_column_int64(st,5),
                                       phase:phase, checkpoint:bytes))
            }
        }
    }

    public func entries() throws -> [TrialEntry] { try queue.sync { try readEntries() } }

    /// An explicit paid retry must name the exact already-reconciled attempt.
    public func reserve(_ request: TrialRequest, retrying prior: UUID? = nil, at date: Date = Date()) throws -> TrialAdmission {
        try transaction {
            if let last = try readEntries(key: request.key).first {
                switch last.phase {
                case .held, .sent: throw TrialError.inFlight
                case .unknown: throw TrialError.receiptUnknown
                case .complete:
                    guard let data = last.checkpoint else { throw TrialError.database }
                    return .cached(data)
                case .paidWithoutResult:
                    guard last.id == prior else { throw TrialError.retryApprovalRequired }
                case .released:
                    guard prior == nil else { throw TrialError.stale }
                }
            } else if prior != nil { throw TrialError.stale }
            let month = Self.month(date)
            guard try readBalance(month).available >= request.estimate else { throw TrialError.exhausted }
            let id = UUID()
            let sql = "INSERT INTO attempts(id,request_key,label,month,estimate,phase) VALUES(?,?,?,?,?,'held')"
            try statement(sql,[.text(id.uuidString),.text(request.key),.text(request.label),.number(Int64(month)),.number(request.estimate)]) { st in
                guard sqlite3_step(st) == SQLITE_DONE else { throw TrialError.database }
            }
            return .reserved(id)
        }
    }

    private func transition(_ id: UUID, from phase: TrialEntry.Phase, to result: TrialEntry.Phase,
                            actual: Int64 = 0, checkpoint: Data? = nil) throws {
        guard actual >= 0 && actual <= 1_000_000_000_000 else { throw TrialError.invalid }
        if let checkpoint, checkpoint.isEmpty || checkpoint.count > 16_777_216 { throw TrialError.invalid }
        try transaction {
            try statement("UPDATE attempts SET phase=?,actual=?,checkpoint=? WHERE id=? AND phase=?",
                          [.text(result.rawValue),.number(actual),checkpoint.map(Field.bytes) ?? .null,
                           .text(id.uuidString),.text(phase.rawValue)]) { st in
                guard sqlite3_step(st) == SQLITE_DONE else { throw TrialError.database }
                guard sqlite3_changes(db) == 1 else { throw TrialError.stale }
            }
        }
    }

    public func markSent(_ id: UUID) throws { try transition(id, from:.held, to:.sent) }
    public func releaseUnsent(_ id: UUID) throws { try transition(id, from:.held, to:.released) }
    public func markUnknown(_ id: UUID) throws { try transition(id, from:.sent, to:.unknown) }

    public func settle(_ id: UUID, response: Data, actualMicros: Int64) throws {
        try transition(id, from:.sent, to:.complete, actual:actualMicros, checkpoint:response)
    }

    public func reconcile(_ id: UUID, verifiedChargeMicros: Int64) throws {
        try transition(id, from:.unknown, to:verifiedChargeMicros == 0 ? .released : .paidWithoutResult,
                       actual:verifiedChargeMicros)
    }

    /// Run only after the previous session is known to have stopped. Never reap
    /// another window's live attempt on a timeout.
    public func recoverStoppedAttempt(_ id: UUID, phase: TrialEntry.Phase) throws {
        switch phase {
        case .held: try releaseUnsent(id)
        case .sent: try markUnknown(id)
        default: throw TrialError.stale
        }
    }

    public func simulate(_ request: TrialRequest, retrying prior: UUID? = nil,
                         send: @Sendable () async throws -> TrialReply) async throws -> Data? {
        try Task.checkCancellation()
        let id: UUID
        switch try reserve(request, retrying: prior) {
        case .cached(let data): return data
        case .reserved(let attempt): id = attempt
        }
        if Task.isCancelled {
            try releaseUnsent(id)
            throw CancellationError()
        }
        try markSent(id)
        do {
            switch try await send() {
            case .completed(let data, let actual):
                try settle(id, response:data, actualMicros:actual)
                return data
            case .explicitlyNotCharged:
                try transition(id, from:.sent, to:.released)
                return nil
            case .lostReceipt:
                throw TrialError.receiptUnknown
            }
        } catch {
            try markUnknown(id)
            if error is CancellationError { throw CancellationError() }
            throw TrialError.receiptUnknown
        }
    }
}
#endif
