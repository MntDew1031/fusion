import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexWorkspaceFinishCancellationTests: XCTestCase {
    func testCancelledFinishCallerAfterEOFReportsCancelledAndStillDrains() async throws {
        let process = try childWaitingForEOF()
        let controllerGate = WorkspaceFinishRoleGate(target: .controller)
        let transport = NativeCodexWorkspaceTransport(
            process: process,
            limits: try limits(),
            receive: { _ in },
            ended: { _ in },
            taskDidReturnBody: { await controllerGate.holdIfTarget($0) }
        )
        addTeardownBlock {
            await controllerGate.release()
            _ = await transport.cancelAndDrain()
        }
        await transport.startReading()
        let finishing = Task { try await transport.finishNaturally() }

        // Natural EOF has already completed the reader body before retirement
        // finishes the controller stream and reaches this post-body hook.
        await fulfillment(of: [controllerGate.entered], timeout: 3)
        try await waitUntil("EOF child was not reaped as a natural zero exit") {
            process.exitObservation == .exited(0)
        }
        finishing.cancel()
        try await waitUntil("finish caller cancellation handler did not run") {
            process.isStopping
        }
        await controllerGate.release()

        do {
            _ = try await finishing.value
            XCTFail("Cancelled finish caller returned cached natural metrics")
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .cancelled)
        }
        let drained = await transport.cancelAndDrain()
        XCTAssertTrue(drained)
        XCTAssertEqual(process.physicalCleanupState, .settled)
    }

    func testFinishAfterSuccessfulDrainRejectsCancellationInsteadOfCachedMetrics() async throws {
        let process = try childWaitingForEOF()
        let transport = NativeCodexWorkspaceTransport(
            process: process,
            limits: try limits(),
            receive: { _ in },
            ended: { _ in }
        )
        addTeardownBlock { _ = await transport.cancelAndDrain() }
        await transport.startReading()

        let metrics = try await transport.finishNaturally()
        XCTAssertEqual(metrics.incomingBytes, 0)
        XCTAssertEqual(metrics.frames, 0)
        let drained = await transport.cancelAndDrain()
        XCTAssertTrue(drained)
        XCTAssertEqual(process.physicalCleanupState, .settled)

        do {
            _ = try await transport.finishNaturally()
            XCTFail("Finish returned cached metrics after transport cancellation")
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .cancelled)
        }
    }

    private func childWaitingForEOF() throws -> NativeCodexChildProcess {
        try NativeCodexChildProcess(
            executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-c", "import sys; sys.stdin.buffer.read()"],
            directory: URL(fileURLWithPath: "/private/tmp")
        )
    }

    private func limits() throws -> NativeCodexWorkspaceTransport.Limits {
        try .init(frameBytes: 1024, incomingBytes: 1024, outgoingBytes: 1024)
    }

    private func waitUntil(_ message: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !predicate() {
            guard ContinuousClock.now < deadline else {
                XCTFail(message)
                throw NativeCodexTransportError.timedOut
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor WorkspaceFinishGate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if !open { await withCheckedContinuation { waiters.append($0) } }
    }

    func release() {
        open = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private final class WorkspaceFinishRoleGate: @unchecked Sendable {
    let entered = XCTestExpectation(description: "workspace finish role reached post-body hook")
    private let target: NativeCodexWorkspaceTransportTaskRole
    private let gate = WorkspaceFinishGate()
    private let lock = NSLock()
    private var captured = false

    init(target: NativeCodexWorkspaceTransportTaskRole) { self.target = target }

    func holdIfTarget(_ role: NativeCodexWorkspaceTransportTaskRole) async {
        guard role == target else { return }
        let first = lock.withLock {
            guard !captured else { return false }
            captured = true
            return true
        }
        guard first else { return }
        entered.fulfill()
        await gate.wait()
    }

    func release() async { await gate.release() }
}
