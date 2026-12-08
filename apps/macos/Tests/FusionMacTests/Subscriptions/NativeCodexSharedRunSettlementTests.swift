import Darwin
import AppKit
import WebKit
import Foundation
import XCTest
@testable import FusionMac

/// Obligation typing and the unchanged text denial path. Concrete project
/// execution is covered below using NativeSharedWorkspaceFixture.
final class NativeCodexSharedRunSettlementTests: XCTestCase {

    // MARK: - Shared vendor obligation

    func testLegacyDrainCannotDischargeASharedObligation() async throws {
        let lock = try SharedLock()
        let registry = try lock.registry(admission: await mintedAdmission())

        registry.vendorDrained(true)
        registry.observeVendorCleanup(.settled)

        XCTAssertNotEqual(registry.cleanupState, .settled,
                          "a per-run drain must never settle a shared obligation")
        // The incorrect legacy call is recorded rather than silently ignored.
        XCTAssertEqual(registry.cleanupState, .ownershipUnknown)
    }

    func testLegacyDrainStillSettlesAProcessScopedObligation() throws {
        let lock = try SharedLock()
        let registry = try lock.registry(admission: nil)
        registry.closeRegistrationAfterHandlerJoin()

        registry.vendorDrained(true)

        XCTAssertEqual(registry.cleanupState, .settled, "legacy behaviour must be unchanged")
    }

    func testAPendingLegacyObservationOnASharedObligationIsInert() async throws {
        let lock = try SharedLock()
        let registry = try lock.registry(admission: await mintedAdmission())

        registry.vendorDrained(false)

        XCTAssertEqual(registry.cleanupState, .pending,
                       "a pending observation supplies no proof and records no fault")
    }

    func testTheRegistrationBarrierIsObservableAndRequiredSeparately() async throws {
        let lock = try SharedLock()
        let registry = try lock.registry(admission: await mintedAdmission())

        XCTAssertFalse(registry.registrationBarrierClosed)
        XCTAssertTrue(registry.nativeConfirmed,
                      "an empty registry reports confirmed even while registration is open")
        registry.closeRegistrationAfterHandlerJoin()
        XCTAssertTrue(registry.registrationBarrierClosed)
    }

    func testTextOnlyRunsKeepAnExplicitDenialPolicy() async throws {
        let h = SharedHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        try await h.bindThread(a, thread: "T-A")
        let baseline = h.wire.all.count

        await h.transport.consume(try Wire.serverRequest(id: "s1", thread: "T-A", call: "c1"))
        try await h.wire.waitForCount(baseline + 1)

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: h.wire.all[baseline])
                                       as? [String: Any])
        XCTAssertNotNil(object["error"], "text-only denial stays explicit and separate")
    }

    func testIOJoinWaitsForOriginalReplyObserverEvenAfterWriterReturned() async throws {
        let gate = SharedControllerReturnGate()
        defer { gate.release() }
        let h = SharedHarness(controllerDidReturnBody: { kind in
            if case .io = kind { await gate.hold() }
        })
        let run = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        try await h.bindThread(run, thread: "T-A")
        await h.transport.consume(try Wire.serverRequest(id: "held", thread: "T-A", call: "c"))
        try await gate.waitUntilHeld()
        XCTAssertEqual(h.writer.snapshot.jobs, 0, "the physical writer already returned")
        let firstReturned = SharedRetirementFlag(), secondReturned = SharedRetirementFlag()
        let first = Task {
            let result = await h.transport.sealAndJoinTransportIO()
            firstReturned.mark()
            return result
        }
        let second = Task {
            let result = await h.transport.sealAndJoinTransportIO()
            secondReturned.mark()
            return result
        }
        first.cancel()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(firstReturned.value)
        XCTAssertFalse(secondReturned.value)
        await assertThrowsAsync(try await h.transport.startThread(run), "sealed I/O cannot reopen admission")
        gate.release()
        let a = await first.value, b = await second.value
        XCTAssertTrue(a.belongs(to: h.writer)); XCTAssertTrue(b.belongs(to: h.writer))
        XCTAssertEqual(h.budget.snapshot.admittedRuns, 1, "I/O joining cannot retire a run")
    }

    func testReturningOrdinaryRPCRootsCannotSpendCleanupCapacity() async throws {
        let gate = SharedRPCMultiReturnGate()
        defer { gate.release() }
        let h = SharedHarness(controllerDidReturnBody: { kind in
            if case .rpc = kind { await gate.holdIfEnabled() }
        })
        let run = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        try await h.bindThread(run, thread: "T-A")
        gate.enable()
        let baseline = h.wire.all.count
        let requests = (0..<4).map { _ in Task { try await h.transport.accountRequest(.models()) } }
        try await h.wire.waitForCount(baseline + 4)
        for index in baseline..<(baseline + 4) {
            await h.transport.consume(try NativeCodexProtocol.encode([
                "id": h.wire.id(at: index), "result": ["data": []]]))
        }
        try await gate.waitForCount(4)
        XCTAssertEqual(h.budget.snapshot.ordinaryRPCs, 0)
        let issued = h.budget.snapshot.lastIssuedID
        do { _ = try await h.transport.accountRequest(.models()); XCTFail("returning ordinary roots are bounded") }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .busy) }
        XCTAssertEqual(h.budget.snapshot.lastIssuedID, issued, "refusal must precede RPC ID consumption")
        await h.transport.sealRun(run)
        let cleanupIndex = h.wire.all.count
        let cleanup = Task { try await h.transport.unsubscribe(run) }
        try await h.wire.waitForCount(cleanupIndex + 1)
        await h.transport.consume(try NativeCodexProtocol.encode([
            "id": h.wire.id(at: cleanupIndex), "result": ["status": "unsubscribed"]]))
        try await gate.waitForCount(5)
        let returned = SharedRetirementFlag()
        let retirement = Task {
            let result = try await h.transport.retire(run)
            returned.mark()
            return result
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(returned.value, "retirement must join original cleanup dispatch return")
        gate.release()
        for request in requests { _ = try await request.value }
        try await cleanup.value
        let receipt = try await retirement.value
        XCTAssertEqual(receipt.proof, .neverStarted)
    }

    /// Admissions exist only where a transport mints them.
    private func mintedAdmission() async throws -> NativeCodexRunNativeAdmission {
        let h = SharedHarness()
        let run = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        return try await h.transport.nativeAdmission(for: run)
    }

    private func assertThrowsAsync(_ expression: @autoclosure () async throws -> Void,
                                   _ message: String,
                                   file: StaticString = #filePath, line: UInt = #line) async {
        do { try await expression(); XCTFail(message, file: file, line: line) } catch {}
    }
}

