import AppKit
import Foundation
import FusionCore
import WebKit
import XCTest
@testable import FusionMac

@MainActor
final class NativeBrowserProcessTests: XCTestCase {
    func testAuthenticatedProcessUsesNativeSnapshotIdentityForClickAndFreshSnapshot() async throws {
        let session = try await loadedSession()
        defer { session.tearDown() }
        let binding = try NativeBrowserRunBinding(session: session)
        defer { binding.cancel() }
        let fixture = try BrowserProcessFixture(mode: "success")
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try NativeRuntimeGenerateRequest(requestID: "browser-process-success", prompt: "Inspect and increment",
            provider: .developerDefault, timeout: .seconds(8), browserBinding: binding)
        let prepared = try prepare(request, supervisor: supervisor, fixture: fixture)
        var events: [NativeRuntimeEvent] = []
        for try await event in prepared.events() { events.append(event) }
        XCTAssertEqual(events, [
            .accepted,
            .toolActivity(toolName: "browser_snapshot", path: "https://example.com"),
            .toolActivity(toolName: "browser_click", path: "https://example.com"),
            .toolActivity(toolName: "browser_snapshot", path: "https://example.com"),
            .toolActivity(toolName: "browser_wait", path: "https://example.com"),
            .delta("Browser verified: Counter 1"),
            .completed(text: "Browser verified: Counter 1", finishReason: "stop", usage: nil),
        ])
        let audit = try fixture.receipt("verified")
        let firstText = try XCTUnwrap(audit["firstText"] as? String)
        let freshText = try XCTUnwrap(audit["freshText"] as? String)
        XCTAssertTrue(firstText.contains("Counter 0"))
        XCTAssertTrue(firstText.contains("Increment"))
        XCTAssertTrue(freshText.contains("Counter 1"))
        XCTAssertTrue(freshText.contains("Increment"))
        XCTAssertEqual(audit["clickDocumentID"] as? String, audit["snapshotDocumentID"] as? String)
        XCTAssertEqual(audit["clickRef"] as? String, audit["snapshotRef"] as? String)
        XCTAssertEqual(audit["waitStatus"] as? String, "matched")
        XCTAssertEqual(audit["waitDocumentID"] as? String, audit["freshDocumentID"] as? String)
        XCTAssertEqual(audit["freshDocumentID"] as? String, session.browserAuthority.documentID?.uuidString.lowercased())
        XCTAssertNotEqual(audit["freshDocumentID"] as? String, audit["snapshotDocumentID"] as? String)
        let actual = try await session.webView.evaluateJavaScript("document.getElementById('counter').textContent") as? String
        XCTAssertEqual(actual, "Counter 1")
        try await Self.requireSettled(prepared, mode: .finish)
    }

