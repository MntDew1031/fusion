import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeClaudePreparedAccountReservationTests: XCTestCase {
    func testConcreteAndExistentialTextReservationWitnessesKeepHealthyLease() async throws {
        let (client, root) = try account()
        defer { try? FileManager.default.removeItem(at: root) }
        let connection: any NativeClaudeAccountConnecting = client
        let lease = await client.launch.lease
        for existential in [false, true] {
            let request = try input().0
            let receipt: NativeClaudePreparedTextReservation
            if existential { receipt = try await connection.reserveText(request) }
            else { receipt = try await client.reserveText(request) }
            let operation = await client.accountOperation
            XCTAssertEqual(operation?.requestID, request.requestID)
            XCTAssertNil(operation?.task)
            XCTAssertNil(operation?.process)
            let state = await receipt.cleanup(.cancel)
            XCTAssertEqual(state, .settled)
            let acknowledged = await receipt.acknowledge()
            XCTAssertTrue(acknowledged)
            XCTAssertTrue(lease.isHeld)
        }
        try await disconnect(client)
        XCTAssertFalse(lease.isHeld)
    }

    func testAcknowledgedTextReceiptCannotCancelSuccessorOperation() async throws {
        let (client, root) = try account()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await client.reserveText(try input().0)
        let finished = await first.cleanup(.finish)
        XCTAssertEqual(finished, .settled)
        let acknowledged = await first.acknowledge()
        XCTAssertTrue(acknowledged)
        let request = try input().0
        let next = try await client.reserveText(request)
        let old = await first.cleanup(.cancel)
        XCTAssertEqual(old, .settled)
        let operation = await client.accountOperation
        XCTAssertEqual(operation?.requestID, request.requestID)
        XCTAssertFalse(try XCTUnwrap(operation).cancelled)
        do { try await first.run { _ in XCTFail("Retired operation ran") }; XCTFail("Retired reservation admitted") }
        catch { XCTAssertEqual(error as? NativeRuntimeError, .cancelled) }
        let nextState = await next.cleanup(.cancel)
        XCTAssertEqual(nextState, .settled)
        let nextAck = await next.acknowledge()
        XCTAssertTrue(nextAck)
        try await disconnect(client)
    }

    func testAcknowledgedWorkspaceReceiptRevokesOnlyOriginalFence() async throws {
        let (client, root) = try account()
        defer { try? FileManager.default.removeItem(at: root) }
        let (oldRequest, oldBinding) = try input()
        let first = try await client.reserveWorkspace(oldRequest, binding: oldBinding)
        let state = await first.cleanup(.finish)
        XCTAssertEqual(state, .settled)
        let acknowledged = await first.acknowledge()
        XCTAssertTrue(acknowledged)
        let (request, binding) = try input()
        let next = try await client.reserveWorkspace(request, binding: binding)
        let old = await first.cleanup(.cancel)
        XCTAssertEqual(old, .settled)
        XCTAssertFalse(oldBinding.workspace.publicationFence.authorize(grantID: oldBinding.workspace.configuration.grantId))
        XCTAssertTrue(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
        let operation = await client.workspaceOperation
        XCTAssertEqual(operation?.requestID, request.requestID)
        XCTAssertFalse(try XCTUnwrap(operation).cancelled)
        let nextState = await next.cleanup(.cancel)
        XCTAssertEqual(nextState, .settled)
        let nextAck = await next.acknowledge()
        XCTAssertTrue(nextAck)
        try await disconnect(client)
    }

    func testCleanupOfUnstartedTextSealsLateRunBeforeAcknowledgment() async throws {
        let (client, root) = try account()
        defer { try? FileManager.default.removeItem(at: root) }
        let request = try input().0
        let evidence = try XCTUnwrap(NativeSubscriptionDispatchRecord.capture(request))
        let reservation = try await client.reserveText(request, dispatchEvidence: evidence)
        let cleanup = await reservation.cleanup(.finish)
        XCTAssertEqual(cleanup, .settled)
        do { try await reservation.run { _ in XCTFail("No vendor event") }; XCTFail("Late native activation") }
        catch { XCTAssertEqual(error as? NativeRuntimeError, .cancelled) }
        let operation = await client.accountOperation
        XCTAssertNil(operation?.task)
        XCTAssertNil(operation?.process)
        XCTAssertNil(evidence.snapshot.serializedModel)
        XCTAssertEqual(evidence.snapshot.inputWrite, .notAttempted)
        let acknowledged = await reservation.acknowledge()
        XCTAssertTrue(acknowledged)
        try await disconnect(client)
    }

    private func account() throws -> (NativeClaudeAccountClient, URL) {
        let root = URL(fileURLWithPath: "/private/tmp/ClaudePreparedReceipt-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let launch = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root)
        let client = NativeClaudeAccountClient(launch: launch, accountProcessFactory: { _, _ in
            XCTFail("Unused exact reservations must never launch vendor processes")
            throw NativeClaudeAccountError.launchFailed
        })
        return (client, root)
    }
    private func input() throws -> (NativeRuntimeGenerateRequest, NativeSubscriptionRunBinding) {
        let accountID = UUID().uuidString.lowercased()
        let request = try NativeRuntimeGenerateRequest(prompt: "fixture",
            provider: .init(kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""), subscriptionConnectionID: accountID)
        let workspace = try NativeWorkspaceRunBinding(configuration: .init(grantID: UUID().uuidString.lowercased(),
            tools: NativeSubscriptionToolCatalog.readNames)) { _, _ in XCTFail("No tools"); return .init(success: false, output: "unused") }
        return (request, .init(requestID: request.requestID, subscriptionConnectionID: accountID, workspace: workspace, isCurrent: { true }))
    }
    private func disconnect(_ client: NativeClaudeAccountClient) async throws {
        let marker = ClaudePreparedAccountMarker()
        let task = Task { marker.state = await client.disconnectState(); marker.done = true }
        addTeardownBlock { task.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !marker.done {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            await Task.yield()
        }
        await task.value
        XCTAssertEqual(marker.state, .settled)
    }
}
@MainActor private final class ClaudePreparedAccountMarker { var done = false; var state: NativeRuntimeCleanupState? }
