import Foundation
import XCTest

/// Test provider ownership. Never block a cooperative executor in Foundation's
/// run-loop-based waitUntilExit; only this Process's termination callback proves exit.
final class NativeCodexFixtureServer: @unchecked Sendable {
    private let process: Process
    private let exit: NativeCodexFixtureExitReceipt

    private init(_ process: Process) {
        self.process = process
        let exit = NativeCodexFixtureExitReceipt(process)
        self.exit = exit
        process.terminationHandler = { ended in exit.observe(ended) }
    }

    @discardableResult
    static func start(_ process: Process, test: XCTestCase) throws -> NativeCodexFixtureServer {
        let owner = NativeCodexFixtureServer(process)
        try process.run()
        test.addTeardownBlock {
            let drained = await owner.stopAndDrain()
            XCTAssertTrue(drained, "Owned loopback fixture did not acknowledge termination within 5 seconds")
        }
        return owner
    }

    func stopAndDrain() async -> Bool {
        if !exit.observed, process.isRunning { process.terminate() }
        return await exit.wait(timeout: .seconds(5))
    }
}

final class NativeCodexFixtureExitReceipt: @unchecked Sendable {
    private let identity: ObjectIdentifier
    private let lock = NSLock()
    private var ended = false
    init(_ process: Process) { identity = ObjectIdentifier(process) }
    var observed: Bool { lock.withLock { ended } }
    func observe(_ process: Process) {
        guard ObjectIdentifier(process) == identity else { return }
        lock.withLock { ended = true }
    }
    func wait(timeout: Duration) async -> Bool {
        // Teardown must remain bounded even if the test task was cancelled.
        await Task.detached { [self] in
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while !observed {
                guard ContinuousClock.now < deadline else { return false }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return true
        }.value
    }
}
