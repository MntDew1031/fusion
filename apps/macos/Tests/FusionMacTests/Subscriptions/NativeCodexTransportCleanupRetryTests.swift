import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexTransportCleanupRetryTests: XCTestCase {
    func testRetainedRealChildCleanupCanRetryAfterDelayedWaitObservation() async throws {
        let waiting = WaitGate()
        let client = NativeCodexAppServerClient()
        try await client.start(executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-c", "pass"],
            directory: URL(fileURLWithPath: "/private/tmp"), version: NativeCodexProtocol.supportedVersion,
            waitForChild: { pid, status, options in
                guard waiting.allowed else { return 0 }
                return Darwin.waitpid(pid, status, options)
            })
        // EOF ends the reader, but this test withholds the wait observation;
        // the genuine child remains owned and unreaped until the gate opens.
        for _ in 0..<700 {
            if await client.cleanupIncomplete { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let incomplete = await client.cleanupIncomplete, initialStopped = await client.isStopped
        XCTAssertTrue(incomplete); XCTAssertFalse(initialStopped)
        waiting.allow()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 { group.addTask { await client.cancel() } }
        }
        let stopped = await client.isStopped, stillIncomplete = await client.cleanupIncomplete
        XCTAssertTrue(stopped); XCTAssertFalse(stillIncomplete)
    }
    private final class WaitGate: @unchecked Sendable {
        private let lock = NSLock()
        private var ready = false
        var allowed: Bool { lock.withLock { ready } }
        func allow() { lock.withLock { ready = true } }
    }
}
