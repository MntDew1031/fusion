import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexWorkspaceLaunchOwnershipTests: XCTestCase {
    func testNeverLaunchedDrainSealsOwnerAgainstLaterFactoryInvocation() async {
        let factory = WorkspaceLaunchFactoryProbe()
        let owner = NativeCodexWorkspaceLaunchOwnership()

        let drained = await owner.drain()
        XCTAssertEqual(drained, .settled)
        XCTAssertEqual(owner.cleanupState, .settled)
        XCTAssertThrowsError(
            try owner.launch(lifetime: nil) { _ in
                factory.record()
                throw NativeCodexTransportError.launchFailed
            }
        ) { error in
            XCTAssertEqual(error as? NativeCodexTransportError, .cancelled)
        }
        XCTAssertEqual(factory.count, 0)
    }

    func testCancellationBeforeLaunchRejectsWithoutInvokingFactory() async {
        let factory = WorkspaceLaunchFactoryProbe()
        let owner = NativeCodexWorkspaceLaunchOwnership()
        owner.cancel()

        XCTAssertThrowsError(
            try owner.launch(lifetime: nil) { _ in
                factory.record()
                throw NativeCodexTransportError.launchFailed
            }
        ) { error in
            XCTAssertEqual(error as? NativeCodexTransportError, .cancelled)
        }
        XCTAssertEqual(factory.count, 0)
        let drained = await owner.drain()
        XCTAssertEqual(drained, .settled)
        XCTAssertEqual(owner.cleanupState, .settled)
    }

    func testInvalidArgumentsBeforeChildIOSetupDrainAsSettled() async {
        let factory = WorkspaceLaunchFactoryProbe()
        let owner = NativeCodexWorkspaceLaunchOwnership()

        XCTAssertThrowsError(
            try owner.launch(lifetime: nil) { resources in
                factory.record()
                return try NativeCodexChildProcess(
                    executable: URL(string: "https://invalid.example/child")!,
                    arguments: [],
                    directory: URL(fileURLWithPath: "/private/tmp"),
                    resources: resources
                )
            }
        ) { error in
            XCTAssertEqual(error as? NativeCodexTransportError, .invalidRequest)
        }
        XCTAssertEqual(factory.count, 1)
        let drained = await owner.drain()
        XCTAssertEqual(drained, .settled)
        XCTAssertEqual(owner.cleanupState, .settled)
    }

    func testForbiddenEnvironmentRetainsStickyUncertainDuplicateCleanup() async {
        let closeProbe = WorkspaceLaunchCloseProbe()
        var owner: NativeCodexWorkspaceLaunchOwnership? = NativeCodexWorkspaceLaunchOwnership(
            closeSpawnDescriptor: { closeProbe.closeWithFirstEINTR($0) }
        )
        var lifetime: WorkspaceLaunchLifetime? = WorkspaceLaunchLifetime()
        weak var retainedLifetime = lifetime

        XCTAssertThrowsError(
            try owner!.launch(lifetime: lifetime) { resources in
                try NativeCodexChildProcess(
                    executable: URL(fileURLWithPath: "/usr/bin/python3"),
                    arguments: ["-c", "pass"],
                    directory: URL(fileURLWithPath: "/private/tmp"),
                    environment: ["FUSION_FORBIDDEN": "value"],
                    resources: resources
                )
            }
        ) { error in
            XCTAssertEqual(error as? NativeCodexTransportError, .invalidRequest)
        }
        lifetime = nil
        let original = closeProbe.snapshot
        XCTAssertEqual(original.callCount, 2)
        XCTAssertEqual(original.uniqueCount, 2)
        XCTAssertEqual(original.repeatCount, 0)
        XCTAssertTrue(original.actualResults.allSatisfy { $0 == 0 })

        let firstDrain = await owner!.drain()
        let secondDrain = await owner!.drain()
        XCTAssertEqual(firstDrain, .ownershipUnknown)
        XCTAssertEqual(secondDrain, .ownershipUnknown)
        XCTAssertEqual(owner!.cleanupState, .ownershipUnknown)
        XCTAssertEqual(closeProbe.snapshot.callCount, original.callCount)
        XCTAssertEqual(closeProbe.snapshot.repeatCount, 0)
        owner = nil
        XCTAssertNotNil(retainedLifetime)
    }

    func testCancelledLocalChildFallbackDrainPhysicallySettles() async throws {
        let owner = NativeCodexWorkspaceLaunchOwnership()
        let child = try owner.launch(lifetime: nil) { resources in
            try NativeCodexChildProcess(
                executable: URL(fileURLWithPath: "/bin/cat"),
                arguments: [],
                directory: URL(fileURLWithPath: "/private/tmp"),
                resources: resources
            )
        }
        addTeardownBlock {
            owner.cancel()
            _ = await owner.drain()
        }

        owner.cancel()
        XCTAssertTrue(child.isStopping)
        let drained = await owner.drain()
        XCTAssertEqual(drained, .settled)
        XCTAssertEqual(owner.cleanupState, .settled)
        XCTAssertEqual(child.physicalCleanupState, .settled)

        XCTAssertThrowsError(
            try owner.makeTransport(
                limits: try limits(),
                receive: { _ in },
                ended: { _ in }
            )
        ) { error in
            XCTAssertEqual(error as? NativeCodexTransportError, .cancelled)
        }
        XCTAssertEqual(child.physicalCleanupState, .settled)
    }

    func testTransportHandoffPreventsFallbackFromClosingPipes() async throws {
        let owner = NativeCodexWorkspaceLaunchOwnership()
        let child = try owner.launch(lifetime: nil) { resources in
            try NativeCodexChildProcess(
                executable: URL(fileURLWithPath: "/bin/cat"),
                arguments: [],
                directory: URL(fileURLWithPath: "/private/tmp"),
                resources: resources
            )
        }
        let transport: NativeCodexWorkspaceTransport
        do {
            transport = try owner.makeTransport(
                limits: try limits(),
                receive: { _ in },
                ended: { _ in }
            )
        } catch {
            owner.cancel()
            _ = await owner.drain()
            throw error
        }
        addTeardownBlock { _ = await transport.cancelAndDrain() }

        let fallback = await owner.drain()
        XCTAssertEqual(fallback, .pending)
        XCTAssertEqual(owner.cleanupState, .pending)
        XCTAssertEqual(child.physicalCleanupState, .pending)

        let drained = await transport.cancelAndDrain()
        XCTAssertTrue(drained)
        XCTAssertEqual(child.physicalCleanupState, .settled)
    }

    func testUnknownDescriptorCleanupStillReapsOriginalChildIndependently() async throws {
        let closeProbe = WorkspaceLaunchCloseProbe()
        let wait = WorkspaceLaunchWaitGate()
        let owner = NativeCodexWorkspaceLaunchOwnership(closeSpawnDescriptor: { closeProbe.closeWithFirstEINTR($0) })
        let child = try owner.launch(lifetime: nil) { resources in
            try NativeCodexChildProcess(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [],
                directory: URL(fileURLWithPath: "/private/tmp"),
                waitForChild: { wait.observe($0, $1, $2) }, resources: resources)
        }
        addTeardownBlock {
            wait.release()
            await child.retireWithoutReaper()
            _ = await owner.drain()
        }
        let receipt = await owner.drain()
        XCTAssertEqual(receipt, .ownershipUnknown)
        XCTAssertEqual(closeProbe.snapshot.callCount, 2)
        wait.release()
        // Only the retained wait observer can produce this event. Reading the
        // child's exit property here would itself reap and mask a missing owner.
        await fulfillment(of: [wait.reaped], timeout: 3)
        XCTAssertEqual(child.processWaitCleanupState, .settled)
        XCTAssertEqual(owner.cleanupState, .ownershipUnknown)
        XCTAssertEqual(closeProbe.snapshot.callCount, 2)
    }

    private func limits() throws -> NativeCodexWorkspaceTransport.Limits {
        try .init(frameBytes: 1024, incomingBytes: 1024, outgoingBytes: 1024)
    }
}

private final class WorkspaceLaunchFactoryProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var count: Int { lock.withLock { calls } }
    func record() { lock.withLock { calls += 1 } }
}

private final class WorkspaceLaunchLifetime: @unchecked Sendable {}

private final class WorkspaceLaunchCloseProbe: @unchecked Sendable {
    struct Snapshot {
        let callCount: Int
        let uniqueCount: Int
        let repeatCount: Int
        let actualResults: [Int32]
    }

    private let lock = NSLock()
    private var calls = 0
    private var descriptors = Set<Int32>()
    private var repeats = 0
    private var results: [Int32] = []

    func closeWithFirstEINTR(_ descriptor: Int32) -> Int32 {
        let result = Darwin.close(descriptor)
        let ordinal = lock.withLock { () -> Int in
            calls += 1
            if !descriptors.insert(descriptor).inserted { repeats += 1 }
            results.append(result)
            return calls
        }
        if ordinal == 1 {
            errno = EINTR
            return -1
        }
        return result
    }

    var snapshot: Snapshot {
        lock.withLock {
            Snapshot(
                callCount: calls,
                uniqueCount: descriptors.count,
                repeatCount: repeats,
                actualResults: results
            )
        }
    }
}

private final class WorkspaceLaunchWaitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false
    let reaped = XCTestExpectation(description: "Original child reaped by retained observer")
    func release() { lock.withLock { open = true } }
    func observe(_ pid: pid_t, _ status: UnsafeMutablePointer<Int32>, _ flags: Int32) -> pid_t {
        guard lock.withLock({ open }) else { return 0 }
        let result = Darwin.waitpid(pid, status, flags)
        if result == pid { reaped.fulfill() }
        return result
    }
}
