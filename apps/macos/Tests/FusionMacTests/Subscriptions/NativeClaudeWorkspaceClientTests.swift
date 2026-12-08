import Foundation
import XCTest
@testable import FusionMac

@MainActor final class NativeClaudeWorkspaceClientTests: XCTestCase {
    func testPreflightReservesAccountAndCancellationWaitsForOriginalCallback() async throws {
        try await withClient { client, root in
            let gate = WorkspacePreflightGate()
            let (request, binding) = try binding(gate: gate)
            let task = Task { try await client.generateWorkspace(request, binding: binding) { _ in XCTFail("Cancelled run emitted") } }
            try await gate.waitForEntry()
            do { _ = try await client.readAccount(); XCTFail("Auth overlapped workspace preflight") }
            catch { XCTAssertEqual(error as? NativeClaudeAccountError, .busy) }
            do { try await client.generateText(request) { _ in }; XCTFail("Text overlapped workspace preflight") }
            catch { XCTAssertEqual(error as? NativeRuntimeError, .busy) }
            do { try await client.generateWorkspace(request, binding: binding) { _ in }; XCTFail("Second workspace admitted") }
            catch { XCTAssertEqual(error as? NativeRuntimeError, .busy) }

            await client.cancelWorkspace(requestID: "different-request")
            XCTAssertTrue(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
            task.cancel()
            XCTAssertFalse(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId),
                           "Caller cancellation must revoke before returning from cancel")
            do { _ = try await client.readAccount(); XCTFail("Pending callback lost ownership") }
            catch { XCTAssertEqual(error as? NativeClaudeAccountError, .busy) }
            await gate.release(current: true)
            guard case .failure = await task.result else { return XCTFail("Cancelled preflight succeeded") }
            let active = await client.active
            XCTAssertNil(active, "Cancellation before spawn must not create a vendor child")
            let remaining = await client.workspaceOperation
            XCTAssertNil(remaining)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("neutral").path), [])

