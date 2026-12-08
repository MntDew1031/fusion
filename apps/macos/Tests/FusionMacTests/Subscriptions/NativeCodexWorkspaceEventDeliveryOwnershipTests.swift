import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexWorkspaceEventDeliveryOwnershipTests: XCTestCase {
    func testPreparedWorkspaceReceiptWaitsForOriginalProducerAndResumedAccount() async throws {
        let gate = WorkspaceDeliveryRoleGate(target: .producer)
        let child = WorkspaceDeliveryChild(preserveOnFinish: true)
        let transports = WorkspaceDeliveryTransportPool([
            WorkspaceDeliveryAccountTransport(), WorkspaceDeliveryAccountTransport()
        ])
        let launch = try workspaceDeliveryLaunch()
        let owner = NativeCodexAccountClient(launch: launch, transportFactory: { transports.take() },
            workspaceFactory: { _, accepted, delta in
                .init(child: child, run: { _, _, _, _, _ in
                    try accepted(); try delta("workspace reply"); return "workspace reply"
                })
            }, workspaceTaskDidReturnBody: { await gate.holdIfTarget($0) })
        addTeardownBlock { await gate.release(); _ = await owner.disconnect() }
        try await owner.prepare()
        let admission = NativeCodexPreparedNativeAdmission()
        let account: any NativeCodexAccountConnecting = owner
        let original = try await account.preparedWorkspaceEvents(model: "fixture-model", transcript: "prepared prompt",
            binding: try workspaceDeliveryBinding(), timeout: .seconds(5), admission: admission)
        let probe = WorkspaceDeliveryStreamProbe(), receiptProbe = WorkspaceDeliveryBoolProbe()
        let done = expectation(description: "prepared workspace completed")
        let consumer = consume(original.events, into: probe, completion: done)
        let observation = Task {
            let state = await original.waitForSettlement()
            receiptProbe.record(state == .settled)
            return state
        }
        await fulfillment(of: [gate.entered], timeout: 2)
        XCTAssertFalse(receiptProbe.returned)
        XCTAssertFalse(probe.returned)
        XCTAssertEqual(transports.count, 1)
        await assertWorkspaceDeliveryAdmissionClosed(owner)
        await gate.release()
        let state = await observation.value
        XCTAssertEqual(state, .settled)
        await fulfillment(of: [done], timeout: 2)
        await consumer.value
        XCTAssertEqual(probe.events, workspaceDeliveryExpectedEvents)
        XCTAssertEqual(transports.count, 2)
        admission.finish(); admission.cancel()
        let disconnected = await owner.isDisconnected
        XCTAssertFalse(disconnected)
    }

    func testHeldSuccessfulProducerBuffersCompletionAndAdmissionUntilExactJoin() async throws {
        let roleGate = WorkspaceDeliveryRoleGate(target: .producer)
        let children = WorkspaceDeliveryChildPool([
            WorkspaceDeliveryChild(preserveOnFinish: true),
            WorkspaceDeliveryChild(preserveOnFinish: true),
        ])
        let transports = WorkspaceDeliveryTransportPool([
            WorkspaceDeliveryAccountTransport(),
            WorkspaceDeliveryAccountTransport(),
            WorkspaceDeliveryAccountTransport(),
        ])
        let launch = try workspaceDeliveryLaunch()
        let owner = NativeCodexAccountClient(
            launch: launch,
            transportFactory: { transports.take() },
            workspaceFactory: { _, accepted, delta in
                let child = children.take()
                return .init(child: child, run: { _, _, _, _, _ in
                    try accepted()
                    try delta("workspace reply")
                    return "workspace reply"
                })
            },
            workspaceTaskDidReturnBody: { await roleGate.holdIfTarget($0) }
        )
        addTeardownBlock {
            await roleGate.release()
            _ = await owner.disconnect()
        }
        try await owner.prepare()

        let firstProbe = WorkspaceDeliveryStreamProbe()
        let firstDone = expectation(description: "first workspace stream ended")
        let firstStream = try await owner.workspaceReadEvents(
            model: "fixture-model",
            transcript: "first prompt",
            binding: try workspaceDeliveryBinding(),
            timeout: .seconds(5)
        )
        let firstConsumer = consume(firstStream, into: firstProbe, completion: firstDone)
        await fulfillment(of: [roleGate.entered], timeout: 2)
        try await workspaceDeliveryWaitUntil("consumer did not receive the queued success prefix") {
            firstProbe.events.count == 2
        }

        XCTAssertEqual(firstProbe.events, [.accepted, .delta("workspace reply")])
        XCTAssertFalse(firstProbe.returned)
        await assertWorkspaceDeliveryAdmissionClosed(owner)
        XCTAssertEqual(transports.count, 1, "The account resumed before the exact producer returned")
        XCTAssertTrue(launch.lease.isHeld)

        await roleGate.release()
        await fulfillment(of: [firstDone], timeout: 2)
        await firstConsumer.value
        XCTAssertNil(firstProbe.error)
        XCTAssertEqual(firstProbe.events, workspaceDeliveryExpectedEvents)
        XCTAssertEqual(transports.count, 2)

        var successorEvents = [NativeCodexTextEvent]()
        let successor = try await owner.workspaceReadEvents(
            model: "fixture-model",
            transcript: "second prompt",
            binding: try workspaceDeliveryBinding(),
            timeout: .seconds(5)
        )
        for try await event in successor { successorEvents.append(event) }
        XCTAssertEqual(successorEvents, workspaceDeliveryExpectedEvents)
        XCTAssertEqual(transports.count, 3)

        // The completed first stream may be released after its successor. Its
        // termination callback must not revoke the successor or account owner.
        firstConsumer.cancel()
        let disconnected = await owner.isDisconnected
        XCTAssertFalse(disconnected)
        let stopped = await owner.disconnect()
        XCTAssertTrue(stopped)
        XCTAssertFalse(launch.lease.isHeld)
    }

    func testHeldFailedProducerDoesNotPublishTerminalErrorBeforeExactJoin() async throws {
        let roleGate = WorkspaceDeliveryRoleGate(target: .producer)
        let child = WorkspaceDeliveryChild()
        let transports = WorkspaceDeliveryTransportPool([
            WorkspaceDeliveryAccountTransport(),
            WorkspaceDeliveryAccountTransport(),
        ])
        let launch = try workspaceDeliveryLaunch()
        let owner = NativeCodexAccountClient(
            launch: launch,
            transportFactory: { transports.take() },
            workspaceFactory: { _, accepted, _ in
                .init(child: child, run: { _, _, _, _, _ in
                    try accepted()
                    throw NativeCodexTransportError.childExited
                })
            },
            workspaceTaskDidReturnBody: { await roleGate.holdIfTarget($0) }
        )
        addTeardownBlock {
            await roleGate.release()
            _ = await owner.disconnect()
        }
        try await owner.prepare()

        let probe = WorkspaceDeliveryStreamProbe()
        let done = expectation(description: "failed workspace stream ended")
        let stream = try await owner.workspaceReadEvents(
            model: "fixture-model",
            transcript: "failing prompt",
            binding: try workspaceDeliveryBinding(),
            timeout: .seconds(5)
        )
        let consumer = consume(stream, into: probe, completion: done)
        await fulfillment(of: [roleGate.entered], timeout: 2)
        try await workspaceDeliveryWaitUntil("consumer did not receive the queued failure prefix") {
            probe.events.count == 1
        }

        XCTAssertEqual(probe.events, [.accepted])
        XCTAssertFalse(probe.returned, "The recorded failure escaped before its producer root returned")
        XCTAssertTrue(child.revoked)
        await assertWorkspaceDeliveryAdmissionClosed(owner)

        await roleGate.release()
        await fulfillment(of: [done], timeout: 2)
        await consumer.value
        XCTAssertEqual(probe.error as? NativeCodexTransportError, .childExited)
        XCTAssertFalse(probe.events.contains { if case .completed = $0 { return true }; return false })
        XCTAssertEqual(transports.count, 2)
        let stopped = await owner.disconnect()
        XCTAssertTrue(stopped)
    }

    func testConsumerCancellationWhileProducerHeldRetainsLeaseUntilOutsideJoin() async throws {
        let roleGate = WorkspaceDeliveryRoleGate(target: .producer)
        let child = WorkspaceDeliveryChild(preserveOnFinish: true)
        let transport = WorkspaceDeliveryAccountTransport()
        let launch = try workspaceDeliveryLaunch()
        let owner = NativeCodexAccountClient(
            launch: launch,
            transportFactory: { transport },
            workspaceFactory: { binding, accepted, delta in
                child.setFence(binding.workspace.publicationFence)
                return .init(child: child, run: { _, _, _, _, _ in
                    try accepted()
                    try delta("workspace reply")
                    return "workspace reply"
                })
            },
            workspaceTaskDidReturnBody: { await roleGate.holdIfTarget($0) }
        )
        addTeardownBlock {
            await roleGate.release()
            _ = await owner.disconnect()
        }
        try await owner.prepare()

        let binding = try workspaceDeliveryBinding()
        let probe = WorkspaceDeliveryStreamProbe()
        let consumerDone = expectation(description: "cancelled workspace consumer ended")
        let stream = try await owner.workspaceReadEvents(
            model: "fixture-model", transcript: "cancel prompt", binding: binding, timeout: .seconds(5)
        )
        let consumer = consume(stream, into: probe, completion: consumerDone)
        await fulfillment(of: [roleGate.entered], timeout: 2)
        consumer.cancel()
        try await workspaceDeliveryWaitUntil("consumer cancellation did not revoke the exact child") { child.revoked }
        XCTAssertFalse(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))

        let stopProbe = WorkspaceDeliveryBoolProbe()
        let stopDone = expectation(description: "disconnect joined held producer")
        let stopping = Task {
            let value = await owner.disconnect()
            stopProbe.record(value)
            stopDone.fulfill()
            return value
        }
        try await workspaceDeliveryWaitUntil("disconnect did not synchronously close account admission") {
            await owner.isDisconnected
        }
        XCTAssertFalse(stopProbe.returned)
        XCTAssertTrue(launch.lease.isHeld, "The launch lease escaped while the producer root was retained")
        XCTAssertFalse(probe.events.contains { if case .completed = $0 { return true }; return false })

        await roleGate.release()
        await fulfillment(of: [stopDone], timeout: 2)
        let stopped = await stopping.value
        XCTAssertTrue(stopped)
        XCTAssertFalse(launch.lease.isHeld)
        await fulfillment(of: [consumerDone], timeout: 2)
        await consumer.value
        XCTAssertFalse(probe.events.contains { if case .completed = $0 { return true }; return false })
    }

    func testDroppingUniteratedStreamJoinsHeldCancellationController() async throws {
        let controllerGate = WorkspaceDeliveryRoleGate(target: .cancellation)
        let operationGate = WorkspaceDeliveryGate()
        let child = WorkspaceDeliveryChild()
        let transport = WorkspaceDeliveryAccountTransport()
        let launch = try workspaceDeliveryLaunch()
        let owner = NativeCodexAccountClient(
            launch: launch,
            transportFactory: { transport },
            workspaceFactory: { _, accepted, _ in
                .init(child: child, run: { _, _, _, _, _ in
                    try accepted()
                    await operationGate.wait()
                    return "late"
                })
            },
            workspaceTaskDidReturnBody: { await controllerGate.holdIfTarget($0) }
        )
        addTeardownBlock {
            await operationGate.release()
            await controllerGate.release()
            _ = await owner.disconnect()
        }
        try await owner.prepare()

        var stream: AsyncThrowingStream<NativeCodexTextEvent, Error>? = try await owner.workspaceReadEvents(
            model: "fixture-model",
            transcript: "unobserved prompt",
            binding: try workspaceDeliveryBinding(),
            timeout: .seconds(5)
        )
        try await workspaceDeliveryWaitUntil("workspace operation did not reach its hold gate") {
            await operationGate.hasEntered
        }
        XCTAssertNotNil(stream)
        stream = nil
        try await workspaceDeliveryWaitUntil("dropping the stream did not cancel its child") { child.revoked }
        await fulfillment(of: [controllerGate.entered], timeout: 2)
        XCTAssertTrue(launch.lease.isHeld)
        await operationGate.release()

        let stopProbe = WorkspaceDeliveryBoolProbe()
        let stopDone = expectation(description: "disconnect joined cancellation controller")
        let stopping = Task {
            let value = await owner.disconnect()
            stopProbe.record(value)
            stopDone.fulfill()
            return value
        }
        try await workspaceDeliveryWaitUntil("disconnect did not close during controller join") {
            await owner.isDisconnected
        }
        XCTAssertFalse(stopProbe.returned)
        XCTAssertTrue(launch.lease.isHeld)

        await controllerGate.release()
        await fulfillment(of: [stopDone], timeout: 2)
        let stopped = await stopping.value
        XCTAssertTrue(stopped)
        XCTAssertFalse(launch.lease.isHeld)
    }

    func testRevokedFenceWhileNormalControllerHeldSuppressesCompletion() async throws {
        let controllerGate = WorkspaceDeliveryRoleGate(target: .cancellation)
        let child = WorkspaceDeliveryChild(preserveOnFinish: true)
        let transports = WorkspaceDeliveryTransportPool([
            WorkspaceDeliveryAccountTransport(),
            WorkspaceDeliveryAccountTransport(),
        ])
        let launch = try workspaceDeliveryLaunch()
        let owner = NativeCodexAccountClient(
            launch: launch,
            transportFactory: { transports.take() },
            workspaceFactory: { _, accepted, delta in
                .init(child: child, run: { _, _, _, _, _ in
                    try accepted()
                    try delta("workspace reply")
                    return "workspace reply"
                })
            },
            workspaceTaskDidReturnBody: { await controllerGate.holdIfTarget($0) }
        )
        addTeardownBlock {
            await controllerGate.release()
            _ = await owner.disconnect()
        }
        try await owner.prepare()

        let binding = try workspaceDeliveryBinding()
        let probe = WorkspaceDeliveryStreamProbe()
        let done = expectation(description: "revoked workspace controller ended")
        let stream = try await owner.workspaceReadEvents(
            model: "fixture-model",
            transcript: "revoked prompt",
            binding: binding,
            timeout: .seconds(5)
        )
        let consumer = consume(stream, into: probe, completion: done)
        await fulfillment(of: [controllerGate.entered], timeout: 2)
        try await workspaceDeliveryWaitUntil("consumer did not receive events queued before the controller hold") {
            probe.events.count == 2
        }
        XCTAssertEqual(probe.events, [.accepted, .delta("workspace reply")])
        XCTAssertFalse(probe.returned)
        XCTAssertEqual(transports.count, 2)

        binding.workspace.publicationFence.revoke()
        await controllerGate.release()
        await fulfillment(of: [done], timeout: 2)
        await consumer.value
        XCTAssertEqual(probe.error as? NativeCodexTransportError, .cancelled)
        XCTAssertFalse(probe.events.contains { if case .completed = $0 { return true }; return false })
        let stopped = await owner.disconnect()
        XCTAssertTrue(stopped)
        XCTAssertFalse(launch.lease.isHeld)
    }

    func testDirectLeaseCancellationStartsChildDrainBeforeJoiningResistantOperation() async throws {
        let operationGate = WorkspaceDeliveryGate()
        let drainGate = WorkspaceDeliveryGate()
        let child = WorkspaceDeliveryChild(gate: drainGate, gatedDrainIndex: 1)
        let transport = WorkspaceDeliveryAccountTransport()
        let launch = try workspaceDeliveryLaunch()
        let owner = NativeCodexAccountClient(launch: launch, transportFactory: { transport })
        addTeardownBlock {
            await operationGate.release()
            await drainGate.release()
            _ = await owner.disconnect()
        }
        try await owner.prepare()
        let lease = try await owner.acquireWorkspaceLease()

        let probe = WorkspaceDeliveryErrorProbe()
        let done = expectation(description: "direct cancelled workspace returned")
        let running = Task {
            do {
                _ = try await lease.run(child: child) { _ in
                    await operationGate.wait()
                    return "late"
                }
                probe.finish(error: nil)
            } catch {
                probe.finish(error: error)
            }
            done.fulfill()
        }
        try await workspaceDeliveryWaitUntil("direct workspace operation did not reach its hold gate") {
            await operationGate.hasEntered
        }
        running.cancel()

        // The operation ignores Task cancellation and is still held. Reaching
        // this gate proves downstream child cleanup started before its join.
        try await workspaceDeliveryWaitUntil("direct cancellation did not start child drain") {
            await drainGate.hasEntered
        }
        XCTAssertTrue(child.revoked)
        XCTAssertFalse(probe.returned)
        XCTAssertTrue(launch.lease.isHeld)

        await operationGate.release()
        await drainGate.release()
        await fulfillment(of: [done], timeout: 2)
        await running.value
        XCTAssertEqual(probe.error as? NativeCodexTransportError, .cancelled)
        let stopped = await owner.disconnect()
        XCTAssertTrue(stopped)
        XCTAssertFalse(launch.lease.isHeld)
    }

    func testCancellationDuringResumedPreparationClosesTransportBeforeJoiningPreparation() async throws {
        for workspaceError in [nil, NativeCodexTransportError.outputLimit] as [NativeCodexTransportError?] {
            try await assertCancellationDuringResumedPreparation(workspaceError: workspaceError)
        }
    }

    private func assertCancellationDuringResumedPreparation(
        workspaceError: NativeCodexTransportError?
    ) async throws {
        let preparationGate = WorkspaceDeliveryGate()
        let accountDrainGate = WorkspaceDeliveryGate()
        let firstTransport = WorkspaceDeliveryAccountTransport()
        let resumedTransport = WorkspaceDeliveryAccountTransport(
            prepareGate: preparationGate,
            drainGate: accountDrainGate
        )
        let transports = WorkspaceDeliveryTransportPool([firstTransport, resumedTransport])
        let child = WorkspaceDeliveryChild(preserveOnFinish: true)
        let launch = try workspaceDeliveryLaunch()
        let owner = NativeCodexAccountClient(
            launch: launch,
            transportFactory: { transports.take() },
            workspaceFactory: { _, accepted, delta in
                .init(child: child, run: { _, _, _, _, _ in
                    try accepted()
                    try delta("workspace reply")
                    if let workspaceError { throw workspaceError }
                    return "workspace reply"
                })
            }
        )
        addTeardownBlock {
            await preparationGate.release()
            await accountDrainGate.release()
            _ = await owner.disconnect()
        }
        try await owner.prepare()

        let probe = WorkspaceDeliveryStreamProbe()
        let done = expectation(description: "workspace cancelled during account resume")
        let stream = try await owner.workspaceReadEvents(
            model: "fixture-model",
            transcript: "resume cancellation prompt",
            binding: try workspaceDeliveryBinding(),
            timeout: .seconds(5)
        )
        let consumer = consume(stream, into: probe, completion: done)
        try await workspaceDeliveryWaitUntil("resumed account preparation did not reach its hold gate") {
            await preparationGate.hasEntered
        }
        try await workspaceDeliveryWaitUntil("consumer did not receive events queued before account resume") {
            probe.events.count == 2
        }
        XCTAssertEqual(probe.events, [.accepted, .delta("workspace reply")])
        XCTAssertFalse(probe.returned)

        consumer.cancel()
        // Preparation deliberately ignores Task cancellation. Entering the
        // transport drain proves the downstream close precedes its exact join.
        try await workspaceDeliveryWaitUntil("resumed account transport drain did not start") {
            await accountDrainGate.hasEntered
        }
        XCTAssertEqual(resumedTransport.drainCount, 1)
        XCTAssertFalse(probe.events.contains { if case .completed = $0 { return true }; return false })
        XCTAssertTrue(launch.lease.isHeld)

        await preparationGate.release()
        await accountDrainGate.release()
        await fulfillment(of: [done], timeout: 2)
        await consumer.value
        XCTAssertFalse(probe.events.contains { if case .completed = $0 { return true }; return false })
        let stopped = await owner.disconnect()
        XCTAssertTrue(stopped)
        XCTAssertFalse(launch.lease.isHeld)
    }

    func testIncompleteChildDrainRetriesSameOwnerAndRetainsFlockUntilSettlement() async throws {
        let lockPath = "/private/tmp/fusion-workspace-delivery-" + UUID().uuidString + ".lock"
        let ownedDescriptor = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard ownedDescriptor >= 0 else { throw WorkspaceDeliveryFixtureError.openFailed }
        guard flock(ownedDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(ownedDescriptor)
            throw WorkspaceDeliveryFixtureError.lockFailed
        }
        let competingDescriptor = Darwin.open(lockPath, O_RDWR | O_CLOEXEC)
        guard competingDescriptor >= 0 else {
            Darwin.close(ownedDescriptor)
            throw WorkspaceDeliveryFixtureError.openFailed
        }
        defer {
            Darwin.close(competingDescriptor)
            try? FileManager.default.removeItem(atPath: lockPath)
        }

        let retryGate = WorkspaceDeliveryGate()
        let child = WorkspaceDeliveryChild(
            drainResults: [false, true],
            gate: retryGate,
            gatedDrainIndex: 2
        )
        let transport = WorkspaceDeliveryAccountTransport()
        let launch = NativeCodexAccountLaunch(
            arguments: ["synthetic"],
            directory: URL(fileURLWithPath: "/private/tmp", isDirectory: true),
            environment: ["FUSION_SYNTHETIC": "workspace-delivery"],
            lease: NativeCodexStateLease(ownedDescriptor)
        )
        let owner = NativeCodexAccountClient(
            launch: launch,
            transportFactory: { transport },
            workspaceFactory: { _, accepted, delta in
                .init(child: child, run: { _, _, _, _, _ in
                    try accepted()
                    try delta("workspace reply")
                    return "workspace reply"
                })
            }
        )
        addTeardownBlock {
            await retryGate.release()
            _ = await owner.disconnect()
        }
        try await owner.prepare()

        let probe = WorkspaceDeliveryStreamProbe()
        let done = expectation(description: "incomplete workspace stream ended")
        let stream = try await owner.workspaceReadEvents(
            model: "fixture-model",
            transcript: "retry prompt",
            binding: try workspaceDeliveryBinding(),
            timeout: .seconds(5)
        )
        let consumer = consume(stream, into: probe, completion: done)
        try await workspaceDeliveryWaitUntil("first failed child drain was not recorded as incomplete") {
            await owner.cleanupIncomplete
        }
        try await workspaceDeliveryWaitUntil("consumer did not receive events queued before child cleanup") {
            probe.events.count == 2
        }
        XCTAssertEqual(probe.events, [.accepted, .delta("workspace reply")])
        XCTAssertFalse(probe.events.contains { if case .completed = $0 { return true }; return false })
        await assertWorkspaceDeliveryAdmissionClosed(owner)
        let incomplete = await owner.cleanupIncomplete
        XCTAssertTrue(incomplete)
        XCTAssertEqual(flock(competingDescriptor, LOCK_EX | LOCK_NB), -1)
        XCTAssertEqual(errno, EWOULDBLOCK)

        let firstRetryDone = expectation(description: "first retry caller returned")
        let secondRetryDone = expectation(description: "second retry caller returned")
        let firstRetry = Task {
            let value = await owner.disconnect()
            firstRetryDone.fulfill()
            return value
        }
        try await workspaceDeliveryWaitUntil("explicit retry did not re-enter the retained child") {
            await retryGate.hasEntered
        }
        let secondRetry = Task {
            let value = await owner.disconnect()
            secondRetryDone.fulfill()
            return value
        }
        XCTAssertEqual(child.drains, 2, "Retry replaced or re-drained the child instead of joining its exact attempt")
        XCTAssertEqual(flock(competingDescriptor, LOCK_EX | LOCK_NB), -1)
        XCTAssertEqual(errno, EWOULDBLOCK)

        await retryGate.release()
        await fulfillment(of: [done, firstRetryDone, secondRetryDone], timeout: 2)
        await consumer.value
        XCTAssertEqual(probe.error as? NativeCodexTransportError, .childExited)
        XCTAssertFalse(probe.events.contains { if case .completed = $0 { return true }; return false })
        let retryResults = await (firstRetry.value, secondRetry.value)
        XCTAssertTrue(retryResults.0)
        XCTAssertTrue(retryResults.1)
        XCTAssertEqual(child.drains, 2)
        let settledIncomplete = await owner.cleanupIncomplete
        XCTAssertFalse(settledIncomplete)
        XCTAssertFalse(launch.lease.isHeld)
        XCTAssertEqual(flock(competingDescriptor, LOCK_EX | LOCK_NB), 0)
    }

    private func consume(
        _ stream: AsyncThrowingStream<NativeCodexTextEvent, Error>,
        into probe: WorkspaceDeliveryStreamProbe,
        completion: XCTestExpectation
    ) -> Task<Void, Never> {
        Task {
            do {
                for try await event in stream { probe.record(event) }
                probe.finish(error: nil)
            } catch {
                probe.finish(error: error)
            }
            completion.fulfill()
        }
    }

    private func assertWorkspaceDeliveryAdmissionClosed(
        _ owner: NativeCodexAccountClient,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await owner.models()
            XCTFail("Account operation admitted before workspace delivery cleanup", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .notStarted, file: file, line: line)
        }
        do {
            let lease = try await owner.acquireWorkspaceLease()
            XCTFail("Workspace lease admitted before prior delivery cleanup", file: file, line: line)
            await lease.cancel()
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .busy, file: file, line: line)
        }
    }
}

