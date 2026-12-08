import Foundation
import XCTest

final class NativeCodexFixtureServerTests: XCTestCase {
    func testOwnedRunningProviderTerminationIsAcknowledged() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        let owner = try NativeCodexFixtureServer.start(process, test: self)
        let drained = await owner.stopAndDrain()
        XCTAssertTrue(drained)
        XCTAssertFalse(process.isRunning)
    }

    func testAlreadyExitedProviderCleanupIsIdempotent() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        let owner = try NativeCodexFixtureServer.start(process, test: self)
        try await Task.sleep(for: .milliseconds(100))
        let first = await owner.stopAndDrain()
        let second = await owner.stopAndDrain()
        XCTAssertTrue(first)
        XCTAssertTrue(second)
        XCTAssertFalse(process.isRunning)
    }

    func testMissingOwnedExitReceiptTimesOutAndForeignReceiptCannotSatisfyIt() async {
        let owned = Process(), foreign = Process()
        let receipt = NativeCodexFixtureExitReceipt(owned)
        receipt.observe(foreign)
        let started = ContinuousClock.now
        let observed = await receipt.wait(timeout: .milliseconds(50))
        XCTAssertFalse(observed)
        XCTAssertLessThan(started.duration(to: ContinuousClock.now), .seconds(1))
        XCTAssertFalse(receipt.observed)
    }
}
