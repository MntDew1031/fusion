import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexMultiplexedProcessIOTests: XCTestCase {
    #if DEBUG
    @MainActor func testWorkspaceMappingPreservesAuthorityAndRejectsForeignProcess() async throws {
        let fixture = try ProcessIOFixture(), workspace = try await NativeSharedWorkspaceFixture()
        defer { workspace.cleanUp(); fixture.remove() }
        let owner = try fixture.launch("import time; time.sleep(30)")
        let other = try fixture.launch("import time; time.sleep(30)")
        defer { owner.stop(); other.stop() }
        let account = UUID(), admission = NativeCodexPreparedNativeAdmission()
        let original = NativeSubscriptionRunBinding(requestID: "original-request",
            subscriptionConnectionID: account.uuidString, workspace: workspace.binding, isCurrent: { true })
        let budget = try NativeSubscriptionRunBudget(remaining: .seconds(30))
        let mapping = try NativeCodexSharedWorkspaceMapping(original: original, accountGeneration: account,
            process: owner, lease: fixture.lease, admission: admission, budget: budget)
        let mapped = try await mapping.workspace(capability: mappingCapability())
        XCTAssertEqual(original.subscriptionConnectionID, account.uuidString)
        XCTAssertEqual(mapped.binding.requestID, original.requestID)
        XCTAssertTrue(mapped.binding.workspace.publicationFence === original.workspace.publicationFence)
        XCTAssertTrue(mapped.binding.workspace.cancellationIntent === original.workspace.cancellationIntent)
        XCTAssertTrue(mapped.runBudget === budget)
        XCTAssertTrue(mapped.lease === fixture.lease)
        do {
            _ = try await other.transport.admit(model: "m", deliver: { _ in true }, serverRequests: .native(mapped))
            XCTFail("a sibling process sharing the same lease cannot accept this mapping")
        } catch { XCTAssertEqual(error as? NativeSubscriptionToolError, .invalidIdentity) }
        let run = try await owner.transport.admit(model: "m", deliver: { _ in true }, serverRequests: .native(mapped))
        mapping.seal()
        let current = await mapped.binding.isCurrent()
        XCTAssertFalse(current)
        XCTAssertThrowsError(try budget.check())
        _ = try await owner.transport.retireNative(run)
        _ = await owner.settleProcessIO()
        _ = await other.settleProcessIO()
    }

    @MainActor func testSealedWorkspaceMappingCannotCancelSiblingAdmission() async throws {
        let fixture = try ProcessIOFixture()
        let a = try await NativeSharedWorkspaceFixture(), b = try await NativeSharedWorkspaceFixture()
        defer { a.cleanUp(); b.cleanUp(); fixture.remove() }
        let owner = try fixture.launch("import time; time.sleep(30)")
        defer { owner.stop() }
        let account = UUID(), admissionA = NativeCodexPreparedNativeAdmission()
        let admissionB = NativeCodexPreparedNativeAdmission()
        let budgetA = try NativeSubscriptionRunBudget(remaining: .seconds(30))
        let budgetB = try NativeSubscriptionRunBudget(remaining: .seconds(30))
        let mappingA = try NativeCodexSharedWorkspaceMapping(original: .init(requestID: "A",
            subscriptionConnectionID: account.uuidString, workspace: a.binding, isCurrent: { true }),
            accountGeneration: account, process: owner, lease: fixture.lease, admission: admissionA, budget: budgetA)
        let mappingB = try NativeCodexSharedWorkspaceMapping(original: .init(requestID: "B",
            subscriptionConnectionID: account.uuidString, workspace: b.binding, isCurrent: { true }),
            accountGeneration: account, process: owner, lease: fixture.lease, admission: admissionB, budget: budgetB)
        let mappedA = try await mappingA.workspace(capability: mappingCapability())
        mappingA.seal()
        do {
            _ = try await owner.transport.admit(model: "m", deliver: { _ in true }, serverRequests: .native(mappedA))
            XCTFail("retained authority must be unusable after seal")
        } catch { XCTAssertEqual(error as? NativeSubscriptionToolError, .invalidIdentity) }
        let mappedB = try await mappingB.workspace(capability: mappingCapability())
        let currentB = await mappedB.binding.isCurrent()
        XCTAssertTrue(currentB)
        XCTAssertNoThrow(try budgetB.check())
        XCTAssertNoThrow(try admissionB.check())
        let runB = try await owner.transport.admit(model: "m", deliver: { _ in true }, serverRequests: .native(mappedB))
        mappingB.seal()
        _ = try await owner.transport.retireNative(runB)
        _ = await owner.settleProcessIO()
    }

    @MainActor func testWorkspaceMappingRejectsWrongAccountAndExactLeaseBeforeCurrentness() async throws {
        let fixture = try ProcessIOFixture(), foreign = try ProcessIOFixture()
        let workspace = try await NativeSharedWorkspaceFixture()
        defer { workspace.cleanUp(); fixture.remove(); foreign.remove() }
        let owner = try fixture.launch("import time; time.sleep(30)")
        let account = UUID(), called = ProcessIOReturnFlag()
        let original = NativeSubscriptionRunBinding(requestID: "request",
            subscriptionConnectionID: account.uuidString, workspace: workspace.binding,
            isCurrent: { called.mark(); return true })
        let budget = try NativeSubscriptionRunBudget(remaining: .seconds(30))
        let admission = NativeCodexPreparedNativeAdmission()
        for (generation, lease) in [(UUID(), fixture.lease), (account, foreign.lease)] {
            XCTAssertThrowsError(try NativeCodexSharedWorkspaceMapping(original: original,
                accountGeneration: generation, process: owner, lease: lease, admission: admission, budget: budget))
        }
        XCTAssertFalse(called.value)
        budget.cancel()
        _ = await owner.settleProcessIO()
    }

    @MainActor func testMappingRechecksSealAdmissionAndProcessAfterCurrentnessAwait() async throws {
        for reason in 0..<4 {
            let fixture = try ProcessIOFixture(), workspace = try await NativeSharedWorkspaceFixture()
            let gate = ProcessIOReturnGate(), stale = ProcessIOReturnFlag()
            defer { gate.release(); workspace.cleanUp(); fixture.remove() }
            let owner = try fixture.launch("import time; time.sleep(30)")
            let account = UUID(), admission = NativeCodexPreparedNativeAdmission()
            let original = NativeSubscriptionRunBinding(requestID: "request",
                subscriptionConnectionID: account.uuidString, workspace: workspace.binding,
                isCurrent: { await gate.hold(); return !stale.value })
            let budget = try NativeSubscriptionRunBudget(remaining: .seconds(30))
            let mapping = try NativeCodexSharedWorkspaceMapping(original: original, accountGeneration: account,
                process: owner, lease: fixture.lease, admission: admission, budget: budget)
            let capability = try mappingCapability()
            let waiting = Task { try await mapping.workspace(capability: capability) }
            try await gate.waitUntilHeld()
            switch reason {
            case 0: mapping.seal()
            case 1: admission.cancel()
            case 2: owner.stop()
            default: stale.mark()
            }
            gate.release()
            do { _ = try await waiting.value; XCTFail("stale preflight must not return transport authority") }
            catch { XCTAssertEqual(error as? NativeSubscriptionToolError, .stale) }
            mapping.seal()
            _ = await owner.settleProcessIO()
        }
    }

    @MainActor private func mappingCapability() throws -> NativeSubscriptionReadCapability {
        try .init(provider: .codex, verifiedVersion: NativeCodexProtocol.supportedVersion,
            transfer: .init(frameBytes: 4_194_304, replyBytesPerTurn: 16_777_216,
                maximumProjectedTextUTF16Units: 2_097_152), workspaceCapability: .reads)
    }

    #endif

    func testActualExitCannotSettleWhileOriginalReaderReturnIsHeld() async throws {
        let fixture = try ProcessIOFixture(), gate = ProcessIOReturnGate()
        defer { gate.release(); fixture.remove() }
        let owner = try fixture.launch("pass", hook: { root in
            if case .reader = root { await gate.hold() }
        })
        try await gate.waitUntilHeld()
        let returned = ProcessIOReturnFlag()
        let waiting = Task {
            let value = await owner.settleProcessIO()
            returned.mark()
            return value
        }
        waiting.cancel()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(owner.cleanupState, .pending)
        XCTAssertFalse(returned.value)
        XCTAssertFalse(try fixture.canAcquireLock())
        gate.release()
        let observed = await waiting.value
        let proof = try XCTUnwrap(observed)
        XCTAssertTrue(proof.belongs(to: owner))
        XCTAssertEqual(owner.cleanupState, .settled)
        XCTAssertFalse(try fixture.canAcquireLock(), "physical I/O does not release the account lease")
        let again = await owner.settleProcessIO()
        XCTAssertTrue(proof === again)
    }

    func testActualReplyWriterReturnAndExternalRPCCallerStaySeparate() async throws {
        let fixture = try ProcessIOFixture(), gate = ProcessIOReturnGate()
        defer { gate.release(); fixture.remove() }
        let owner = try fixture.launch("import sys,json; r=json.loads(sys.stdin.readline()); print(json.dumps({'id':r['id'],'result':{'data':[]}}),flush=True)", hook: { root in
            if case .writer = root { await gate.hold() }
        })
        let request = Task { try await owner.transport.accountRequest(.models()) }
        try await gate.waitUntilHeld()
        owner.stop()
        let returned = ProcessIOReturnFlag()
        let shutdown = Task {
            let value = await owner.settleProcessIO()
            returned.mark()
            return value
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(returned.value)
        XCTAssertEqual(owner.cleanupState, .pending)
        gate.release()
        let result = await shutdown.value
        XCTAssertNotNil(result)
        _ = try? await request.value // outside RPC caller is an additional owned root
        XCTAssertEqual(owner.cleanupState, .settled)
        XCTAssertFalse(try fixture.canAcquireLock())
    }

    func testRealProcessShutdownWaitsForOriginalRPCDispatchReturn() async throws {
        let fixture = try ProcessIOFixture(), gate = ProcessIOReturnGate()
        defer { gate.release(); fixture.remove() }
        let owner = try fixture.launch("import sys,time; sys.stdin.readline(); open('received','w').close(); time.sleep(30)", hook: { root in
            if case .rpc = root { await gate.hold() }
        })
        let request = Task { try await owner.transport.accountRequest(.models()) }
        let received = fixture.root.appendingPathComponent("received")
        for _ in 0..<300 {
            if FileManager.default.fileExists(atPath: received.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: received.path))
        owner.stop()
        try await gate.waitUntilHeld()
        let returned = ProcessIOReturnFlag()
        let shutdown = Task {
            let result = await owner.settleProcessIO()
            returned.mark()
            return result
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(returned.value)
        XCTAssertEqual(owner.cleanupState, .pending)
        XCTAssertFalse(try fixture.canAcquireLock())
        gate.release()
        let result = await shutdown.value
        XCTAssertNotNil(result)
        _ = await request.result
        XCTAssertEqual(owner.cleanupState, .settled)
    }

    func testClaimedBootstrapRequiresExactProcessProofAndRetiresRepeatedly() async throws {
        let fixture = try ProcessIOFixture()
        defer { fixture.remove() }
        // Both processes share the very same lease. Process identity, not lease
        // equality or a connection label, must reject the first process's proof.
        let previous = try fixture.launch("pass")
        let previousObservation = await previous.settleProcessIO()
        let foreign = try XCTUnwrap(previousObservation)
        let owner = try fixture.launch("import sys,time; sys.stdin.readline(); open('received','w').close(); time.sleep(30)")
        let run = try await owner.transport.admit(model: "m", deliver: { _ in true })
        let startup = Task { try await owner.transport.startThread(run) }
        try await fixture.waitForFile("received")
        do {
            _ = try await owner.transport.retireAfterProcessLoss(run, process: foreign)
            XCTFail("a previous process proof cannot seal or retire this live process")
        } catch {}
        let liveFailure = await owner.transport.failure
        XCTAssertNil(liveFailure)
        owner.stop()
        let observed = await owner.settleProcessIO()
        let proof = try XCTUnwrap(observed)
        _ = await startup.result
        do {
            _ = try await owner.transport.retire(run)
            XCTFail("a claimed, unacknowledged thread is not never-started proof")
        } catch {}
        do {
            _ = try await owner.transport.retireAfterProcessLoss(run, process: foreign)
            XCTFail("even after seal, a prior process sharing the lease cannot retire this run")
        } catch {}
        let calls = (0..<8).map { _ in Task {
            try await owner.transport.retireAfterProcessLoss(run, process: proof)
        } }
        let connection = await owner.transport.connectionID
        for call in calls {
            let receipt = try await call.value
            XCTAssertEqual(receipt.proof, .processExited)
            XCTAssertTrue(receipt.identifies(run, connection: connection))
        }
        let remaining = await owner.transport.binding(for: run)
        XCTAssertNil(remaining)
        XCTAssertFalse(try fixture.canAcquireLock(), "run recovery cannot release account ownership")
        do {
            _ = try await owner.transport.admit(model: "m", deliver: { _ in true })
            XCTFail("retirement cannot reopen the dead connection")
        } catch {}
    }

    #if DEBUG
    @MainActor func testNativeBootstrapWithoutSessionSettlesAfterActualProcessLoss() async throws {
        let fixture = try ProcessIOFixture(), workspace = try await NativeSharedWorkspaceFixture()
        defer { workspace.cleanUp(); fixture.remove() }
        let owner = try fixture.launch("import sys,time; sys.stdin.readline(); open('received','w').close(); time.sleep(30)")
        let run = try await admitNative(workspace, owner: owner, lease: fixture.lease)
        let startup = Task { try await owner.transport.startThread(run) }
        try await fixture.waitForFile("received")
        owner.stop()
        let observed = await owner.settleProcessIO()
        let proof = try XCTUnwrap(observed)
        _ = await startup.result
        let receipt = try await owner.transport.retireAfterProcessLoss(run, process: proof)
        XCTAssertEqual(receipt.proof, .processExited)
        let repeated = try await owner.transport.retireAfterProcessLoss(run, process: proof)
        XCTAssertTrue(receipt.admissionIdentity === repeated.admissionIdentity)
        XCTAssertFalse(try fixture.canAcquireLock())
    }

    @MainActor func testProcessLossCannotRetireAHeldNativeCommand() async throws {
        let fixture = try ProcessIOFixture(), workspace = try await NativeSharedWorkspaceFixture()
        let control = NativeAgentCommandSettlementTestControl()
        await workspace.commands.setSettlementTestControl(control)
        defer { control.releaseNativeSettlement(); workspace.cleanUp(); fixture.remove() }
        let owner = try fixture.launch("""
        import sys,json,time
        def emit(value): print(json.dumps(value),flush=True)
        request=json.loads(sys.stdin.readline())
        emit({'id':request['id'],'result':{'thread':{'id':'T','ephemeral':True},'model':'m','approvalPolicy':'never','runtimeWorkspaceRoots':[],'sandbox':{'type':'readOnly','networkAccess':False}}})
        request=json.loads(sys.stdin.readline())
        emit({'id':request['id'],'result':{'turn':{'id':'U','status':'inProgress'}}})
        emit({'method':'turn/started','params':{'threadId':'T','turn':{'id':'U','status':'inProgress'}}})
        args={'path':'.','command':'printf held > held.txt'}
        emit({'method':'item/started','params':{'threadId':'T','turnId':'U','item':{'id':'command','type':'dynamicToolCall','tool':'fusion_runCommand','namespace':'fusion','arguments':args,'status':'inProgress','contentItems':None,'success':None}}})
        emit({'id':'command-rpc','method':'item/tool/call','params':{'threadId':'T','turnId':'U','callId':'command','tool':'fusion_runCommand','namespace':'fusion','arguments':args}})
        time.sleep(30)
        """)
        let run = try await admitNative(workspace, owner: owner, lease: fixture.lease, commands: true)
        try await owner.transport.startThread(run)
        try await owner.transport.startTurn(run, prompt: "write held.txt")
        try await workspace.approve()
        for _ in 0..<300 {
            if FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("held.txt").path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try String(contentsOf: workspace.root.appendingPathComponent("held.txt"), encoding: .utf8), "held")
        owner.stop()
        let observed = await owner.settleProcessIO()
        let proof = try XCTUnwrap(observed)
        XCTAssertEqual(owner.cleanupState, .settled, "physical I/O must not wait for native settlement")
        do {
            _ = try await owner.transport.retireAfterProcessLoss(run, process: proof)
            XCTFail("actual native command ownership remains outstanding")
        } catch {}
        XCTAssertTrue(workspace.store.isApplying)
        XCTAssertEqual(workspace.releases, 0)
        XCTAssertFalse(try fixture.canAcquireLock())
        control.releaseNativeSettlement()
        for _ in 0..<300 {
            if !workspace.store.isApplying { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let receipt = try await owner.transport.retireAfterProcessLoss(run, process: proof)
        XCTAssertEqual(receipt.proof, .processExited)
        XCTAssertEqual(workspace.releases, 1)
        let again = try await owner.transport.retireAfterProcessLoss(run, process: proof)
        XCTAssertTrue(receipt.admissionIdentity === again.admissionIdentity)
        XCTAssertFalse(try fixture.canAcquireLock())
    }

    @MainActor private func admitNative(_ workspace: NativeSharedWorkspaceFixture,
        owner: NativeCodexMultiplexedProcessIO, lease: NativeCodexStateLease, commands: Bool = false)
        async throws -> NativeCodexMultiplexedRPCBudget.Run {
        let connection = await owner.transport.connectionID
        let binding = NativeSubscriptionRunBinding(requestID: UUID().uuidString,
            subscriptionConnectionID: connection.uuidString, workspace: workspace.binding, isCurrent: { true })
        let capability = try NativeSubscriptionReadCapability(provider: .codex, verifiedVersion: NativeCodexProtocol.supportedVersion,
            transfer: .init(frameBytes: 4_194_304, replyBytesPerTurn: 16_777_216, maximumProjectedTextUTF16Units: 2_097_152),
            workspaceCapability: commands ? .reviewedCommands : .reads)
        let budget = try NativeSubscriptionRunBudget(remaining: .seconds(30), onExpiry: { workspace.binding.publicationFence.revoke() })
        return try await owner.transport.admit(model: "m", deliver: { _ in true },
            serverRequests: .native(.init(binding: binding, capability: capability, runBudget: budget, lease: lease)))
    }

    #endif

    func testConcurrentModelPreflightsShareOneRPCAndCancellationDoesNotCancelSibling() async throws {
        let fixture = try ProcessIOFixture(), gate = ProcessIOReturnGate()
        defer { gate.release(); fixture.remove() }
        let owner = try fixture.launch("""
        import sys,json
        for line in sys.stdin:
            request=json.loads(line)
            with open('requests','a') as f: f.write('model\\n')
            print(json.dumps({'id':request['id'],'result':{'data':[{'id':'choice','model':'vendor-slug','displayName':'Choice'}]}}),flush=True)
        """, hook: { root in if case .models = root { await gate.hold() } })
        let calls = (0..<12).map { _ in Task { try await owner.models() } }
        try await gate.waitUntilHeld()
        calls[0].cancel()
        gate.release()
        do { _ = try await calls[0].value; XCTFail("cancelled waiter must not publish models") }
        catch { XCTAssertTrue(error is CancellationError) }
        for call in calls.dropFirst() {
            let models = try await call.value
            XCTAssertEqual(models, [.init(id: "choice", displayName: "Choice", model: "vendor-slug")])
        }
        let cached = try await owner.models()
        XCTAssertEqual(cached.first?.model, "vendor-slug")
        XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("requests"), encoding: .utf8), "model\n")
        let proof = await owner.settleProcessIO()
        XCTAssertNotNil(proof)
        do { _ = try await owner.models(); XCTFail("stopped generation cannot serve its old cache") } catch {}
        XCTAssertFalse(try fixture.canAcquireLock())
    }

    func testPhysicalCleanupWaitsForOriginalModelControllerReturn() async throws {
        let fixture = try ProcessIOFixture(), gate = ProcessIOReturnGate()
        defer { gate.release(); fixture.remove() }
        let owner = try fixture.launch("import sys,json; r=json.loads(sys.stdin.readline()); print(json.dumps({'id':r['id'],'result':{'data':[]}}),flush=True)", hook: { root in
            if case .models = root { await gate.hold() }
        })
        let models = Task { try await owner.models() }
        try await gate.waitUntilHeld()
        models.cancel()
        let returned = ProcessIOReturnFlag()
        let cleanup = Task {
            let proof = await owner.settleProcessIO()
            returned.mark()
            return proof
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(returned.value)
        XCTAssertEqual(owner.cleanupState, .pending)
        gate.release()
        let proof = await cleanup.value
        XCTAssertNotNil(proof)
        _ = await models.result
        do { _ = try await owner.models(); XCTFail("late lookup result cannot repopulate a stopped cache") } catch {}
        XCTAssertFalse(try fixture.canAcquireLock())
    }

    func testMalformedModelCatalogueRetriesAndNewProcessNeverInheritsOldCache() async throws {
        let fixture = try ProcessIOFixture()
        defer { fixture.remove() }
        let owner = try fixture.launch("""
        import sys,json
        for index,line in enumerate(sys.stdin):
            request=json.loads(line)
            with open('requests','a') as f: f.write('model\\n')
            data=[{'id':'bad'}] if index==0 else [{'id':'first','model':'first-slug','displayName':'First'}]
            print(json.dumps({'id':request['id'],'result':{'data':data}}),flush=True)
        """)
        do { _ = try await owner.models(); XCTFail("malformed catalogue must fail") }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .malformedFrame) }
        let retry = try await owner.models()
        XCTAssertEqual(retry.first?.id, "first")
        _ = try await owner.models()
        XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("requests"), encoding: .utf8), "model\nmodel\n")
        let oldProof = await owner.settleProcessIO()
        XCTAssertNotNil(oldProof)
        let successor = try fixture.launch("""
        import sys,json
        for line in sys.stdin:
            request=json.loads(line)
            print(json.dumps({'id':request['id'],'result':{'data':[{'id':'second','model':'second-slug','displayName':'Second'}]}}),flush=True)
        """)
        let fresh = try await successor.models()
        XCTAssertEqual(fresh.first?.id, "second", "same account lease does not share a previous child's cache")
        let proof = await successor.settleProcessIO()
        XCTAssertNotNil(proof)
        XCTAssertFalse(try fixture.canAcquireLock())
    }

    func testUnresponsiveModelPreflightStopsOnlyItsOriginalProcessAtDeadline() async throws {
        let fixture = try ProcessIOFixture()
        defer { fixture.remove() }
        let owner = try fixture.launch("import sys,time; sys.stdin.readline(); open('received','w').close(); time.sleep(30)",
            modelTimeout: .milliseconds(250))
        let first = Task { try await owner.models() }, second = Task { try await owner.models() }
        try await fixture.waitForFile("received")
        for call in [first, second] {
            do { _ = try await call.value; XCTFail("unresponsive model preflight cannot succeed") } catch {}
        }
        let proof = await owner.settleProcessIO()
        XCTAssertNotNil(proof)
        XCTAssertEqual(owner.cleanupState, .settled)
        XCTAssertFalse(try fixture.canAcquireLock())
    }

    func testBootstrapIsCoalescedAndReadinessWaitsForInitializedWriteReturn() async throws {
        let fixture = try ProcessIOFixture(), gate = ProcessIOReturnGate(), writes = ProcessIOCounter()
        defer { gate.release(); fixture.remove() }
        let owner = try fixture.launch("""
        import sys,json
        request=json.loads(sys.stdin.readline())
        with open('methods','a') as f:f.write(request['method']+'\\n')
        print(json.dumps({'id':request['id'],'result':{'codexHome':'/fixture','platformFamily':'unix','platformOs':'macos','userAgent':'fixture'}}),flush=True)
        initialized=json.loads(sys.stdin.readline())
        with open('methods','a') as f:f.write(initialized['method']+'\\n')
        for line in sys.stdin:
            request=json.loads(line)
            with open('methods','a') as f:f.write(request['method']+'\\n')
            print(json.dumps({'id':request['id'],'result':{'data':[]}}),flush=True)
        """, hook: { root in
            if case .writer = root, writes.next() == 2 { await gate.hold() }
        })
        let returned = ProcessIOReturnFlag()
        let first = Task { try await owner.prepare(); returned.mark() }
        let others = (0..<7).map { _ in Task { try await owner.prepare() } }
        try await gate.waitUntilHeld()
        XCTAssertFalse(returned.value)
        do { _ = try await owner.models(); XCTFail("catalogue cannot pass returning bootstrap") } catch {}
        do {
            _ = try await owner.transport.admit(model: "m", deliver: { _ in true })
            XCTFail("chat admission must wait for initialized write return")
        } catch { XCTAssertEqual(error as? NativeCodexTransportError, .notStarted) }
        gate.release()
        try await first.value
        for other in others { try await other.value }
        try await owner.prepare() // cached observation, never a second handshake
        _ = try await owner.models()
        XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("methods"), encoding: .utf8), "initialize\ninitialized\nmodel/list\n")
        do { try await owner.transport.initialize(); XCTFail("raw repeated handshake must refuse") } catch {}
        let proof = await owner.settleProcessIO()
        XCTAssertNotNil(proof)
        XCTAssertFalse(try fixture.canAcquireLock())
    }

    func testMalformedBootstrapStopsOriginalProcessAndCleanupJoinsPreparationReturn() async throws {
        let fixture = try ProcessIOFixture(), gate = ProcessIOReturnGate()
        defer { gate.release(); fixture.remove() }
        let owner = try fixture.launch("""
        import sys,json,time
        request=json.loads(sys.stdin.readline())
        open('received','w').close()
        print(json.dumps({'id':request['id'],'result':[]}),flush=True)
        time.sleep(30)
        """, hook: { root in if case .prepare = root { await gate.hold() } })
        let bootstrap = Task { try await owner.prepare() }
        try await gate.waitUntilHeld()
        let failure = await owner.transport.failure
        XCTAssertEqual(failure, .malformedFrame)
        let returned = ProcessIOReturnFlag()
        let cleanup = Task {
            let result = await owner.settleProcessIO()
            returned.mark()
            return result
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(returned.value)
        XCTAssertEqual(owner.cleanupState, .pending)
        gate.release()
        do { try await bootstrap.value; XCTFail("invalid initialize response cannot succeed") } catch {}
        let proof = await cleanup.value
        XCTAssertNotNil(proof)
        do { try await owner.prepare(); XCTFail("failed original bootstrap cannot retry duplicate handshake") } catch {}
        XCTAssertFalse(try fixture.canAcquireLock())
    }

    func testCancellationDuringBootstrapStopsItsOriginalProcess() async throws {
        let fixture = try ProcessIOFixture()
        defer { fixture.remove() }
        let owner = try fixture.launch("import sys,time; sys.stdin.readline(); open('received','w').close(); time.sleep(30)")
        let bootstrap = Task { try await owner.prepare() }
        try await fixture.waitForFile("received")
        bootstrap.cancel()
        do { try await bootstrap.value; XCTFail("cancelled bootstrap cannot become ready") } catch {}
        let proof = await owner.settleProcessIO()
        XCTAssertNotNil(proof)
        XCTAssertEqual(owner.cleanupState, .settled)
        XCTAssertFalse(try fixture.canAcquireLock())
    }

    func testBootstrapCannotBeRetrofittedAfterExistingControlTraffic() async throws {
        let fixture = try ProcessIOFixture()
        defer { fixture.remove() }
        let owner = try fixture.launch("""
        import sys,json
        for line in sys.stdin:
            request=json.loads(line)
            with open('methods','a') as f:f.write(request['method']+'\\n')
            print(json.dumps({'id':request['id'],'result':{'data':[]}}),flush=True)
        """)
        _ = try await owner.models()
        do { try await owner.prepare(); XCTFail("late handshake cannot relabel an already used connection") }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .invalidRequest) }
        let proof = await owner.settleProcessIO()
        XCTAssertNotNil(proof)
        XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("methods"), encoding: .utf8), "model/list\n")
    }

    func testRetiredNoWireRunStillPreventsRetrofitBootstrap() async throws {
        let fixture = try ProcessIOFixture()
        defer { fixture.remove() }
        let owner = try fixture.launch("""
        import sys,json
        for line in sys.stdin:
            open('unexpected-wire','w').close()
            request=json.loads(line)
            print(json.dumps({'id':request['id'],'result':{}}),flush=True)
        """)
        let run = try await owner.transport.admit(model: "m", deliver: { _ in true })
        let retired = try await owner.transport.retire(run)
        XCTAssertEqual(retired.proof, .neverStarted)
        let liveRun = await owner.transport.binding(for: run)
        XCTAssertNil(liveRun)
        do { try await owner.prepare(); XCTFail("retirement cannot erase physical-generation admission history") }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .invalidRequest) }
        let proof = await owner.settleProcessIO()
        XCTAssertNotNil(proof)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("unexpected-wire").path))
        XCTAssertFalse(try fixture.canAcquireLock())
    }

    func testProofIsOriginalAndCacheDoesNotCreateAnOwnerRetainCycle() async throws {
        let first = try ProcessIOFixture(), second = try ProcessIOFixture()
        defer { first.remove(); second.remove() }
        var owner: NativeCodexMultiplexedProcessIO? = try first.launch("pass")
        weak var weakOwner = owner
        let other = try second.launch("pass")
        let observed = await owner!.settleProcessIO()
        let proof = try XCTUnwrap(observed)
        XCTAssertTrue(proof.belongs(to: owner!))
        XCTAssertFalse(proof.belongs(to: other))
        let otherProof = await other.settleProcessIO()
        XCTAssertNotNil(otherProof)
        owner = nil
        XCTAssertNil(weakOwner, "cached proof must not retain its own process owner")
        XCTAssertFalse(try first.canAcquireLock(), "original account still holds its lease")
    }
}

