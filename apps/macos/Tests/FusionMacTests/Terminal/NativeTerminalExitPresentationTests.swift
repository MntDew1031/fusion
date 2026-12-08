import XCTest
@testable import FusionMac

final class NativeTerminalExitPresentationTests: XCTestCase {
    func testNormalExitStatusIsPresented() {
        XCTAssertEqual(NativeTerminalExitPresentation.outcome(rawWaitStatus: 0), "exit 0")
        XCTAssertEqual(NativeTerminalExitPresentation.outcome(rawWaitStatus: 7 << 8), "exit 7")
    }

    func testSignalTerminationIsPresented() {
        XCTAssertEqual(NativeTerminalExitPresentation.outcome(rawWaitStatus: 9), "signal 9")
    }

    func testUnavailableOrUndecodableStatusFallsBack() {
        XCTAssertNil(NativeTerminalExitPresentation.outcome(rawWaitStatus: nil))
        XCTAssertNil(NativeTerminalExitPresentation.outcome(rawWaitStatus: -1))
        XCTAssertNil(NativeTerminalExitPresentation.outcome(rawWaitStatus: 0x1_0000))
        XCTAssertNil(NativeTerminalExitPresentation.outcome(rawWaitStatus: 0x80))
    }

    func testCoreDumpAndStoppedOrContinuedStatusesAreNotNormalExits() {
        XCTAssertEqual(NativeTerminalExitPresentation.outcome(rawWaitStatus: 9 | 0x80), "signal 9")
        XCTAssertNil(NativeTerminalExitPresentation.outcome(rawWaitStatus: 0x117f))
        XCTAssertNil(NativeTerminalExitPresentation.outcome(rawWaitStatus: 0x137f))
        XCTAssertNil(NativeTerminalExitPresentation.outcome(rawWaitStatus: 0xffff))
    }

    func testOutcomeIsClearedUnlessSnapshotIsExited() {
        XCTAssertEqual(
            NativeTerminalExitPresentation.outcome(state: .exited, rawWaitStatus: 7 << 8),
            "exit 7")
        XCTAssertNil(
            NativeTerminalExitPresentation.outcome(state: .running, rawWaitStatus: 7 << 8))
        XCTAssertNil(
            NativeTerminalExitPresentation.outcome(state: .stopping, rawWaitStatus: nil))
    }
}
