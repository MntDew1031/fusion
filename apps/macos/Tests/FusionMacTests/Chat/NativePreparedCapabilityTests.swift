import XCTest
@testable import FusionMac

@MainActor final class NativePreparedCapabilityTests: XCTestCase {
    func testProtocolDefaultDoesNotAdvertisePreparedRuns() throws {
        let runtime = DefaultPreparedCapabilityRuntime()

        XCTAssertFalse(runtime.supportsPreparedRuns(for: try request(.ollama)))
        XCTAssertFalse(runtime.supportsPreparedRuns(for: try request(.codex)))
    }

    func testSupervisorAdvertisesOnlyLocalProviderKinds() throws {
        let supervisor = NativeRuntimeProcessSupervisor(locator: StaticNativeRuntimeExecutableLocator(
            location: .init(executableURL: URL(fileURLWithPath: "/unused"))))

        for kind in NativeLocalProviderKind.localCases {
            XCTAssertTrue(supervisor.supportsPreparedRuns(for: try request(kind)), "Expected support for \(kind)")
        }
        for kind in [NativeLocalProviderKind.codex, .claude] {
            XCTAssertFalse(supervisor.supportsPreparedRuns(for: try request(kind)), "Unexpected support for \(kind)")
        }
    }

    func testRouterDelegatesLocalCapabilityWithoutResolvingAccount() throws {
        let supported = FixedPreparedCapabilityRuntime(supported: true)
        let unsupported = FixedPreparedCapabilityRuntime(supported: false)
        let supportedResolver = PreparedCapabilityResolverProbe(runtime: supported)
        let unsupportedResolver = PreparedCapabilityResolverProbe(runtime: supported)
        let supportedRouter = NativeProviderRoutingRuntime(local: supported) { kind, _ in
            supportedResolver.resolve(kind)
        }
        let unsupportedRouter = NativeProviderRoutingRuntime(local: unsupported) { kind, _ in
            unsupportedResolver.resolve(kind)
        }
        let localRequest = try request(.litellm)

        XCTAssertTrue(supportedRouter.supportsPreparedRuns(for: localRequest))
        XCTAssertFalse(unsupportedRouter.supportsPreparedRuns(for: localRequest))
        XCTAssertEqual(supportedResolver.calls, 0)
        XCTAssertEqual(unsupportedResolver.calls, 0)
    }

    func testRouterRejectsSubscriptionsWithoutResolvingAccounts() throws {
        let local = FixedPreparedCapabilityRuntime(supported: true)
        let resolver = PreparedCapabilityResolverProbe(runtime: local)
        let router = NativeProviderRoutingRuntime(local: local) { kind, _ in
            resolver.resolve(kind)
        }

        XCTAssertFalse(router.supportsPreparedRuns(for: try request(.codex)))
        XCTAssertFalse(router.supportsPreparedRuns(for: try request(.claude)))
        XCTAssertEqual(resolver.calls, 0)
    }

    func testRouterAdvertisesConfiguredSubscriptionsWithoutResolvingAccounts() throws {
        let local = FixedPreparedCapabilityRuntime(supported: false)
        let resolver = PreparedCapabilityResolverProbe(runtime: local)
        let router = NativeProviderRoutingRuntime(local: local, preparedSubscriptions: [.codex, .claude]) { kind, _ in
            resolver.resolve(kind)
        }

        XCTAssertTrue(router.supportsPreparedRuns(for: try request(.codex)))
        XCTAssertTrue(router.supportsPreparedRuns(for: try request(.claude)))
        XCTAssertEqual(resolver.calls, 0)
    }

    func testRouterSubscriptionCapabilityUsesExactConfiguredSubset() throws {
        let local = FixedPreparedCapabilityRuntime(supported: false)
        let resolver = PreparedCapabilityResolverProbe(runtime: local)
        let router = NativeProviderRoutingRuntime(local: local, preparedSubscriptions: [.codex]) { kind, _ in
            resolver.resolve(kind)
        }

        XCTAssertTrue(router.supportsPreparedRuns(for: try request(.codex)))
        XCTAssertFalse(router.supportsPreparedRuns(for: try request(.claude)))
        XCTAssertEqual(resolver.calls, 0)
    }

