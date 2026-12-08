import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexChildResourceTests: XCTestCase {
    func testRepeatedStopSendsOneTermAndStillEscalatesIgnoringChild() async throws {
        let signals = NativeCodexSignalProbe()
        let child = try NativeCodexChildProcess(
            executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-c", "import os,signal; signal.signal(signal.SIGTERM, signal.SIG_IGN); os.write(1,b'ready'); os.read(0,1)"],
            directory: URL(fileURLWithPath: "/private/tmp"),
            signalChild: { signals.send(pid: $0, signal: $1) }
        )
        addTeardownBlock {
            await child.retireWithoutReaper()
            child.closePipesAfterIOJoined()
        }
        let ready = try await Task.detached { try child.readChunk() }.value
        XCTAssertEqual(ready, Data("ready".utf8))
        child.stop()
        child.stop()
        await child.retireWithoutReaper()
        XCTAssertEqual(signals.values, [SIGTERM, SIGKILL])
        XCTAssertEqual(child.exitObservation, .signalled(SIGKILL))
        child.closePipesAfterIOJoined()
        XCTAssertEqual(child.physicalCleanupState, .settled)
    }

    func testNaturalExitAndDrainedOutputRemainPendingUntilParentEndpointsClose() async throws {
        let child = try NativeCodexChildProcess(
            executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-c", "import os; os.write(1, b'Z' * 200000); os._exit(0)"],
            directory: URL(fileURLWithPath: "/private/tmp")
        )

        let output = try await Task.detached {
            var bytes = Data()
            while let chunk = try child.readChunk() {
                bytes.append(chunk)
                if bytes.count > 200_000 { throw NativeCodexTransportError.outputLimit }
            }
            return bytes
        }.value
        XCTAssertEqual(output, Data(repeating: 90, count: 200_000))
        let exit = await child.waitForExit(timeout: .seconds(2))
        XCTAssertEqual(exit, .exited(0))

        // EOF and a reaped child do not prove that the parent's pipe endpoints
        // have closed. That happens only after the outside reader has joined.
        XCTAssertEqual(child.physicalCleanupState, .pending)
        child.closePipesAfterIOJoined()
        XCTAssertEqual(child.physicalCleanupState, .settled)

        let unrelated = Darwin.open("/dev/null", O_RDONLY)
        XCTAssertGreaterThanOrEqual(unrelated, 3)
        guard unrelated >= 3 else { return }
        defer { _ = Darwin.close(unrelated) }
        child.closePipesAfterIOJoined()
        await child.retireWithoutReaper()
        child.closePipesAfterIOJoined()
        XCTAssertEqual(child.physicalCleanupState, .settled)
        XCTAssertGreaterThanOrEqual(Darwin.fcntl(unrelated, F_GETFD), 0)
    }

    func testUncertainDuplicateCloseStaysUnknownAfterRealExitAndNeverRetries() async throws {
        let closeProbe = NativeCodexUncertainCloseProbe()
        let resources = NativeCodexChildResources(
            lifetime: nil,
            closeSpawnDescriptor: { closeProbe.closeAndReportEINTR($0) }
        )
        let child = try NativeCodexChildProcess(
            executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-c", "import os; os.write(1, b'final'); os._exit(0)"],
            directory: URL(fileURLWithPath: "/private/tmp"),
            resources: resources
        )
        let originalCloseCalls = closeProbe.snapshot
        XCTAssertEqual(originalCloseCalls.count, 2)
        XCTAssertEqual(Set(originalCloseCalls.descriptors).count, 2)
        XCTAssertTrue(originalCloseCalls.actualResults.allSatisfy { $0 == 0 })

        let output = try await Task.detached {
            var bytes = Data()
            while let chunk = try child.readChunk() { bytes.append(chunk) }
            return bytes
        }.value
        XCTAssertEqual(output, Data("final".utf8))
        let exit = await child.waitForExit(timeout: .seconds(2))
        XCTAssertEqual(exit, .exited(0))
        child.closePipesAfterIOJoined()
        XCTAssertEqual(child.physicalCleanupState, .ownershipUnknown)

        resources.spawnDescriptors.closeAll()
        await child.retireWithoutReaper()
        child.closePipesAfterIOJoined()
        resources.spawnDescriptors.closeAll()
        XCTAssertEqual(child.physicalCleanupState, .ownershipUnknown)
        XCTAssertEqual(closeProbe.snapshot.descriptors, originalCloseCalls.descriptors)
    }

    func testFailedSpawnClosesSuppliedResourcesWithoutUpgradingUncertainClose() throws {
        let closeProbe = NativeCodexUncertainCloseProbe()
        let resources = NativeCodexChildResources(
            lifetime: nil,
            closeSpawnDescriptor: { closeProbe.closeAndReportEINTR($0) }
        )
        let endpointDescriptors = [
            resources.input.fileHandleForReading.fileDescriptor,
            resources.input.fileHandleForWriting.fileDescriptor,
            resources.output.fileHandleForReading.fileDescriptor,
            resources.output.fileHandleForWriting.fileDescriptor,
        ]
        let missingExecutable = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("fusion-missing-codex-child-\(UUID().uuidString)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingExecutable.path))

        XCTAssertThrowsError(
            try NativeCodexChildProcess(
                executable: missingExecutable,
                arguments: [],
                directory: URL(fileURLWithPath: "/private/tmp"),
                resources: resources
            )
        ) { error in
            XCTAssertEqual(error as? NativeCodexTransportError, .launchFailed)
        }

        let originalCloseCalls = closeProbe.snapshot
        XCTAssertEqual(originalCloseCalls.count, 2)
        XCTAssertEqual(Set(originalCloseCalls.descriptors).count, 2)
        XCTAssertTrue(originalCloseCalls.actualResults.allSatisfy { $0 == 0 })
        for descriptor in endpointDescriptors {
            errno = 0
            XCTAssertEqual(Darwin.fcntl(descriptor, F_GETFD), -1)
            XCTAssertEqual(errno, EBADF)
        }
        XCTAssertEqual(resources.cleanupState, .ownershipUnknown)

        resources.closeUnspawned()
        resources.closeParentAfterIOJoined()
        resources.spawnDescriptors.closeAll()
        XCTAssertEqual(resources.cleanupState, .ownershipUnknown)
        XCTAssertEqual(closeProbe.snapshot.descriptors, originalCloseCalls.descriptors)
    }
}

private final class NativeCodexUncertainCloseProbe: @unchecked Sendable {
    struct Snapshot {
        let descriptors: [Int32]
        let actualResults: [Int32]
        var count: Int { descriptors.count }
    }

    private let lock = NSLock()
    private var descriptors: [Int32] = []
    private var actualResults: [Int32] = []

    func closeAndReportEINTR(_ descriptor: Int32) -> Int32 {
        let result = Darwin.close(descriptor)
        lock.withLock {
            descriptors.append(descriptor)
            actualResults.append(result)
        }
        errno = EINTR
        return -1
    }

    var snapshot: Snapshot {
        lock.withLock { Snapshot(descriptors: descriptors, actualResults: actualResults) }
    }
}

private final class NativeCodexSignalProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Int32] = []
    var values: [Int32] { lock.withLock { recorded } }
    func send(pid: pid_t, signal: Int32) -> Int32 {
        lock.withLock { recorded.append(signal) }
        return Darwin.kill(pid, signal)
    }
}