    func testMissingBrowserCapabilityRefusesBeforeGenerateIsSubmitted() async throws {
        let session = try await loadedSession()
        defer { session.tearDown() }
        let binding = try NativeBrowserRunBinding(session: session)
        defer { binding.cancel() }
        let fixture = try BrowserProcessFixture(mode: "missing-browser-capability")
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try NativeRuntimeGenerateRequest(requestID: "browser-missing-capability", prompt: "Inspect",
            provider: .developerDefault, timeout: .seconds(8), browserBinding: binding)
        let prepared = try prepare(request, supervisor: supervisor, fixture: fixture)
        var events: [NativeRuntimeEvent] = []
        do {
            for try await event in prepared.events() { events.append(event) }
            XCTFail("Browser request admitted without the advertised capability")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities) }
        XCTAssertTrue(events.isEmpty)
        try await Self.requireSettled(prepared, mode: .finish)
        XCTAssertTrue(fixture.exists("ready"))
        XCTAssertFalse(fixture.exists("generate"), "The child received generation before browser capability admission")
    }

    func testUnrequestedBrowserCallFailsBeforeNativeToolDispatch() async throws {
        let fixture = try BrowserProcessFixture(mode: "unrequested-browser")
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try NativeRuntimeGenerateRequest(requestID: "browser-unrequested", prompt: "Text only",
            provider: .developerDefault, timeout: .seconds(8))
        let prepared = try prepare(request, supervisor: supervisor, fixture: fixture)
        var events: [NativeRuntimeEvent] = []
        do {
            for try await event in prepared.events() { events.append(event) }
            XCTFail("Unrequested browser call was accepted")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities) }
        XCTAssertEqual(events, [.accepted])
        try await Self.requireSettled(prepared, mode: .finish)
        XCTAssertTrue(fixture.exists("generate"))
        XCTAssertFalse(fixture.exists("browser-result"))
    }

    func testLegacyTextHandshakeWithoutBrowserCapabilityStillCompletesAndSettles() async throws {
        let fixture = try BrowserProcessFixture(mode: "text")
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try NativeRuntimeGenerateRequest(requestID: "browser-old-text", prompt: "Text only",
            provider: .developerDefault, timeout: .seconds(8))
        let prepared = try prepare(request, supervisor: supervisor, fixture: fixture)
        var events: [NativeRuntimeEvent] = []
        for try await event in prepared.events() { events.append(event) }
        XCTAssertEqual(events, [.accepted, .delta("Text remains available"),
            .completed(text: "Text remains available", finishReason: "stop", usage: nil)])
        try await Self.requireSettled(prepared, mode: .finish)
        XCTAssertTrue(fixture.exists("generate"))
    }

    func testFailedWorkspaceDeliveryPreventsMixedBrowserDispatch() async throws {
        try await assertMixedBrowserDispatch(deliverySucceeds: false)
    }

    func testSuccessfulWorkspaceDeliveryPrecedesMixedBrowserDispatch() async throws {
        try await assertMixedBrowserDispatch(deliverySucceeds: true)
    }

    func testBrowserIntentSaveFailurePreventsDispatch() async throws {
        try await assertBrowserHistoryFailure(stage: "begin")
    }

    func testBrowserOutcomeSaveFailurePreventsPublication() async throws {
        try await assertBrowserHistoryFailure(stage: "commit")
    }

    func testBrowserDeliverySaveFailurePreventsNextNativeEffect() async throws {
        try await assertBrowserHistoryFailure(stage: "resolve")
    }

    func testBrowserOnlyHistoryPersistsFullReceiptsAndReopensWithoutReplay() async throws {
        let session = try await loadedSession(extraText: String(repeating: "retained browser observation ", count: 200))
        defer { session.tearDown() }
        let historyFixture = try ProjectDirectoryFixture()
        defer { try? historyFixture.remove() }
        let profileStore = NativeDeviceProfileStore(rootURL: historyFixture.root)
        let profile = try await profileStore.bootstrap()
        let storage = NativeChatFolderThreadStorage(rootURL: historyFixture.root, owner: profile)
        let library = NativeChatLibraryService(ownerID: profile, profile: profileStore, storage: storage)
        await library.load()
        let thread = try await library.createThread()
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
            selectionGeneration: 1, requestID: "browser-history-durable")
        try library.reserveRun(owner)
        _ = try await library.beginExecution(prompt: "Inspect", userMessageID: UUID(), assistantMessageID: UUID(),
            provider: .developerDefault, owner: owner)
        let browser = try NativeBrowserRunBinding(session: session)
        defer { browser.cancel() }
        let request = try NativeRuntimeGenerateRequest(requestID: owner.requestID, prompt: "Inspect",
            provider: .developerDefault, timeout: .seconds(8), browserBinding: browser)
            .withBrowserChatHistoryBridge(NativeBrowserChatHistoryCapture.bridge(library: library, owner: owner))
        XCTAssertNil(request.workspace)
        let fixture = try BrowserProcessFixture(mode: "success")
        let prepared = try prepare(request, supervisor: NativeRuntimeProcessSupervisor(locator: fixture.locator), fixture: fixture)
        for try await _ in prepared.events() { }
        try await Self.requireSettled(prepared, mode: .finish)
        let durable = try await savedThread(root: historyFixture.root, owner: profile, id: thread.id)
        let records = try XCTUnwrap(durable.toolHistory?.records)
        XCTAssertEqual(records.map(\.toolName), ["browser_snapshot", "browser_click", "browser_snapshot", "browser_wait"])
        XCTAssertTrue(records.allSatisfy { $0.delivery == .delivered && $0.relativePath == nil && $0.review == nil })
        let output = try XCTUnwrap(records.first?.outcome?.output)
        XCTAssertGreaterThan(output.excerpt.utf8.count, 2_048)
        XCTAssertEqual(output.excerpt.utf8.count, output.totalByteCount)
        XCTAssertFalse(output.isTruncated)
        let snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.excerpt.utf8)) as? [String: Any])
        XCTAssertTrue((snapshot["text"] as? String)?.contains("retained browser observation") == true)
        let replay = try ProjectDirectoryFixture()
        defer { try? replay.remove() }
        try FileManager.default.copyItem(at: historyFixture.root.appendingPathComponent("chats-v2"),
            to: replay.root.appendingPathComponent("chats-v2"))
        let reopened = NativeChatLibraryService(ownerID: profile, profile: profileStore,
            storage: NativeChatFolderThreadStorage(rootURL: replay.root, owner: profile))
        await reopened.load()
        try await reopened.hydrateFolderThread(thread.id)
        XCTAssertEqual(reopened.thread(id: thread.id)?.toolHistory?.records, records)
        XCTAssertTrue(fixture.exists("verified"))
    }

    func testStopAfterBrowserOutcomeCommitRetainsFactWithoutPublishing() async throws {
        let session = try await loadedSession()
        defer { session.tearDown() }
        let historyFixture = try ProjectDirectoryFixture()
        defer { try? historyFixture.remove() }
        let profileStore = NativeDeviceProfileStore(rootURL: historyFixture.root)
        let profile = try await profileStore.bootstrap()
        let storage = NativeChatFolderThreadStorage(rootURL: historyFixture.root, owner: profile)
        let library = NativeChatLibraryService(ownerID: profile, profile: profileStore, storage: storage)
        await library.load()
        let thread = try await library.createThread()
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
            selectionGeneration: 1, requestID: "browser-history-stop")
        try library.reserveRun(owner)
        _ = try await library.beginExecution(prompt: "Inspect", userMessageID: UUID(), assistantMessageID: UUID(),
            provider: .developerDefault, owner: owner)
        let saved = expectation(description: "Browser outcome durable before Stop")
        let gate = BrowserHistoryDeliveryGate(started: saved)
        defer { gate.release(succeeds: false) }
        let history = NativeBrowserChatHistoryCapture.bridge(library: library, owner: owner)
        let browser = try NativeBrowserRunBinding(session: session).withChatHistoryBridge(.init(
            begin: history.begin, commit: { call, result in
                try await history.commit(call, result)
                try await gate.wait()
            }, resolve: history.resolve))
        defer { browser.cancel() }
        let fixture = try BrowserProcessFixture(mode: "success")
        let request = try NativeRuntimeGenerateRequest(requestID: owner.requestID, prompt: "Inspect",
            provider: .developerDefault, timeout: .seconds(8), browserBinding: browser)
        let prepared = try prepare(request, supervisor: NativeRuntimeProcessSupervisor(locator: fixture.locator), fixture: fixture)
        let collection = Task { () -> NativeRuntimeError? in
            do { for try await _ in prepared.events() { }; return nil }
            catch { return error as? NativeRuntimeError }
        }
        await fulfillment(of: [saved], timeout: 3)
        let held = try await savedThread(root: historyFixture.root, owner: profile, id: thread.id)
        let before = try XCTUnwrap(held.toolHistory?.records.first)
        XCTAssertNotNil(before.outcome)
        XCTAssertEqual(before.delivery, .pending)
        let terminal = try library.prepareTerminalExecution(owner: owner, status: .cancelled)
        prepared.requestCancellation()
        let error = await collection.value
        XCTAssertEqual(error, .cancelled)
        gate.release(succeeds: true)
        _ = try await terminal.value
        try await Self.requireSettled(prepared, mode: .finish)
        let durable = try await savedThread(root: historyFixture.root, owner: profile, id: thread.id)
        let after = try XCTUnwrap(durable.toolHistory?.records.first)
        XCTAssertEqual(after.outcome, before.outcome)
        XCTAssertTrue([NativeChatToolDelivery.pending, .notDelivered].contains(after.delivery))
        let counter = try await session.webView.evaluateJavaScript("document.getElementById('counter').textContent") as? String
        XCTAssertEqual(counter, "Counter 0")
        XCTAssertFalse(fixture.exists("verified"))
    }

    func testFailedBrowserDeliveryPreventsMixedWorkspaceDispatch() async throws {
        let session = try await loadedSession()
        defer { session.tearDown() }
        session.performAgentReload = { _ in nil }
        let deliveryStarted = expectation(description: "Browser delivery save started")
        let workspaceAdmitted = expectation(description: "Workspace request reached supervisor")
        let gate = BrowserHistoryDeliveryGate(started: deliveryStarted)
        defer { gate.release(succeeds: false) }
        let browser = try NativeBrowserRunBinding(session: session).withChatHistoryBridge(.init(
            begin: { _ in }, commit: { _, _ in }, resolve: { _, delivery in
                XCTAssertEqual(delivery, .delivered)
                try await gate.wait()
            }))
        defer { browser.cancel() }
        let calls = BrowserHistoryTrace(failing: "")
        let config = try NativeWorkspaceConfiguration(
            grantID: "12345678-1234-1234-1234-123456789abc", tools: ["listDirectory"])
        let workspace = try NativeWorkspaceRunBinding(configuration: config) { _, _ in
            try? await calls.record("workspace")
            return .init(success: true, output: "[]")
        }
        let fixture = try BrowserProcessFixture(mode: "mixed-history")
        let request = try NativeRuntimeGenerateRequest(requestID: "browser-history-mixed", prompt: "Inspect",
            provider: .developerDefault, timeout: .seconds(8), workspace: config, browserBinding: browser)
        let prepared = try prepare(request, supervisor: NativeRuntimeProcessSupervisor(locator: fixture.locator),
            fixture: fixture, workspaceBinding: workspace)
        let collection = Task { () -> NativeRuntimeError? in
            do {
                for try await event in prepared.events() {
                    if case .workspaceToolActivity = event { workspaceAdmitted.fulfill() }
                }
                return nil
            } catch { return error as? NativeRuntimeError }
        }
        await fulfillment(of: [deliveryStarted, workspaceAdmitted], timeout: 3)
        XCTAssertTrue(calls.stages.isEmpty)
        gate.release(succeeds: false)
        let error = await collection.value
        XCTAssertEqual(error, NativeChatToolHistoryCapture.storageFailure)
        try await Self.requireSettled(prepared, mode: .finish)
        XCTAssertTrue(calls.stages.isEmpty)
        XCTAssertFalse(fixture.exists("mixed-browser-result"))
    }

    func testDeferredBrowserTabEffectRunsAfterDeliveryBeforeNextCall() async throws {
        try await assertDeferredTabEffect(failing: "")
    }

    func testDeferredBrowserTabEffectIsDiscardedWhenOutcomeSaveFails() async throws {
        try await assertDeferredTabEffect(failing: "commit:browser_tabs")
    }

    func testDeferredBrowserTabEffectIsDiscardedWhenDeliverySaveFails() async throws {
        try await assertDeferredTabEffect(failing: "resolve:browser_tabs")
    }

    private func assertDeferredTabEffect(failing: String) async throws {
        let session = try await loadedSession()
        defer { session.tearDown() }
        let trace = BrowserHistoryTrace(failing: failing)
        session.performBrowserTabAction = { _, _, _ in
            .init(output: "", afterDelivery: { try? trace.record("effect") })
        }
        let browser = try NativeBrowserRunBinding(session: session).withChatHistoryBridge(.init(
            begin: { call in
                await trace.bind(call)
                try await trace.record("begin:" + call.toolName)
            }, commit: { call, _ in try await trace.record("commit:" + call.toolName) },
            resolve: { callID, _ in try await trace.resolve(callID) }))
        defer { browser.cancel() }
        let fixture = try BrowserProcessFixture(mode: "history-tab")
        let request = try NativeRuntimeGenerateRequest(requestID: "deferred-tab-" + UUID().uuidString.lowercased(),
            prompt: "Inspect", provider: .developerDefault, timeout: .seconds(8), browserBinding: browser)
        let prepared = try prepare(request, supervisor: NativeRuntimeProcessSupervisor(locator: fixture.locator), fixture: fixture)
        do {
            for try await _ in prepared.events() { }
            XCTAssertTrue(failing.isEmpty)
        } catch {
            XCTAssertFalse(failing.isEmpty)
            XCTAssertEqual(error as? NativeRuntimeError, NativeChatToolHistoryCapture.storageFailure)
        }
        try await Self.requireSettled(prepared, mode: .finish)
        if failing.isEmpty {
            XCTAssertEqual(trace.stages, ["begin:browser_snapshot", "commit:browser_snapshot", "resolve:browser_snapshot",
                "begin:browser_tabs", "commit:browser_tabs", "resolve:browser_tabs", "effect",
                "begin:browser_snapshot", "commit:browser_snapshot", "resolve:browser_snapshot"])
        } else {
            XCTAssertFalse(trace.stages.contains("effect"))
            XCTAssertEqual(trace.stages.filter { $0 == "begin:browser_snapshot" }.count, 1)
        }
    }

    private func assertBrowserHistoryFailure(stage: String) async throws {
        let session = try await loadedSession()
        defer { session.tearDown() }
        let trace = BrowserHistoryTrace(failing: stage)
        let browser = try NativeBrowserRunBinding(session: session).withChatHistoryBridge(.init(
            begin: { _ in try await trace.record("begin") },
            commit: { _, _ in try await trace.record("commit") },
            resolve: { _, delivery in
                XCTAssertEqual(delivery, .delivered)
                try await trace.record("resolve")
            }))
        defer { browser.cancel() }
        let fixture = try BrowserProcessFixture(mode: "success")
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try NativeRuntimeGenerateRequest(requestID: "browser-history-failure-" + stage,
            prompt: "Inspect", provider: .developerDefault, timeout: .seconds(8), browserBinding: browser)
        let prepared = try prepare(request, supervisor: supervisor, fixture: fixture)
        do {
            for try await _ in prepared.events() { }
            XCTFail("A failed browser history save must stop the run")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, NativeChatToolHistoryCapture.storageFailure) }
        try await Self.requireSettled(prepared, mode: .finish)
        XCTAssertEqual(trace.stages, stage == "begin" ? ["begin"] : stage == "commit" ? ["begin", "commit"] : ["begin", "commit", "resolve"])
        let counter = try await session.webView.evaluateJavaScript("document.getElementById('counter').textContent") as? String
        XCTAssertEqual(counter, "Counter 0", "The next native click cannot run after a history failure")
        XCTAssertFalse(fixture.exists("verified"))
    }

    private func assertMixedBrowserDispatch(deliverySucceeds: Bool) async throws {
        let session = try await loadedSession()
        defer { session.tearDown() }
        let browser = try NativeBrowserRunBinding(session: session)
        defer { browser.cancel() }
        let deliveryStarted = expectation(description: "workspace delivery save started")
        let browserAdmitted = expectation(description: "mixed browser call reached supervisor")
        let dispatchedWhileHeld = expectation(description: "browser must not dispatch while delivery is held")
        dispatchedWhileHeld.isInverted = true
        let gate = BrowserHistoryDeliveryGate(started: deliveryStarted)
        defer { gate.release(succeeds: false) }
        var browserHandlerCalls = 0
        session.performAgentReload = { _ in
            browserHandlerCalls += 1
            if !gate.released { dispatchedWhileHeld.fulfill() }
            XCTAssertTrue(gate.released && deliverySucceeds,
                          "Native browser dispatch requires successful delivery settlement")
            // Existing native seam: retain all grant/document checks, but do
            // not perform a network reload in this disposable fixture.
            return nil
        }
        let config = try NativeWorkspaceConfiguration(
            grantID: "12345678-1234-1234-1234-123456789abc", tools: ["listDirectory"])
        let workspace = try NativeWorkspaceRunBinding(configuration: config) { _, _ in
            .init(success: true, output: "[]")
        }.withChatHistoryBridge(.init(begin: { _ in }, commit: { _, _, _ in }, resolve: { _, delivery in
            XCTAssertEqual(delivery, .delivered)
            try await gate.wait()
        }))
        let fixture = try BrowserProcessFixture(mode: "mixed-history")
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try NativeRuntimeGenerateRequest(requestID: "mixed-browser-history", prompt: "Inspect",
            provider: .developerDefault, timeout: .seconds(8), workspace: config, browserBinding: browser)
        let prepared = try prepare(request, supervisor: supervisor, fixture: fixture, workspaceBinding: workspace)
        let collection = Task { @MainActor () -> Result<[NativeRuntimeEvent], Error> in
            do {
                var events: [NativeRuntimeEvent] = []
                for try await event in prepared.events() {
                    events.append(event)
                    if case .toolActivity(toolName: "browser_reload", path: _) = event { browserAdmitted.fulfill() }
                }
                return .success(events)
            } catch { return .failure(error) }
        }
        await fulfillment(of: [deliveryStarted, browserAdmitted], timeout: 3)
        XCTAssertFalse(gate.released)
        XCTAssertEqual(browserHandlerCalls, 0)
        // Admission is positively observed before this bounded negative check.
        // The gate stays held throughout; no sleep decides when persistence ends.
        await fulfillment(of: [dispatchedWhileHeld], timeout: 0.2)
        XCTAssertEqual(browserHandlerCalls, 0)
        gate.release(succeeds: deliverySucceeds)
        let result = await collection.value
        if deliverySucceeds {
            let events = try result.get()
            XCTAssertTrue(events.contains(.completed(text: "mixed complete", finishReason: "stop", usage: nil)))
        } else {
            switch result {
            case .success: XCTFail("Failed delivery must fail the mixed run")
            case .failure(let error):
                XCTAssertEqual(error as? NativeRuntimeError, NativeChatToolHistoryCapture.storageFailure)
            }
        }
        try await Self.requireSettled(prepared, mode: .finish)
        XCTAssertEqual(browserHandlerCalls, deliverySucceeds ? 1 : 0)
        XCTAssertEqual(fixture.exists("mixed-browser-result"), deliverySucceeds)
    }

    private func savedThread(root: URL, owner: LocalProfileID, id: UUID) async throws -> NativeChatThreadRecord {
        let disk = NativeChatFolderStore(rootURL: root, ownerID: owner)
        let head = try await disk.metadata(threadID: id)
        let page = try await disk.page(threadID: id)
        return try NativeChatFolderThreadStorage.project(head, page.records)
    }

    private func prepare(_ request: NativeRuntimeGenerateRequest, supervisor: NativeRuntimeProcessSupervisor,
                         fixture: BrowserProcessFixture,
                         workspaceBinding: NativeWorkspaceRunBinding? = nil) throws -> NativePreparedRuntimeRun {
        let prepared = try supervisor.prepareRun(for: request, toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: workspaceBinding)
        addTeardownBlock {
            prepared.requestCancellation()
            // Retain fixture evidence if exact native cleanup cannot prove settlement.
            try await Self.requireSettled(prepared, mode: .cancel)
            XCTAssertTrue(prepared.acknowledgeCleanup())
            fixture.remove()
        }
        return prepared
    }

    private nonisolated static func requireSettled(_ prepared: NativePreparedRuntimeRun,
                                                  mode: NativeRuntimeCleanupMode) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            let state = await prepared.cleanup(mode)
            if state == .settled { return }
            guard state == .pending else {
                XCTFail("Exact process cleanup did not settle: \(state)")
                throw BrowserProcessFixtureFailure.cleanupUnsettled
            }
            guard ContinuousClock.now < deadline else {
                XCTFail("Exact process cleanup remained pending")
                throw BrowserProcessFixtureFailure.cleanupUnsettled
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func loadedSession(extraText: String = "") async throws -> LocalPreviewSession {
        let session = LocalPreviewSession(paneID: UUID())
        let page = URL(string: "https://example.com/process-fixture")!
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        session.webView.loadHTMLString("""
            <!doctype html><html><head><title>Process fixture</title></head><body>
            <main id="counter">Counter 0</main><button aria-label="Increment"
            onclick="counter.textContent='Counter 1'">Increment</button><p>\(extraText)</p></body></html>
            """, baseURL: page)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.webView.isLoading || session.webView.url != page || session.browserAuthority.documentID == nil {
            guard ContinuousClock.now < deadline else {
                session.tearDown()
                throw BrowserProcessFixtureFailure.pageDidNotSettle
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        do { try session.allowBrowserAgentOnCurrentSite() }
        catch { session.tearDown(); throw error }
        return session
    }
}

@MainActor
private final class BrowserHistoryDeliveryGate {
    private let started: XCTestExpectation
    private var continuation: CheckedContinuation<Void, Error>?
    private var resolution: Bool?
    var released: Bool { resolution != nil }

    init(started: XCTestExpectation) { self.started = started }

    func wait() async throws {
        started.fulfill()
        try await withCheckedThrowingContinuation { continuation in
            if let resolution {
                if resolution { continuation.resume() }
                else { continuation.resume(throwing: NativeChatToolHistoryCapture.storageFailure) }
            } else {
                self.continuation = continuation
            }
        }
    }

    func release(succeeds: Bool) {
        guard resolution == nil else { return }
        resolution = succeeds
        guard let continuation else { return }
        self.continuation = nil
        if succeeds { continuation.resume() }
        else { continuation.resume(throwing: NativeChatToolHistoryCapture.storageFailure) }
    }
}

private enum BrowserProcessFixtureFailure: Error { case cleanupUnsettled, pageDidNotSettle }

private struct BrowserProcessFixture: Sendable {
    let directory: URL
    let script: URL
    let mode: String

    init(mode: String) throws {
        self.mode = mode
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("fusion-browser-process-\(UUID().uuidString)")
        script = directory.appendingPathComponent("fixture.py")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(Self.source.utf8).write(to: script, options: .atomic)
    }
    var locator: StaticNativeRuntimeExecutableLocator {
        .init(location: .init(executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: [script.path, mode, directory.path]))
    }
    func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) }
    func receipt(_ name: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent(name))) as? [String: Any])
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }

    private static let source = #"""
