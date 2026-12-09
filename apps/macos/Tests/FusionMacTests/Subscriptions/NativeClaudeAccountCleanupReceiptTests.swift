import Darwin
import Foundation
import os
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeClaudeAccountCleanupReceiptTests: XCTestCase {
    func testTextDispatchEvidenceRecordsActualArgumentsAndWriteBeforeCloseFailure() async throws {
        for effort: String? in [nil, "low", "high"] {
            for failure in ["none", "input", "close"] {
                var outcomes: [NativeRuntimeError] = []
                for observed in [false, true] {
                    let request = try NativeRuntimeGenerateRequest(prompt: "PRIVATE_PROMPT",
                        provider: .init(kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""),
                        subscriptionConnectionID: UUID().uuidString, reasoningEffort: effort)
                    let initialize = try NativeClaudeTextProtocol.frame(["type": "control_response", "response": [
                        "request_id": request.requestID, "subtype": "success", "pending_permission_requests": [],
                        "pending_user_dialog_requests": [], "response": ["commands": [], "models": [["value": "default",
                            "supportsEffort": true, "supportedEffortLevels": ["low", "high"]]], "claude_code_version": "2.1.301"]]])
                    let process = ClaudeAccountReceiptProcess(data: initialize, writeFailure: failure == "input", closeFailure: failure == "close")
                    let (client, root) = try account(process)
                    let record = observed ? NativeSubscriptionDispatchRecord.capture(request) : nil
                    let connection: any NativeClaudeAccountConnecting = client
                    let reservation: NativeClaudePreparedTextReservation
                    do { reservation = try await connection.reserveText(request, dispatchEvidence: record) }
                    catch {
                        // No reservation exists; join the account before removing
                        // its root. A failed join deliberately retains the root.
                        try await disconnectAndJoin(client)
                        let accountCleanup = await client.cleanupState
                        XCTAssertEqual(accountCleanup, .settled)
                        if accountCleanup == .settled { try FileManager.default.removeItem(at: root) }
                        throw error
                    }
                    var runError: Error?
                    do { try await reservation.run { _ in } }
                    catch { runError = error }
                    // Settle the exact reservation and account before any
                    // throwing assertion. Failed settlement retains its root.
                    let cleanup = await reservation.cleanup(.cancel)
                    let acknowledged = await reservation.acknowledge()
                    try await disconnectAndJoin(client)
                    let accountCleanup = await client.cleanupState
                    XCTAssertEqual(accountCleanup, .settled)
                    if cleanup == .settled && acknowledged && accountCleanup == .settled {
                        try FileManager.default.removeItem(at: root)
                    }
                    XCTAssertEqual(cleanup, .settled)
                    XCTAssertTrue(acknowledged)
                    let error = try XCTUnwrap(runError, "Fixture has no terminal result")
                    outcomes.append(try XCTUnwrap(error as? NativeRuntimeError, "Unexpected fixture error: \(type(of: error))"))
                    if let record {
                        XCTAssertEqual(record.snapshot.serializedModel, .init("default"))
                        XCTAssertEqual(record.snapshot.serializedEffort, .init(effort))
                        XCTAssertFalse(record.snapshot.metadataInconsistent)
                        XCTAssertEqual(record.snapshot.inputWrite, failure == "input" ? .attemptedOutcomeUnknown : .completedLocally)
                        let arguments = process.snapshot().arguments
                        XCTAssertEqual(arguments[try XCTUnwrap(arguments.firstIndex(of: "--model")) + 1], "default")
                        if let effort { XCTAssertEqual(arguments[try XCTUnwrap(arguments.firstIndex(of: "--effort")) + 1], effort) }
                        else { XCTAssertFalse(arguments.contains("--effort")) }
                    }
                    XCTAssertEqual(process.snapshot().inputWrites, 1)
                }
                XCTAssertEqual(outcomes.count, 2)
                XCTAssertEqual(outcomes.first, outcomes.last, "Observation must not change native failure behavior")
            }
        }
    }

    func testObservedServerFailureSettlesClientWithoutPublishingAnAnswer() async throws {
        let request = try textRequest(), accepted = ClaudeAccountReceiptCounter()
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/claude_2_1_301_server_error.json")
        let failure = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        let session = try XCTUnwrap(failure["session_id"] as? String)
        var frames = try NativeClaudeTextProtocol.frame(["type": "control_response", "response": [
            "request_id": request.requestID, "subtype": "success", "pending_permission_requests": [],
            "pending_user_dialog_requests": [], "response": ["commands": [], "models": [["value": "default"]],
                                                             "claude_code_version": "2.1.301"]]])
        frames += try NativeClaudeTextProtocol.frame(["type": "system", "subtype": "init", "session_id": session,
            "tools": [], "mcp_servers": [], "slash_commands": [], "permissionMode": "dontAsk",
            "model": "claude-opus-5-5", "claude_code_version": "2.1.301"])
        frames += try NativeClaudeTextProtocol.frame(failure)
        let process = ClaudeAccountReceiptProcess(data: frames)
        let (client, root) = try account(process)
        defer { try? FileManager.default.removeItem(at: root) }
        let lease = await client.launch.lease
        do {
            try await client.generateText(request) { event in
                XCTAssertEqual(event, .accepted, "No synthetic error text or completed answer may be published")
                accepted.increment()
            }
            XCTFail("A server failure cannot complete successfully")
        } catch {
            XCTAssertEqual((error as? NativeClaudeReportedAPIError)?.failure, NativeClaudeTextFailure.providerResult.error)
            XCTAssertEqual(error.localizedDescription, "Synthetic server failure text; must never become an answer.")
        }
        XCTAssertEqual(accepted.value, 1)
        XCTAssertEqual(process.snapshot().drains, 1)
        XCTAssertEqual(process.snapshot().closes, 1)
        let operation = await client.accountOperation
        XCTAssertNil(operation)
        try await disconnectAndJoin(client)
        XCTAssertFalse(lease.isHeld)
        XCTAssertEqual(process.snapshot().drains, 1, "The exact child cleanup is not repeated")
    }

    func testConcurrentDisconnectWaitsForOriginalControlRootAndClosesLeaseLast() async throws {
        let gate = ClaudeAccountReceiptGate(), process = ClaudeAccountReceiptProcess()
        addTeardownBlock { await gate.release() }
        let (client, root) = try account(process, hook: { role in if case .control = role { await gate.hold() } })
        defer { try? FileManager.default.removeItem(at: root) }
        let lease = await client.launch.lease
        let work = markerTask { _ = try? await client.readAccount() }
        try await wait { await gate.entered }
        let first = markerTask { _ = await client.disconnectState() }
        let second = markerTask { _ = await client.disconnectState() }
        try await wait { process.snapshot().drains == 1 }
        let held = await client.observeDisconnectCleanup()
        XCTAssertEqual(held, .pending)
        XCTAssertFalse(first.marker.done)
        XCTAssertFalse(second.marker.done)
        XCTAssertTrue(lease.isHeld)
        XCTAssertEqual(process.snapshot().closes, 0)
        await gate.release()
        try await joined(first); try await joined(second); try await joined(work)
        let state = await client.cleanupState
        XCTAssertEqual(state, .settled)
        XCTAssertFalse(lease.isHeld)
        XCTAssertEqual(process.snapshot().drains, 1)
        XCTAssertEqual(process.snapshot().closes, 1)
    }

    func testLoginCallbackCanInitiateNonjoiningCleanupWhileItRemainsHeld() async throws {
        let gate = ClaudeAccountReceiptGate()
        addTeardownBlock { await gate.release() }
        let process = ClaudeAccountReceiptProcess(data: Data("If the browser didn't open, visit: https://claude.com/cai/oauth/authorize?state=fixture\n".utf8))
        let (client, root) = try account(process)
        defer { try? FileManager.default.removeItem(at: root) }
        let lease = await client.launch.lease
        let callback = ClaudeAccountReceiptMarker()
        let login = markerTask {
            try? await client.login(subscription: true) { _ in
                let state = await client.observeDisconnectCleanup()
                await MainActor.run { callback.state = state }
                await gate.hold()
            }
        }
        try await wait { await gate.entered }
        try await wait { process.snapshot().drains == 1 }
        XCTAssertEqual(callback.state, .pending)
        XCTAssertTrue(lease.isHeld)
        XCTAssertFalse(login.marker.done)
        await gate.release()
        try await joined(login)
        try await wait { await client.cleanupState == .settled }
        XCTAssertFalse(lease.isHeld)
    }

    func testTextCallbackAndExactSettingsRemainOwnedUntilOriginalReturn() async throws {
        let gate = ClaudeAccountReceiptGate()
        addTeardownBlock { await gate.release() }
        let request = try textRequest()
        let initialize = try NativeClaudeTextProtocol.frame(["type": "control_response", "response": [
            "request_id": request.requestID, "subtype": "success",
            "pending_permission_requests": [], "pending_user_dialog_requests": [],
            "response": ["commands": [], "models": [["value": "default"]], "claude_code_version": "2.1.301"]]])
        let process = ClaudeAccountReceiptProcess(data: initialize)
        let (client, root) = try account(process)
        defer { try? FileManager.default.removeItem(at: root) }
        let lease = await client.launch.lease
        let text = markerTask {
            try? await client.generateText(request) { event in if case .accepted = event { await gate.hold() } }
        }
        try await wait { await gate.entered }
        let launchDirectory = await client.launch.directory
        let names = try FileManager.default.contentsOfDirectory(atPath: launchDirectory.path).filter { $0.hasPrefix("fusion-text-") }
        XCTAssertEqual(names.count, 1)
        let settingsURL = launchDirectory.appendingPathComponent(try XCTUnwrap(names.first))
        let stop = markerTask { _ = await client.disconnectState() }
        try await wait { process.snapshot().drains == 1 }
        XCTAssertTrue(FileManager.default.fileExists(atPath: settingsURL.path))
        XCTAssertTrue(lease.isHeld)
        XCTAssertEqual(process.snapshot().closes, 0)
        await gate.release()
        try await joined(text); try await joined(stop)
        XCTAssertFalse(FileManager.default.fileExists(atPath: settingsURL.path))
        XCTAssertFalse(lease.isHeld)
    }

    func testTextCallbackCanAwaitLegacyCancelWithoutJoiningItself() async throws {
        let gate = ClaudeAccountReceiptGate()
        addTeardownBlock { await gate.release() }
        let request = try textRequest()
        let initialize = try NativeClaudeTextProtocol.frame(["type": "control_response", "response": [
            "request_id": request.requestID, "subtype": "success",
            "pending_permission_requests": [], "pending_user_dialog_requests": [],
            "response": ["commands": [], "models": [["value": "default"]], "claude_code_version": "2.1.301"]]])
        let process = ClaudeAccountReceiptProcess(data: initialize)
        let (client, root) = try account(process)
        defer { try? FileManager.default.removeItem(at: root) }
        let lease = await client.launch.lease
        let text = markerTask {
            try? await client.generateText(request) { event in
                if case .accepted = event {
                    await client.cancelText(requestID: request.requestID)
                    await gate.hold() // Entry proves the included cancel returned.
                }
            }
        }
        try await wait { await gate.entered }
        XCTAssertEqual(process.snapshot().drains, 1)
        XCTAssertEqual(process.snapshot().closes, 0)
        XCTAssertTrue(lease.isHeld)
        let stop = markerTask { _ = await client.disconnectState() }
        let state = await client.observeDisconnectCleanup()
        XCTAssertEqual(state, .pending)
        XCTAssertFalse(stop.marker.done)
        await gate.release()
        try await joined(text); try await joined(stop)
        let settled = await client.cleanupState
        XCTAssertEqual(settled, .settled)
        XCTAssertEqual(process.snapshot().drains, 1)
        XCTAssertFalse(lease.isHeld)
    }

    func testPendingRetriesOnlyOriginalPhysicalOwnerAfterCompletedAttempt() async throws {
        let process = ClaudeAccountReceiptProcess(state: .pending)
        let (client, root) = try account(process)
        defer { try? FileManager.default.removeItem(at: root) }
        let lease = await client.launch.lease
        let read = markerTask { _ = try? await client.readAccount() }
        try await joined(read)
        let first = markerTask { _ = await client.disconnectState() }
        try await joined(first)
        let pending = await client.cleanupState
        XCTAssertEqual(pending, .pending)
        XCTAssertEqual(process.snapshot().drains, 1)
        XCTAssertTrue(lease.isHeld)
        process.setState(.settled)
        let retry = markerTask { _ = await client.disconnectState() }
        try await joined(retry)
        let settled = await client.cleanupState
        XCTAssertEqual(settled, .settled)
        XCTAssertEqual(process.snapshot().drains, 2)
        XCTAssertEqual(process.snapshot().closes, 1)
        XCTAssertFalse(lease.isHeld)
    }

    func testPhysicalUnknownCannotUpgradeAndRetainsOriginalClientAndLease() async throws {
        let process = ClaudeAccountReceiptProcess(state: .ownershipUnknown)
        let lifetime = ClaudeAccountReceiptLifetime()
        var (client, root) = try optionalAccount(process, lifetime: lifetime)
        defer { try? FileManager.default.removeItem(at: root) }
        weak var original = client
        try await readAndDisconnect(try XCTUnwrap(client))
        let first = await client?.cleanupState
        XCTAssertEqual(first, .ownershipUnknown)
        process.setState(.settled)
        try await disconnectAndJoin(try XCTUnwrap(client))
        let second = await client?.cleanupState
        XCTAssertEqual(second, .ownershipUnknown)
        XCTAssertEqual(process.snapshot().drains, 1)
        client = nil
        XCTAssertNotNil(original)
        XCTAssertNotNil(lifetime.lease)
        XCTAssertTrue(lifetime.lease?.isHeld == true)
    }

    func testEndpointCloseUnknownRetainsAccountAndNeverRepeatsPhysicalClose() async throws {
        let process = ClaudeAccountReceiptProcess(ioState: .ownershipUnknown)
        let (client, root) = try account(process)
        defer { try? FileManager.default.removeItem(at: root) }
        let lease = await client.launch.lease
        try await readAndDisconnect(client)
        let state = await client.cleanupState
        XCTAssertEqual(state, .ownershipUnknown)
        XCTAssertEqual(process.snapshot().closes, 1)
        try await disconnectAndJoin(client)
        XCTAssertEqual(process.snapshot().closes, 1)
        XCTAssertTrue(lease.isHeld)
    }

    func testLeaseCloseProofLossIsStickyAndConsumesOriginalDescriptorOnce() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let descriptor = Darwin.open(root.appendingPathComponent(".fusion-lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        let count = ClaudeAccountReceiptCounter()
        let lease = NativeClaudeStateLease(descriptor, close: { fd in
            count.increment()
            _ = Darwin.close(fd)
            errno = EINTR
            return -1
        })
        let launch = NativeClaudeAccountLaunch(directory: root, environment: [:], prefixArguments: [], lease: lease)
        let client = NativeClaudeAccountClient(launch: launch)
        try await disconnectAndJoin(client)
        let state = await client.cleanupState
        XCTAssertEqual(state, .ownershipUnknown)
        try await disconnectAndJoin(client)
        XCTAssertEqual(count.value, 1)
        XCTAssertEqual(lease.cleanupState, .ownershipUnknown)
    }

    func testWorkspaceSettingsFailureRootIsJoinedBeforeWholeAccountLeaseRelease() async throws {
        let gate = ClaudeAccountReceiptGate()
        addTeardownBlock { await gate.release() }
        let (client, root) = try account(ClaudeAccountReceiptProcess(), hook: { role in if case .workspace = role { await gate.hold() } })
        defer { try? FileManager.default.removeItem(at: root) }
        let lease = await client.launch.lease
        let (request, binding) = try workspaceInput()
        var operations = NativeClaudeWorkspaceSettingsOwner.Operations()
        operations.write = { _, _ in -1 } // Fail before vendor creation.
        let reservation = try await client.reserveWorkspace(request, binding: binding, settingsOperations: operations)
        let run = markerTask { try? await reservation.run { _ in XCTFail("No vendor event") } }
        try await wait { await gate.entered }
        let stop = markerTask { _ = await client.disconnectState() }
        let held = await client.observeDisconnectCleanup()
        XCTAssertEqual(held, .pending)
        XCTAssertTrue(lease.isHeld)
        XCTAssertFalse(stop.marker.done)
        await gate.release()
        try await joined(run); try await joined(stop)
        let state = await client.cleanupState
        XCTAssertEqual(state, .settled)
        XCTAssertFalse(lease.isHeld)
        let acknowledged = await reservation.acknowledge()
        XCTAssertTrue(acknowledged, "Account cleanup acknowledges only this settled original operation")
    }

    func testPerTurnReceiptDoesNotReleaseHealthyAccountLease() async throws {
        let (client, root) = try account(ClaudeAccountReceiptProcess())
        defer { try? FileManager.default.removeItem(at: root) }
        let lease = await client.launch.lease
        let (request, binding) = try workspaceInput()
        let reservation = try await client.reserveWorkspace(request, binding: binding)
        let state = await reservation.cleanup(.cancel)
        XCTAssertEqual(state, .settled)
        let acknowledged = await reservation.acknowledge()
        XCTAssertTrue(acknowledged)
        XCTAssertTrue(lease.isHeld)
        let accountState = await client.cleanupState
        XCTAssertEqual(accountState, .pending)
        try await disconnectAndJoin(client)
        XCTAssertFalse(lease.isHeld)
    }

    func testConcreteAndExistentialWorkspaceReservationsUseProductionWitness() async throws {
        let process = ClaudeAccountReceiptProcess()
        let (client, root) = try account(process)
        defer { try? FileManager.default.removeItem(at: root) }
        let connection: any NativeClaudeAccountConnecting = client
        let lease = await client.launch.lease
        for throughProtocol in [false, true] {
            let (request, binding) = try workspaceInput()
            let reservation: NativeClaudeWorkspaceReservation
            if throughProtocol {
                reservation = try await connection.reserveWorkspace(request, binding: binding)
            } else {
                reservation = try await client.reserveWorkspace(request, binding: binding)
            }
            let operation = await client.workspaceOperation
            XCTAssertEqual(operation?.requestID, request.requestID)
            XCTAssertNil(operation?.task)
            XCTAssertNil(operation?.child)
            let cleanup = await reservation.cleanup(.cancel)
            XCTAssertEqual(cleanup, .settled)
            let acknowledged = await reservation.acknowledge()
            XCTAssertTrue(acknowledged)
            XCTAssertTrue(lease.isHeld)
        }
        XCTAssertEqual(process.snapshot().drains, 0)
        try await disconnectAndJoin(client)
        XCTAssertFalse(lease.isHeld)
    }

    func testPlainFailuresEmitClosedCodesFromEachStage() async throws {
        let session = UUID().uuidString
        let request = try textRequest()
        let ack: [String: Any] = [
            "type": "control_response", "response": [
                "subtype": "success", "request_id": request.requestID,
                "response": ["commands": [], "models": [["value": "default"]], "claude_code_version": "2.1.318"],
                "pending_permission_requests": [], "pending_user_dialog_requests": []
            ]
        ]
        let system: [String: Any] = [
            "type": "system", "subtype": "init", "session_id": session, "claude_code_version": "2.1.318",
            "model": "claude-haiku-5-5", "tools": [], "mcp_servers": [], "slash_commands": [], "permissionMode": "dontAsk"
        ]
        let tests: [(NativeClaudePlainFailure.Stage, String, [[String: Any]])] = [
            (.launch, "busy", []),
            (.bootstrap, "launch-failed", []),
            (.attestation, "unsupported", []),
            (.initialize, "initialize-identity", [["type": "control_response", "response": ["request_id": "foreign"]]]),
            (.initialize, "claude-text-missing-result", []),
            (.systemInit, "session-identity", [ack, ["type": "system", "subtype": "init", "session_id": "foreign"]]),
            (.streamParse, "malformed-stream-event", [ack, system, ["type": "stream_event", "session_id": session,
                "uuid": UUID().uuidString, "parent_tool_use_id": NSNull(), "event": NSNull()]]),
            (.credentialHandoff, "assistant-error-reported-authentication-failed", [ack, system, [
                "type": "assistant", "error": "authentication_failed", "session_id": session,
                "parent_tool_use_id": NSNull(), "private": "fixture-private"
            ]]),
            (.terminalResult, "claude-text-result-state", [ack, system, [
                "type": "result", "session_id": session, "result": "fixture-private"
            ]]),
            (.cleanup, "cleanup-incomplete", [])
        ]
        for (stage, code, frames) in tests {
            let root = try directory()
            defer { try? FileManager.default.removeItem(at: root) }
            let launch = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root, protocolProfile: .current("2.1.318"))
            let recorded = OSAllocatedUnfairLock(initialState: [NativeClaudePlainFailure]())
            let bytes = try frames.reduce(into: Data()) { data, frame in
                data.append(try NativeClaudeTextProtocol.frame(frame))
            }
            let process = ClaudeAccountReceiptProcess(data: bytes, state: stage == .cleanup ? .pending : .settled,
                                                      attestationFailure: stage == .attestation)
            let client = NativeClaudeAccountClient(launch: launch, accountProcessFactory: { _, _ in
                if stage == .bootstrap { throw NativeCodexTransportError.launchFailed }
                return process
            }, plainDiagnostic: { failure in recorded.withLock { $0.append(failure) } })
            let reservation = try await client.reserveText(request)
            do {
                if stage == .launch { _ = try await client.reserveText(request) }
                else { try await reservation.run { _ in } }
                XCTFail("Expected the injected failure at \(stage)")
            } catch {}
            let failures = recorded.withLock { $0 }
            XCTAssertTrue(failures.contains { $0.stage == stage && $0.code.label == code }, "\(stage): \(failures)")
            XCTAssertFalse(failures.contains { $0.code.label.contains("fixture-private") })
            process.setState(.settled)
            let state = await reservation.cleanup(.cancel)
            XCTAssertEqual(state, .settled)
            let acknowledged = await reservation.acknowledge()
            XCTAssertTrue(acknowledged)
            try await disconnectAndJoin(client)
        }
        let unknown = NativeClaudePlainFailure(.streamParse,
            NativeRuntimeError.runtimeFailure(code: "fixture-private-code", message: "fixture-private-text"))
        XCTAssertEqual(unknown.code.label, "other")
        let staticAttestation = NativeClaudePlainFailure(.bootstrap, NativeCodexTransportError.unsupportedVersion)
        XCTAssertEqual(staticAttestation.stage, .attestation)
        XCTAssertEqual(staticAttestation.code.label, "unsupported")
    }

    private func account(_ process: ClaudeAccountReceiptProcess,
        hook: @escaping @Sendable (NativeClaudeAccountTaskRole) async -> Void = { _ in },
        lifetime: ClaudeAccountReceiptLifetime? = nil) throws -> (NativeClaudeAccountClient, URL) {
        let root = try directory()
        let launch = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root)
        lifetime?.lease = launch.lease
        return (NativeClaudeAccountClient(launch: launch, accountProcessFactory: { arguments, _ in
            process.capture(arguments); return process
        }, accountTaskDidReturnBody: hook), root)
    }
    private func optionalAccount(_ process: ClaudeAccountReceiptProcess, lifetime: ClaudeAccountReceiptLifetime) throws -> (NativeClaudeAccountClient?, URL) {
        let (client, root) = try account(process, lifetime: lifetime)
        return (client, root)
    }
    private func directory() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp/ClaudeAccountReceipt-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
    }
    private func textRequest() throws -> NativeRuntimeGenerateRequest {
        try .init(prompt: "fixture", provider: .init(kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""),
                  subscriptionConnectionID: UUID().uuidString)
    }
    private func workspaceInput() throws -> (NativeRuntimeGenerateRequest, NativeSubscriptionRunBinding) {
        let request = try textRequest()
        let workspace = try NativeWorkspaceRunBinding(configuration: .init(grantID: UUID().uuidString.lowercased(),
            tools: NativeSubscriptionToolCatalog.readNames)) { _, _ in XCTFail("No tools"); return .init(success: false, output: "unused") }
        return (request, .init(requestID: request.requestID, subscriptionConnectionID: try XCTUnwrap(request.subscriptionConnectionID),
            workspace: workspace, isCurrent: { true }))
    }
    private func markerTask(_ body: @escaping @MainActor () async -> Void) -> (task: Task<Void, Never>, marker: ClaudeAccountReceiptMarker) {
        let marker = ClaudeAccountReceiptMarker()
        let task = Task { await body(); marker.done = true }
        addTeardownBlock { task.cancel() }
        return (task, marker)
    }
    private func joined(_ work: (task: Task<Void, Never>, marker: ClaudeAccountReceiptMarker)) async throws {
        try await wait { work.marker.done }
        await work.task.value
    }
    private func readAndDisconnect(_ client: NativeClaudeAccountClient) async throws {
        try await joined(markerTask { _ = try? await client.readAccount() })
        try await disconnectAndJoin(client)
    }
    private func disconnectAndJoin(_ client: NativeClaudeAccountClient) async throws {
        try await joined(markerTask { _ = await client.disconnectState() })
    }
    private func wait(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            await Task.yield()
        }
    }
}

