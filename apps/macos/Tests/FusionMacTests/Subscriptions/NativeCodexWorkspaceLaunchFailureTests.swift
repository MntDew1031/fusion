import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexWorkspaceLaunchFailureTests: XCTestCase {
    func testFailedLaunchWithUncertainDescriptorCloseNeverRetriesAndRetainsLease() async throws {
        let launch = Self.syntheticLaunch(lease: try Self.devNullLease())
        let closes = WorkspaceLaunchCloseProbe(uncertain: true)
        let client = try Self.actualClient(binding: try Self.binding(), closes: closes)
        addTeardownBlock { launch.lease.releaseAfterOwnedDrain() }

        do {
            _ = try await client.runBorrowed(
                launch: launch, model: "synthetic-model", prompt: "pre-spawn rejection", remaining: .seconds(5)
            )
            XCTFail("Forbidden environment reached a provider launch")
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .invalidRequest)
        }
        XCTAssertEqual(closes.uniqueCount, 2)
        XCTAssertEqual(closes.repeatCount, 0)
        XCTAssertTrue(launch.lease.isHeld)
        let initialState = await client.cleanupState
        XCTAssertEqual(initialState, .ownershipUnknown)

        let firstReturned = XCTestExpectation(description: "first typed unknown cleanup returned")
        let firstTask = Task {
            let value = await client.cancelAndDrainState()
            firstReturned.fulfill()
            return value
        }
        guard await XCTWaiter.fulfillment(of: [firstReturned], timeout: 1) == .completed else {
            firstTask.cancel()
            XCTFail("first typed unknown cleanup did not return")
            throw NativeCodexTransportError.timedOut
        }
        let first = await firstTask.value
        let secondReturned = XCTestExpectation(description: "second typed unknown cleanup returned")
        let secondTask = Task {
            let value = await client.cancelAndDrainState()
            secondReturned.fulfill()
            return value
        }
        guard await XCTWaiter.fulfillment(of: [secondReturned], timeout: 1) == .completed else {
            secondTask.cancel()
            XCTFail("second typed unknown cleanup did not return")
            throw NativeCodexTransportError.timedOut
        }
        let second = await secondTask.value
        XCTAssertEqual(first, .ownershipUnknown)
        XCTAssertEqual(second, .ownershipUnknown)
        let booleanReturned = XCTestExpectation(description: "Boolean unknown cleanup projection returned")
        let booleanTask = Task {
            let value = await client.cancelAndDrain()
            booleanReturned.fulfill()
            return value
        }
        guard await XCTWaiter.fulfillment(of: [booleanReturned], timeout: 1) == .completed else {
            booleanTask.cancel()
            XCTFail("Boolean unknown cleanup projection did not return")
            throw NativeCodexTransportError.timedOut
        }
        let booleanProjection = await booleanTask.value
        XCTAssertFalse(booleanProjection)
        let finalState = await client.cleanupState
        XCTAssertEqual(finalState, .ownershipUnknown)
        XCTAssertEqual(closes.callCount, 2)
        XCTAssertEqual(closes.uniqueCount, 2)
        XCTAssertEqual(closes.repeatCount, 0)
        XCTAssertTrue(launch.lease.isHeld)
    }

    func testFailedLaunchWithConfirmedDescriptorClosesHasSettledFallbackReceipt() async throws {
        let launch = Self.syntheticLaunch(lease: try Self.devNullLease())
        let closes = WorkspaceLaunchCloseProbe(uncertain: false)
        let client = try Self.actualClient(binding: try Self.binding(), closes: closes)
        addTeardownBlock { launch.lease.releaseAfterOwnedDrain() }

        do {
            _ = try await client.runBorrowed(
                launch: launch, model: "synthetic-model", prompt: "pre-spawn rejection", remaining: .seconds(5)
            )
            XCTFail("Forbidden environment reached a provider launch")
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .invalidRequest)
        }
        let firstReturned = XCTestExpectation(description: "first typed settled cleanup returned")
        let firstTask = Task {
            let value = await client.cancelAndDrainState()
            firstReturned.fulfill()
            return value
        }
        guard await XCTWaiter.fulfillment(of: [firstReturned], timeout: 1) == .completed else {
            firstTask.cancel()
            XCTFail("first typed settled cleanup did not return")
            throw NativeCodexTransportError.timedOut
        }
        let first = await firstTask.value
        let secondReturned = XCTestExpectation(description: "second typed settled cleanup returned")
        let secondTask = Task {
            let value = await client.cancelAndDrainState()
            secondReturned.fulfill()
            return value
        }
        guard await XCTWaiter.fulfillment(of: [secondReturned], timeout: 1) == .completed else {
            secondTask.cancel()
            XCTFail("second typed settled cleanup did not return")
            throw NativeCodexTransportError.timedOut
        }
        let second = await secondTask.value
        XCTAssertEqual(first, .settled)
        XCTAssertEqual(second, .settled)
        let booleanReturned = XCTestExpectation(description: "Boolean settled cleanup projection returned")
        let booleanTask = Task {
            let value = await client.cancelAndDrain()
            booleanReturned.fulfill()
            return value
        }
        guard await XCTWaiter.fulfillment(of: [booleanReturned], timeout: 1) == .completed else {
            booleanTask.cancel()
            XCTFail("Boolean settled cleanup projection did not return")
            throw NativeCodexTransportError.timedOut
        }
        let booleanProjection = await booleanTask.value
        XCTAssertTrue(booleanProjection)
        let finalState = await client.cleanupState
        XCTAssertEqual(finalState, .settled)
        XCTAssertEqual(closes.callCount, 2)
        XCTAssertEqual(closes.uniqueCount, 2)
        XCTAssertEqual(closes.repeatCount, 0)
    }

    func testAccountDisconnectReleasesFlockOnlyForConfirmedLaunchCleanup() async throws {
        for uncertain in [true, false] {
            let fixture = try WorkspaceLaunchLockFixture()
            let launch = Self.syntheticLaunch(lease: fixture.lease)
            let closes = WorkspaceLaunchCloseProbe(uncertain: uncertain)
            let binding = try Self.binding()
            let account = NativeCodexAccountClient(
                launch: launch,
                transportFactory: { WorkspaceLaunchAccountTransport() },
                workspaceFactory: { received, accepted, delta in
                    XCTAssertEqual(received.requestID, binding.requestID)
                    XCTAssertEqual(received.subscriptionConnectionID, binding.subscriptionConnectionID)
                    XCTAssertTrue(received.workspace.publicationFence === binding.workspace.publicationFence)
                    let client = try Self.actualClient(
                        binding: received, closes: closes, onAccepted: accepted, onDelta: delta
                    )
                    return .init(child: client, run: { borrowed, model, reasoningEffort, prompt, remaining in
                        try await client.runBorrowed(
                            launch: borrowed, model: model, prompt: prompt, remaining: remaining
                        ).text
                    })
                }
            )
            addTeardownBlock {
                _ = await account.disconnect()
                launch.lease.releaseAfterOwnedDrain()
                fixture.remove()
            }
            try await account.prepare()
            let events = try await account.workspaceReadEvents(
                model: "synthetic-model", transcript: "pre-spawn rejection",
                binding: binding, timeout: .seconds(5)
            )
            let result = WorkspaceLaunchStreamProbe()
            let consumer = Task {
                do {
                    for try await _ in events { result.recordEvent() }
                    result.finish(error: nil)
                } catch {
                    result.finish(error: error as? NativeCodexTransportError)
                }
            }
            try await waitUntil("Failed launch stream did not terminate") { result.didReturn }
            await consumer.value
            XCTAssertEqual(result.eventCount, 0)
            XCTAssertEqual(result.error, uncertain ? .childExited : .invalidRequest)

            let disconnected = await account.disconnect()
            XCTAssertEqual(disconnected, !uncertain)
            XCTAssertEqual(closes.callCount, 2)
            XCTAssertEqual(closes.uniqueCount, 2)
            XCTAssertEqual(closes.repeatCount, 0)
            XCTAssertEqual(launch.lease.isHeld, uncertain)
            if uncertain {
                XCTAssertTrue(fixture.isLockedByOriginalOwner())
                let repeated = await account.disconnect()
                XCTAssertFalse(repeated)
                XCTAssertEqual(closes.callCount, 2)
            } else {
                XCTAssertTrue(fixture.canAcquireAfterOwnerRelease())
            }
        }
    }

    private static func actualClient(
        binding: NativeSubscriptionRunBinding,
        closes: WorkspaceLaunchCloseProbe,
        onAccepted: @escaping @Sendable () throws -> Void = { XCTFail("Failed launch was accepted") },
        onDelta: @escaping @Sendable (String) throws -> Void = { _ in XCTFail("Failed launch published text") }
    ) throws -> NativeCodexWorkspaceClient {
        try .accountOwned(
            binding: binding, onAccepted: onAccepted, onDelta: onDelta,
            capture: { _ in XCTFail("Failed launch captured provider output") },
            closeSpawnDescriptor: { closes.close($0) }
        )
    }

    private static func syntheticLaunch(lease: NativeCodexStateLease) -> NativeCodexAccountLaunch {
        .init(
            arguments: [], directory: URL(fileURLWithPath: "/private/tmp"),
            environment: ["FUSION_FORBIDDEN_ENVIRONMENT": "1"], lease: lease
        )
    }

    private static func binding() throws -> NativeSubscriptionRunBinding {
        let configuration = try NativeWorkspaceConfiguration(
            grantID: UUID().uuidString.lowercased(), tools: ["readFile"], projectName: "launch failure fixture"
        )
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
            XCTFail("Pre-spawn rejection reached the native tool host")
            return .init(success: false, output: "unreachable")
        }
        return .init(
            requestID: UUID().uuidString.lowercased(),
            subscriptionConnectionID: UUID().uuidString.lowercased(),
            workspace: workspace, isCurrent: { true }
        )
    }

    private static func devNullLease() throws -> NativeCodexStateLease {
        let descriptor = Darwin.open("/dev/null", O_RDONLY)
        guard descriptor >= 0 else { throw NativeCodexTransportError.launchFailed }
        return NativeCodexStateLease(descriptor)
    }

    private func waitUntil(_ message: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate() {
            guard ContinuousClock.now < deadline else {
                XCTFail(message)
                throw NativeCodexTransportError.timedOut
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private final class WorkspaceLaunchCloseProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let uncertain: Bool
    private var calls = 0
    private var descriptors = Set<Int32>()
    private var repeats = 0
    init(uncertain: Bool) { self.uncertain = uncertain }
    var callCount: Int { lock.withLock { calls } }
    var uniqueCount: Int { lock.withLock { descriptors.count } }
    var repeatCount: Int { lock.withLock { repeats } }
    func close(_ descriptor: Int32) -> Int32 {
        lock.withLock {
            calls += 1
            if !descriptors.insert(descriptor).inserted { repeats += 1 }
        }
        let result = Darwin.close(descriptor)
        if uncertain {
            errno = EINTR
            return -1
        }
        return result
    }
}

private final class WorkspaceLaunchStreamProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var returned = false
    private var events = 0
    private var terminalError: NativeCodexTransportError?
    var didReturn: Bool { lock.withLock { returned } }
    var eventCount: Int { lock.withLock { events } }
    var error: NativeCodexTransportError? { lock.withLock { terminalError } }
    func recordEvent() { lock.withLock { events += 1 } }
    func finish(error: NativeCodexTransportError?) {
        lock.withLock {
            terminalError = error
            returned = true
        }
    }
}

private final class WorkspaceLaunchLockFixture: @unchecked Sendable {
    let directory: URL
    let lockURL: URL
    let lease: NativeCodexStateLease
    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fusion-codex-workspace-launch-failure-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        lockURL = directory.appendingPathComponent("lease.lock")
        let descriptor = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            if descriptor >= 0 { Darwin.close(descriptor) }
            throw NativeCodexTransportError.launchFailed
        }
        lease = NativeCodexStateLease(descriptor)
    }
    func isLockedByOriginalOwner() -> Bool {
        let contender = Darwin.open(lockURL.path, O_RDWR | O_CLOEXEC)
        guard contender >= 0 else { return false }
        defer { Darwin.close(contender) }
        let result = flock(contender, LOCK_EX | LOCK_NB)
        return result == -1 && errno == EWOULDBLOCK
    }
    func canAcquireAfterOwnerRelease() -> Bool {
        let contender = Darwin.open(lockURL.path, O_RDWR | O_CLOEXEC)
        guard contender >= 0 else { return false }
        defer {
            _ = flock(contender, LOCK_UN)
            Darwin.close(contender)
        }
        return flock(contender, LOCK_EX | LOCK_NB) == 0
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}