/// One flock-backed account lease plus a fence, enough to build a registry.
private final class SharedLock {
    private let path = "/private/tmp/fusion-shared-run-settlement-" + UUID().uuidString
    private let descriptor: Int32
    let fence: NativeWorkspacePublicationFence

    init() throws {
        descriptor = Darwin.open(path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw NativeCodexTransportError.launchFailed
        }
        fence = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
    }

    deinit { Darwin.close(descriptor); try? FileManager.default.removeItem(atPath: path) }

    /// A shared obligation needs a real transport-minted admission; nothing in
    /// the tests can fabricate one.
    func registry(admission: NativeCodexRunNativeAdmission?) throws
        -> NativeSubscriptionCommandOwnership {
        try NativeSubscriptionCommandOwnership(
            lease: .codex(NativeCodexStateLease(descriptor)), publicationFence: fence,
            obligation: admission.map { .sharedRun($0) } ?? .processScoped)
    }
}

/// Minimal harness for the shared-run bridge. It reuses the four accepted
/// components and drives the transport directly, with no process or child.
private struct SharedHarness {
    let budget = NativeCodexMultiplexedRPCBudget()
    let events = EventLog()
    let wire: WireLog
    let writer: NativeCodexMultiplexedWriter
    let router: NativeCodexMultiplexedResponseRouter
    let bindings: NativeCodexMultiplexedBindings
    let transport: NativeCodexMultiplexedTransport

    init(nativeAccountLease: NativeCodexStateLease? = nil,
         controllerDidReturnBody: @escaping @Sendable (NativeCodexMultiplexedTransport.ControllerKind) async -> Void = { _ in }) {
        let log = WireLog(); wire = log
        writer = .init(write: { try log.write($0) })
        router = .init(budget: budget, writer: writer)
        bindings = .init(budget: budget)
        transport = .init(budget: budget, writer: writer, router: router, bindings: bindings,
            nativeAccountLease: nativeAccountLease, controllerDidReturnBody: controllerDidReturnBody)
    }

    func bindThread(_ run: NativeCodexMultiplexedRPCBudget.Run, thread: String) async throws {
        let baseline = wire.all.count
        let task = Task { try await transport.startThread(run) }
        try await wire.waitForCount(baseline + 1)
        let id = try wire.id(at: baseline)
        await transport.consume(try Wire.threadResult(id: id, thread: thread))
        try await task.value
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(String, NativeCodexTextEvent)] = []
    func completed(_ label: String) -> Bool {
        lock.withLock { entries.contains { entry in
            guard entry.0 == label else { return false }
            if case .completed = entry.1 { return true }; return false
        } }
    }
    func sink(_ label: String) -> @Sendable (NativeCodexTextEvent) -> Bool {
        { [self] event in lock.withLock { entries.append((label, event)) }; return true }
    }
}