private let workspaceDeliveryExpectedEvents: [NativeCodexTextEvent] = [
    .accepted,
    .delta("workspace reply"),
    .completed("workspace reply"),
]

private enum WorkspaceDeliveryFixtureError: Error {
    case openFailed
    case lockFailed
}

private func workspaceDeliveryLaunch() throws -> NativeCodexAccountLaunch {
    let descriptor = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
    guard descriptor >= 0 else { throw WorkspaceDeliveryFixtureError.openFailed }
    return .init(
        arguments: ["synthetic"],
        directory: URL(fileURLWithPath: "/private/tmp", isDirectory: true),
        environment: ["FUSION_SYNTHETIC": "workspace-delivery"],
        lease: NativeCodexStateLease(descriptor)
    )
}

private func workspaceDeliveryBinding() throws -> NativeSubscriptionRunBinding {
    let configuration = try NativeWorkspaceConfiguration(
        grantID: UUID().uuidString.lowercased(),
        tools: ["readFile"],
        projectName: "workspace-delivery"
    )
    let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
        .init(success: true, output: "fixture")
    }
    return .init(
        requestID: UUID().uuidString.lowercased(),
        subscriptionConnectionID: UUID().uuidString.lowercased(),
        workspace: workspace,
        isCurrent: { workspace.publicationFence.authorize(grantID: configuration.grantId) }
    )
}