import base64, hashlib, hmac, json, os, re, signal, sys, uuid

# Hard bound even if the parent never starts or completes cleanup.
signal.alarm(12)
mode, root = sys.argv[1:3]
PROTOCOL, VERSION = "fusion.native-runtime", 3

def mark(name, value=True):
    path = os.path.join(root, name)
    with open(path + ".tmp", "x") as output:
        json.dump(value, output, separators=(",", ":"))
        output.flush()
        os.fsync(output.fileno())
    os.replace(path + ".tmp", path)

def b64(value):
    return base64.urlsafe_b64encode(value).decode("ascii").rstrip("=")

def unb64(value):
    return base64.urlsafe_b64decode(value + "=" * ((4 - len(value) % 4) % 4))

def digest(key, value):
    return hmac.new(key, value.encode("utf-8"), hashlib.sha256).digest()

def emit(value):
    sys.stdout.write(json.dumps(value, separators=(",", ":")) + "\n")
    sys.stdout.flush()

secret = unb64(os.environ.pop("FUSION_NATIVE_RUNTIME_BOOTSTRAP_SECRET"))
child_nonce = b64(bytes(range(32)))
emit({"protocol": PROTOCOL, "version": VERSION, "type": "challenge", "algorithm": "HMAC-SHA256", "childNonce": child_nonce})
auth = json.loads(sys.stdin.readline())
assert auth["protocol"] == PROTOCOL and auth["version"] == VERSION and auth["type"] == "authenticate"
client_nonce = auth["clientNonce"]
assert hmac.compare_digest(auth["proof"], b64(digest(secret, f"{PROTOCOL}|{VERSION}|client-auth|{auth['requestId']}|{child_nonce}|{client_nonce}")))
prk = hmac.new(f"{child_nonce}|{client_nonce}".encode(), secret, hashlib.sha256).digest()
session_key = hmac.new(prk, f"{PROTOCOL}|{VERSION}|session-key".encode() + b"\x01", hashlib.sha256).digest()
session_id = b64(digest(session_key, f"{PROTOCOL}|{VERSION}|session-id"))
response_sequence = 0
request_sequence = 0