private final class WireLog: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Data] = []
    var all: [Data] { lock.withLock { frames } }
    func write(_ data: Data) throws { lock.withLock { frames.append(data) } }
    func reply(_ id: String) -> [String: Any]? {
        all.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            .first { $0["id"] as? String == id }
    }
    func waitForReply(_ id: String) async throws -> [String: Any] {
        for _ in 0..<300 {
            if let reply = reply(id) { return reply }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NativeCodexTransportError.timedOut
    }
    func waitForCount(_ count: Int) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while all.count < count {
            guard ContinuousClock.now < deadline else {
                throw NativeCodexTransportError.timedOut
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    func id(at index: Int) throws -> Int {
        let object = try JSONSerialization.jsonObject(with: all[index]) as? [String: Any]
        guard let value = object?["id"] as? Int else { throw NativeCodexTransportError.malformedFrame }
        return value
    }
}

private enum Wire {
    static func threadResult(id: Int, thread: String, model: String = "m") throws -> Data {
        try NativeCodexProtocol.encode(["id": id, "result": [
            "thread": ["id": thread, "ephemeral": true], "model": model,
            "approvalPolicy": "never", "runtimeWorkspaceRoots": [],
            "sandbox": ["type": "readOnly", "networkAccess": false]]])
    }
    static func serverRequest(id: String, thread: String, call: String) throws -> Data {
        try NativeCodexProtocol.encode(["id": id, "method": "tool/call",
            "params": ["threadId": thread, "callId": call]])
    }
}

#if DEBUG
@MainActor
final class NativeCodexConcreteSharedWorkspaceTests: XCTestCase {
    typealias Run = NativeCodexMultiplexedRPCBudget.Run

    func testScriptedCodexProviderUsesSharedTransportAndExactVisibleBrowser() async throws {
        let page = LocalPreviewSession(paneID: UUID())
        defer { page.tearDown() }
        let url = URL(string: "http://localhost/subscription-fixture")!
        page.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        page.webView.loadHTMLString("<html><body><label>Query<input value='existing'></label></body></html>", baseURL: url)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while page.webView.isLoading || page.webView.url != url || page.browserAuthority.documentID == nil {
            guard ContinuousClock.now < deadline else { throw NativeBrowserAuthority.Failure.unavailable }
            try await Task.sleep(for: .milliseconds(20))
        }
        try page.allowBrowserAgentOnCurrentSite()
        let browser = try NativeBrowserRunBinding(session: page)
        defer { browser.cancel() }
        let account = try NativeFixtureAccount(), h = SharedHarness(nativeAccountLease: account.lease)
        let project = try await NativeSharedWorkspaceFixture()
        defer { project.cleanUp() }
        let run = try await admit(project, label: "Browser", h: h, lease: account.lease, browser: browser)
        try await start(run, label: "Browser", h: h)
        func item(_ name: String, id: String, arguments: [String: Any]) -> [String: Any] {
            ["id": id, "type": "dynamicToolCall", "tool": "fusion_" + name, "namespace": "fusion",
             "arguments": arguments, "status": "inProgress", "contentItems": NSNull(), "success": NSNull()]
        }
        func request(_ item: [String: Any], rpc: String) async throws -> [String: Any] {
            await h.transport.consume(try notification("item/started", label: "Browser", fields: ["item": item]))
            await h.transport.consume(try NativeCodexProtocol.encode(["id": rpc, "method": "item/tool/call", "params": [
                "threadId": "T-Browser", "turnId": "U-Browser", "callId": item["id"]!, "tool": item["tool"]!,
                "namespace": "fusion", "arguments": item["arguments"]!]]))
            return try await h.wire.waitForReply(rpc)
        }
        let snapshotItem = item("browser_snapshot", id: "snapshot", arguments: [:])
        let snapshotReply = try await request(snapshotItem, rpc: "snapshot-rpc")
        let result = try XCTUnwrap(snapshotReply["result"] as? [String: Any])
        let blocks = try XCTUnwrap(result["contentItems"] as? [[String: Any]])
        let snapshot = try JSONDecoder().decode(NativeBrowserDOMSnapshot.self, from: Data(try XCTUnwrap(blocks.first?["text"] as? String).utf8))
        var completedSnapshot = snapshotItem
        completedSnapshot["status"] = "completed"; completedSnapshot["success"] = result["success"]
        completedSnapshot["contentItems"] = result["contentItems"]
        await h.transport.consume(try notification("item/completed", label: "Browser", fields: ["item": completedSnapshot]))
        let field = try XCTUnwrap(snapshot.controls.first { $0.name == "Query" })
        let typeItem = item("browser_type", id: "typed", arguments: ["documentId": snapshot.documentID, "ref": field.ref, "text": "scripted replacement"])
        let typed = try await request(typeItem, rpc: "type-rpc")
        XCTAssertEqual((typed["result"] as? [String: Any])?["success"] as? Bool, true)
        try await complete(label: "Browser", reply: typed, h: h, suppliedItem: typeItem)
        let receipt = try await h.transport.retireNative(run)
        XCTAssertEqual(receipt.proof, .vendorTerminal)
        let final = try await page.webView.evaluateJavaScript("document.querySelector('input').value") as? String
        XCTAssertEqual(final, "scripted replacement")
        XCTAssertTrue(h.budget.snapshot.isAccountingIdle)
        XCTAssertTrue(account.lease.isHeld)
    }

    func testTwoActualProjectsReadIdenticalPathsAndRetireWithoutReleasingAccountLease() async throws {
        let account = try NativeFixtureAccount(), h = SharedHarness(nativeAccountLease: account.lease)
        let a = try await NativeSharedWorkspaceFixture(), b = try await NativeSharedWorkspaceFixture()
        defer { a.cleanUp(); b.cleanUp() }
        try Data("project A".utf8).write(to: a.root.appendingPathComponent("same.txt"))
        try Data("project B".utf8).write(to: b.root.appendingPathComponent("same.txt"))
        let ra = try await admit(a, label: "A", h: h, lease: account.lease)
        let rb = try await admit(b, label: "B", h: h, lease: account.lease)
        try await start(ra, label: "A", h: h)
        try await start(rb, label: "B", h: h)
        try await read(label: "A", h: h)
        try await read(label: "B", h: h)
        let ar = try await h.wire.waitForReply("rpc-A"), br = try await h.wire.waitForReply("rpc-B")
        XCTAssertEqual(try receiptText(ar), "project A")
        XCTAssertEqual(try receiptText(br), "project B")
        try await complete(label: "A", reply: ar, h: h)
        try await complete(label: "B", reply: br, h: h)
        let receiptA = try await h.transport.retireNative(ra)
        let receiptB = try await h.transport.retireNative(rb)
        XCTAssertEqual(receiptA.proof, .vendorTerminal)
        XCTAssertEqual(receiptB.proof, .vendorTerminal)
        XCTAssertTrue(h.budget.snapshot.isAccountingIdle)
        XCTAssertTrue(account.lease.isHeld, "a run receipt is not physical account shutdown")
    }

    func testConcurrentAndRepeatedNativeRetirementPreservesOriginalReceipt() async throws {
        let account = try NativeFixtureAccount(), h = SharedHarness(nativeAccountLease: account.lease)
        let project = try await NativeSharedWorkspaceFixture()
        defer { project.cleanUp() }
        try Data("original project".utf8).write(to: project.root.appendingPathComponent("same.txt"))
        let run = try await admit(project, label: "A", h: h, lease: account.lease)
        try await start(run, label: "A", h: h)
        try await read(label: "A", h: h)
        let reply = try await h.wire.waitForReply("rpc-A")
        XCTAssertEqual(try receiptText(reply), "original project")
        try await complete(label: "A", reply: reply, h: h)
        let receipts = try await withThrowingTaskGroup(of: NativeCodexMultiplexedRunReceipt.self) { group in
            for _ in 0..<16 { group.addTask { try await h.transport.retireNative(run) } }
            var result: [NativeCodexMultiplexedRunReceipt] = []
            for try await receipt in group { result.append(receipt) }
            return result
        }
        let original = try XCTUnwrap(receipts.first)
        let repeated = try await h.transport.retireNative(run)
        let connection = await h.transport.connectionID
        for receipt in receipts + [repeated] {
            XCTAssertTrue(receipt.admissionIdentity === original.admissionIdentity)
            XCTAssertTrue(receipt.identifies(run, connection: connection))
            XCTAssertEqual(receipt.proof, .vendorTerminal)
            XCTAssertEqual(receipt.encounteredWriteFailure, original.encounteredWriteFailure)
        }
        XCTAssertEqual(receipts.count, 16)
        XCTAssertTrue(h.budget.snapshot.isAccountingIdle)
        XCTAssertTrue(account.lease.isHeld)
    }

    func testPreAckNativeFramesWaitForExactTurnAcknowledgement() async throws {
        let account = try NativeFixtureAccount(), h = SharedHarness(nativeAccountLease: account.lease)
        let project = try await NativeSharedWorkspaceFixture()
        defer { project.cleanUp() }
        try Data("early".utf8).write(to: project.root.appendingPathComponent("same.txt"))
        let run = try await admit(project, label: "A", h: h, lease: account.lease)
        try await h.bindThread(run, thread: "T-A")
        let index = h.wire.all.count
        let startup = Task { try await h.transport.startTurn(run, prompt: "read same.txt") }
        try await h.wire.waitForCount(index + 1)
        let started = try notification("turn/started", label: "A", fields: ["turn": ["id":"U-A", "status":"inProgress"]])
        await h.transport.consume(started)
        try await read(label: "A", h: h)
        XCTAssertNil(h.wire.reply("rpc-A"), "unconfirmed turn cannot run or reply")
        await h.transport.consume(try NativeCodexProtocol.encode(["id":h.wire.id(at:index), "result":["turn":["id":"U-A", "status":"inProgress"]]]))
        try await startup.value
        let reply = try await h.wire.waitForReply("rpc-A")
        XCTAssertEqual(try receiptText(reply), "early")
        try await complete(label: "A", reply: reply, h: h)
        _ = try await h.transport.retireNative(run)
    }

    func testForeignTurnCannotReadAndDoesNotCloseSibling() async throws {
        let account = try NativeFixtureAccount(), h = SharedHarness(nativeAccountLease: account.lease)
        let a = try await NativeSharedWorkspaceFixture(), b = try await NativeSharedWorkspaceFixture()
        defer { a.cleanUp(); b.cleanUp() }
        try Data("B survives".utf8).write(to: b.root.appendingPathComponent("same.txt"))
        let ra = try await admit(a, label: "A", h: h, lease: account.lease)
        let rb = try await admit(b, label: "B", h: h, lease: account.lease)
        try await start(ra, label: "A", h: h); try await start(rb, label: "B", h: h)
        await h.transport.consume(try NativeCodexProtocol.encode(["id":"foreign", "method":"item/tool/call", "params":["threadId":"T-A", "turnId":"U-B", "callId":"tool-A", "tool":"fusion_readFile", "namespace":"fusion", "arguments":["path":"same.txt"]]]))
        XCTAssertFalse(h.budget.isRunOpen(ra))
        XCTAssertTrue(h.budget.isRunOpen(rb))
        let failure = await h.transport.failure
        XCTAssertNil(failure)
        XCTAssertNil(h.wire.reply("foreign"))
        try await read(label: "B", h: h)
        let reply = try await h.wire.waitForReply("rpc-B")
        XCTAssertEqual(try receiptText(reply), "B survives")
        try await complete(label: "B", reply: reply, h: h)
        _ = try await h.transport.retireNative(rb)
        // A lacks a vendor terminal. Its reservation intentionally remains held.
        do { _ = try await h.transport.retireNative(ra); XCTFail("foreign call cannot prove vendor settlement") } catch {}
    }

    func testEveryPreAckTerminalStatusPreservesSiblingWithOpaqueSummaryAfterAck() async throws {
        for status in ["completed", "interrupted", "failed"] {
            let account = try NativeFixtureAccount(), h = SharedHarness(nativeAccountLease: account.lease)
            let a = try await NativeSharedWorkspaceFixture(), b = try await NativeSharedWorkspaceFixture()
            defer { a.cleanUp(); b.cleanUp() }
            try Data(("sibling " + status).utf8).write(to:b.root.appendingPathComponent("same.txt"))
            let ra = try await admit(a, label:"A", h:h, lease:account.lease)
            let rb = try await admit(b, label:"B", h:h, lease:account.lease)
            try await h.bindThread(ra, thread:"T-A")
            try await start(rb, label:"B", h:h)
            let index = h.wire.all.count
            let startup = Task { try await h.transport.startTurn(ra, prompt:"answer briefly") }
            try await h.wire.waitForCount(index + 1)
            await h.transport.consume(try notification("turn/started", label:"A", fields:["turn":["id":"U-A","status":"inProgress"]]))
            if status == "completed" {
                await h.transport.consume(try notification("item/started", label:"A", fields:["item":["id":"early-agent","type":"agentMessage","text":""]]))
                await h.transport.consume(try notification("item/agentMessage/delta", label:"A", fields:["itemId":"early-agent","delta":"early done"]))
                let item = ["id":"early-agent","type":"agentMessage","text":"early done"]
                await h.transport.consume(try notification("item/completed", label:"A", fields:["item":item]))
            }
            await h.transport.consume(try notification("turn/completed", label:"A", fields:["turn":["id":"U-A","status":status,"itemsView":"future","items":["opaqueSummary":true]]]))
            let earlyFailure = await h.transport.failure
            XCTAssertNil(earlyFailure, status)
            XCTAssertTrue(h.budget.isRunOpen(rb), status)
            XCTAssertFalse(h.events.completed("A"), "terminal must wait for exact ACK")
            await h.transport.consume(try NativeCodexProtocol.encode(["id":h.wire.id(at:index),"result":["turn":["id":"U-A","status":"inProgress"]]]))
            try await startup.value
            try await read(label:"B", h:h)
            let reply = try await h.wire.waitForReply("rpc-B")
            XCTAssertEqual(try receiptText(reply), "sibling " + status)
            try await complete(label:"B", reply:reply, h:h)
            _ = try await h.transport.retireNative(rb)
            let receipt = try await h.transport.retireNative(ra)
            XCTAssertEqual(receipt.proof, .vendorTerminal)
            XCTAssertTrue(h.budget.snapshot.isAccountingIdle)
        }
    }

    func testStoppedOrRejectedStartupRetiresOnBufferedOrLateTerminalWithoutNativeExecution() async throws {
        for (terminalBeforeAck, badCall) in [(true, false), (false, false), (true, true)] {
            let account = try NativeFixtureAccount(), h = SharedHarness(nativeAccountLease:account.lease)
            let a = try await NativeSharedWorkspaceFixture(), b = try await NativeSharedWorkspaceFixture()
            defer { a.cleanUp(); b.cleanUp() }
            let calls = NativeFixtureCallCounter()
            let observed = a.binding.observingResults { _, _ in calls.record() }
            try Data("must not read".utf8).write(to:a.root.appendingPathComponent("same.txt"))
            try Data("B remains available".utf8).write(to:b.root.appendingPathComponent("same.txt"))
            let ra = try await admit(a, label:"A", h:h, lease:account.lease, workspaceBinding:observed)
            let rb = try await admit(b, label:"B", h:h, lease:account.lease)
            try await h.bindThread(ra, thread:"T-A")
            try await start(rb, label:"B", h:h)
            let index = h.wire.all.count
            let startup = Task { try await h.transport.startTurn(ra, prompt:"read same.txt") }
            try await h.wire.waitForCount(index + 1)
            await h.transport.consume(try notification("turn/started", label:"A", fields:["turn":["id":"U-A","status":"inProgress"]]))
            try await read(label:"A", h:h, turnOverride:badCall ? "wrong-turn" : nil)
            if !badCall { await h.transport.sealRun(ra) }
            let terminal = try notification("turn/completed", label:"A", fields:["turn":["id":"U-A","status":"interrupted","items":[]]])
            if terminalBeforeAck { await h.transport.consume(terminal) }
            await h.transport.consume(try NativeCodexProtocol.encode(["id":h.wire.id(at:index),"result":["turn":["id":"U-A","status":"inProgress"]]]))
            try await startup.value
            if !terminalBeforeAck { await h.transport.consume(terminal) }
            let receipt = try await h.transport.retireNative(ra)
            XCTAssertEqual(receipt.proof, .vendorTerminal)
            XCTAssertEqual(calls.count, 0)
            XCTAssertNil(h.wire.reply("rpc-A"))
            XCTAssertTrue(h.budget.isRunOpen(rb))
            try await read(label:"B", h:h)
            let reply = try await h.wire.waitForReply("rpc-B")
            XCTAssertEqual(try receiptText(reply), "B remains available")
            try await complete(label:"B", reply:reply, h:h)
            _ = try await h.transport.retireNative(rb)
            XCTAssertTrue(h.budget.snapshot.isAccountingIdle)
            XCTAssertTrue(account.lease.isHeld)
        }
    }

    func testDuplicateNativeAuthorityRefusedButFreshSameProjectGrantRemainsIndependent() async throws {
        let account = try NativeFixtureAccount(), h = SharedHarness(nativeAccountLease:account.lease)
        let project = try await NativeSharedWorkspaceFixture()
        defer { project.cleanUp() }
        try Data("same project".utf8).write(to:project.root.appendingPathComponent("same.txt"))
        let sharedBudget = try NativeSubscriptionRunBudget(remaining:.seconds(30), onExpiry:{})
        let ra = try await admit(project, label:"A", h:h, lease:account.lease, suppliedBudget:sharedBudget)
        do {
            _ = try await admit(project, label:"alias-fence", h:h, lease:account.lease)
            XCTFail("same live publication fence cannot belong to two native runs")
        } catch {}
        let host = project.host
        let fresh = try NativeWorkspaceRunBinding(configuration:project.binding.configuration) { call, _ in
            await host.execute(call)
        }
        do {
            _ = try await admit(project, label:"alias-budget", h:h, lease:account.lease,
                                workspaceBinding:fresh, suppliedBudget:sharedBudget)
            XCTFail("same live budget cannot belong to two native runs")
        } catch {}
        XCTAssertEqual(h.budget.snapshot.admittedRuns, 1)
        let rb = try await admit(project, label:"B", h:h, lease:account.lease, workspaceBinding:fresh)
        _ = try await h.transport.retireNative(ra)
        XCTAssertTrue(h.budget.isRunOpen(rb))
        XCTAssertTrue(fresh.publicationFence.authorize(grantID:host.grantID))
        try await start(rb, label:"B", h:h)
        try await read(label:"B", h:h)
        let reply = try await h.wire.waitForReply("rpc-B")
        XCTAssertEqual(try receiptText(reply), "same project")
        try await complete(label:"B", reply:reply, h:h)
        _ = try await h.transport.retireNative(rb)
        XCTAssertTrue(h.budget.snapshot.isAccountingIdle)
    }

    func testStoppedCommandRetainsItsOriginalNativeHandleWhileSiblingCompletes() async throws {
        let account = try NativeFixtureAccount(), h = SharedHarness(nativeAccountLease: account.lease)
        let a = try await NativeSharedWorkspaceFixture(), b = try await NativeSharedWorkspaceFixture()
        let control = NativeAgentCommandSettlementTestControl()
        await a.commands.setSettlementTestControl(control)
        defer { control.releaseNativeSettlement(); a.cleanUp(); b.cleanUp() }
        try Data("sibling".utf8).write(to: b.root.appendingPathComponent("same.txt"))
        let ra = try await admit(a, label: "A", h: h, lease: account.lease, commands: true)
        let rb = try await admit(b, label: "B", h: h, lease: account.lease)
        try await start(ra, label: "A", h: h); try await start(rb, label: "B", h: h)
        let args = ["path":".", "command":"printf held > held.txt"]
        await h.transport.consume(try notification("item/started", label:"A", fields:["item":["id":"command", "type":"dynamicToolCall", "tool":"fusion_runCommand", "namespace":"fusion", "arguments":args, "status":"inProgress", "contentItems":NSNull(), "success":NSNull()]]))
        await h.transport.consume(try NativeCodexProtocol.encode(["id":"command-rpc", "method":"item/tool/call", "params":["threadId":"T-A", "turnId":"U-A", "callId":"command", "tool":"fusion_runCommand", "namespace":"fusion", "arguments":args]]))
        try await a.approve()
        for _ in 0..<300 {
            if FileManager.default.fileExists(atPath:a.root.appendingPathComponent("held.txt").path) { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        XCTAssertEqual(try String(contentsOf:a.root.appendingPathComponent("held.txt"), encoding:.utf8), "held")
        XCTAssertTrue(a.store.isApplying)
        XCTAssertEqual(a.releases, 0)
        try await read(label:"B", h:h)
        let reply = try await h.wire.waitForReply("rpc-B")
        try await complete(label:"B", reply:reply, h:h)
        _ = try await h.transport.retireNative(rb)
        await h.transport.sealRun(ra)
        await h.transport.consume(try notification("turn/completed", label:"A", fields:["turn":["id":"U-A", "status":"interrupted", "items":[]]]))
        do { _ = try await h.transport.retireNative(ra); XCTFail("held original native handle cannot retire") } catch {}
        XCTAssertFalse(h.budget.snapshot.isAccountingIdle)
        XCTAssertTrue(a.store.isApplying); XCTAssertEqual(a.releases, 0)
        XCTAssertTrue(account.lease.isHeld)
        control.releaseNativeSettlement()
        for _ in 0..<300 {
            if !a.store.isApplying { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        let receipt = try await h.transport.retireNative(ra)
        XCTAssertEqual(receipt.proof, .vendorTerminal)
        XCTAssertTrue(h.budget.snapshot.isAccountingIdle)
        XCTAssertEqual(a.releases, 1)
        XCTAssertTrue(account.lease.isHeld)
        XCTAssertNil(h.wire.reply("command-rpc"), "Stop cannot publish a late command reply")
    }

    func testAccountMismatchRefusesBeforeReservingAndStoppedUnstartedRunCanRetire() async throws {
        let account = try NativeFixtureAccount(), h = SharedHarness(nativeAccountLease: account.lease)
        let project = try await NativeSharedWorkspaceFixture()
        defer { project.cleanUp() }
        do {
            _ = try await admit(project, label: "A", h: h, lease: account.lease, connection: UUID())
            XCTFail("wrong account connection must be refused")
        } catch {}
        XCTAssertTrue(h.budget.snapshot.isAccountingIdle)
        let otherAccount = try NativeFixtureAccount()
        do {
            _ = try await admit(project, label: "A", h: h, lease: otherAccount.lease)
            XCTFail("borrowed connection UUID cannot substitute a sibling account lease")
        } catch {}
        XCTAssertTrue(h.budget.snapshot.isAccountingIdle)
        let run = try await admit(project, label: "A", h: h, lease: account.lease)
        let receipt = try await h.transport.retireNative(run)
        XCTAssertEqual(receipt.proof, .neverStarted)
        let repeated = try await h.transport.retireNative(run)
        XCTAssertTrue(repeated.admissionIdentity === receipt.admissionIdentity)
        XCTAssertEqual(repeated.proof, .neverStarted)
        XCTAssertFalse(project.binding.publicationFence.authorize(grantID: project.host.grantID))
        XCTAssertTrue(account.lease.isHeld)
    }

    func testIOJoinDoesNotWaitForNativeTerminalButRetirementStillDoes() async throws {
        let gate = SharedControllerReturnGate()
        let account = try NativeFixtureAccount()
        let h = SharedHarness(nativeAccountLease: account.lease, controllerDidReturnBody: { kind in
            if case .nativeTerminal = kind { await gate.hold() }
        })
        let project = try await NativeSharedWorkspaceFixture()
        defer { gate.release(); project.cleanUp() }
        try Data("original".utf8).write(to: project.root.appendingPathComponent("same.txt"))
        let run = try await admit(project, label: "A", h: h, lease: account.lease)
        try await start(run, label: "A", h: h)
        try await read(label: "A", h: h)
        let reply = try await h.wire.waitForReply("rpc-A")
        XCTAssertEqual(try receiptText(reply), "original")
        try await complete(label: "A", reply: reply, h: h)
        try await gate.waitUntilHeld()
        let ioFinished = expectation(description: "I/O join excludes native terminal")
        let io = Task {
            let result = await h.transport.sealAndJoinTransportIO()
            ioFinished.fulfill()
            return result
        }
        await fulfillment(of: [ioFinished], timeout: 2)
        // Release on failure as well, so a regression does not strand the suite.
        if !gate.isHeld { XCTFail("native terminal was not held") }
        let returned = SharedRetirementFlag()
        let retirement = Task {
            let receipt = try await h.transport.retireNative(run)
            returned.mark()
            return receipt
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(returned.value, "ordinary retirement must still join native terminal")
        XCTAssertTrue(account.lease.isHeld)
        gate.release()
        let writes = await io.value
        XCTAssertTrue(writes.belongs(to: h.writer))
        let receipt = try await retirement.value
        XCTAssertEqual(receipt.proof, .vendorTerminal)
        XCTAssertTrue(account.lease.isHeld, "I/O/run settlement cannot release shared account")
    }

    private func admit(_ fixture: NativeSharedWorkspaceFixture, label: String, h: SharedHarness,
                       lease: NativeCodexStateLease, connection: UUID? = nil, commands: Bool = false,
                       workspaceBinding: NativeWorkspaceRunBinding? = nil,
                       suppliedBudget: NativeSubscriptionRunBudget? = nil, browser: NativeBrowserRunBinding? = nil) async throws -> Run {
        let connectionID = await h.transport.connectionID
        let workspaceBinding = workspaceBinding ?? fixture.binding
        let binding = NativeSubscriptionRunBinding(requestID: UUID().uuidString,
            subscriptionConnectionID: (connection ?? connectionID).uuidString,
            workspace: workspaceBinding, browser: browser, isCurrent: { true })
        let capability = try NativeSubscriptionReadCapability(provider: .codex, verifiedVersion: NativeCodexProtocol.supportedVersion,
            transfer: .init(frameBytes: 4_194_304, replyBytesPerTurn: 16_777_216, maximumProjectedTextUTF16Units: 2_097_152), workspaceCapability: commands ? .reviewedCommands : .reads)
        let runBudget = try suppliedBudget ?? NativeSubscriptionRunBudget(remaining: .seconds(30), onExpiry: { workspaceBinding.publicationFence.revoke() })
        return try await h.transport.admit(model: "m", deliver: h.events.sink(label),
            serverRequests: .native(.init(binding: binding, capability: capability, runBudget: runBudget, lease: lease)))
    }

    private func start(_ run: Run, label: String, h: SharedHarness) async throws {
        try await h.bindThread(run, thread: "T-" + label)
        let index = h.wire.all.count
        let startup = Task { try await h.transport.startTurn(run, prompt: "read same.txt") }
        try await h.wire.waitForCount(index + 1)
        await h.transport.consume(try NativeCodexProtocol.encode(["id":h.wire.id(at:index), "result":["turn":["id":"U-"+label, "status":"inProgress"]]]))
        try await startup.value
        await h.transport.consume(try notification("turn/started", label: label, fields: ["turn":["id":"U-"+label, "status":"inProgress"]]))
    }

    private func read(label: String, h: SharedHarness, turnOverride: String? = nil) async throws {
        await h.transport.consume(try notification("item/started", label: label, fields: ["item":tool(label:label)]))
        await h.transport.consume(try NativeCodexProtocol.encode(["id":"rpc-"+label, "method":"item/tool/call", "params":["threadId":"T-"+label, "turnId":turnOverride ?? "U-"+label, "callId":"tool-"+label, "tool":"fusion_readFile", "namespace":"fusion", "arguments":["path":"same.txt"]]]))
    }

    private func complete(label: String, reply: [String: Any], h: SharedHarness, suppliedItem: [String: Any]? = nil) async throws {
        let result = try XCTUnwrap(reply["result"] as? [String:Any])
        var item = suppliedItem ?? tool(label:label)
        item["status"] = "completed"; item["success"] = true; item["contentItems"] = result["contentItems"]
        await h.transport.consume(try notification("item/completed", label:label, fields:["item":item]))
        await h.transport.consume(try notification("item/started", label:label, fields:["item":["id":"agent-"+label,"type":"agentMessage","text":""]]))
        await h.transport.consume(try notification("item/agentMessage/delta", label:label, fields:["itemId":"agent-"+label,"delta":"done"]))
        let agent = ["id":"agent-"+label,"type":"agentMessage","text":"done"]
        await h.transport.consume(try notification("item/completed", label:label, fields:["item":agent]))
        await h.transport.consume(try notification("turn/completed", label:label, fields:["turn":["id":"U-"+label,"status":"completed","itemsView":"summary","items":[agent]]]))
        for _ in 0..<300 {
            if h.events.completed(label) { return }
            try await Task.sleep(for:.milliseconds(10))
        }
        XCTFail("native terminal never completed")
    }

    private func tool(label:String) -> [String:Any] {
        ["id":"tool-"+label,"type":"dynamicToolCall","tool":"fusion_readFile","namespace":"fusion","arguments":["path":"same.txt"],"status":"inProgress","contentItems":NSNull(),"success":NSNull()]
    }
    private func notification(_ method: String, label: String, fields: [String:Any]) throws -> Data {
        var fields = fields; fields["threadId"]="T-"+label; fields["turnId"]="U-"+label
        return try NativeCodexProtocol.encode(["method":method,"params":fields])
    }
    private func receiptText(_ reply:[String:Any]) throws -> String {
        let result = try XCTUnwrap(reply["result"] as? [String:Any])
        let content = try XCTUnwrap(result["contentItems"] as? [[String:Any]])
        let text = try XCTUnwrap(content.first?["text"] as? String)
        let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(text.utf8)) as? [String:Any])
        return try XCTUnwrap(receipt["text"] as? String)
    }
}

private final class NativeFixtureCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func record() { lock.withLock { value += 1 } }
}

private final class NativeFixtureAccount {
    private let path = "/private/tmp/fusion-native-shared-account-" + UUID().uuidString
    let lease: NativeCodexStateLease
    init() throws {
        let fd = Darwin.open(path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NativeCodexTransportError.launchFailed }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(fd); throw NativeCodexTransportError.launchFailed }
        lease = NativeCodexStateLease(fd)
    }
    deinit { try? FileManager.default.removeItem(atPath:path) }
}
#endif

private final class SharedControllerReturnGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    var isHeld: Bool { lock.withLock { entered && !released } }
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
            if isHeld { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NativeCodexTransportError.timedOut
    }
}
private final class SharedRetirementFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var returned = false
    var value: Bool { lock.withLock { returned } }
    func mark() { lock.withLock { returned = true } }
}

private final class SharedRPCMultiReturnGate: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = false, released = false
    private var entered = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func enable() { lock.withLock { enabled = true } }
    func holdIfEnabled() async {
        await withCheckedContinuation { continuation in
            let resume = lock.withLock {
                if !enabled || released { return true }
                entered += 1; waiters.append(continuation)
                return false
            }
            if resume { continuation.resume() }
        }
    }
    func release() {
        let values = lock.withLock {
            released = true
            let old = waiters; waiters = []
            return old
        }
        values.forEach { $0.resume() }
    }
    func waitForCount(_ count: Int) async throws {
        for _ in 0..<300 {
            if lock.withLock({ entered >= count }) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NativeCodexTransportError.timedOut
    }
}