private func workspaceDeliveryWaitUntil(
    _ message: String,
    _ predicate: () async -> Bool
) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while !(await predicate()) {
        guard ContinuousClock.now < deadline else {
            XCTFail(message)
            throw NativeCodexTransportError.timedOut
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private actor WorkspaceDeliveryGate {
    private var open = false
    private var reached = false
    private var waiters = [CheckedContinuation<Void, Never>]()
    private var entryWaiters = [CheckedContinuation<Void, Never>]()
    var hasEntered: Bool { reached }

    func wait() async {
        reached = true
        entryWaiters.forEach { $0.resume() }
        entryWaiters.removeAll()
        if !open { await withCheckedContinuation { waiters.append($0) } }
    }

    func entered() async {
        if !reached { await withCheckedContinuation { entryWaiters.append($0) } }
    }

    func release() {
        open = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

private final class WorkspaceDeliveryRoleGate: @unchecked Sendable {
    let entered = XCTestExpectation(description: "workspace delivery task reached post-body gate")
    private let target: NativeCodexWorkspaceDeliveryTaskRole
    private let gate = WorkspaceDeliveryGate()
    private let lock = NSLock()
    private var signalled = false

    init(target: NativeCodexWorkspaceDeliveryTaskRole) { self.target = target }

    func holdIfTarget(_ role: NativeCodexWorkspaceDeliveryTaskRole) async {
        guard role == target else { return }
        let first = lock.withLock {
            guard !signalled else { return false }
            signalled = true
            return true
        }
        if first { entered.fulfill() }
        await gate.wait()
    }

    func release() async { await gate.release() }
}

private final class WorkspaceDeliveryStreamProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded = [NativeCodexTextEvent]()
    private var terminalError: Error?
    private var didReturn = false

    var events: [NativeCodexTextEvent] { lock.withLock { recorded } }
    var error: Error? { lock.withLock { terminalError } }
    var returned: Bool { lock.withLock { didReturn } }

    func record(_ event: NativeCodexTextEvent) { lock.withLock { recorded.append(event) } }
    func finish(error: Error?) {
        lock.withLock {
            terminalError = error
            didReturn = true
        }
    }
}

private final class WorkspaceDeliveryBoolProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool?
    var returned: Bool { lock.withLock { value != nil } }
    func record(_ value: Bool) { lock.withLock { self.value = value } }
}

private final class WorkspaceDeliveryErrorProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var terminalError: Error?
    private var didReturn = false
    var error: Error? { lock.withLock { terminalError } }
    var returned: Bool { lock.withLock { didReturn } }
    func finish(error: Error?) {
        lock.withLock {
            terminalError = error
            didReturn = true
        }
    }
}

private final class WorkspaceDeliveryTransportPool: @unchecked Sendable {
    private let lock = NSLock()
    private let transports: [WorkspaceDeliveryAccountTransport]
    private var index = 0

    init(_ transports: [WorkspaceDeliveryAccountTransport]) { self.transports = transports }
    var count: Int { lock.withLock { index } }

    func take() -> any NativeCodexAccountTransporting {
        lock.withLock {
            precondition(index < transports.count, "Unexpected replacement account transport")
            defer { index += 1 }
            return transports[index]
        }
    }
}

private final class WorkspaceDeliveryAccountTransport: NativeCodexAccountTransporting, @unchecked Sendable {
    private let eventsPair = AsyncStream<NativeCodexAccountEvent>.makeStream()
    private let lock = NSLock()
    private let prepareGate: WorkspaceDeliveryGate?
    private let drainGate: WorkspaceDeliveryGate?
    private var drains = 0
    private var cleanup: NativeRuntimeCleanupState = .pending

    init(prepareGate: WorkspaceDeliveryGate? = nil, drainGate: WorkspaceDeliveryGate? = nil) {
        self.prepareGate = prepareGate
        self.drainGate = drainGate
    }

    var drainCount: Int { lock.withLock { drains } }

    func prepare(launch: NativeCodexAccountLaunch) async throws { await prepareGate?.wait() }
    func events() async -> AsyncStream<NativeCodexAccountEvent> { eventsPair.stream }
    func request(_ request: NativeCodexProtocol.Request, timeout: Duration) async throws -> Data {
        Data(#"{"data":[]}"#.utf8)
    }
    func textEvents(
        model: String,
        reasoningEffort: String? = nil,
        transcript: String,
        timeout: Duration,
        admission: NativeCodexAccountTextAdmission
    ) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        throw NativeCodexTransportError.capabilityNotAdmitted
    }
    func cancelAndDrain() async -> Bool {
        lock.withLock { drains += 1; cleanup = .pending }
        eventsPair.continuation.finish()
        await drainGate?.wait()
        lock.withLock { cleanup = .settled }
        return true
    }
    var cleanupState: NativeRuntimeCleanupState { lock.withLock { cleanup } }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState {
        _ = await cancelAndDrain()
        return cleanupState
    }
}

private final class WorkspaceDeliveryChildPool: @unchecked Sendable {
    private let lock = NSLock()
    private let children: [WorkspaceDeliveryChild]
    private var index = 0

    init(_ children: [WorkspaceDeliveryChild]) { self.children = children }
    func take() -> WorkspaceDeliveryChild {
        lock.withLock {
            precondition(index < children.count, "Unexpected workspace child")
            defer { index += 1 }
            return children[index]
        }
    }
}

private final class WorkspaceDeliveryChild: NativeCodexAccountWorkspaceOwning, @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var drainResults: [Bool]
    private var drainCount = 0
    private let gate: WorkspaceDeliveryGate?
    private let gatedDrainIndex: Int?
    private let preserveOnFinish: Bool
    private var fence: NativeWorkspacePublicationFence?
    private var cleanup: NativeRuntimeCleanupState = .pending

    init(
        drainResults: [Bool] = [true],
        gate: WorkspaceDeliveryGate? = nil,
        gatedDrainIndex: Int? = nil,
        preserveOnFinish: Bool = false
    ) {
        self.drainResults = drainResults
        self.gate = gate
        self.gatedDrainIndex = gatedDrainIndex
        self.preserveOnFinish = preserveOnFinish
    }

    var revoked: Bool { lock.withLock { cancelled } }
    var drains: Int { lock.withLock { drainCount } }

    func setFence(_ value: NativeWorkspacePublicationFence) {
        lock.withLock { fence = value }
    }

    func cancelAdmission() {
        let capturedFence = lock.withLock {
            cancelled = true
            return fence
        }
        capturedFence?.revoke()
    }

    func cancelAndDrain() async -> Bool {
        cancelAdmission()
        return await drain()
    }

    func finishAndDrain() async -> Bool {
        if !preserveOnFinish { cancelAdmission() }
        return await drain()
    }

    private func drain() async -> Bool {
        let snapshot = lock.withLock { () -> (Int, Bool) in
            drainCount += 1
            let result = drainResults.isEmpty ? true : drainResults.removeFirst()
            cleanup = .pending
            return (drainCount, result)
        }
        if snapshot.0 == gatedDrainIndex { await gate?.wait() }
        lock.withLock { cleanup = snapshot.1 ? .settled : .pending }
        return snapshot.1
    }
    var cleanupState: NativeRuntimeCleanupState { lock.withLock { cleanup } }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState {
        _ = await cancelAndDrain()
        return cleanupState
    }
    func finishAndDrainState() async -> NativeRuntimeCleanupState {
        _ = await finishAndDrain()
        return cleanupState
    }
}
