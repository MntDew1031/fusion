import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexAccountWorkspaceLeaseTests: XCTestCase {
    @MainActor func test75FStoreQueuesSecondGrantedTurnUntilOriginalSettlement() async throws {
        try await checkStoreQueue(cancelQueued: false)
    }

    @MainActor func test75FCancellingQueuedGrantDoesNotCancelRunningGrant() async throws {
        try await checkStoreQueue(cancelQueued: true)
    }

    @MainActor func test75FEqualRequestLabelsKeepSeparateQueuedOwners() async throws {
        try await checkStoreQueue(cancelQueued: false, sameRequestID: true)
    }

    @MainActor private func checkStoreQueue(cancelQueued: Bool, sameRequestID: Bool = false) async throws {
        let held = Gate(), started = DrainCounter()
        let transports = (0..<4).map { _ in AccountTransport() }
        for transport in transports {
            await transport.setResponse(Data(#"{"account":{"type":"chatgpt","planType":"plus"}}"#.utf8))
            await transport.setCatalogPages(Array(repeating:
                Data(#"{"data":[{"id":"selected","model":"selected","displayName":"Selected"}]}"#.utf8), count: 8), gates: [])
        }
        let pool = Pool(transports)
        let account = NativeCodexAccountClient(launch: launch(), transportFactory: { pool.take() },
            workspaceFactory: { received, accepted, _ in
                let child = WorkspaceChild(preserveOnFinish: true, fence: received.workspace.publicationFence)
                return .init(child: child, run: { _, _, _, _, _ in
                    await started.increment(); try accepted(); await held.wait(); return received.requestID
                })
            })
        let store = NativeCodexSubscriptionStore(factory: { account }, openBrowser: { _ in false })
        store.reconnectSavedAccount()
        for _ in 0..<600 {
            if store.isConnected && store.hasLoadedModels && !store.loadingModels { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(store.isConnected)
        let connection = try XCTUnwrap(store.chatAdmissionID)
        let runtime = try XCTUnwrap(store.makeChatRuntime() as? NativeCodexChatRuntime)
        func prepare(_ id: String) throws -> NativePreparedRuntimeRun {
            let request = try NativeRuntimeGenerateRequest(requestID: id, prompt: "fixture",
                provider: .init(kind: .codex, providerId: "codex", modelId: "selected", baseUrl: ""),
                timeout: .seconds(10), subscriptionConnectionID: connection)
            let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
            let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
                .init(success: true, output: id)
            }
            let binding = NativeSubscriptionRunBinding(requestID: id, subscriptionConnectionID: connection,
                workspace: workspace, isCurrent: { true })
            return try runtime.prepareRun(for: request, toolHandler: nil, subscriptionBinding: binding, workspaceBinding: nil)
        }
        let a = try prepare("A")
        let consumerA = Task { () -> [NativeRuntimeEvent] in
            var events = [NativeRuntimeEvent](); do { for try await event in a.events() { events.append(event) } } catch {}
            return events
        }
        await held.entered()
        var b: NativePreparedRuntimeRun?
        do { b = try prepare(sameRequestID ? "A" : "B") }
        catch { XCTFail("Second chat must enter a visible queue instead of failing busy: \(error)") }
        let consumerB = Task { () -> [NativeRuntimeEvent] in
            guard let b else { return [] }; var events = [NativeRuntimeEvent]()
            do { for try await event in b.events() { events.append(event) } } catch {}
            return events
        }
        try await Task.sleep(for: .milliseconds(50))
        let before = await started.count; XCTAssertEqual(before, 1)
        if cancelQueued { b?.requestCancellation() }
        await held.release()
        let firstEvents = await consumerA.value, secondEvents = await consumerB.value
        let finalStarted = await started.count; XCTAssertEqual(finalStarted, cancelQueued ? 1 : 2)
        XCTAssertTrue(firstEvents.contains { if case .completed = $0 { return true }; return false })
        XCTAssertEqual(secondEvents.contains { if case .completed = $0 { return true }; return false }, !cancelQueued)
        a.requestCancellation(); b?.requestCancellation()
        await store.disconnect()
    }

    /// 75F baseline constraint: the exact account lease remains exclusive;
    /// the product queues above this boundary instead of widening state ownership.
    func test75FAccountExclusivityRequiresPredispatchQueue() async throws {
        let a = try binding(), b = try binding(), held = Gate()
        let first = AccountTransport(), pool = Pool([first])
        let owner = NativeCodexAccountClient(launch: launch(), transportFactory: { pool.take() },
            workspaceFactory: { received, accepted, _ in
                let child = WorkspaceChild(preserveOnFinish: true, fence: received.workspace.publicationFence)
                return .init(child: child, run: { _, _, _, _, _ in
                    try accepted(); await held.wait(); return received.requestID
                })
            })
        try await owner.prepare()
        let admissionA = NativeCodexPreparedNativeAdmission(), admissionB = NativeCodexPreparedNativeAdmission()
        let runA = try await owner.preparedWorkspaceEvents(model: "selected", transcript: "A", binding: a,
            timeout: .seconds(10), admission: admissionA)
        await held.entered()
        var second: NativeCodexPreparedAccountRun?
        do {
            second = try await owner.preparedWorkspaceEvents(model: "selected", transcript: "B", binding: b,
                timeout: .seconds(10), admission: admissionB)
            XCTFail("The account lease must remain exclusive below the queue")
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .busy)
        }
        XCTAssertTrue(b.workspace.publicationFence.authorize(grantID: b.workspace.configuration.grantId))
        admissionA.cancel()
        await held.release()
        _ = await runA.waitForSettlement()
        if let second { admissionB.cancel(); _ = await second.waitForSettlement() }
        let stopped = await owner.disconnect(); XCTAssertTrue(stopped)
    }

    func testHandoffRetainsExactLaunchAndLockAndUsesFreshAccountTransport() async throws {
        let first = AccountTransport(), second = AccountTransport()
        let pool = Pool([first, second]), original = launch()
        let owner = NativeCodexAccountClient(launch: original, transportFactory: { pool.take() })
        let stream = await owner.events()
        let observer = Task { var result = [NativeCodexAccountEvent](); for await event in stream { result.append(event) }; return result }
        try await owner.prepare()
        let lease = try await owner.acquireWorkspaceLease()
        let firstDrains = await first.drains; XCTAssertEqual(firstDrains, 1)
        XCTAssertEqual(pool.count, 1)
        let child = WorkspaceChild()
        let result = try await lease.run(child: child) { received in
            XCTAssertTrue(received.lease === original.lease)
            XCTAssertEqual(received.arguments, original.arguments)
            XCTAssertEqual(received.directory, original.directory)
            XCTAssertEqual(received.environment, original.environment)
            XCTAssertEqual(pool.count, 1, "Replacement account cannot start while workspace owns state")
            return "workspace result"
        }
        XCTAssertEqual(result, "workspace result"); XCTAssertEqual(pool.count, 2)
        let resumedLaunch = await second.receivedLaunch
        XCTAssertTrue(resumedLaunch?.lease === original.lease)
        XCTAssertTrue(child.revoked)
        let childDrains = await child.drains; XCTAssertEqual(childDrains, 1)
        do { try await lease.release(); XCTFail("Reservation replay admitted") } catch {}
        let stopped = await owner.disconnect(); XCTAssertTrue(stopped)
        let events = await observer.value; XCTAssertEqual(events, [])
    }

    func testStableListenerRejectsRetiredTransportEventsAndReportsUnexpectedEOF() async throws {
        let first = AccountTransport(finishOnDrain: false), second = AccountTransport()
        let pool = Pool([first, second]), owner = NativeCodexAccountClient(launch: launch(), transportFactory: { pool.take() })
        let stream = await owner.events()
        let observer = Task { var result = [NativeCodexAccountEvent](); for await event in stream { result.append(event) }; return result }
        try await owner.prepare()
        let lease = try await owner.acquireWorkspaceLease()
        try await lease.release()
        let stale = NativeCodexAccountEvent.loginCompleted(id: UUID().uuidString, success: false)
        await first.emit(stale); await first.end()
        await second.emit(.accountChanged); await second.end()
        let events = await observer.value
        XCTAssertEqual(events, [.accountChanged])
        do { _ = try await owner.acquireWorkspaceLease(); XCTFail("EOF owner remained usable") } catch {}
        let stopped = await owner.disconnect(); XCTAssertTrue(stopped)
    }

    func testDisconnectDuringInitialPreparationWaitsAndNeverAdmitsWorkspace() async throws {
        let gate = Gate(), first = AccountTransport(prepareGate: nil)
        await first.setPrepareGate(gate)
        let pool = Pool([first]), owner = NativeCodexAccountClient(launch: launch(), transportFactory: { pool.take() })
        let preparing = Task { try await owner.prepare() }
        await gate.entered()
        let stopped = Task { await owner.disconnect() }
        await waitForDisconnect(owner)
        await gate.release()
        do { try await preparing.value; XCTFail("Preparation survived disconnect") } catch {}
        let drained = await stopped.value; XCTAssertTrue(drained); XCTAssertEqual(pool.count, 1)
    }

    func testDisconnectDuringRetirementRevokesLeaseAndWaitsForSameDrain() async throws {
        let gate = Gate(), first = AccountTransport(drainGate: nil)
        await first.setDrainGate(gate)
        let pool = Pool([first]), owner = NativeCodexAccountClient(launch: launch(), transportFactory: { pool.take() })
        try await owner.prepare()
        let acquiring = Task { try await owner.acquireWorkspaceLease() }
        await gate.entered()
        let stopping = Task { await owner.disconnect() }
        await waitForDisconnect(owner)
        await gate.release()
        do { _ = try await acquiring.value; XCTFail("Lease issued after disconnect") } catch {}
        let stopped = await stopping.value; XCTAssertTrue(stopped)
        let count = await first.drains; XCTAssertEqual(count, 1); XCTAssertEqual(pool.count, 1)
    }

    func testDisconnectRevokesUnconsumedLease() async throws {
        let first = AccountTransport(), pool = Pool([first])
        let owner = NativeCodexAccountClient(launch: launch(), transportFactory: { pool.take() })
        try await owner.prepare(); let lease = try await owner.acquireWorkspaceLease()
        let stopped = await owner.disconnect(); XCTAssertTrue(stopped)
        do { _ = try await lease.run(child: WorkspaceChild()) { _ in XCTFail("Revoked operation invoked"); return 1 }; XCTFail() } catch {}
        do { try await lease.release(); XCTFail() } catch {}
        XCTAssertEqual(pool.count, 1)
    }

    func testPreCancelledRunConveysNoLaunchAndConsumesReservation() async throws {
        let first = AccountTransport(), pool = Pool([first]), child = WorkspaceChild(), gate = Gate()
        let owner = NativeCodexAccountClient(launch: launch(), transportFactory: { pool.take() })
        try await owner.prepare(); let lease = try await owner.acquireWorkspaceLease()
        let running = Task {
            await gate.wait()
            return try await lease.run(child: child) { _ in XCTFail("Cancelled attempt received launch"); return 1 }
        }
        await gate.entered(); running.cancel(); await gate.release()
        do { _ = try await running.value; XCTFail() } catch {}
        do { try await lease.release(); XCTFail("Cancelled reservation replay admitted") } catch {}
        XCTAssertFalse(child.revoked, "Rejected child remains owned by its caller")
        let stopped = await owner.disconnect(); XCTAssertTrue(stopped); XCTAssertEqual(pool.count, 1)
    }

    func testDisconnectDuringWorkspaceDrainsExactChildAndPreventsResume() async throws {
        let first = AccountTransport(), pool = Pool([first])
        let owner = NativeCodexAccountClient(launch: launch(), transportFactory: { pool.take() })
        try await owner.prepare(); let lease = try await owner.acquireWorkspaceLease()
        let operationGate = Gate(), drainGate = Gate(), child = WorkspaceChild(drainGate: drainGate)
        let running = Task { try await lease.run(child: child) { _ in await operationGate.wait(); return 7 } }
        await operationGate.entered()
        let stopping = Task { await owner.disconnect() }
        await drainGate.entered()
        XCTAssertTrue(child.revoked); XCTAssertEqual(pool.count, 1)
        await operationGate.release(); await drainGate.release()
        let stopped = await stopping.value; XCTAssertTrue(stopped)
        do { _ = try await running.value; XCTFail("Disconnected operation published") } catch {}
        let count = await child.drains; XCTAssertEqual(count, 1); XCTAssertEqual(pool.count, 1)
    }

    func testDisconnectDuringResumePreparationDrainsNewTransportAndPreventsReadmission() async throws {
        let gate = Gate(), first = AccountTransport(), second = AccountTransport(prepareGate: gate)
        let pool = Pool([first, second]), owner = NativeCodexAccountClient(launch: launch(), transportFactory: { pool.take() })
        try await owner.prepare(); let lease = try await owner.acquireWorkspaceLease()
        let resuming = Task { try await lease.release() }
        await gate.entered()
        let stopping = Task { await owner.disconnect() }
        await waitForDisconnect(owner)
        await gate.release()
        do { try await resuming.value; XCTFail("Resume survived disconnect") } catch {}
        let stopped = await stopping.value; XCTAssertTrue(stopped)
        await assertNoWorkspace(owner)
        let count = await second.drains; XCTAssertEqual(count, 1)
    }

    func testCallerCancellationDuringWorkspaceResumeFinishesStableEventsAndDrainsReplacement() async throws {
        let gate = Gate(), first = AccountTransport(), second = AccountTransport(prepareGate: gate)
        let pool = Pool([first, second]), owner = NativeCodexAccountClient(launch: launch(), transportFactory: { pool.take() })
        let stream = await owner.events()
        let observer = Task { var events = [NativeCodexAccountEvent](); for await event in stream { events.append(event) }; return events }
        try await owner.prepare(); let lease = try await owner.acquireWorkspaceLease()
        let running = Task { try await lease.run(child: WorkspaceChild()) { _ in 7 } }
        await gate.entered()
        // The operation's cancellation handler has already ended. Cancellation
        // now belongs to account restart and must still end the stable stream.
        running.cancel(); await gate.release()
        do { _ = try await running.value; XCTFail("Cancelled restart published workspace result") } catch {}
        let events = await observer.value; XCTAssertEqual(events, [])
        await assertNoWorkspace(owner)
        let drains = await second.drains; XCTAssertEqual(drains, 1)
        let stopped = await owner.disconnect(); XCTAssertTrue(stopped)
    }

    func testIncompleteAccountCleanupRetainsSlotAndForbidsReplacement() async throws {
        let first = AccountTransport(stopped: false), pool = Pool([first])
        let owner = NativeCodexAccountClient(launch: launch(), transportFactory: { pool.take() })
        try await owner.prepare()
        do { _ = try await owner.acquireWorkspaceLease(); XCTFail("Undrained account handed off") } catch {}
        let incomplete = await owner.cleanupIncomplete; XCTAssertTrue(incomplete)
        let stopped = await owner.disconnect(); XCTAssertFalse(stopped)
        do { try await owner.prepare(); XCTFail() } catch {}
        XCTAssertEqual(pool.count, 1)
    }

    func testIncompleteWorkspaceCleanupRetainsChildAndForbidsResume() async throws {
        let first = AccountTransport(), pool = Pool([first]), child = WorkspaceChild(stopped: false)
        let owner = NativeCodexAccountClient(launch: launch(), transportFactory: { pool.take() })
        try await owner.prepare(); let lease = try await owner.acquireWorkspaceLease()
        do { _ = try await lease.run(child: child) { _ in 7 }; XCTFail("Undrained workspace published") } catch {}
        let incomplete = await owner.cleanupIncomplete; XCTAssertTrue(incomplete)
        let stopped = await owner.disconnect(); XCTAssertFalse(stopped)
        XCTAssertEqual(pool.count, 1)
    }

    func testActiveAccountRequestAndTextPreventRetirement() async throws {
        let first = AccountTransport(), pool = Pool([first]), gate = Gate()
        await first.setRequestGate(gate)
        let owner = NativeCodexAccountClient(launch: launch(), transportFactory: { pool.take() })
        try await owner.prepare()
        let read = Task { try await owner.readAccount() }
        await gate.entered(); await assertNoWorkspace(owner); await gate.release()
        _ = try await read.value
        let text = try await owner.textEvents(model: "synthetic", transcript: "synthetic", timeout: .seconds(1))
        let observer = Task { for try await _ in text {} }
        await assertNoWorkspace(owner)
        let stopped = await owner.disconnect(); XCTAssertTrue(stopped)
        _ = try? await observer.value
    }

    func testWorkspaceReadStreamForwardsExactBindingAndCompletesOnlyAfterGracefulDrainAndResume() async throws {
        let original = launch(), binding = try binding(), gate = Gate()
        let child = WorkspaceChild(drainGate: gate, preserveOnFinish: true, fence: binding.workspace.publicationFence)
        let first = AccountTransport(), second = AccountTransport(), pool = Pool([first, second])
        let owner = NativeCodexAccountClient(launch: original, transportFactory: { pool.take() }, workspaceFactory: { received, accepted, delta in
            XCTAssertEqual(received.requestID, binding.requestID)
            XCTAssertEqual(received.subscriptionConnectionID, binding.subscriptionConnectionID)
            XCTAssertEqual(received.workspace.configuration, binding.workspace.configuration)
            XCTAssertTrue(received.workspace.publicationFence === binding.workspace.publicationFence)
            return .init(child: child, run: { launch, model, _, prompt, timeout in
                XCTAssertTrue(launch.lease === original.lease)
                XCTAssertEqual(model, "selected-model"); XCTAssertEqual(prompt, "exact transcript"); XCTAssertEqual(timeout, .seconds(19))
                let current = await received.isCurrent(); XCTAssertTrue(current)
                try accepted(); try delta("response")
                return "response"
            })
        })
        try await owner.prepare()
        let events = try await owner.workspaceReadEvents(model: "selected-model", transcript: "exact transcript", binding: binding, timeout: .seconds(19))
        var iterator = events.makeAsyncIterator()
        let accepted = try await iterator.next(), delta = try await iterator.next()
        XCTAssertEqual(accepted, .accepted); XCTAssertEqual(delta, .delta("response"))
        await gate.entered(); XCTAssertEqual(pool.count, 1)
        XCTAssertTrue(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
        await gate.release()
        let completed = try await iterator.next(); XCTAssertEqual(completed, .completed("response")); XCTAssertEqual(pool.count, 2)
        let end = try await iterator.next(); XCTAssertNil(end)
        XCTAssertFalse(child.revoked)
        let stopped = await owner.disconnect(); XCTAssertTrue(stopped)
    }

    func testWorkspaceConsumerCancellationRevokesFenceAndWaitsOwnedOperation() async throws {
        let binding = try binding(), operationGate = Gate(), child = WorkspaceChild(preserveOnFinish: true)
        let first = AccountTransport(), pool = Pool([first])
        let owner = NativeCodexAccountClient(launch: launch(), transportFactory: { pool.take() }, workspaceFactory: { received, accepted, _ in
            child.setFence(received.workspace.publicationFence)
            return .init(child: child, run: { _, _, _, _, _ in try accepted(); await operationGate.wait(); return "late" })
        })
        try await owner.prepare()
        let events = try await owner.workspaceReadEvents(model: "selected", transcript: "synthetic", binding: binding, timeout: .seconds(10))
        let consumer = Task { for try await event in events { if case .completed = event { XCTFail("Cancelled completion") } } }
        await operationGate.entered(); consumer.cancel()
        for _ in 0..<1000 { if child.revoked { break }; await Task.yield() }
        XCTAssertTrue(child.revoked); XCTAssertFalse(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
        await waitForDisconnect(owner)
        XCTAssertEqual(pool.count, 1)
        await operationGate.release(); _ = try? await consumer.value
        let stopped = await owner.disconnect(); XCTAssertTrue(stopped)
    }

    func testWorkspaceOutputBackpressureFailsWithoutCompletionAndAccountRecovers() async throws {
        let child = WorkspaceChild(), first = AccountTransport(), second = AccountTransport(), pool = Pool([first, second]), produced = Gate()
        let owner = NativeCodexAccountClient(launch: launch(), transportFactory: { pool.take() }, workspaceFactory: { _, accepted, delta in
            .init(child: child, run: { _, _, _, _, _ in
                do { try accepted(); for _ in 0..<4096 { try delta("x") }; XCTFail("Overflow was accepted"); return "bad" }
                catch { await produced.release(); throw error }
            })
        })
        try await owner.prepare()
        let events = try await owner.workspaceReadEvents(model: "selected", transcript: "synthetic", binding: try binding(), timeout: .seconds(10))
        await produced.wait()
        do { for try await event in events { if case .completed = event { XCTFail("Overflow completed") } }; XCTFail("Overflow not reported") }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .outputLimit) }
        XCTAssertTrue(child.revoked); XCTAssertEqual(pool.count, 2)
        let account = try await owner.readAccount(); XCTAssertNil(account)
        let stopped = await owner.disconnect(); XCTAssertTrue(stopped)
    }

    func testWorkspaceConstructionFailureReturnsReservationAndProtocolDefaultIsDisabled() async throws {
        let first = AccountTransport(), second = AccountTransport(), pool = Pool([first, second])
        let owner = NativeCodexAccountClient(launch: launch(), transportFactory: { pool.take() }, workspaceFactory: { _, _, _ in throw NativeCodexTransportError.invalidRequest })
        let binding = try binding(), unsupported: any NativeCodexAccountConnecting = FakeAccountClient()
        XCTAssertFalse(unsupported.supportsWorkspaceReads)
        do { _ = try await unsupported.workspaceReadEvents(model: "selected", transcript: "synthetic", binding: binding, timeout: .seconds(10)); XCTFail() }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .capabilityNotAdmitted) }
        try await owner.prepare()
        do { _ = try await owner.workspaceReadEvents(model: "selected", transcript: "synthetic", binding: binding, timeout: .seconds(10)); XCTFail() }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .invalidRequest) }
        XCTAssertEqual(pool.count, 2)
        let account = try await owner.readAccount(); XCTAssertNil(account)
        let stopped = await owner.disconnect(); XCTAssertTrue(stopped)
    }

    func testLateCancellationOfReturnedLeaseCannotDisconnectNewReservation() async throws {
        let first = AccountTransport(), second = AccountTransport(), pool = Pool([first, second])
        let owner = NativeCodexAccountClient(launch: launch(), transportFactory: { pool.take() })
        try await owner.prepare(); let firstLease = try await owner.acquireWorkspaceLease(); try await firstLease.release()
        let next = try await owner.acquireWorkspaceLease()
        await firstLease.cancel()
        let closed = await owner.isDisconnected; XCTAssertFalse(closed)
        await next.cancel()
        let stopped = await owner.disconnect(); XCTAssertTrue(stopped)
    }

    private func binding() throws -> NativeSubscriptionRunBinding {
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"], projectName: "synthetic")
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in .init(success: true, output: "synthetic") }
        return .init(requestID: UUID().uuidString.lowercased(), subscriptionConnectionID: UUID().uuidString.lowercased(), workspace: workspace,
            isCurrent: { workspace.publicationFence.authorize(grantID: configuration.grantId) })
    }

    func testEarlyLoginCompletionDoesNotLeaveAccountPermanentlyBusy() async throws {
        let first = AccountTransport(), second = AccountTransport(), pool = Pool([first, second])
        let owner = NativeCodexAccountClient(launch: launch(), transportFactory: { pool.take() })
        let gate = Gate(), loginID = UUID().uuidString
        await first.setRequestGate(gate)
        await first.setResponse(Data("{\"type\":\"chatgpt\",\"loginId\":\"\(loginID)\",\"authUrl\":\"https://auth.openai.com/authorize\"}".utf8))
        let stream = await owner.events()
        var iterator = stream.makeAsyncIterator()
        try await owner.prepare()
        let loggingIn = Task { try await owner.login() }
        await gate.entered()
        await first.emit(.loginCompleted(id: loginID, success: true))
        let event = await iterator.next(); XCTAssertEqual(event, .loginCompleted(id: loginID, success: true))
        await gate.release(); _ = try await loggingIn.value
        let lease = try await owner.acquireWorkspaceLease()
        try await lease.release()
        let stopped = await owner.disconnect(); XCTAssertTrue(stopped)
    }

    func testCompletedFalseAccountDrainCanRetryAndConcurrentRetryWaitersJoin() async throws {
        let first = AccountTransport(stopped: false), pool = Pool([first])
        let owner = NativeCodexAccountClient(launch: launch(), transportFactory: { pool.take() })
        try await owner.prepare()
        do { _ = try await owner.acquireWorkspaceLease(); XCTFail() } catch {}
        let gate = Gate(); await first.setDrainGate(gate); await first.setStopped(true)
        let retry = Task { await owner.disconnect() }; await gate.entered()
        let other = Task { await owner.disconnect() }
        await gate.release()
        let results = await (retry.value, other.value); XCTAssertTrue(results.0 && results.1)
        let count = await first.drains; XCTAssertEqual(count, 2)
        let incomplete = await owner.cleanupIncomplete; XCTAssertFalse(incomplete)
        XCTAssertEqual(pool.count, 1)
    }

    func testCompletedFalseWorkspaceDrainCanRetryAndRetainsExactLock() async throws {
        let path = "/private/tmp/fusion-account-lock-" + UUID().uuidString
        let descriptor = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0); XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let first = AccountTransport(), pool = Pool([first]), child = WorkspaceChild(stopped: false)
        let original = NativeCodexAccountLaunch(arguments: [], directory: URL(fileURLWithPath: "/private/tmp"),
            environment: [:], lease: NativeCodexStateLease(descriptor))
        let owner = NativeCodexAccountClient(launch: original, transportFactory: { pool.take() })
        try await owner.prepare(); let lease = try await owner.acquireWorkspaceLease()
        do { _ = try await lease.run(child: child) { _ in 7 }; XCTFail() } catch {}
        let competing = Darwin.open(path, O_RDWR | O_CLOEXEC); defer { Darwin.close(competing) }
        XCTAssertEqual(flock(competing, LOCK_EX | LOCK_NB), -1)
        XCTAssertEqual(errno, EWOULDBLOCK)
        let gate = Gate(); child.setStopped(true); child.setGate(gate)
        let retry = Task { await owner.disconnect() }; await gate.entered()
        let other = Task { await owner.disconnect() }
        await gate.release()
        let results = await (retry.value, other.value); XCTAssertTrue(results.0 && results.1)
        let count = await child.drains; XCTAssertEqual(count, 2)
        let incomplete = await owner.cleanupIncomplete; XCTAssertFalse(incomplete)
        XCTAssertEqual(pool.count, 1)
    }

    func testCatalogPagesRetainOneAccountReservationAndOneTimeoutBudget() async throws {
        let gate = Gate(), transport = AccountTransport()
        await transport.setCatalogPages([
            Data(#"{"data":[{"id":"a","model":"a","displayName":"A"}],"nextCursor":"page2"}"#.utf8),
            Data(#"{"data":[{"id":"b","model":"b","displayName":"B"}]}"#.utf8)
        ], gates: [nil, gate])
        let owner = NativeCodexAccountClient(launch: launch(), transportFactory: { transport })
        try await owner.prepare()
        let catalog = Task { try await owner.models() }
        await gate.entered()
        do { _ = try await owner.readAccount(); XCTFail("Account request must not interleave paginated discovery") }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .busy) }
        await assertNoWorkspace(owner)
        let timeouts = await transport.catalogTimeouts
        XCTAssertEqual(timeouts.count, 2)
        XCTAssertLessThanOrEqual(timeouts[0], .seconds(10))
        XCTAssertLessThan(timeouts[1], timeouts[0])
        await gate.release()
        let models = try await catalog.value
        XCTAssertEqual(models.map(\.id), ["a", "b"])
        let cursors = await transport.catalogCursors; XCTAssertEqual(cursors, [nil, "page2"])
        let stopped = await owner.disconnect(); XCTAssertTrue(stopped)
    }

    func testCancelledAccountCatalogCannotDispatchItsNextPage() async throws {
        let gate = Gate(), transport = AccountTransport()
        await transport.setCatalogPages([
            Data(#"{"data":[{"id":"a","model":"a","displayName":"A"}],"nextCursor":"page2"}"#.utf8),
            Data(#"{"data":[]}"#.utf8)
        ], gates: [gate, nil])
        let owner = NativeCodexAccountClient(launch: launch(), transportFactory: { transport })
        try await owner.prepare()
        let catalog = Task { try await owner.models() }
        await gate.entered(); catalog.cancel(); await gate.release()
        do { _ = try await catalog.value; XCTFail("Cancelled catalog cannot publish") }
        catch { XCTAssertTrue(error is CancellationError) }
        let cursors = await transport.catalogCursors; XCTAssertEqual(cursors, [nil])
        let stopped = await owner.disconnect(); XCTAssertTrue(stopped)
    }

    private func waitForDisconnect(_ owner: NativeCodexAccountClient) async {
        for _ in 0..<1000 { if await owner.isDisconnected { return }; await Task.yield() }
        XCTFail("Disconnect did not revoke admission before held work was released")
    }

    private func assertNoWorkspace(_ owner: NativeCodexAccountClient) async {
        do { _ = try await owner.acquireWorkspaceLease(); XCTFail("Unexpected workspace admission") } catch {}
    }
    private func launch() -> NativeCodexAccountLaunch {
        .init(arguments: ["synthetic-original-arguments"], directory: URL(fileURLWithPath: "/private/tmp"),
            environment: ["FUSION_SYNTHETIC": "original"], lease: NativeCodexStateLease(Darwin.open("/dev/null", O_RDONLY)))
    }
}

private actor Gate {
    private var open = false, reached = false
    private var waiters = [CheckedContinuation<Void, Never>]()
    private var entryWaiters = [CheckedContinuation<Void, Never>]()
    func wait() async {
        reached = true; entryWaiters.forEach { $0.resume() }; entryWaiters.removeAll()
        if !open { await withCheckedContinuation { waiters.append($0) } }
    }
    func entered() async { if !reached { await withCheckedContinuation { entryWaiters.append($0) } } }
    func release() { open = true; waiters.forEach { $0.resume() }; waiters.removeAll() }
}

private final class Pool: @unchecked Sendable {
    private let lock = NSLock()
    private let transports: [AccountTransport]
    private var index = 0
    init(_ transports: [AccountTransport]) { self.transports = transports }
    var count: Int { lock.lock(); defer { lock.unlock() }; return index }
    func take() -> any NativeCodexAccountTransporting {
        lock.lock(); defer { lock.unlock() }
        precondition(index < transports.count, "Unexpected replacement transport")
        defer { index += 1 }; return transports[index]
    }
}

private actor AccountTransport: NativeCodexAccountTransporting {
    let pair = AsyncStream<NativeCodexAccountEvent>.makeStream()
    let text = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream()
    var drains = 0
    var receivedLaunch: NativeCodexAccountLaunch?
    var prepareGate: Gate?, drainGate: Gate?, requestGate: Gate?
    var stopped: Bool
    private var cleanup: NativeRuntimeCleanupState = .pending
    let finishOnDrain: Bool
    var catalogPages: [Data]?
    var catalogGates: [Gate?] = []
    var catalogCursors: [String?] = []
    var catalogTimeouts: [Duration] = []
    func setCatalogPages(_ pages: [Data], gates: [Gate?]) { catalogPages = pages; catalogGates = gates }
    var response = Data(#"{"account":null}"#.utf8)
    init(prepareGate: Gate? = nil, drainGate: Gate? = nil, stopped: Bool = true, finishOnDrain: Bool = true) {
        self.prepareGate = prepareGate; self.drainGate = drainGate; self.stopped = stopped; self.finishOnDrain = finishOnDrain
    }
    func setPrepareGate(_ gate: Gate) { prepareGate = gate }
    func setDrainGate(_ gate: Gate) { drainGate = gate }
    func setRequestGate(_ gate: Gate) { requestGate = gate }
    func setStopped(_ value: Bool) { stopped = value }
    func setResponse(_ value: Data) { response = value }
    func prepare(launch: NativeCodexAccountLaunch) async throws { receivedLaunch = launch; await prepareGate?.wait() }
    func events() -> AsyncStream<NativeCodexAccountEvent> { pair.stream }
    func emit(_ event: NativeCodexAccountEvent) { pair.continuation.yield(event) }
    func end() { pair.continuation.finish() }
    func request(_ request: NativeCodexProtocol.Request, timeout: Duration) async throws -> Data {
        if case .models(let cursor) = request, let catalogPages {
            let index = catalogCursors.count
            guard index < catalogPages.count else { throw NativeCodexTransportError.unexpectedResponse }
            catalogCursors.append(cursor); catalogTimeouts.append(timeout)
            if index < catalogGates.count { await catalogGates[index]?.wait() }
            return catalogPages[index]
        }
        await requestGate?.wait(); return response
    }
    func textEvents(model: String, reasoningEffort: String? = nil, transcript: String, timeout: Duration,
                    admission: NativeCodexAccountTextAdmission) throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        let native = NativeCodexTextTaskOwnership(accountAdmission: admission)
        guard admission.attach(native, from: ObjectIdentifier(self)) else {
            native.requestCancellation()
            native.markRootsReturned()
            throw NativeCodexTransportError.cancelled
        }
        native.markRootsReturned()
        return text.stream
    }
    func cancelAndDrain() async -> Bool {
        drains += 1; if finishOnDrain { pair.continuation.finish() }
        text.continuation.finish(throwing: NativeCodexTransportError.cancelled)
        cleanup = .pending
        await drainGate?.wait()
        cleanup = stopped ? .settled : .pending
        return stopped
    }
    var cleanupState: NativeRuntimeCleanupState { cleanup }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState {
        _ = await cancelAndDrain()
        return cleanup
    }
}

private final class WorkspaceChild: NativeCodexAccountWorkspaceOwning, @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let counter = DrainCounter()
    private var gate: Gate?
    private var stopped: Bool
    private var cleanup: NativeRuntimeCleanupState = .pending
    private let preserveOnFinish: Bool
    private var fence: NativeWorkspacePublicationFence?
    init(drainGate: Gate? = nil, stopped: Bool = true, preserveOnFinish: Bool = false, fence: NativeWorkspacePublicationFence? = nil) {
        gate = drainGate; self.stopped = stopped; self.preserveOnFinish = preserveOnFinish; self.fence = fence
    }
    var revoked: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    var drains: Int { get async { await counter.count } }
    func setGate(_ value: Gate) { lock.lock(); gate = value; lock.unlock() }
    func setStopped(_ value: Bool) { lock.lock(); stopped = value; lock.unlock() }
    func setFence(_ value: NativeWorkspacePublicationFence) { lock.lock(); fence = value; lock.unlock() }
    private func snapshot() -> (Gate?, Bool) { lock.lock(); defer { lock.unlock() }; return (gate, stopped) }
    func cancelAdmission() { lock.lock(); cancelled = true; let fence = fence; lock.unlock(); fence?.revoke() }
    func cancelAndDrain() async -> Bool {
        cancelAdmission()
        return await drain(snapshot())
    }
    func finishAndDrain() async -> Bool {
        guard preserveOnFinish else { return await cancelAndDrain() }
        return await drain(snapshot())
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
    private func drain(_ value: (Gate?, Bool)) async -> Bool {
        lock.withLock { cleanup = .pending }
        await counter.increment()
        await value.0?.wait()
        lock.withLock { cleanup = value.1 ? .settled : .pending }
        return value.1
    }
}
private actor DrainCounter {
    var count = 0
    func increment() { count += 1 }
}