def send(payload):
    global response_sequence
    response_sequence += 1
    encoded = b64(json.dumps(payload, separators=(",", ":")).encode())
    emit({"protocol": PROTOCOL, "version": VERSION, "type": "response", "sessionId": session_id,
          "sequence": response_sequence, "payload": encoded,
          "mac": b64(digest(session_key, f"{PROTOCOL}|{VERSION}|response|{session_id}|{response_sequence}|{encoded}"))})

def receive():
    global request_sequence
    line = sys.stdin.readline()
    if not line:
        sys.exit(0)
    frame = json.loads(line)
    request_sequence += 1
    assert frame["protocol"] == PROTOCOL and frame["version"] == VERSION and frame["type"] == "request"
    assert frame["sessionId"] == session_id and frame["sequence"] == request_sequence
    assert hmac.compare_digest(frame["mac"], b64(digest(session_key, f"{PROTOCOL}|{VERSION}|request|{session_id}|{request_sequence}|{frame['payload']}")))
    return json.loads(unb64(frame["payload"]))

capabilities = {
    "generate": True, "cancel": True, "tools": True, "filesystem": False,
    "toolNames": ["proposeNativeFile"],
    "fileProposals": {"version": 1, "modes": ["create", "replace"], "maximumTextUTF8Bytes": 16384, "maximumProposalsPerTurn": 1},
    "workspaceTools": {"version": 6, "maximumFileUTF8Bytes": 262144, "maximumFragmentUTF8Bytes": 16384,
        "maximumReadContextUTF8BytesPerTurn": 1048576, "maximumResultUTF8BytesPerTurn": 8388608, "maximumFrameBytes": 4194304,
        "approvalToolNames": ["createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath", "runCommand"],
        "toolNames": ["listDirectory", "readFile", "readFileRange", "searchFiles", "createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath", "runCommand"],
        "maximumResultUTF8Bytes": 2097152, "maximumCallsPerTurn": 96, "maximumApprovalWaitMs": 600000, "maximumExecutionWaitMs": 605000},
}
if mode not in ("missing-browser-capability", "text"):
    capabilities["browserTools"] = {"version": 1, "toolNames": ["browser_snapshot", "browser_click", "browser_fill", "browser_select_option", "browser_navigate", "browser_scroll", "browser_navigate_back", "browser_navigate_forward", "browser_reload", "browser_wait", "browser_drag", "browser_fill_form", "browser_find", "browser_handle_dialog", "browser_hover", "browser_mouse_wheel", "browser_press_key", "browser_resize", "browser_tabs", "browser_take_screenshot", "browser_type", "browser_wait_for", "browser_upload"],
        "maximumResultUTF8Bytes": 65536, "maximumResultUTF8BytesPerTurn": 524288, "maximumCallsPerTurn": 48}
