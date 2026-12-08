import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeSubscriptionToolSessionTests: XCTestCase {
    func testSubscriptionReadRecordsDurableHistoryForCodexAndClaude() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let history = SubscriptionHistoryProbe()
            let h = try Harness(provider: provider, history: history); defer { h.remove() }
            try await h.session.submit(h.call())
            XCTAssertEqual(h.metrics.handlerCount, 1, "\(provider)")
            XCTAssertEqual(h.metrics.outputs.count, 1, "\(provider)")
            XCTAssertEqual(history.stages, ["begin:readFile", "commit:readFile:true:false:true",
                "publication:writeStarted", "publication:handedOff", "resolve:delivered"], "\(provider)")
            XCTAssertEqual(Set(history.callIDs).count, 1, "Every durable stage must identify the same native call")
        }
    }

    func testSubscriptionHistoryBeginFailurePreventsNativeReadForCodexAndClaude() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let history = SubscriptionHistoryProbe(failBegin: true)
            let ownerFailure = SubscriptionOwnerFailureProbe()
            let h = try Harness(provider: provider, history: history, ownerFailure: ownerFailure); defer { h.remove() }
            do {
                try await h.session.submit(h.call())
                XCTFail("\(provider) dispatched after durable begin failed")
            } catch {
                XCTAssertEqual(error as? NativeRuntimeError, NativeChatToolHistoryCapture.storageFailure)
            }
            XCTAssertEqual(h.metrics.handlerCount, 0, "\(provider)")
            XCTAssertTrue(h.metrics.outputs.isEmpty, "\(provider)")
            XCTAssertEqual(history.stages, ["begin:readFile"], "\(provider)")
            XCTAssertEqual(ownerFailure.stages, ["owner", "drain"], "Owner must hear the exact save failure before cleanup")
        }
    }

    func testSubscriptionHistoryCommitAndDeliveryFailuresStopFurtherDispatch() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            for failure in [SubscriptionHistoryProbe.Failure.commit, .resolve] {
                let history = SubscriptionHistoryProbe(failure: failure)
                let ownerFailure = SubscriptionOwnerFailureProbe()
                let h = try Harness(provider: provider, history: history, ownerFailure: ownerFailure); defer { h.remove() }
                do { try await h.session.submit(h.call()); XCTFail("\(provider) accepted \(failure) failure") }
                catch { XCTAssertEqual(error as? NativeRuntimeError, NativeChatToolHistoryCapture.storageFailure) }
                do { try await h.session.submit(h.call()); XCTFail("\(provider) admitted a second call after storage failure") }
                catch {}
                XCTAssertEqual(h.metrics.handlerCount, 1, "\(provider), \(failure)")
                XCTAssertEqual(h.metrics.outputs.count, failure == .commit ? 0 : 1)
                XCTAssertEqual(history.stages.filter { $0 == "begin:readFile" }.count, 1)
                XCTAssertEqual(history.stages.filter { $0 == "commit:readFile:true:false:true" }.count, 1)
                if failure == .resolve { XCTAssertEqual(history.stages.last, "resolve:delivered") }
                XCTAssertEqual(ownerFailure.stages, ["owner", "drain"], "\(provider), \(failure)")
            }
        }
    }

    func testSubscriptionPublicationClassifiesBeforeWriteAndAfterWriteFailures() async throws {
        for mode in [SubscriptionPublishMode.failBeforeWrite, .failAfterWrite] {
            let history = SubscriptionHistoryProbe()
            let publishGate = mode == .failBeforeWrite ? Gate() : nil
            let h = try Harness(publishGate: publishGate, history: history, publishMode: mode); defer { h.remove() }
            let task = Task { try await h.session.submit(h.call()) }
            if let publishGate {
                await publishGate.entered()
                h.session.cancelAdmission()
                await publishGate.release()
            }
            do { try await task.value; XCTFail("Accepted publisher failure") } catch {}
            XCTAssertEqual(h.metrics.handlerCount, 1)
            XCTAssertEqual(h.metrics.outputs.count, mode == .failBeforeWrite ? 0 : 1)
            XCTAssertEqual(history.stages.last, mode == .failBeforeWrite ? "resolve:notDelivered" : "resolve:uncertain")
            XCTAssertEqual(history.stages.contains("publication:writeStarted"), mode == .failAfterWrite)
            XCTAssertFalse(history.stages.contains("publication:handedOff"))
        }
    }

    func testSubscriptionStopAfterSuccessfulHandoffStillRecordsDelivered() async throws {
        let history = SubscriptionHistoryProbe()
        let h = try Harness(history: history); defer { h.remove() }
        history.onPublication = { stage in if case .handedOff = stage { h.session.cancelAdmission() } }
        do { try await h.session.submit(h.call()); XCTFail("Stop after handoff should end the run") } catch {}
        XCTAssertEqual(h.metrics.outputs.count, 1)
        XCTAssertEqual(history.stages.last, "resolve:delivered")
        XCTAssertTrue(history.stages.contains("publication:handedOff"))
    }

    func testSubscriptionLateNativeReadKeepsOutcomeButDoesNotDeliverIt() async throws {
        let gate = Gate(), history = SubscriptionHistoryProbe()
        let h = try Harness(handlerGate: gate, history: history); defer { h.remove() }
        let task = Task { try await h.session.submit(h.call()) }
        await gate.entered()
        h.session.cancelAdmission()
        await gate.release()
        do { try await task.value; XCTFail("Late result was delivered") } catch {}
        XCTAssertEqual(h.metrics.handlerCount, 1)
        XCTAssertTrue(h.metrics.outputs.isEmpty)
        XCTAssertEqual(history.stages.first, "begin:readFile")
        XCTAssertTrue(history.stages.contains { $0.hasPrefix("commit:readFile:") }, "Host result must be captured even after Stop")
        XCTAssertEqual(history.stages.last, "resolve:notDelivered")
    }

    func testReviewedSubscriptionMutationForwardsBridgeAndLatchesItsSaveFailure() async throws {
        let request = try NativeChatToolReviewRequest(id: UUID(), selection: .init(
            requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1,
            rootIdentity: ProjectFileIdentity(bytes: Data("synthetic review root".utf8)),
            displayName: "Synthetic review", persistence: .sessionOnly), sessionEpoch: UUID(),
            action: .init(toolName: "createFile", relativePath: "b.txt",
                proposedContent: .init(observedUTF8: "synthetic")),
            approvalMode: .askForApproval, reason: .approvalMode)
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let history = SubscriptionHistoryProbe(failReview: true)
            let ownerFailure = SubscriptionOwnerFailureProbe()
            let h = try Harness(provider: provider, tools: ["createFile"], history: history,
                workspaceCapability: .reviewedMutations, reviewRequest: request, ownerFailure: ownerFailure)
            defer { h.remove() }
            do { try await h.session.submit(h.call("createFile", #"{"path":"b.txt","text":"synthetic"}"#))
                XCTFail("\(provider) published after durable review failed")
            } catch { XCTAssertEqual(error as? NativeRuntimeError, NativeChatToolHistoryCapture.storageFailure) }
            do { try await h.session.submit(h.call("createFile", #"{"path":"b.txt","text":"synthetic"}"#))
                XCTFail("\(provider) dispatched again after failed review save")
            } catch {}
            XCTAssertEqual(h.metrics.handlerCount, 1)
            XCTAssertTrue(h.metrics.outputs.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.directory.appendingPathComponent("b.txt").path))
            XCTAssertEqual(history.stages, ["begin:createFile", "review:createFile"])
            XCTAssertEqual(ownerFailure.stages, ["owner", "drain"])
        }
    }

    func testClaudeRejectsEveryMutationAndCommandBeforeHandlerEvenWithBroaderGrant() async throws {
        let broadTools = NativeSubscriptionToolCatalog.readNames + NativeSubscriptionToolCatalog.mutationNames
            + NativeSubscriptionToolCatalog.commandNames
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: broadTools)
        let catalog = try NativeSubscriptionToolCatalog(configuration: configuration)
        let schema = try NativeClaudeWorkspaceToolSpecifications.specifications(catalog: catalog)
        XCTAssertEqual(schema.compactMap { $0["name"] as? String }, NativeSubscriptionToolCatalog.readNames)
        for name in NativeSubscriptionToolCatalog.mutationNames + NativeSubscriptionToolCatalog.commandNames {
            let h = try Harness(provider: .claude, tools: broadTools)
            defer { h.remove() }
            do { try await h.session.submit(h.call(name, #"{"path":"a.txt"}"#)); XCTFail("Claude admitted \(name)") }
            catch { XCTAssertEqual(error as? NativeSubscriptionToolError, .unsupported) }
            XCTAssertEqual(h.metrics.handlerCount, 0)
            XCTAssertTrue(h.metrics.outputs.isEmpty)
        }
        let allowed = try Harness(provider: .claude, tools: broadTools)
        defer { allowed.remove() }
        try await allowed.session.submit(allowed.call())
        XCTAssertEqual(allowed.metrics.handlerCount, 1)
        XCTAssertEqual(allowed.metrics.outputs.count, 1)
    }
    func testRealHostReadRangeListSearchAndExactPublication() async throws {
        let h = try Harness(); defer { h.remove() }
        for (name, args) in [("readFile", #"{"path":"a.txt"}"#), ("readFileRange", #"{"path":"a.txt","startLine":1,"maxLines":1}"#),
                             ("listDirectory", #"{"path":"."}"#), ("searchFiles", #"{"path":".","query":"Fusion"}"#)] {
            try await h.session.submit(h.call(name, args))
        }
        XCTAssertEqual(h.metrics.handlerCount, 4); XCTAssertEqual(h.metrics.outputs.count, 4)
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: h.metrics.nativeOutput(0)) as? [String:Any])
        XCTAssertEqual(first["text"] as? String, "Fusion 😀\nsecond line\n")
        XCTAssertEqual(first["byteCount"] as? Int, "Fusion 😀\nsecond line\n".utf8.count)
        let range = try XCTUnwrap(JSONSerialization.jsonObject(with: h.metrics.nativeOutput(1)) as? [String:Any])
        XCTAssertEqual(range["nextStartLine"] as? Int, 2)
        try await h.session.finishVendorTurn()
        do { try await h.session.submit(h.call()); XCTFail("terminal accepted") } catch {}
    }

    func testClaudeSessionPublishesTwoBlocksButChargesFullNativeReceipt() async throws {
        let text = String(repeating:"\u{1}",count:262144)
        let h = try Harness(provider:.claude,text:text); defer { h.remove() }
        try await h.session.submit(h.call())
        let ledger = await h.session.ledger
        XCTAssertEqual(ledger.readBytes,262144); XCTAssertGreaterThan(ledger.resultBytes,1_500_000)
        let data = try XCTUnwrap(h.metrics.outputs.first)
        let outer = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        let response = try XCTUnwrap(outer["response"] as? [String:Any]); let payload = try XCTUnwrap(response["response"] as? [String:Any])
        let mcp = try XCTUnwrap(payload["mcp_response"] as? [String:Any]); let result = try XCTUnwrap(mcp["result"] as? [String:Any])
        let content = try XCTUnwrap(result["content"] as? [[String:String]])
        XCTAssertEqual(content.count,2)
        XCTAssertEqual(Data(try XCTUnwrap(content.last?["text"]).utf8),Data(text.utf8))
        XCTAssertEqual(ledger.replyBytes,data.count)
    }

    func testSynchronousRevokeWhileCurrentnessHeldPreventsHandlerAdmission() async throws {
        let gate = Gate(); let h = try Harness(currentGate:gate); defer { h.remove() }
        let task = Task { try await h.session.submit(h.call()) }
        await gate.entered()
        h.session.cancelAdmission()
        XCTAssertFalse(h.fence.authorize(grantID:h.host.grantID))
        let drain = Task { await h.session.cancelAndDrain() }
        await gate.release()
        do { try await task.value; XCTFail("revoked call accepted") } catch {}
        let settled = await drain.value
        XCTAssertEqual(settled,.settled); XCTAssertEqual(h.metrics.handlerCount,0); XCTAssertTrue(h.metrics.outputs.isEmpty)
    }

    func testRevokePreparedReplyAndPublicationWaitPreventsWrite() async throws {
        for publish in [false,true] {
            let gate = Gate(); let h = try Harness(prepareGate:publish ? nil : gate,publishGate:publish ? gate : nil)
            let task = Task { try await h.session.submit(h.call()) }
            await gate.entered(); h.session.cancelAdmission(); await gate.release()
            do { try await task.value; XCTFail("published revoked result") } catch {}
            XCTAssertEqual(h.metrics.handlerCount,1); XCTAssertTrue(h.metrics.outputs.isEmpty)
            h.remove()
        }
    }

    func testActorReentrancyRejectsConcurrentSubmitAndSettlesBoth() async throws {
        let gate = Gate(); let h = try Harness(currentGate:gate); defer { h.remove() }
        let first = Task { try await h.session.submit(h.call()) }; await gate.entered()
        let second = Task { try await h.session.submit(h.call()) }
        // The second submit revokes immediately before waiting for the held first task.
        for _ in 0..<100 where h.fence.authorize(grantID:h.host.grantID) { try await Task.sleep(for:.milliseconds(1)) }
        XCTAssertFalse(h.fence.authorize(grantID:h.host.grantID)); await gate.release()
        do { try await first.value; XCTFail("first call survived cancellation") } catch {}
        do { try await second.value; XCTFail("concurrent call accepted") } catch {}
        XCTAssertEqual(h.metrics.handlerCount,0)
    }

    func testReplayUnsupportedMalformedAndForeignOwnerNeverEnterHandler() async throws {
        for mode in ["duplicate","unsupported","malformed","foreign","canonical"] {
            let h = try Harness(); defer { h.remove() }
            var call = try h.call()
            if mode == "duplicate" { try await h.session.submit(call) }
            if mode == "unsupported" { call = try h.call("createFile",#"{"path":"x","text":"bad"}"#) }
            if mode == "malformed" { call = try h.call("readFile",#"{"path":"a.txt","p\u0061th":"x"}"#) }
            if mode == "foreign" || mode == "canonical" {
                let scope = NativeSubscriptionVendorScope.codex(session:h.vendorSession,thread:try .init(mode == "canonical" ? "e\u{301}" : "foreign"),turn:try .init("turn"))
                call = .init(identity:.init(scope:scope,rpc:.integer(0),call:try .init("c"),message:nil,outerControl:nil),nativeToolName:"readFile",argumentsJSON:Data(#"{"path":"a.txt"}"#.utf8))
            }
            do { try await h.session.submit(call); XCTFail(mode) } catch {}
            XCTAssertEqual(h.metrics.handlerCount,mode == "duplicate" ? 1 : 0,mode)
        }
    }

    func testDistinctCanonicalCallIDsRemainSeparateReplaySubjects() async throws {
        let h = try Harness(); defer { h.remove() }
        try await h.session.submit(h.call(callID:"\u{e9}",rpc:1))
        try await h.session.submit(h.call(callID:"e\u{301}",rpc:2))
        XCTAssertEqual(h.metrics.handlerCount,2)
        do { try await h.session.submit(h.call(callID:"e\u{301}",rpc:3)); XCTFail("call ID replay") } catch {}
        XCTAssertEqual(h.metrics.handlerCount,2)
    }

    func testReadPhaseHooksRefusePauseAndStaleOwnerRefusesRead() async throws {
        let h = try Harness(testPhases:true); defer { h.remove() }
        try await h.session.submit(h.call())
        XCTAssertEqual(h.metrics.phaseRefusals,4)
        let stale = try Harness(current:false); defer { stale.remove() }
        do { try await stale.session.submit(stale.call()); XCTFail("stale owner") } catch {}
        XCTAssertEqual(stale.metrics.handlerCount,0)
    }

    func testDeadlineRevokeWhileAwaitingAndCleanupIncomplete() async throws {
        let gate = Gate(); let h = try Harness(currentGate:gate,drainSuccess:false,remaining:.milliseconds(20)); defer { h.remove() }
        let task = Task { try await h.session.submit(h.call()) }; await gate.entered()
        for _ in 0..<100 where h.fence.authorize(grantID:h.host.grantID) { try await Task.sleep(for:.milliseconds(2)) }
        XCTAssertFalse(h.fence.authorize(grantID:h.host.grantID)); await gate.release()
        do { try await task.value; XCTFail("deadline ignored") } catch {}
        let settled = await h.session.cancelAndDrain()
        XCTAssertEqual(settled,.cleanupIncomplete); XCTAssertEqual(h.metrics.handlerCount,0)
    }

    func testConsumerCancellationDrainsHeldNativeHandlerWithoutPublication() async throws {
        let gate = Gate(); let h = try Harness(handlerGate:gate); defer { h.remove() }
        let task = Task { try await h.session.submit(h.call()) }; await gate.entered()
        task.cancel()
        for _ in 0..<100 where h.fence.authorize(grantID:h.host.grantID) { try await Task.sleep(for:.milliseconds(1)) }
        XCTAssertFalse(h.fence.authorize(grantID:h.host.grantID)); await gate.release()
        do { try await task.value; XCTFail("cancelled consumer published") } catch {}
        XCTAssertEqual(h.metrics.handlerCount,1); XCTAssertTrue(h.metrics.outputs.isEmpty)
        let settled = await h.session.cancelAndDrain(); XCTAssertEqual(settled,.settled)
    }

    func testTerminalCannotPassPendingNativeWorkAndPublicationTicketIsOneUse() async throws {
        let gate = Gate(); let h = try Harness(handlerGate:gate); defer { h.remove() }
        let task = Task { try await h.session.submit(h.call()) }; await gate.entered()
        do { try await h.session.finishVendorTurn(); XCTFail("pending work marked terminal") } catch {}
        h.session.cancelAdmission(); await gate.release()
        do { try await task.value; XCTFail("revoked work survived") } catch {}
        let fence = try NativeWorkspacePublicationFence(grantID:UUID().uuidString.lowercased())
        let cancellation = NativeSubscriptionCancellationAdmission(fence:fence,deadline:ContinuousClock.now.advanced(by:.seconds(1)))
        let ticket = NativeSubscriptionPublicationAdmission(cancellation:cancellation)
        var writes = 0
        try ticket.perform { writes += 1 }
        XCTAssertThrowsError(try ticket.perform { writes += 1 })
        XCTAssertEqual(writes,1)
        let revokedTicket = NativeSubscriptionPublicationAdmission(cancellation:cancellation)
        cancellation.cancel()
        XCTAssertThrowsError(try revokedTicket.perform { writes += 1 })
        XCTAssertEqual(writes,1)
    }

    func testExpiredFinalTicketRejectsWithoutTimeoutTaskScheduling() throws {
        let fence = try NativeWorkspacePublicationFence(grantID:UUID().uuidString.lowercased())
        let expired = NativeSubscriptionCancellationAdmission(fence:fence,deadline:ContinuousClock.now.advanced(by:.milliseconds(-1)))
        let ticket = NativeSubscriptionPublicationAdmission(cancellation:expired)
        var writes = 0
        XCTAssertTrue(fence.authorize(grantID:fence.grantID), "No timeout actor/task has revoked this fence")
        XCTAssertThrowsError(try ticket.perform { writes += 1 })
        XCTAssertEqual(writes,0); XCTAssertFalse(ticket.wasUsed)
    }

    func testIncompleteDrainCoalescesWaitersThenAllowsSuccessfulRetry() async throws {
        let controller = DrainController()
        let h = try Harness(drainOverride:{ await controller.drain() }); defer { h.remove() }
        let first = Task { await h.session.cancelAndDrain() }
        await controller.entered()
        let others = (0..<8).map { _ in Task { await h.session.cancelAndDrain() } }
        // Hold the actual publisher continuation while concurrent actor callers join.
        try await Task.sleep(for:.milliseconds(20))
        let callsBeforeRelease = await controller.calls
        XCTAssertEqual(callsBeforeRelease,1)
        await controller.release()
        let original = await first.value; XCTAssertEqual(original,.cleanupIncomplete)
        for task in others { let result = await task.value; XCTAssertEqual(result,.cleanupIncomplete) }
        let retry = await h.session.cancelAndDrain()
        XCTAssertEqual(retry,.settled)
        let callsAfterRetry = await controller.calls; XCTAssertEqual(callsAfterRetry,2)
        let again = await h.session.cancelAndDrain(); XCTAssertEqual(again,.settled)
        let callsAfterSuccess = await controller.calls; XCTAssertEqual(callsAfterSuccess,2)
    }

    func testNativeSymlinkRefusalIsPublishedWithoutContent() async throws {
        let h = try Harness(); defer { h.remove() }
        try FileManager.default.createSymbolicLink(at:h.directory.appendingPathComponent("link.txt"),withDestinationURL:h.directory.appendingPathComponent("a.txt"))
        try await h.session.submit(h.call("readFile",#"{"path":"link.txt"}"#))
        let output = String(decoding:try XCTUnwrap(h.metrics.outputs.first),as:UTF8.self)
        XCTAssertFalse(output.contains("second line")); XCTAssertEqual(h.metrics.handlerCount,1)
    }
}

private actor Gate {
    var opened = false
    var arrived = false
    var waits: [CheckedContinuation<Void,Never>] = []
    var observers: [CheckedContinuation<Void,Never>] = []
    func wait() async {
        arrived = true; observers.forEach{$0.resume()}; observers=[]
        if !opened { await withCheckedContinuation { waits.append($0) } }
    }
    func entered() async { if !arrived { await withCheckedContinuation { observers.append($0) } } }
    func release() { opened=true; waits.forEach{$0.resume()}; waits=[] }
}
private final class Metrics: @unchecked Sendable {
    private let lock=NSLock()
    private var handlers=0, phases=0
    private var values:[Data]=[]
    var handlerCount:Int { lock.withLock { handlers } }
    var phaseRefusals:Int { lock.withLock { phases } }
    var outputs:[Data] { lock.withLock { values } }
    func nativeOutput(_ index:Int) throws -> Data {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with:outputs[index]) as? [String:Any])
        let result = try XCTUnwrap(object["result"] as? [String:Any])
        let items = try XCTUnwrap(result["contentItems"] as? [[String:Any]])
        return Data(try XCTUnwrap(items.first?["text"] as? String).utf8)
    }
    func handler() { lock.withLock { handlers += 1 } }
    func phase() { lock.withLock { phases += 1 } }
    func output(_ data:Data) { lock.withLock { values.append(data) } }
}
private final class SubscriptionHistoryProbe: @unchecked Sendable {
    enum Failure: Equatable, CustomStringConvertible { case commit, resolve
        var description: String { self == .commit ? "commit" : "resolve" }
    }
    private let lock = NSLock()
    private var recordedStages: [String] = []
    private var recordedCallIDs: [String] = []
    private let failBegin: Bool
    let failReview: Bool
    private let failure: Failure?
    private var publicationObserver: (@Sendable (NativeChatToolPublicationStage) -> Void)?

    init(failBegin: Bool = false, failure: Failure? = nil, failReview: Bool = false) {
        self.failBegin = failBegin; self.failure = failure; self.failReview = failReview
    }
    var stages: [String] { lock.withLock { recordedStages } }
    var callIDs: [String] { lock.withLock { recordedCallIDs } }
    var onPublication: (@Sendable (NativeChatToolPublicationStage) -> Void)? {
        get { lock.withLock { publicationObserver } }
        set { lock.withLock { publicationObserver = newValue } }
    }

    func begin(_ call: NativeWorkspaceToolCall) throws {
        lock.withLock {
            recordedStages.append("begin:\(call.toolName)")
            recordedCallIDs.append(call.callID)
        }
        if failBegin { throw NativeChatToolHistoryCapture.storageFailure }
    }
    func commit(_ call: NativeWorkspaceToolCall, _ result: NativeWorkspaceToolResult, _ commandExecuted: Bool) throws {
        lock.withLock {
            recordedStages.append("commit:\(call.toolName):\(result.success):\(commandExecuted):\(result.output.contains("Fusion"))")
            recordedCallIDs.append(call.callID)
        }
        if failure == .commit { throw NativeChatToolHistoryCapture.storageFailure }
    }
    func resolve(_ callID: String, _ delivery: NativeChatToolDelivery) throws {
        lock.withLock {
            recordedStages.append("resolve:\(delivery.rawValue)")
            recordedCallIDs.append(callID)
        }
        if failure == .resolve { throw NativeChatToolHistoryCapture.storageFailure }
    }
    func notePublication(_ callID: String, _ stage: NativeChatToolPublicationStage) {
        let observer = lock.withLock { () -> (@Sendable (NativeChatToolPublicationStage) -> Void)? in
            recordedStages.append("publication:\(stage)")
            recordedCallIDs.append(callID)
            return publicationObserver
        }
        observer?(stage)
    }
    func prepareReview(_ call: NativeWorkspaceToolCall, _ request: NativeChatToolReviewRequest) throws -> NativeChatToolReview {
        lock.withLock {
            recordedStages.append("review:\(call.toolName)")
            recordedCallIDs.append(call.callID)
        }
        throw NativeChatToolHistoryCapture.storageFailure
    }
}
private final class SubscriptionOwnerFailureProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    var stages: [String] { lock.withLock { events } }
    func record(_ stage: String) { lock.withLock { events.append(stage) } }
}
private enum SubscriptionPublishMode: Equatable, Sendable { case normal, failBeforeWrite, failAfterWrite }
private struct Harness: Sendable {
    let directory:URL
    let host:NativeAgentWorkspaceHost
    let session:NativeSubscriptionToolSession
    let fence:NativeWorkspacePublicationFence
    let scope:NativeSubscriptionVendorScope
    let vendorSession:UUID
    let metrics:Metrics
    init(currentGate:Gate?=nil,handlerGate:Gate?=nil,prepareGate:Gate?=nil,publishGate:Gate?=nil,current:Bool=true,
         provider:NativeSubscriptionReadCapability.Provider = .codex,text:String = "Fusion 😀\nsecond line\n",testPhases:Bool=false,drainSuccess:Bool=true,drainOverride:(@Sendable () async -> Bool)?=nil,remaining:Duration = .seconds(30),tools:[String] = NativeAgentWorkspaceHost.advertisedToolNames,history:SubscriptionHistoryProbe?=nil,publishMode:SubscriptionPublishMode = .normal,workspaceCapability:NativeSubscriptionWorkspaceCapability = .reads,reviewRequest:NativeChatToolReviewRequest?=nil,ownerFailure:SubscriptionOwnerFailureProbe?=nil) throws {
        directory=URL(fileURLWithPath:"/private/tmp/fusion-subscription-host-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        try Data(text.utf8).write(to:directory.appendingPathComponent("a.txt"))
        let host=try NativeAgentWorkspaceHost(rootURL:directory, allowsEditing:reviewRequest != nil); self.host=host
        let metrics=Metrics(); self.metrics=metrics
        let configuration=try NativeWorkspaceConfiguration(grantID:host.grantID,tools:tools)
        let baseWorkspace=try NativeWorkspaceRunBinding(configuration:configuration) { call,context in
            metrics.handler()
            await handlerGate?.wait()
            if let reviewRequest {
                if let bridge = context.reviewBridge { _ = try? await bridge.prepare(call, reviewRequest) }
                return .init(success:false,output:"Synthetic review was refused")
            }
            if testPhases {
                for phase in [context.beginApproval,context.endApproval,context.beginExecution,context.endExecution] {
                    do { try await phase() } catch { metrics.phase() }
                }
            }
            return await host.execute(call)
        }
        let workspace: NativeWorkspaceRunBinding
        if let history {
            let review: NativeChatToolReviewBridge? = history.failReview ? .init(
                prepare: { call, request in try history.prepareReview(call, request) },
                decide: { _, _ in XCTFail("No review decision follows failed preparation") }) : nil
            workspace = baseWorkspace.withChatHistoryBridge(.init(
                begin: { call in try history.begin(call) },
                commit: { call, result, commandExecuted in try history.commit(call, result, commandExecuted) },
                resolve: { callID, delivery in try history.resolve(callID, delivery) },
                review: review,
                notePublication: { callID, stage in history.notePublication(callID, stage) }))
        } else { workspace = baseWorkspace }
        fence=workspace.publicationFence
        let publisher=NativeSubscriptionToolPublisher(prepare:{ identity,projection in
            await prepareGate?.wait()
            return try .encode(identity:identity,projection:projection)
        },publish:{ reply,admission in
            await publishGate?.wait()
            if publishMode == .failBeforeWrite { throw NativeSubscriptionToolError.invalidResult }
            try admission.perform { metrics.output(reply.bytes) }
            if publishMode == .failAfterWrite { throw NativeSubscriptionToolError.invalidResult }
        },cancelAndDrain:{
            ownerFailure?.record("drain")
            if let drainOverride { return await drainOverride() }
            return drainSuccess
        },historySaveFailed:{ ownerFailure?.record("owner") })
        vendorSession=UUID(); scope = provider == .codex ? .codex(session:vendorSession,thread:try .init("\u{e9}"),turn:try .init("turn")) : .claude(session:vendorSession)
        session=try NativeSubscriptionToolSession(binding:.init(requestID:UUID().uuidString,subscriptionConnectionID:UUID().uuidString,workspace:workspace,isCurrent:{ await currentGate?.wait(); return current }),scope:scope,
            capability:.init(provider:provider,verifiedVersion:provider == .codex ? NativeCodexProtocol.supportedVersion : "2.1.133",transfer:.init(frameBytes:4_194_304,replyBytesPerTurn:16_777_216,maximumProjectedTextUTF16Units:provider == .codex ? 2_097_152 : 500000),workspaceCapability:workspaceCapability),publisher:publisher,deadline:.init(remaining:remaining))
    }
    func call(_ name:String="readFile",_ json:String = #"{"path":"a.txt"}"#,callID:String?=nil,rpc:Int64?=nil) throws -> NativeSubscriptionVendorCall {
        let id=try NativeSubscriptionOpaqueID(callID ?? UUID().uuidString)
        let claude: Bool
        switch scope { case .claude: claude = true; case .codex: claude = false }
        return .init(identity:.init(scope:scope,rpc:rpc.map(NativeSubscriptionRPCID.integer) ?? .string(id),call:id,message:claude ? try .init("message") : nil,outerControl:claude ? id : nil),nativeToolName:name,argumentsJSON:Data(json.utf8))
    }
    func remove() { session.cancelAdmission(); try? FileManager.default.removeItem(at:directory) }
}

private actor DrainController {
    private(set) var calls = 0
    private let gate = Gate()
    func drain() async -> Bool { calls += 1; if calls == 1 { await gate.wait(); return false }; return true }
    func entered() async { await gate.entered() }
    func release() async { await gate.release() }
}
