#if BILINE_OFFLINE_TESTS
import Foundation
import XCTest
@testable import BilineCore

final class TemporaryBudgetTests: XCTestCase {
    private func request(_ tag: String, cost: Int64 = 60_000) throws -> TrialRequest {
        try TrialRequest(operation:"translation", label:"片段 \(tag)", fingerprint:tag, estimateMicros:cost)
    }

    private func held(_ value: TrialAdmission) throws -> UUID {
        guard case .reserved(let ticket) = value else { throw TrialError.invalid }
        return ticket
    }

    func testOnlyOneWindowCanReserveLastAllowance() async throws {
        let trial = try BudgetTrial(limitMicros:100_000)
        let a = try trial.connect(), b = try trial.connect()
        let requests = try [request("A"),request("B")]
        for _ in 0..<20 {
            let wins = await withTaskGroup(of: UUID?.self, returning: [UUID].self) { group in
                for (ledger, request) in zip([a,b],requests) {
                    group.addTask {
                        guard case .reserved(let id) = try? ledger.reserve(request) else { return nil }
                        return id
                    }
                }
                var tickets = [UUID]()
                for await value in group { if let value { tickets.append(value) } }
                return tickets
            }
            XCTAssertEqual(wins.count, 1)
            XCTAssertEqual(try a.balance().available, 40_000)
            XCTAssertEqual(try a.balance(), try b.balance())
            try b.releaseUnsent(try XCTUnwrap(wins.first))
        }
    }

    func testReopenRestoresExactCheckpointAndLostReceiptBlocksReplay() async throws {
        let trial = try BudgetTrial(limitMicros:100_000)
        let first = try request("a",cost:20_000), second = try request("b")
        let data = Data("首块不重发".utf8)
        do {
            let db = try trial.connect()
            _ = try await db.simulate(first) { .completed(data:data, actualMicros:15_000) }
            do { _ = try await db.simulate(second) { throw URLError(.timedOut) }; XCTFail() }
            catch TrialError.receiptUnknown {}
        }
        let other = try trial.connect()
        let cached = try await other.simulate(first) { XCTFail("Duplicate request"); return .lostReceipt }
        XCTAssertEqual(cached,data)
        XCTAssertEqual(try other.balance().spent,15_000)
        XCTAssertEqual(try other.balance().available,25_000)
        XCTAssertThrowsError(try other.reserve(second)) { XCTAssertEqual($0 as? TrialError,.receiptUnknown) }
        let unknown = try XCTUnwrap(other.entries().first { $0.phase == .unknown })
        try other.reconcile(unknown.id,verifiedChargeMicros:30_000)
        XCTAssertEqual(try other.balance().held,0)
        XCTAssertEqual(try other.balance().spent,45_000)
        XCTAssertThrowsError(try other.reconcile(unknown.id,verifiedChargeMicros:0))
        XCTAssertThrowsError(try other.reserve(second)) { XCTAssertEqual($0 as? TrialError,.retryApprovalRequired) }
        XCTAssertThrowsError(try other.reserve(second,retrying:unknown.id)) { XCTAssertEqual($0 as? TrialError,.exhausted) }
    }

    func testExplicitRetryAfterVerifiedChargeAndDifferentFingerprint() async throws {
        let db = try BudgetTrial(limitMicros:200_000).connect()
        let r = try request("a")
        let id = try held(db.reserve(r))
        try db.markSent(id)
        try db.markUnknown(id)
        try db.reconcile(id,verifiedChargeMicros:50_000)
        XCTAssertThrowsError(try db.reserve(r,retrying:UUID()))
        let confirmed = try await db.simulate(r,retrying:id) { .completed(data:Data([9]),actualMicros:47_000) }
        XCTAssertEqual(confirmed,Data([9]))
        XCTAssertEqual(try db.balance().spent,97_000)
        let otherVersion = try request("a-with-updated-context")
        let next = try held(db.reserve(otherVersion))
        try db.releaseUnsent(next)
        XCTAssertEqual(try db.entries().count,3)
    }

    func testInterruptedBeforeAndAfterDispatchAreDifferent() throws {
        let trial = try BudgetTrial(limitMicros:100_000)
        let a = try trial.connect()
        let b = try trial.connect()
        let unsent = try held(a.reserve(request("A",cost:30_000)))
        let sent = try held(a.reserve(request("B",cost:40_000)))
        try a.markSent(sent)
        XCTAssertThrowsError(try b.reserve(request("B",cost:40_000))) { XCTAssertEqual($0 as? TrialError,.inFlight) }
        try b.recoverStoppedAttempt(unsent,phase:.held)
        try b.recoverStoppedAttempt(sent,phase:.sent)
        XCTAssertEqual(try a.balance().held,40_000)
        XCTAssertThrowsError(try a.settle(sent,response:Data([1]),actualMicros:1000))
        try a.reconcile(sent,verifiedChargeMicros:0)
        XCTAssertEqual(try a.balance().available,100_000)
        let retry = try held(b.reserve(request("B")))
        try b.markSent(retry)
        try b.settle(retry,response:Data([2]),actualMicros:101_000)
        XCTAssertEqual(try a.balance().available,0)
        XCTAssertEqual(try a.balance().spent,101_000)
        XCTAssertThrowsError(try a.reserve(request("C",cost:1)))
    }

    func testMicrodollarsPacificRolloverAndNoApplicationTables() throws {
        XCTAssertThrowsError(try BudgetTrial(limitMicros: -1))
        let db = try BudgetTrial(limitMicros:5).connect()
        let boundary = try XCTUnwrap(ISO8601DateFormatter().date(from:"2027-01-01T08:00:00Z"))
        let previous = boundary.addingTimeInterval(-1)
        let key = try request("speech",cost:5)
        let id = try held(db.reserve(key,at:previous))
        try db.markSent(id)
        try db.markUnknown(id)
        XCTAssertEqual(try db.balance(at:boundary).available,5)
        XCTAssertThrowsError(try db.reserve(key,at:boundary))
        try db.reconcile(id,verifiedChargeMicros:4)
        XCTAssertEqual(try db.balance(at:previous).spent,4)
        XCTAssertEqual(try db.balance(at:boundary).spent,0)
        let app = try SQLiteStore(path:":memory:")
        try app.clearUsageLedger()
        XCTAssertEqual(try db.balance(at:previous).spent,4)
        XCTAssertTrue(app.loadUsageRecords().isEmpty)
    }

    func testMalformedSettlementAndCancellationNeverSilentlyRelease() async throws {
        let db = try BudgetTrial(limitMicros:100_000).connect()
        do {
            _ = try await db.simulate(request("bad",cost:20_000)) { .completed(data:Data(),actualMicros:1) }
            XCTFail()
        } catch TrialError.receiptUnknown {}
        do {
            _ = try await db.simulate(request("cancel",cost:20_000)) { throw CancellationError() }
            XCTFail()
        } catch is CancellationError {}
        let noCharge = try await db.simulate(request("negative")) { .explicitlyNotCharged }
        XCTAssertNil(noCharge)
        XCTAssertEqual(try db.balance().held,40_000)
        XCTAssertEqual(try db.entries().filter { $0.phase == .unknown }.count,2)
    }
}
#endif