mark("ready")
send({"type": "ready", "requestId": auth["requestId"], "sessionId": session_id, "capabilities": capabilities})
request = receive()
assert request["type"] == "generate"
mark("generate")
request_id = request["requestId"]
send({"type": "accepted", "requestId": request_id})

if mode == "text":
    assert "browser" not in request and "workspace" not in request
    send({"type": "delta", "requestId": request_id, "text": "Text remains available"})
    send({"type": "result", "requestId": request_id, "text": "Text remains available", "finishReason": "stop"})
    sys.exit(0)

if mode == "missing-browser-capability":
    sys.exit(20)

if mode == "unrequested-browser":
    assert "browser" not in request
    send({"type": "browser-tool-call", "requestId": request_id, "callId": str(uuid.uuid4()),
          "grantId": str(uuid.uuid4()), "toolName": "browser_snapshot", "arguments": {}})
    response = receive()
    if response["type"] == "browser-tool-result":
        mark("browser-result")
    sys.exit(0)

browser = request["browser"]
assert set(browser) == {"version", "grantId", "origin", "tools"}
assert browser["version"] == 1 and browser["origin"] == "https://example.com"
assert browser["tools"] == ["browser_snapshot", "browser_click", "browser_fill", "browser_select_option", "browser_navigate", "browser_scroll", "browser_navigate_back", "browser_navigate_forward", "browser_reload", "browser_wait", "browser_drag", "browser_fill_form", "browser_find", "browser_handle_dialog", "browser_hover", "browser_mouse_wheel", "browser_press_key", "browser_resize", "browser_tabs", "browser_take_screenshot", "browser_type", "browser_wait_for", "browser_upload"]
assert ("workspace" in request) == (mode == "mixed-history")

