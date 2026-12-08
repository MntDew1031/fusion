import XCTest
@testable import FusionMac

final class NativeReconnectScheduleTests: XCTestCase {
    func testBackoffRepeatsFifteenSecondsWithoutResettingFiveMinuteBudget() {
        let start = ContinuousClock().now
        var schedule = NativeReconnectSchedule(disconnectedAt: start)
        var now = start
        for expected in [Duration.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15), .seconds(15)] {
            let delay = schedule.delayAfterFailure(at: now)
            XCTAssertEqual(delay, expected)
            now = now.advanced(by: expected)
        }
        XCTAssertEqual(schedule.deadline, start.advanced(by: .seconds(300)))
    }

    func testWakeAndPathAttemptsAreImmediateAndDoNotResetBackoff() {
        let start = ContinuousClock().now
        var schedule = NativeReconnectSchedule(disconnectedAt: start)
        XCTAssertEqual(schedule.delayAfterFailure(at: start), .seconds(1))
        XCTAssertEqual(schedule.immediateDelay(at: start.advanced(by: .milliseconds(100))), .zero)
        XCTAssertEqual(schedule.immediateDelay(at: start.advanced(by: .milliseconds(200))), .zero)
        XCTAssertEqual(schedule.delayAfterFailure(at: start.advanced(by: .milliseconds(200))), .seconds(2))
        XCTAssertEqual(schedule.deadline, start.advanced(by: .seconds(300)))
    }

    func testFinalDelayStopsAtDeadlineAndNoAttemptStartsThere() {
        let start = ContinuousClock().now
        var schedule = NativeReconnectSchedule(disconnectedAt: start)
        XCTAssertEqual(schedule.delayAfterFailure(at: start.advanced(by: .seconds(298))), .seconds(1))
        XCTAssertEqual(schedule.delayAfterFailure(at: start.advanced(by: .seconds(298))), .seconds(2))
        XCTAssertFalse(schedule.canAttempt(at: start.advanced(by: .seconds(300))))
        XCTAssertNil(schedule.immediateDelay(at: start.advanced(by: .seconds(300))))
        XCTAssertNil(schedule.delayAfterFailure(at: start.advanced(by: .seconds(300))))
    }
}
