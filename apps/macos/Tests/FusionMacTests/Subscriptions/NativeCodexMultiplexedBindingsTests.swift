import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeCodexMultiplexedBindingsTests: XCTestCase {
    private typealias Bindings = NativeCodexMultiplexedBindings
    private typealias Budget = NativeCodexMultiplexedRPCBudget

    private func expect(_ error: NativeCodexTransportError, _ action: () throws -> Void) {
        XCTAssertThrowsError(try action()) { XCTAssertEqual($0 as? NativeCodexTransportError, error) }
    }

    func testResponseFirstAndNotificationFirstBindExactIndependentOwners() throws {
        let budget = Budget(), bindings = Bindings(budget: budget)
        let a = try budget.reserveRun(), b = try budget.reserveRun()
        try bindings.register(a); try bindings.register(b)

        try bindings.beginThread(a)
        let aThread = try bindings.confirmThread("thread-A", for: a)
        XCTAssertTrue(aThread.run === a); XCTAssertFalse(aThread.confirmed); XCTAssertFalse(aThread.sealed)
        try bindings.beginTurn(a)
        let aTurn = try bindings.confirmTurn("turn-A", for: a)
        XCTAssertTrue(aTurn.run === a); XCTAssertTrue(aTurn.confirmed)

        // A's already-bound route stays available while B owns the one bootstrap slot.
        try bindings.beginThread(b)
        let aDuringBStart = try bindings.observedThread("thread-A")
        XCTAssertTrue(aDuringBStart.run === a); XCTAssertTrue(aDuringBStart.confirmed)
        let bCandidate = try bindings.observedThread("thread-B")
        XCTAssertTrue(bCandidate.run === b); XCTAssertFalse(bCandidate.confirmed)
        let bThread = try bindings.confirmThread("thread-B", for: b)
        XCTAssertTrue(bThread.run === b); XCTAssertFalse(bThread.confirmed)
        try bindings.beginTurn(b)
        let bCandidateTurn = try bindings.observedTurn("turn-B", thread: "thread-B")
        XCTAssertTrue(bCandidateTurn.run === b); XCTAssertFalse(bCandidateTurn.confirmed)
        let bTurn = try bindings.confirmTurn("turn-B", for: b)
        XCTAssertTrue(bTurn.run === b); XCTAssertTrue(bTurn.confirmed)

        XCTAssertTrue((try bindings.lookup(thread: "thread-A", turn: "turn-A")).run === a)
        XCTAssertTrue((try bindings.lookup(thread: "thread-B", turn: "turn-B")).run === b)
    }

    func testLateAcknowledgementForCancelledBootstrapRemainsSealed() throws {
        let budget = Budget(), bindings = Bindings(budget: budget), run = try budget.reserveRun()
        try bindings.register(run); try bindings.beginThread(run)
        XCTAssertTrue(bindings.seal(run))

        let late = try bindings.confirmThread("thread-A", for: run)
        XCTAssertTrue(late.run === run); XCTAssertTrue(late.sealed); XCTAssertFalse(late.confirmed)
        expect(.invalidRequest) { try bindings.beginTurn(run) }
    }

    func testRunningBRemainsRoutableWhileASerializedBootstrapIsPending() throws {
        let budget = Budget(), bindings = Bindings(budget: budget)
        let a = try budget.reserveRun(), b = try budget.reserveRun()
        try bindings.register(a); try bindings.register(b)

        try bindings.beginThread(b)
        _ = try bindings.confirmThread("thread-B", for: b)
        try bindings.beginTurn(b)
        _ = try bindings.confirmTurn("turn-B", for: b)

        try bindings.beginThread(a)
        let bDuringAStart = try bindings.lookup(thread: "thread-B", turn: "turn-B")
        XCTAssertTrue(bDuringAStart.run === b); XCTAssertTrue(bDuringAStart.confirmed); XCTAssertFalse(bDuringAStart.sealed)
        let aCandidate = try bindings.observedThread("thread-A")
        XCTAssertTrue(aCandidate.run === a); XCTAssertFalse(aCandidate.confirmed)
    }

    func testExternallySealedBudgetMakesAnExistingRouteSealed() throws {
        let budget = Budget(), bindings = Bindings(budget: budget), run = try budget.reserveRun()
        try bindings.register(run); try bindings.beginThread(run)
        _ = try bindings.confirmThread("thread-A", for: run)
        try bindings.beginTurn(run)
        _ = try bindings.confirmTurn("turn-A", for: run)

        XCTAssertTrue(budget.seal(run))
        let route = try bindings.lookup(thread: "thread-A", turn: "turn-A")
        XCTAssertTrue(route.run === run); XCTAssertTrue(route.confirmed); XCTAssertTrue(route.sealed)
    }

    func testConflictingLiveAndRetiredThreadIdentitiesFailTheSharedBinding() throws {
        do {
            let budget = Budget(), bindings = Bindings(budget: budget)
            let a = try budget.reserveRun(), b = try budget.reserveRun()
            try bindings.register(a); try bindings.register(b)
            try bindings.beginThread(a)
            _ = try bindings.confirmThread("thread-A", for: a)
            try bindings.beginThread(b)
            expect(.unexpectedResponse) { _ = try bindings.confirmThread("thread-A", for: b) }
            XCTAssertEqual(bindings.failure, .unexpectedResponse); XCTAssertTrue(budget.snapshot.sealed)
        }

        do {
            let budget = Budget(), bindings = Bindings(budget: budget)
            let retired = try budget.reserveRun(), next = try budget.reserveRun()
            try bindings.register(retired); try bindings.register(next)
            try bindings.beginThread(retired)
            _ = try bindings.confirmThread("thread-retired", for: retired)
            XCTAssertTrue(bindings.seal(retired))
            try bindings.retire(retired)
            XCTAssertTrue(budget.retireReservation(retired))
            XCTAssertTrue(bindings.isRetired(thread: "thread-retired"))

            try bindings.beginThread(next)
            expect(.unexpectedResponse) { _ = try bindings.observedThread("thread-retired") }
            XCTAssertEqual(bindings.failure, .unexpectedResponse); XCTAssertTrue(budget.snapshot.sealed)
        }
    }

    func testForeignClosedAndRetiredOwnersCannotRegisterAgain() throws {
        let budget = Budget(), bindings = Bindings(budget: budget), foreignBudget = Budget()
        let foreign = try foreignBudget.reserveRun()
        expect(.invalidRequest) { try bindings.register(foreign) }

        let cancelled = try budget.reserveRun()
        XCTAssertTrue(budget.seal(cancelled))
        expect(.invalidRequest) { try bindings.register(cancelled) }

        let retired = try budget.reserveRun()
        try bindings.register(retired)
        XCTAssertTrue(bindings.seal(retired))
        try bindings.retire(retired)
        XCTAssertTrue(budget.retireReservation(retired))
        expect(.invalidRequest) { try bindings.register(retired) }
    }

    func testUnclaimedBootstrapRetiresOnlyAfterWriterAndResponseSettle() throws {
        let budget = Budget(), bindings = Bindings(budget: budget), run = try budget.reserveRun()
        try bindings.register(run); try bindings.beginThread(run)
        let ticket = try budget.begin(.threadStart, for: run)
        XCTAssertTrue(bindings.seal(run))
        XCTAssertFalse(budget.unwrittenThreadStartSettled(run))
        expect(.invalidRequest) { try bindings.retire(run) }

        XCTAssertTrue(budget.writerJoined(ticket))
        XCTAssertFalse(budget.unwrittenThreadStartSettled(run))
        expect(.invalidRequest) { try bindings.retire(run) }

        XCTAssertTrue(budget.responseResolved(ticket))
        XCTAssertTrue(budget.unwrittenThreadStartSettled(run))
        try bindings.retire(run)
        XCTAssertTrue(budget.retireReservation(run))
    }

    func testClaimedThreadStartCannotRetireAsUnwrittenEvenAfterSettlement() throws {
        let budget = Budget(), bindings = Bindings(budget: budget), run = try budget.reserveRun()
        try bindings.register(run); try bindings.beginThread(run)
        let ticket = try budget.begin(.threadStart, for: run)
        XCTAssertTrue(budget.claimWrite(ticket))
        XCTAssertTrue(bindings.seal(run))
        XCTAssertTrue(budget.writerJoined(ticket)); XCTAssertTrue(budget.responseResolved(ticket))
        XCTAssertFalse(budget.unwrittenThreadStartSettled(run))
        expect(.invalidRequest) { try bindings.retire(run) }
    }

    func testLifetimeLimitRetainsThirtyTwoOwnersWhileBudgetAllowsOnlyFourLive() throws {
        let budget = Budget(), bindings = Bindings(budget: budget)
        let firstFour = try (0..<4).map { _ in try budget.reserveRun() }
        for run in firstFour { try bindings.register(run) }
        XCTAssertEqual(budget.snapshot.admittedRuns, 4)
        expect(.busy) { _ = try budget.reserveRun() }

        for run in firstFour {
            XCTAssertTrue(bindings.seal(run)); try bindings.retire(run)
            XCTAssertTrue(budget.retireReservation(run))
        }
        for _ in 4..<Bindings.maximumLifetimeRuns {
            let run = try budget.reserveRun()
            try bindings.register(run)
            XCTAssertTrue(bindings.seal(run)); try bindings.retire(run)
            XCTAssertTrue(budget.retireReservation(run))
        }

        let overflow = try budget.reserveRun()
        expect(.sessionExhausted) { try bindings.register(overflow) }
        XCTAssertEqual(budget.snapshot.admittedRuns, 1)
    }

    func testVisuallyEquivalentUnicodeWireIDsRemainByteDistinct() throws {
        let composed = "thread-caf\u{00E9}"
        let decomposed = "thread-cafe\u{0301}"
        XCTAssertEqual(composed, decomposed)
        XCTAssertNotEqual(Data(composed.utf8), Data(decomposed.utf8))

        let budget = Budget(), bindings = Bindings(budget: budget)
        let a = try budget.reserveRun(), b = try budget.reserveRun()
        try bindings.register(a); try bindings.register(b)
        try bindings.beginThread(a)
        let aRoute = try bindings.confirmThread(composed, for: a)
        try bindings.beginThread(b)
        let bRoute = try bindings.confirmThread(decomposed, for: b)
        XCTAssertTrue(aRoute.run === a); XCTAssertTrue(bRoute.run === b)
        XCTAssertEqual(Data(aRoute.threadID.utf8), Data(composed.utf8))
        XCTAssertEqual(Data(bRoute.threadID.utf8), Data(decomposed.utf8))
    }

    func testVisuallyEquivalentTurnCandidateAndAcknowledgementConflict() throws {
        let composed = "turn-caf\u{00E9}"
        let decomposed = "turn-cafe\u{0301}"
        XCTAssertEqual(composed, decomposed)
        XCTAssertNotEqual(Data(composed.utf8), Data(decomposed.utf8))

        let budget = Budget(), bindings = Bindings(budget: budget), run = try budget.reserveRun()
        try bindings.register(run); try bindings.beginThread(run)
        _ = try bindings.confirmThread("thread-A", for: run)
        try bindings.beginTurn(run)
        _ = try bindings.observedTurn(composed, thread: "thread-A")
        expect(.unexpectedResponse) { _ = try bindings.confirmTurn(decomposed, for: run) }
        XCTAssertEqual(bindings.failure, .unexpectedResponse); XCTAssertTrue(budget.snapshot.sealed)
    }
}