            // A fresh run reaches its own currentness callback after exact old
            // settlement. An intentionally stale result prevents any spawn.
            let nextGate = WorkspacePreflightGate()
            let (next, nextBinding) = try self.binding(gate: nextGate)
            let nextTask = Task { try await client.generateWorkspace(next, binding: nextBinding) { _ in XCTFail() } }
            try await nextGate.waitForEntry()
            XCTAssertTrue(nextBinding.workspace.publicationFence.authorize(grantID: nextBinding.workspace.configuration.grantId))
            await nextGate.release(current: false)
            guard case .failure = await nextTask.result else { return XCTFail("Stale replacement succeeded") }
        }
    }

    func testDisconnectClosesAdmissionBeforeJoiningPreflightAndNeverLaunchesAfterRelease() async throws {
        try await withClient { client, _ in
            let gate = WorkspacePreflightGate()
            let (request, binding) = try binding(gate: gate)
            let task = Task { try await client.generateWorkspace(request, binding: binding) { _ in XCTFail() } }
            try await gate.waitForEntry()
            let disconnect = Task { await client.disconnect() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId) {
                guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
                try await Task.sleep(for: .milliseconds(2))
            }
            do { try await client.generateText(request) { _ in }; XCTFail("Disconnect left admission open") }
            catch { XCTAssertEqual(error as? NativeRuntimeError, .busy) }
            await gate.release(current: true)
            guard case .failure = await task.result else { return XCTFail("Disconnected run succeeded") }
            let drained = await disconnect.value
            XCTAssertTrue(drained)
            let active = await client.active
            XCTAssertNil(active)
            do { _ = try await client.readAccount(); XCTFail("Closed account was reused") }
            catch { XCTAssertEqual(error as? NativeClaudeAccountError, .busy) }
        }
    }

    func testForeignBindingRejectsWithoutReservingOrEnteringCurrentness() async throws {
        try await withClient { client, _ in
            let gate = WorkspacePreflightGate()
            let (_, binding) = try binding(gate: gate)
            let request = try request(ticket: binding.subscriptionConnectionID)
            do { try await client.generateWorkspace(request, binding: binding) { _ in XCTFail() }; XCTFail("Foreign request accepted") }
            catch { XCTAssertEqual(error as? NativeSubscriptionToolError, .invalidIdentity) }
            let calls = await gate.entries
            XCTAssertEqual(calls, 0)
            let operation = await client.workspaceOperation
            XCTAssertNil(operation)
            XCTAssertTrue(client.supportsWorkspaceReads, "Reviewed concrete client exposes native project reads")
            XCTAssertFalse(client.supportsWorkspaceMutations, "Default production construction stays read-only")
        }
    }

    func testSummaryCannotEnterDirectWorkspaceReservation() async throws {
        try await withClient { client, _ in
            let gate = WorkspacePreflightGate()
            let (ordinary, binding) = try binding(gate: gate)
            let summary = try NativeRuntimeGenerateRequest(requestID: ordinary.requestID,
                prompt: ordinary.prompt, provider: ordinary.provider, timeout: ordinary.timeout,
                maximumOutputTokens: 1_024, subscriptionConnectionID: ordinary.subscriptionConnectionID,
                subscriptionPurpose: .summary)
            do { _ = try await client.reserveWorkspace(summary, binding: binding); XCTFail("Summary reserved workspace") }
            catch { XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities) }
            let operation = await client.workspaceOperation
            let entries = await gate.entries
            XCTAssertNil(operation)
            XCTAssertEqual(entries, 0)
        }
    }

    func testExpiredPreflightDoesNotReceiveFreshRunBudgetOrLaunchChild() async throws {
        try await withClient { client, _ in
            let gate = WorkspacePreflightGate()
            let (request, binding) = try binding(gate: gate, timeout: .seconds(1))
            let started = ContinuousClock.now
            let task = Task { try await client.generateWorkspace(request, binding: binding) { _ in XCTFail() } }
            try await gate.waitForEntry()
            try await ContinuousClock().sleep(until: started.advanced(by: .milliseconds(1100)))
            await gate.release(current: true)
            do { try await task.value; XCTFail("Expired preflight launched a new budget") }
            catch { XCTAssertEqual(error as? NativeClaudeAccountError, .timedOut) }
            let active = await client.active
            XCTAssertNil(active)
        }
    }

    func testExplicitCommandClientRetainsMutationSupportAndOriginalPreflightOwnership() async throws {
        try await withClient { _, root in
            let launch = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root.appendingPathComponent("command-client"))
            let client = NativeClaudeAccountClient(launch: launch, workspaceCapability: .reviewedCommands)
            XCTAssertTrue(client.supportsWorkspaceMutations)
            let gate = WorkspacePreflightGate()
            let (request, binding) = try self.binding(gate: gate)
            let task = Task { try await client.generateWorkspace(request, binding: binding) { _ in XCTFail("Stale preflight emitted") } }
            try await gate.waitForEntry()
            let reserved = await client.workspaceOperation
            XCTAssertNotNil(reserved)
            let child = await client.active
            XCTAssertNil(child)
            task.cancel()
            await gate.release(current: false)
            guard case .failure = await task.result else { return XCTFail("Cancelled preflight succeeded") }
            let operation = await client.workspaceOperation
            XCTAssertNil(operation)
            let drained = await client.disconnect()
            XCTAssertTrue(drained)
        }
    }

    private func binding(gate: WorkspacePreflightGate, timeout: Duration = .seconds(10)) throws
        -> (NativeRuntimeGenerateRequest, NativeSubscriptionRunBinding) {
        let ticket = UUID().uuidString
        let request = try request(ticket: ticket, timeout: timeout)
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(),
                                                               tools: NativeSubscriptionToolCatalog.readNames)
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
            XCTFail("Preflight test invoked native handler")
            return .init(success: false, output: "Cancelled")
        }
        return (request, .init(requestID: request.requestID, subscriptionConnectionID: ticket,
                               workspace: workspace, isCurrent: { await gate.check() }))
    }
    private func request(ticket: String, timeout: Duration = .seconds(10)) throws -> NativeRuntimeGenerateRequest {
        try .init(prompt: "Read the selected project", provider: .init(kind: .claude, providerId: "claude",
            modelId: "default", baseUrl: ""), timeout: timeout, subscriptionConnectionID: ticket)
    }
    private func withClient(_ body: (NativeClaudeAccountClient, URL) async throws -> Void) async throws {
        let root = URL(fileURLWithPath: "/private/tmp/FusionClaudeWorkspaceClient-" + UUID().uuidString)
        let launch = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root)
        let client = NativeClaudeAccountClient(launch: launch)
        do {
            try await body(client, root)
            let drained = await client.disconnect()
            XCTAssertTrue(drained)
            try FileManager.default.removeItem(at: root)
        } catch {
            _ = await client.disconnect()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }
}

private actor WorkspacePreflightGate {
    private var waiters: [CheckedContinuation<Bool, Never>] = []
    private var result: Bool?
    private(set) var entries = 0
    func check() async -> Bool {
        entries += 1
        if let result { return result }
        return await withCheckedContinuation { waiters.append($0) }
    }
    func release(current: Bool) {
        result = current
        let pending = waiters; waiters.removeAll()
        pending.forEach { $0.resume(returning: current) }
    }
    func waitForEntry() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while entries == 0 {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}
