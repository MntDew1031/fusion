import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexMultiplexedRPCBudgetTests: XCTestCase {
    private typealias Budget = NativeCodexMultiplexedRPCBudget
    private func finish(_ ticket: Budget.Ticket, in budget: Budget) {
        XCTAssertTrue(budget.writerJoined(ticket))
        XCTAssertTrue(budget.responseResolved(ticket))
    }
    private func expect(_ error: NativeCodexTransportError, _ action: () throws -> Void) {
        XCTAssertThrowsError(try action()) { XCTAssertEqual($0 as? NativeCodexTransportError, error) }
    }
    func testFourBusyStartsLeaveFourStopSlotsThenFourUnsubscribeSlots() throws {
        let budget = Budget()
        let runs = try (0..<4).map { _ in try budget.reserveRun() }
        let starts = try runs.map { try budget.begin(.threadStart, for: $0) }
        expect(.busy) { _ = try budget.beginAccountRequest() }
        expect(.busy) { _ = try budget.reserveRun() }
        for run in runs { XCTAssertTrue(budget.seal(run)) }
        let stops = try runs.map { try budget.begin(.interrupt, for: $0) }
        XCTAssertEqual(budget.snapshot.ordinaryRPCs, 4)
        XCTAssertEqual(budget.snapshot.cleanupRPCs, 4)
        expect(.busy) { _ = try budget.begin(.unsubscribe, for: runs[0]) }
        stops.forEach { finish($0, in: budget) }
        let unsubscribes = try runs.map { try budget.begin(.unsubscribe, for: $0) }
        XCTAssertEqual(Set((starts + stops + unsubscribes).map(\.id)).count, 12)
        unsubscribes.forEach { finish($0, in: budget) }
        XCTAssertFalse(budget.retireReservation(runs[0]))
        starts.forEach { finish($0, in: budget) }
        runs.forEach { XCTAssertTrue(budget.retireReservation($0)) }
        XCTAssertTrue(budget.snapshot.isAccountingIdle)
    }
    func testCatalogueCannotConsumeLastRunsStartupOrStopIDs() throws {
        let budget = Budget()
        for _ in 0..<124 { finish(try budget.beginAccountRequest(), in: budget) }
        let run = try budget.reserveRun()
        expect(.sessionExhausted) { _ = try budget.beginAccountRequest() }
        var ids: [Int] = []
        for phase in Budget.Phase.allCases {
            let ticket = try budget.begin(phase, for: run)
            ids.append(ticket.id); finish(ticket, in: budget)
        }
        XCTAssertEqual(ids, [125, 126, 127, 128])
        XCTAssertTrue(budget.seal(run)); XCTAssertTrue(budget.retireReservation(run))
        expect(.sessionExhausted) { _ = try budget.reserveRun() }
        expect(.sessionExhausted) { _ = try budget.beginAccountRequest() }
    }
    func testRefusedReservationDoesNotStealRemainingControlIDs() throws {
        let budget = Budget()
        for _ in 0..<125 { finish(try budget.beginAccountRequest(), in: budget) }
        let before = budget.snapshot
        expect(.sessionExhausted) { _ = try budget.reserveRun() }
        XCTAssertEqual(budget.snapshot, before)
        for expected in 126...128 {
            let ticket = try budget.beginAccountRequest()
            XCTAssertEqual(ticket.id, expected); finish(ticket, in: budget)
        }
    }
    func testBothWriterJoinAndContinuationResolutionAreRequiredToReturnSlot() throws {
        let budget = Budget()
        let tickets = try (0..<4).map { _ in try budget.beginAccountRequest() }
        for ticket in tickets { XCTAssertTrue(budget.responseResolved(ticket)) }
        expect(.busy) { _ = try budget.beginAccountRequest() }
        XCTAssertTrue(budget.writerJoined(tickets[0]))
        XCTAssertFalse(budget.writerJoined(tickets[0]))
        XCTAssertFalse(budget.responseResolved(tickets[0]))
        let next = try budget.beginAccountRequest()
        XCTAssertEqual(next.id, 5)
        XCTAssertTrue(budget.writerJoined(next))
        expect(.busy) { _ = try budget.beginAccountRequest() }
        XCTAssertTrue(budget.responseResolved(next))
        XCTAssertEqual(try budget.beginAccountRequest().id, 6)
    }
    func testForeignAndRetiredTokensCannotReleaseOrClaimSuccessorWork() throws {
        let old = Budget(), current = Budget()
        let oldRun = try old.reserveRun(), currentRun = try current.reserveRun()
        let oldTicket = try old.begin(.threadStart, for: oldRun)
        let currentTicket = try current.begin(.threadStart, for: currentRun)
        XCTAssertEqual(oldTicket.id, currentTicket.id)
        let before = current.snapshot
        XCTAssertFalse(current.claimWrite(oldTicket))
        XCTAssertFalse(current.writerJoined(oldTicket))
        XCTAssertFalse(current.responseResolved(oldTicket))
        XCTAssertFalse(current.seal(oldRun))
        XCTAssertFalse(current.retireReservation(oldRun))
        expect(.cancelled) { _ = try current.begin(.interrupt, for: oldRun) }
        XCTAssertEqual(current.snapshot, before)
        XCTAssertTrue(current.seal(currentRun)); finish(currentTicket, in: current)
        XCTAssertTrue(current.retireReservation(currentRun))
        let successor = try current.reserveRun()
        XCTAssertFalse(current.retireReservation(currentRun))
        XCTAssertFalse(successor === currentRun)
        XCTAssertEqual(current.snapshot.admittedRuns, 1)
    }
    func testStopBlocksUnclaimedStartupWriteButKeepsCleanupAvailable() throws {
        let budget = Budget(), run = try Budget().reserveRun()
        expect(.cancelled) { _ = try budget.begin(.turnStart, for: run) }
        let own = try budget.reserveRun()
        let start = try budget.begin(.turnStart, for: own)
        XCTAssertTrue(budget.seal(own))
        XCTAssertFalse(budget.claimWrite(start))
        XCTAssertEqual(budget.turnStartWriteWasClaimed(own), false)
        expect(.cancelled) { _ = try budget.begin(.threadStart, for: own) }
        let stop = try budget.begin(.interrupt, for: own)
        XCTAssertTrue(budget.claimWrite(stop))
        finish(start, in: budget); finish(stop, in: budget)
        XCTAssertTrue(budget.retireReservation(own))
    }
    func testClaimedTurnRemainsAmbiguousAfterCancellationAndWriterJoin() throws {
        let budget = Budget(), run = try Budget().reserveRun()
        XCTAssertNil(budget.turnStartWriteWasClaimed(run))
        let own = try budget.reserveRun(), ticket = try budget.begin(.turnStart, for: own)
        XCTAssertTrue(budget.claimWrite(ticket)); XCTAssertTrue(budget.seal(own))
        XCTAssertFalse(budget.claimWrite(ticket))
        finish(ticket, in: budget)
        XCTAssertEqual(budget.turnStartWriteWasClaimed(own), true)
        // This retained claim is accounting evidence only; it cannot become a
        // no-start receipt just because the writer subsequently returned.
    }
    func testResolvedUnclaimedRPCNeverStartsPhysicalWrite() throws {
        let budget = Budget(), run = try budget.reserveRun()
        let account = try budget.beginAccountRequest()
        let startup = try budget.begin(.turnStart, for: run)
        for ticket in [account, startup] {
            XCTAssertTrue(budget.responseResolved(ticket))
            XCTAssertFalse(budget.claimWrite(ticket), "A cancelled continuation cannot start a queued physical write")
            XCTAssertTrue(budget.writerJoined(ticket))
        }
        XCTAssertEqual(budget.turnStartWriteWasClaimed(run), false)
    }
    func testAccountSealClosesAllAdmissionWithoutForgivingOutstandingWork() throws {
        let budget = Budget(), run = try budget.reserveRun()
        let ticket = try budget.begin(.interrupt, for: run)
        budget.sealAccount()
        expect(.cancelled) { _ = try budget.reserveRun() }
        expect(.cancelled) { _ = try budget.beginAccountRequest() }
        expect(.cancelled) { _ = try budget.begin(.unsubscribe, for: run) }
        XCTAssertFalse(budget.claimWrite(ticket))
        XCTAssertTrue(budget.seal(run)); XCTAssertFalse(budget.retireReservation(run))
        finish(ticket, in: budget); XCTAssertTrue(budget.retireReservation(run))
        XCTAssertTrue(budget.snapshot.isAccountingIdle)
        XCTAssertTrue(budget.snapshot.sealed)
    }
    func testConcurrentReservationHasNoOverAdmissionOrLostCredits() {
        let budget = Budget(), capture = Capture()
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            do { capture.record(try budget.reserveRun()) }
            catch { capture.record(error) }
        }
        XCTAssertEqual(capture.runs.count, 4)
        XCTAssertEqual(capture.errors.count, 28)
        XCTAssertTrue(capture.errors.allSatisfy { $0 as? NativeCodexTransportError == .busy })
        XCTAssertEqual(budget.snapshot.unreservedIDs, 112)
    }
    private final class Capture: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var runs: [Budget.Run] = []
        private(set) var errors: [Error] = []
        func record(_ value: Budget.Run) { lock.withLock { runs.append(value) } }
        func record(_ error: Error) { lock.withLock { errors.append(error) } }
    }
}
