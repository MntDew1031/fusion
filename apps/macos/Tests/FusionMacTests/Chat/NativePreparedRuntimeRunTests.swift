import Foundation
import XCTest
@testable import FusionMac

final class NativePreparedRuntimeRunTests: XCTestCase {
    func testAdapterCanReenterCancellationDuringStreamConstruction() async {
        let box = PreparedReentryBox()
        let completed = expectation(description: "reentrant stream construction returned")
        let run = NativePreparedRuntimeRun(requestID: "reentrant-start", start: {
            box.run?.requestCancellation()
            return AsyncThrowingStream { $0.finish() }
        }, cancel: { box.recordCancellation() }, cleanup: { _ in .settled }, acknowledge: { true })
        box.run = run
        Task.detached {
            do { for try await _ in run.events() {} } catch { XCTFail("Unexpected stream error: \(error)") }
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(box.cancellations, 1)
    }

    func testAdapterAcknowledgmentCanReenterWithoutReleasingTwice() async {
        let box = PreparedReentryBox()
        let completed = expectation(description: "reentrant acknowledgment returned")
        let run = NativePreparedRuntimeRun(requestID: "reentrant-ack", start: {
            AsyncThrowingStream { $0.finish() }
        }, cancel: {}, cleanup: { _ in .settled }, acknowledge: {
            box.recordAcknowledgment()
            XCTAssertFalse(box.run?.acknowledgeCleanup() ?? true, "An in-flight acknowledgment was recursively accepted")
            return true
        })
        box.run = run
        _ = await run.cleanup(.finish)
        Task.detached {
            XCTAssertTrue(run.acknowledgeCleanup())
            XCTAssertTrue(run.acknowledgeCleanup())
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(box.acknowledgments, 1)
    }

    func testUnusedReservationIsCancelledAndCannotActivateAfterCleanup() async {
        let box = PreparedReentryBox()
        let run = NativePreparedRuntimeRun(requestID: "unused", start: {
            XCTFail("Disposed reservation activated")
            return AsyncThrowingStream { $0.finish() }
        }, cancel: { box.recordCancellation() }, cleanup: { mode in
            XCTAssertEqual(mode, .cancel)
            return .settled
        }, acknowledge: { true })
        let result = await run.cleanup(.finish)
        XCTAssertEqual(result, .settled)
        XCTAssertEqual(box.cancellations, 1)
        XCTAssertTrue(run.acknowledgeCleanup())
        do {
            for try await _ in run.events() {}
            XCTFail("Disposed reservation returned a successful stream")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError, .cancelled)
        }
    }
}

private final class PreparedReentryBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var storedRun: NativePreparedRuntimeRun?
    private var cancelCount = 0
    private var ackCount = 0
    var run: NativePreparedRuntimeRun? {
        get { lock.withLock { storedRun } }
        set { lock.withLock { storedRun = newValue } }
    }
    var cancellations: Int { lock.withLock { cancelCount } }
    var acknowledgments: Int { lock.withLock { ackCount } }
    func recordCancellation() { lock.withLock { cancelCount += 1 } }
    func recordAcknowledgment() { lock.withLock { ackCount += 1 } }
}
