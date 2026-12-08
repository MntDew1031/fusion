import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class ProjectFileWritePreparedEnrollmentTests: XCTestCase {
    func testPreparedEnrollmentBorrowsExactBytesAndFencesReentrantBegin() async throws {
        let harness = try await T5Harness(retainingVerifiedFixture: false)
        defer { harness.remove() }
        try harness.operation.withPreparedSnapshot(expecting: harness.operation.key) { baseline, proposed in
            XCTAssertEqual(Data(baseline), harness.baseline)
            XCTAssertEqual(Data(proposed), harness.proposal)
            XCTAssertFalse(harness.operation.begin(expecting: harness.operation.key))
            XCTAssertThrowsError(try harness.operation.withPreparedSnapshot(expecting: harness.operation.key) { _, _ in
                XCTFail("Reentrant prepared enrollment")
            })
        }
        _ = try await harness.execute()
        let result = try XCTUnwrap(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
        XCTAssertTrue(result.consume(expecting: harness.operation.key) { $0.proposedBytes == harness.proposal })
        XCTAssertThrowsError(try harness.operation.withPreparedSnapshot(expecting: harness.operation.key) { _, _ in
            XCTFail("Finished enrollment")
        })
        await harness.close()
    }

    func testPreparedEnrollmentRejectsForeignAndAlreadyRunningOperation() async throws {
        let harness = try await T5Harness(retainingVerifiedFixture: false)
        defer { harness.remove() }
        let foreign = ProjectFileWriteOperationKey(accessKey: harness.operation.key.accessKey, generation: UUID())
        XCTAssertThrowsError(try harness.operation.withPreparedSnapshot(expecting: foreign) { _, _ in XCTFail("Foreign") })
        XCTAssertTrue(harness.operation.begin(expecting: harness.operation.key))
        XCTAssertThrowsError(try harness.operation.withPreparedSnapshot(expecting: harness.operation.key) { _, _ in XCTFail("Running") })
        XCTAssertTrue(harness.operation.requestCancellation(expecting: harness.operation.key))
        _ = await harness.operation.terminalObservation()
        XCTAssertNil(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
        await harness.close()
    }

    func testCancellationDuringPreparedEnrollmentFailsRecheckThenDrainsBorrow() async throws {
        let harness = try await T5Harness(retainingVerifiedFixture: false)
        defer { harness.remove() }
        XCTAssertThrowsError(try harness.operation.withPreparedSnapshot(expecting: harness.operation.key) { baseline, proposed in
            XCTAssertTrue(harness.operation.requestCancellation(expecting: harness.operation.key))
            XCTAssertEqual(Data(baseline), harness.baseline)
            XCTAssertEqual(Data(proposed), harness.proposal)
            XCTAssertEqual(harness.budget.snapshot().count(.retainedSourceSaveByte), 3_571_712)
        })
        let terminal = await harness.operation.terminalObservation()
        XCTAssertFalse(terminal.commitMayHaveHappened)
        XCTAssertTrue(terminal.cancellationRequested)
        XCTAssertNil(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
        XCTAssertEqual(harness.budget.snapshot().count(.retainedSourceSaveByte), 0)
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
        await harness.close()
    }

    func testThrowingPreparedEnrollmentReleasesFenceWithoutChangingAttempt() async throws {
        let harness = try await T5Harness(retainingVerifiedFixture: false)
        defer { harness.remove() }
        enum Rejected: Error { case validation }
        XCTAssertThrowsError(try harness.operation.withPreparedSnapshot(expecting: harness.operation.key) { _, _ in throw Rejected.validation })
        try harness.operation.withPreparedSnapshot(expecting: harness.operation.key) { _, _ in }
        _ = try await harness.execute()
        let result = try XCTUnwrap(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
        XCTAssertTrue(result.consume(expecting: harness.operation.key) { $0.proposedBytes == harness.proposal })
        await harness.close()
    }
}
