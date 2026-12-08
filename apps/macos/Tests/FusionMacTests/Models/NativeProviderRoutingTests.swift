import XCTest
@testable import FusionMac

@MainActor final class NativeProviderRoutingTests: XCTestCase {
    func testCancellationUsesOriginalRuntimeAfterSelectionChanges() async throws {
        let local = RoutingRecorder(), codex = RoutingRecorder(), claude = RoutingRecorder()
        var selected: any NativeChatRuntime = codex
        let router = NativeProviderRoutingRuntime(local: local, resolve: { _, _ in selected })
        let first = try request(.codex, model: "actual-codex-id")
        let consumer = Task { do { for try await _ in router.events(for: first) {} } catch {} }
        try await waitForStart(codex)
        selected = claude
        await router.cancel(requestID: first.requestID)
        await consumer.value
        let codexRequests = await codex.requests
        let codexCancels = await codex.cancelledIDs
        let claudeCancels = await claude.cancelledIDs
        XCTAssertEqual(codexRequests.first?.provider.modelId, "actual-codex-id")
        XCTAssertTrue(codexCancels.contains(first.requestID))
        XCTAssertTrue(claudeCancels.isEmpty)
        let second = try request(.claude, model: "sonnet")
        let nextConsumer = Task { do { for try await _ in router.events(for: second) {} } catch {} }
        try await waitForStart(claude)
        await router.cancel(requestID: second.requestID)
        await nextConsumer.value
        let claudeRequests = await claude.requests
        XCTAssertEqual(claudeRequests.first?.provider.kind, .claude)
        let localRequests = await local.requests
        XCTAssertTrue(localRequests.isEmpty)
    }
    func testUnavailableSubscriptionNeverFallsBackToLocal() async throws {
        let local = RoutingRecorder()
        let router = NativeProviderRoutingRuntime(local: local, resolve: { _, _ in nil })
        do {
            for try await _ in router.events(for: try request(.codex, model: "model")) {}
            XCTFail("Missing subscription should fail")
        } catch {}
        let requests = await local.requests
        XCTAssertTrue(requests.isEmpty)
    }
    func testExactTicketSelectsOwnerAndStopRetainsItAcrossSameModelConnectionChanges() async throws {
        let local = RoutingRecorder(), first = RoutingRecorder(), second = RoutingRecorder()
        let firstTicket = UUID().uuidString, secondTicket = UUID().uuidString
        var firstOwner: any NativeChatRuntime = first
        var resolvedTickets: [String?] = []
        let router = NativeProviderRoutingRuntime(local: local, resolve: { kind, ticket in
            XCTAssertEqual(kind, .codex)
            resolvedTickets.append(ticket)
            if ticket == firstTicket { return firstOwner }
            if ticket == secondTicket { return second }
            return nil
        })
        let a = try request(.codex, model: "same-model", ticket: firstTicket)
        let firstConsumer = Task { do { for try await _ in router.events(for: a) {} } catch {} }
        try await waitForStart(first)
        firstOwner = second
        await router.cancel(requestID: a.requestID)
        await firstConsumer.value
        let firstCancels = await first.cancelledIDs, secondCancelsAfterFirst = await second.cancelledIDs
        XCTAssertTrue(firstCancels.contains(a.requestID))
        XCTAssertTrue(secondCancelsAfterFirst.isEmpty)

        let b = try request(.codex, model: "same-model", ticket: secondTicket)
        let secondConsumer = Task { do { for try await _ in router.events(for: b) {} } catch {} }
        try await waitForStart(second)
        await router.cancel(requestID: b.requestID)
        await secondConsumer.value
        let firstRequests = await first.requests, secondRequests = await second.requests
        XCTAssertEqual(firstRequests.map(\.subscriptionConnectionID), [firstTicket])
        XCTAssertEqual(secondRequests.map(\.subscriptionConnectionID), [secondTicket])
        XCTAssertEqual(firstRequests.map(\.provider.modelId), ["same-model"])
        XCTAssertEqual(secondRequests.map(\.provider.modelId), ["same-model"])

        let stale = try request(.codex, model: "same-model", ticket: UUID().uuidString)
        do {
            for try await _ in router.events(for: stale) {}
            XCTFail("Unknown subscription ticket reached another runtime")
        } catch {}
        let noFallback = await local.requests, firstAfterStale = await first.requests, secondAfterStale = await second.requests
        XCTAssertTrue(noFallback.isEmpty)
        XCTAssertEqual(firstAfterStale.count, 1)
        XCTAssertEqual(secondAfterStale.count, 1)
        XCTAssertEqual(resolvedTickets, [firstTicket, secondTicket, stale.subscriptionConnectionID])
    }
    func testCancellationBeforeAdmissionStartsNoProvider() async throws {
        let local = RoutingRecorder(), codex = RoutingRecorder()
        let gate = RoutingResolutionGate()
        let router = NativeProviderRoutingRuntime(local: local, resolve: { _, _ in await gate.wait(); return codex })
        let pending = try request(.codex, model: "model")
        for index in 0..<160 { await router.cancel(requestID: "stale-\(index)") }
        let stream = router.events(for: pending)
        for _ in 0..<1000 {
            if await gate.entered { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        await router.cancel(requestID: pending.requestID)
        await gate.release()
        do {
            for try await _ in stream {}
            XCTFail("Cancelled request started")
        } catch {}
        let requests = await codex.requests
        XCTAssertTrue(requests.isEmpty)
    }
    func testLocalRequestStillUsesLocalRuntime() async throws {
        let local = RoutingRecorder(), other = RoutingRecorder()
        let router = NativeProviderRoutingRuntime(local: local, resolve: { _, _ in other })
        let pending = try NativeRuntimeGenerateRequest(prompt: "Hello", provider: .developerDefault)
        let consumer = Task { do { for try await _ in router.events(for: pending) {} } catch {} }
        try await waitForStart(local)
        await router.cancel(requestID: pending.requestID); await consumer.value
        let requests = await local.requests
        XCTAssertEqual(requests.first?.provider, .developerDefault)
        let otherRequests = await other.requests
        XCTAssertTrue(otherRequests.isEmpty)
    }
    func testSubscriptionWorkspaceBindingReachesSelectedAdapterUnchanged() async throws {
        let local = RoutingRecorder(), selected = RoutingRecorder()
        let router = NativeProviderRoutingRuntime(local: local, resolve: { _, _ in selected })
        let request = try request(.codex, model: "actual-codex-id")
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"], projectName: "workspace")
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
            .init(success: true, output: "unused")
        }
        let binding = NativeSubscriptionRunBinding(
            requestID: request.requestID,
            subscriptionConnectionID: request.subscriptionConnectionID!,
            workspace: workspace,
            isCurrent: { true }
        )
        let consumer = Task {
            do { for try await _ in router.events(for: request, toolHandler: nil, subscriptionBinding: binding) {} }
            catch {}
        }
        for _ in 0..<1000 {
            if await !selected.subscriptionBindings.isEmpty { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        let received = await selected.subscriptionBindings.first
        XCTAssertEqual(received?.requestID, binding.requestID)
        XCTAssertEqual(received?.subscriptionConnectionID, binding.subscriptionConnectionID)
        XCTAssertTrue(received?.workspace.publicationFence === binding.workspace.publicationFence)
        XCTAssertEqual(received?.workspace.configuration, binding.workspace.configuration)
        let receivedBinding = try XCTUnwrap(received)
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(),
            grantID: configuration.grantId, toolName: "readFile", arguments: .init(path: "value.txt"))
        let result = await receivedBinding.workspace.handler(call, .unmanaged)
        XCTAssertTrue(result.success)
        XCTAssertEqual(result.output, "unused")
        XCTAssertTrue(result.publicationFence === binding.workspace.publicationFence)
        await router.cancel(requestID: request.requestID)
        XCTAssertFalse(binding.workspace.publicationFence.authorize(grantID: configuration.grantId))
        await consumer.value
        let localRequests = await local.requests
        XCTAssertTrue(localRequests.isEmpty)
    }
    private func request(_ provider: NativeLocalProviderKind, model: String, ticket: String = UUID().uuidString) throws -> NativeRuntimeGenerateRequest {
        try .init(prompt: "Hello", provider: .init(kind: provider, providerId: provider.rawValue, modelId: model, baseUrl: ""), subscriptionConnectionID: ticket)
    }
    func testInvalidSubscriptionBindingsNeverEnterAdapter() async throws {
        for invalidity in ["request", "connection", "revoked", "stale", "local"] {
            let local = RoutingRecorder(), selected = RoutingRecorder()
            var resolutions = 0
            let router = NativeProviderRoutingRuntime(local: local, resolve: { _, _ in resolutions += 1; return selected })
            let pending = try invalidity == "local"
                ? NativeRuntimeGenerateRequest(prompt: "Hello", provider: .developerDefault)
                : request(.codex, model: "model")
            let workspace = try workspace()
            if invalidity == "revoked" { workspace.publicationFence.revoke() }
            let binding = NativeSubscriptionRunBinding(
                requestID: invalidity == "request" ? "other-request" : pending.requestID,
                subscriptionConnectionID: invalidity == "connection" ? "other-connection" : pending.subscriptionConnectionID ?? "connection",
                workspace: workspace, isCurrent: { invalidity != "stale" })
            do {
                for try await _ in router.events(for: pending, toolHandler: nil, subscriptionBinding: binding) {}
                XCTFail("Invalid binding admitted: \(invalidity)")
            } catch {}
            let localRequests = await local.requests, selectedRequests = await selected.requests
            XCTAssertTrue(localRequests.isEmpty); XCTAssertTrue(selectedRequests.isEmpty)
            XCTAssertEqual(resolutions, 0)
            XCTAssertFalse(workspace.publicationFence.authorize(grantID: workspace.configuration.grantId))
        }
    }

    func testBindingIsRecheckedAfterAccountResolution() async throws {
        let local = RoutingRecorder(), selected = RoutingRecorder(), gate = RoutingResolutionGate()
        let current = RoutingCurrentness()
        let router = NativeProviderRoutingRuntime(local: local, resolve: { _, _ in await gate.wait(); return selected })
        let pending = try request(.codex, model: "model"), workspace = try workspace()
        let binding = NativeSubscriptionRunBinding(requestID: pending.requestID,
            subscriptionConnectionID: pending.subscriptionConnectionID!, workspace: workspace,
            isCurrent: { await current.value })
        let stream = router.events(for: pending, toolHandler: nil, subscriptionBinding: binding)
        try await waitForResolution(gate)
        await current.invalidate()
        await gate.release()
        do { for try await _ in stream {}; XCTFail("Stale binding admitted after resolution") } catch {}
        let requests = await selected.requests, cancellations = await selected.cancelledIDs
        XCTAssertTrue(requests.isEmpty); XCTAssertTrue(cancellations.isEmpty)
    }

    func testCancellationRevokesBindingBeforeSuspendedResolutionReturns() async throws {
        let local = RoutingRecorder(), selected = RoutingRecorder(), gate = RoutingResolutionGate()
        let router = NativeProviderRoutingRuntime(local: local, resolve: { _, _ in await gate.wait(); return selected })
        let pending = try request(.codex, model: "model"), workspace = try workspace()
        let binding = NativeSubscriptionRunBinding(requestID: pending.requestID,
            subscriptionConnectionID: pending.subscriptionConnectionID!, workspace: workspace, isCurrent: { true })
        let stream = router.events(for: pending, toolHandler: nil, subscriptionBinding: binding)
        try await waitForResolution(gate)
        await router.cancel(requestID: pending.requestID)
        XCTAssertFalse(workspace.publicationFence.authorize(grantID: workspace.configuration.grantId))
        await gate.release()
        do { for try await _ in stream {}; XCTFail("Cancelled binding admitted") } catch {}
        let requests = await selected.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testLocalWorkspaceOverloadRetainsHandlerCompatibility() async throws {
        let local = RoutingLocalWorkspaceRecorder()
        let router = NativeProviderRoutingRuntime(local: local, resolve: { _, _ in nil })
        let workspace = try workspace()
        let pending = try NativeRuntimeGenerateRequest(prompt: "Read", provider: .developerDefault, workspace: workspace.configuration)
        for try await _ in router.events(for: pending, toolHandler: workspace.handler) {}
        let received = await local.received
        XCTAssertTrue(received)
    }

    func testCancellationRevokesFenceWhileCurrentnessCheckIsSuspended() async throws {
        let local = RoutingRecorder(), selected = RoutingRecorder(), gate = RoutingResolutionGate()
        let router = NativeProviderRoutingRuntime(local: local, resolve: { _, _ in selected })
        let pending = try request(.codex, model: "model"), workspace = try workspace()
        let binding = NativeSubscriptionRunBinding(requestID: pending.requestID,
            subscriptionConnectionID: pending.subscriptionConnectionID!, workspace: workspace,
            isCurrent: { await gate.wait(); return true })
        let stream = router.events(for: pending, toolHandler: nil, subscriptionBinding: binding)
        try await waitForResolution(gate)
        await router.cancel(requestID: pending.requestID)
        XCTAssertFalse(workspace.publicationFence.authorize(grantID: workspace.configuration.grantId))
        await gate.release()
        do { for try await _ in stream {}; XCTFail("Cancelled currentness wait admitted") } catch {}
        let requests = await selected.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testTextOnlyAdapterRejectsExplicitBindingWithoutFallingBackToText() async throws {
        let textOnly = RoutingLocalWorkspaceRecorder()
        let router = NativeProviderRoutingRuntime(local: RoutingRecorder(), resolve: { _, _ in textOnly })
        let pending = try request(.codex, model: "model"), workspace = try workspace()
        let binding = NativeSubscriptionRunBinding(requestID: pending.requestID,
            subscriptionConnectionID: pending.subscriptionConnectionID!, workspace: workspace, isCurrent: { true })
        do {
            for try await _ in router.events(for: pending, toolHandler: nil, subscriptionBinding: binding) {}
            XCTFail("Unsupported adapter accepted workspace binding")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities) }
        let received = await textOnly.received
        XCTAssertFalse(received)
        XCTAssertFalse(workspace.publicationFence.authorize(grantID: workspace.configuration.grantId))
    }

    private func workspace() throws -> NativeWorkspaceRunBinding {
        try .init(configuration: NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"], projectName: "workspace")) { _, _ in
            .init(success: true, output: "unused")
        }
    }
    private func waitForResolution(_ gate: RoutingResolutionGate) async throws {
        for _ in 0..<1000 {
            if await gate.entered { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("Resolver did not suspend")
    }
    private func waitForStart(_ recorder: RoutingRecorder) async throws {
        for _ in 0..<1000 {
            if await !recorder.requests.isEmpty { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("Provider did not start")
    }
}

private actor RoutingCurrentness {
    private(set) var value = true
    func invalidate() { value = false }
}

private actor RoutingLocalWorkspaceRecorder: NativeChatRuntime {
    private(set) var received = false
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
    }
    nonisolated func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.record(request.workspace != nil && toolHandler != nil); continuation.finish() }
        }
    }
    private func record(_ value: Bool) { received = value }
    func cancel(requestID: String) async {}
}

private actor RoutingRecorder: NativeChatRuntime {
    private(set) var requests: [NativeRuntimeGenerateRequest] = []
    private(set) var subscriptionBindings: [NativeSubscriptionRunBinding] = []
    private(set) var cancelledIDs: [String] = []
    private var continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        events(for: request, toolHandler: nil, subscriptionBinding: nil)
    }

    nonisolated func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?, subscriptionBinding: NativeSubscriptionRunBinding?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.started(request, subscriptionBinding: subscriptionBinding, continuation: continuation) }
        }
    }
    private func started(_ request: NativeRuntimeGenerateRequest, subscriptionBinding: NativeSubscriptionRunBinding?, continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        requests.append(request); self.continuation = continuation; continuation.yield(.accepted)
        if let subscriptionBinding { subscriptionBindings.append(subscriptionBinding) }
    }
    func cancel(requestID: String) async {
        cancelledIDs.append(requestID); continuation?.finish(throwing: NativeRuntimeError.cancelled); continuation = nil
    }
}

private actor RoutingResolutionGate {
    private(set) var entered = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async {
        entered = true
        await withCheckedContinuation { waiter = $0 }
    }
    func release() { waiter?.resume(); waiter = nil }
}