@MainActor private final class ClaudeAccountReceiptMarker { var done = false; var state: NativeRuntimeCleanupState? }
@MainActor private final class ClaudeAccountReceiptLifetime { weak var lease: NativeClaudeStateLease? }
private actor ClaudeAccountReceiptGate {
    private(set) var entered = false
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func hold() async { entered = true; if !released { await withCheckedContinuation { waiters.append($0) } } }
    func release() { released = true; let original = waiters; waiters.removeAll(); original.forEach { $0.resume() } }
}
private final class ClaudeAccountReceiptCounter: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
private final class ClaudeAccountReceiptProcess: NativeClaudeAccountProcessOwning, @unchecked Sendable {
    struct Snapshot { let drains: Int; let closes: Int; let inputWrites: Int; let arguments: [String] }
    private let lock = NSLock()
    private var bytes: Data?
    private var state: NativeRuntimeCleanupState
    private let ioState: NativeRuntimeCleanupState
    private var stopping = false, closed = false
    private var drains = 0, closes = 0
    private var inputWrites = 0
    private var arguments: [String] = []
    private let writeFailure: Bool, closeFailure: Bool, attestationFailure: Bool
    init(data: Data = Data(#"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"pro"}"#.utf8),
         state: NativeRuntimeCleanupState = .settled, ioState: NativeRuntimeCleanupState = .settled,
         writeFailure: Bool = false, closeFailure: Bool = false, attestationFailure: Bool = false) {
        bytes = data; self.state = state; self.ioState = ioState
        self.writeFailure = writeFailure; self.closeFailure = closeFailure; self.attestationFailure = attestationFailure
    }
    var isStopping: Bool { lock.withLock { stopping } }
    var exitCode: Int32? { attestationFailure ? nil : 0 }
    func ensureRunningVendor() throws { if attestationFailure { throw NativeClaudeAccountError.unsupportedVersion } }
    var physicalCleanupState: NativeRuntimeCleanupState { lock.withLock { state } }
    func setState(_ state: NativeRuntimeCleanupState) { lock.withLock { self.state = state } }
    func readAvailable() throws -> Data? { lock.withLock { let data = bytes; bytes = nil; return data } }
    func capture(_ arguments: [String]) { lock.withLock { self.arguments = arguments } }
    func write(_ bytes: Data) throws {
        let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
        if object?["type"] as? String == "user" {
            lock.withLock { inputWrites += 1 }
            if writeFailure { throw NativeRuntimeError.writeFailed }
        }
    }
    func closeInput() throws { if closeFailure { throw NativeRuntimeError.writeFailed } }
    func stop() { lock.withLock { stopping = true } }
    func drainState() async -> NativeRuntimeCleanupState { lock.withLock { drains += 1; return state } }
    func closeOwnedIOAfterJoin() -> NativeRuntimeCleanupState {
        lock.withLock { if !closed { closed = true; closes += 1 }; return ioState }
    }
    func snapshot() -> Snapshot { lock.withLock { .init(drains: drains, closes: closes, inputWrites: inputWrites, arguments: arguments) } }
}