private actor WorkspaceLaunchAccountTransport: NativeCodexAccountTransporting {
    private let stream: AsyncStream<NativeCodexAccountEvent>
    private let continuation: AsyncStream<NativeCodexAccountEvent>.Continuation
    private var cleanup: NativeRuntimeCleanupState = .pending
    init() {
        let pair = AsyncStream<NativeCodexAccountEvent>.makeStream(bufferingPolicy: .bufferingOldest(1))
        stream = pair.stream
        continuation = pair.continuation
    }
    func prepare(launch: NativeCodexAccountLaunch) async throws {
        guard launch.lease.isHeld else { throw NativeCodexTransportError.cancelled }
    }
    func events() async -> AsyncStream<NativeCodexAccountEvent> { stream }
    func request(_ request: NativeCodexProtocol.Request, timeout: Duration) async throws -> Data {
        throw NativeCodexTransportError.invalidRequest
    }
    func textEvents(
        model: String, reasoningEffort: String? = nil, transcript: String, timeout: Duration, admission: NativeCodexAccountTextAdmission
    ) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        throw NativeCodexTransportError.invalidRequest
    }
    func cancelAndDrain() async -> Bool {
        continuation.finish()
        cleanup = .settled
        return true
    }
    var cleanupState: NativeRuntimeCleanupState { cleanup }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState {
        _ = await cancelAndDrain()
        return cleanup
    }
}