    func testRouterLocalCapabilityStillDelegatesWhenLocalKindIsInConfiguredSet() throws {
        let local = FixedPreparedCapabilityRuntime(supported: false)
        let resolver = PreparedCapabilityResolverProbe(runtime: local)
        let router = NativeProviderRoutingRuntime(local: local, preparedSubscriptions: [.codex, .ollama]) { kind, _ in
            resolver.resolve(kind)
        }

        XCTAssertFalse(router.supportsPreparedRuns(for: try request(.ollama)))
        XCTAssertTrue(router.supportsPreparedRuns(for: try request(.codex)))
        XCTAssertEqual(resolver.calls, 0)
    }

    func testRouterBusyPreparedAdmissionDoesNotDowngradeConfiguredSubscriptionCapability() async throws {
        let local = FixedPreparedCapabilityRuntime(supported: false)
        let resolver = PreparedCapabilityResolverProbe(runtime: local)
        let router = NativeProviderRoutingRuntime(local: local, preparedSubscriptions: [.codex]) { kind, _ in
            resolver.resolve(kind)
        }
        let request = try request(.codex)
        let first = try router.prepareRun(for: request, toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        XCTAssertThrowsError(try router.prepareRun(for: request, toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)) {
            XCTAssertEqual($0 as? NativeRuntimeError, .busy)
        }
        XCTAssertTrue(router.supportsPreparedRuns(for: request))
        XCTAssertEqual(resolver.calls, 0)
        first.requestCancellation()
        let state = await first.cleanup(.cancel)
        XCTAssertEqual(state, .settled)
        XCTAssertTrue(first.acknowledgeCleanup())
    }

    func testSupervisorBusyAdmissionDoesNotDowngradeCapability() async throws {
        let supervisor = NativeRuntimeProcessSupervisor(locator: StaticNativeRuntimeExecutableLocator(
            location: .init(executableURL: URL(fileURLWithPath: "/unused"))))
        let originalRequest = try request(.ollama)
        let prepared = try supervisor.prepareRun(for: originalRequest, toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)

        XCTAssertThrowsError(try supervisor.prepareRun(for: originalRequest, toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .busy)
        }
        XCTAssertTrue(supervisor.supportsPreparedRuns(for: originalRequest))

        prepared.requestCancellation()
        let cleanup = try await waitForSettledCleanup(prepared)
        XCTAssertEqual(cleanup, .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    func testRouterBusyAdmissionDoesNotDowngradeCapability() async throws {
        let local = FixedPreparedCapabilityRuntime(supported: true)
        let resolver = PreparedCapabilityResolverProbe(runtime: local)
        let router = NativeProviderRoutingRuntime(local: local) { kind, _ in
            resolver.resolve(kind)
        }
        let originalRequest = try request(.ollama)
        let prepared = try router.prepareRun(for: originalRequest, toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)

        XCTAssertThrowsError(try router.prepareRun(for: try request(.ollama), toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .busy)
        }
        XCTAssertTrue(router.supportsPreparedRuns(for: originalRequest))
        XCTAssertEqual(resolver.calls, 0)

        prepared.requestCancellation()
        let cleanup = await prepared.cleanup(.cancel)
        XCTAssertEqual(cleanup, .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    func testLegacyPreparedCleanupReportsPendingWithoutJoiningCancellation() async throws {
        let gate = LegacyPreparedCleanupGate()
        let runtime = HeldLegacyPreparedCleanupRuntime(gate: gate)
        let policy = try NativeRuntimeContextPolicy(resolution: NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 32_768, provenance: .fallback), purpose: .conversation
        ))
        let request = try NativeRuntimeGenerateRequest(
            requestID: "legacy-cleanup-observer",
            prompt: "hello",
            provider: .developerDefault,
            maximumOutputTokens: policy.outputReserveTokens,
            contextPolicy: policy
        )
        let prepared = try runtime.prepareRun(
            for: request,
            toolHandler: nil,
            subscriptionBinding: nil,
            workspaceBinding: nil
        )
        let probe = LegacyPreparedCleanupProbe()
        let observation = Task {
            let state = await prepared.cleanup(.cancel)
            await probe.record(state)
            return state
        }

        await gate.waitUntilEntered()
        try await Task.sleep(for: .milliseconds(30))
        let stateWhileHeld = await probe.value
        XCTAssertEqual(stateWhileHeld, .pending, "Cleanup observation joined the retained cancellation")

        await gate.release()
        let initialObservation = await observation.value
        XCTAssertEqual(initialObservation, .pending)
        let settled = try await waitForSettledCleanup(prepared)
        XCTAssertEqual(settled, .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    private func waitForSettledCleanup(
        _ prepared: NativePreparedRuntimeRun
    ) async throws -> NativeRuntimeCleanupState {
        for _ in 0..<1_000 {
            let state = await prepared.cleanup(.cancel)
            if state != .pending { return state }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("Prepared cleanup remained pending")
        return .pending
    }

    private func request(_ kind: NativeLocalProviderKind) throws -> NativeRuntimeGenerateRequest {
        let provider = NativeLocalModelProvider(
            kind: kind,
            providerId: kind.rawValue,
            modelId: "fixture-model",
            baseUrl: kind.isSubscription ? "" : kind.publicAPIEndpoint ?? "http://127.0.0.1:11434"
        )
        return try NativeRuntimeGenerateRequest(
            prompt: "hello",
            provider: provider,
            apiKey: kind == .anthropic ? "synthetic-prepared-run-key" : nil,
            subscriptionConnectionID: kind.isSubscription ? UUID().uuidString.lowercased() : nil
        )
    }
}

private struct DefaultPreparedCapabilityRuntime: NativeChatRuntime {
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func cancel(requestID: String) async {}
}

private struct FixedPreparedCapabilityRuntime: NativeChatRuntime {
    let supported: Bool

    func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool {
        supported
    }

    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func cancel(requestID: String) async {}
}

private actor HeldLegacyPreparedCleanupRuntime: LegacyPreparedTestRuntime {
    private let gate: LegacyPreparedCleanupGate

    init(gate: LegacyPreparedCleanupGate) { self.gate = gate }

    nonisolated func events(
        for request: NativeRuntimeGenerateRequest
    ) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { _ in }
    }

    func cancel(requestID: String) async { await gate.enter() }
}

private actor LegacyPreparedCleanupGate {
    private var entered = false
    private var released = false
    private var entryWaiters = [CheckedContinuation<Void, Never>]()
    private var releaseWaiters = [CheckedContinuation<Void, Never>]()

    func enter() async {
        entered = true
        let waiting = entryWaiters
        entryWaiters.removeAll()
        waiting.forEach { $0.resume() }
        if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
    }

    func waitUntilEntered() async {
        if !entered { await withCheckedContinuation { entryWaiters.append($0) } }
    }

    func release() {
        released = true
        let waiting = releaseWaiters
        releaseWaiters.removeAll()
        waiting.forEach { $0.resume() }
    }
}

private actor LegacyPreparedCleanupProbe {
    private(set) var value: NativeRuntimeCleanupState?
    func record(_ state: NativeRuntimeCleanupState) { value = state }
}

@MainActor private final class PreparedCapabilityResolverProbe {
    private(set) var calls = 0
    private let runtime: any NativeChatRuntime

    init(runtime: any NativeChatRuntime) {
        self.runtime = runtime
    }

    func resolve(_ kind: NativeLocalProviderKind) -> (any NativeChatRuntime)? {
        calls += 1
        return runtime
    }
}
