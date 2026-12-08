import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexWorkspaceCleanupCompatibilityTests: XCTestCase {
    func testLegacyBooleanOwnerCannotManufactureTypedCleanupProof() async {
        let owner = LegacyTruthyWorkspaceOwner()

        let initialState = await owner.cleanupState
        XCTAssertEqual(initialState, .ownershipUnknown)

        let directCancel = await owner.cancelAndDrain()
        let directFinish = await owner.finishAndDrain()
        XCTAssertTrue(directCancel)
        XCTAssertTrue(directFinish)

        let cancelledState = await owner.cancelAndDrainState()
        let finishedState = await owner.finishAndDrainState()
        XCTAssertEqual(cancelledState, .ownershipUnknown)
        XCTAssertEqual(finishedState, .ownershipUnknown)
        XCTAssertEqual(owner.cancelAdmissionCount, 1)
        XCTAssertEqual(owner.cancelDrainCount, 2)
        XCTAssertEqual(owner.finishDrainCount, 2)
    }
}

private final class LegacyTruthyWorkspaceOwner: NativeCodexAccountWorkspaceOwning, @unchecked Sendable {
    private let lock = NSLock()
    private var admissions = 0
    private var cancellations = 0
    private var finishes = 0

    var cancelAdmissionCount: Int { lock.withLock { admissions } }
    var cancelDrainCount: Int { lock.withLock { cancellations } }
    var finishDrainCount: Int { lock.withLock { finishes } }

    func cancelAdmission() { lock.withLock { admissions += 1 } }
    func cancelAndDrain() async -> Bool {
        lock.withLock { cancellations += 1 }
        return true
    }
    func finishAndDrain() async -> Bool {
        lock.withLock { finishes += 1 }
        return true
    }
}