def call(tool, arguments):
    call_id = str(uuid.uuid4())
    send({"type": "browser-tool-call", "requestId": request_id, "callId": call_id,
          "grantId": browser["grantId"], "toolName": tool, "arguments": arguments})
    result = receive()
    assert set(result) == {"type", "requestId", "callId", "grantId", "success", "output"}
    assert result["type"] == "browser-tool-result" and result["requestId"] == request_id
    assert result["callId"] == call_id and result["grantId"] == browser["grantId"] and result["success"] is True
    assert len(result["output"].encode()) <= 65536
    return json.loads(result["output"])

first = call("browser_snapshot", {})
assert first["origin"] == browser["origin"] and "Counter 0" in first["text"]
assert re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", first["documentId"])
control = next(control for control in first["controls"] if control["name"] == "Increment")
if mode == "history-tab":
    scheduled = call("browser_tabs", {"documentId": first["documentId"], "action": "new", "url": "https://example.com/new"})
    assert scheduled["status"] == "scheduled"
    mark("tab-result")
    call("browser_snapshot", {})
    send({"type": "result", "requestId": request_id, "text": "tab complete", "finishReason": "stop"})
    sys.exit(0)

if mode == "mixed-history":
    workspace = request["workspace"]
    assert workspace["tools"] == ["listDirectory"]
    workspace_call_id = str(uuid.uuid4())
    send({"type": "tool-call", "requestId": request_id, "callId": workspace_call_id,
          "grantId": workspace["grantId"], "toolName": "listDirectory", "arguments": {"path": "."}})
    workspace_result = receive()
    assert workspace_result["type"] == "tool-result" and workspace_result["requestId"] == request_id
    assert workspace_result["callId"] == workspace_call_id and workspace_result["grantId"] == workspace["grantId"]
    assert workspace_result["success"] is True
    reload_id = str(uuid.uuid4())
    send({"type": "browser-tool-call", "requestId": request_id, "callId": reload_id,
          "grantId": browser["grantId"], "toolName": "browser_reload", "arguments": {"documentId": first["documentId"]}})
    reloaded = receive()
    assert reloaded["type"] == "browser-tool-result" and reloaded["requestId"] == request_id
    assert reloaded["callId"] == reload_id and reloaded["grantId"] == browser["grantId"]
    # The native reload seam returns nil intentionally; success here means the
    # dispatch ordering was preserved, not that a browser navigation occurred.
    assert reloaded["success"] is False
    mark("mixed-browser-result")
    send({"type": "result", "requestId": request_id, "text": "mixed complete", "finishReason": "stop"})
    sys.exit(0)