private struct ProcessIOFixture {
    let root: URL
    let lease: NativeCodexStateLease
    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/fusion-process-io-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let fd = Darwin.open(root.appendingPathComponent("state.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NativeCodexTransportError.launchFailed }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd); throw NativeCodexTransportError.launchFailed
        }
        lease = NativeCodexStateLease(fd)
    }
    func launch(_ source: String, modelTimeout: Duration = .seconds(10), hook: @escaping @Sendable (NativeCodexMultiplexedProcessIO.Root) async -> Void = { _ in }) throws -> NativeCodexMultiplexedProcessIO {
        try NativeCodexMultiplexedProcessIO(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-u", "-c", source], directory: root, lease: lease,
            modelTimeout: modelTimeout, rootDidReturnBody: hook)
    }
    func waitForFile(_ name: String) async throws {
        for _ in 0..<300 {
            if FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NativeCodexTransportError.timedOut
    }
    func canAcquireLock() throws -> Bool {
        let fd = Darwin.open(root.appendingPathComponent("state.lock").path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { throw NativeCodexTransportError.launchFailed }
        defer { Darwin.close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return true }
        guard errno == EWOULDBLOCK else { throw NativeCodexTransportError.launchFailed }
        return false
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

private final class ProcessIOReturnGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false, released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func hold() async {
        await withCheckedContinuation { continuation in
            let resume = lock.withLock {
                entered = true
                if released { return true }
                waiter = continuation
                return false
            }
            if resume { continuation.resume() }
        }
    }
    func release() {
        let continuation = lock.withLock {
            released = true
            let old = waiter; waiter = nil
            return old
        }
        continuation?.resume()
    }
    func waitUntilHeld() async throws {
        for _ in 0..<300 {
            if lock.withLock({ entered }) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NativeCodexTransportError.timedOut
    }
}
private final class ProcessIOReturnFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    var value: Bool { lock.withLock { done } }
    func mark() { lock.withLock { done = true } }
}

private final class ProcessIOCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}