clicked = call("browser_click", {"documentId": first["documentId"], "ref": control["ref"]})
assert clicked == {"status": "submitted", "documentId": first["documentId"], "ref": control["ref"], "navigationMayFollow": True}
fresh = call("browser_snapshot", {})
assert fresh["documentId"] != first["documentId"] and "Counter 1" in fresh["text"]
waited = call("browser_wait", {"documentId": fresh["documentId"], "text": "Counter 1", "timeoutMs": 1000})
assert waited == {"status": "matched", "documentId": fresh["documentId"], "inspectAgain": True}
mark("verified", {"firstText": first["text"], "freshText": fresh["text"],
    "snapshotDocumentID": first["documentId"], "freshDocumentID": fresh["documentId"], "clickDocumentID": clicked["documentId"],
    "snapshotRef": control["ref"], "clickRef": clicked["ref"],
    "waitStatus": waited["status"], "waitDocumentID": waited["documentId"]})
send({"type": "delta", "requestId": request_id, "text": "Browser verified: Counter 1"})
send({"type": "result", "requestId": request_id, "text": "Browser verified: Counter 1", "finishReason": "stop"})
"""#
}

@MainActor
private final class BrowserHistoryTrace {
    let failing: String
    var stages: [String] = []
    private var names: [String: String] = [:]
    func bind(_ call: NativeBrowserToolCall) { names[call.callID] = call.toolName }
    func resolve(_ callID: String) throws { try record("resolve:" + (names[callID] ?? "unknown")) }
    init(failing: String) { self.failing = failing }
    func record(_ stage: String) throws {
        stages.append(stage)
        if stage == failing { throw NativeChatToolHistoryCapture.storageFailure }
    }
}
