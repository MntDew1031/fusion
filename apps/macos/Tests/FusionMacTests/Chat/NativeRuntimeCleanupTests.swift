import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeRuntimeCleanupTests: XCTestCase {
    private let grantID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

    func testCancelledStreamAndVoidCancelDoNotSettleCancellationResistantHandler() async throws {
        let fixture = try NativeCleanupPythonFixture(mode: .heldToolCall)
        let locator = NativeCleanupSequenceLocator([fixture.location])
        let supervisor = NativeRuntimeProcessSupervisor(locator: locator)
        let request = try workspaceRequest("held-handler")
        let ticket = try supervisor.reserveRun(requestID: request.requestID)
        let handler = NativeCleanupHandlerGate()
        let stream = NativeCleanupStreamProbe()
        addTeardownBlock {
            await handler.release(.init(success: false, output: "cancelled"))
            try? fixture.releaseChild()
            _ = await ticket.cleanup(.cancel)
            defer { fixture.removeIfSuccessful() }
            try await fixture.waitForLifetimeRelease()
        }

        let producer = Task {
            do {
                for try await event in supervisor.events(for: request, ticket: ticket, toolHandler: { _, _ in
                    await handler.wait()
                }) {
                    await stream.record(event)
                }
                await stream.finish(error: nil)
            } catch {
                await stream.finish(error: error as? NativeRuntimeError)
            }
        }

        _ = try await fixture.waitForEvent(.toolCall)
        try await handler.waitUntilEntered()
        try await fixture.assertSignalUnblocked(SIGTERM)

        // The legacy Void API ends publication but is not cleanup evidence.
        await supervisor.cancel(requestID: request.requestID)
        try await stream.waitUntilFinished()
        await producer.value
        let cancelledError = await stream.error
        XCTAssertEqual(cancelledError, .cancelled)
        try await handler.waitUntilCancellationObserved()
        XCTAssertFalse(ticket.acknowledgeCleanup())

        let firstCleanup = try await boundedCleanup(ticket, .cancel)
        let repeatedCleanup = try await boundedCleanup(ticket, .cancel)
        XCTAssertEqual(firstCleanup, .pending)
        XCTAssertEqual(repeatedCleanup, .pending)

        let termCount = try await fixture.waitForEvent(.term)
        XCTAssertEqual(termCount, "1")
        XCTAssertEqual(locator.locateCount, 1)
        try fixture.releaseChild()
        try await fixture.waitForLifetimeRelease()

        // Exact child exit is still insufficient while the native callback owns
        // its cancellation-resistant continuation.
        let childExitedCleanup = try await boundedCleanup(ticket, .cancel)
        XCTAssertEqual(childExitedCleanup, .pending)

        await handler.release(.init(success: false, output: "cancelled"))
        try await waitForCleanup(ticket, .cancel, expected: .settled)
        XCTAssertTrue(ticket.acknowledgeCleanup())
        try fixture.assertReaped()
        try fixture.markSuccessful()
    }

    func testFinishWaitsForPhysicalDrainWithoutRelabellingCompletedResult() async throws {
        let fixture = try NativeCleanupPythonFixture(mode: .heldNormalResult)
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try workspaceRequest("normal-finish")
        let ticket = try supervisor.reserveRun(requestID: request.requestID)
        let stream = NativeCleanupStreamProbe()
        addTeardownBlock {
            try? fixture.releaseChild()
            _ = await ticket.cleanup(.cancel)
            defer { fixture.removeIfSuccessful() }
            try await fixture.waitForLifetimeRelease()
        }

        let producer = Task {
            do {
                for try await event in supervisor.events(for: request, ticket: ticket, toolHandler: inertHandler) {
                    await stream.record(event)
                }
                await stream.finish(error: nil)
            } catch {
                await stream.finish(error: error as? NativeRuntimeError)
            }
        }

        _ = try await fixture.waitForEvent(.terminal)
        try await stream.waitUntilCompleted()
        let publishedEvents = await stream.events
        XCTAssertEqual(publishedEvents, [
            .accepted,
            .completed(text: "complete", finishReason: "stop", usage: nil),
        ])
        let pendingFinish = try await boundedCleanup(ticket, .finish)
        XCTAssertEqual(pendingFinish, .pending)

        try fixture.releaseChild()
        try await waitForCleanup(ticket, .finish, expected: .settled)
        try await stream.waitUntilFinished()
        await producer.value
        let finalError = await stream.error
        let finalEvent = await stream.events.last
        XCTAssertNil(finalError)
        XCTAssertEqual(finalEvent,
                       .completed(text: "complete", finishReason: "stop", usage: nil))
        XCTAssertTrue(ticket.acknowledgeCleanup())
        try fixture.assertReaped()
        try fixture.markSuccessful()
    }

    func testPendingDuplicateIDIsRefusedAndLateCallbackCannotAffectUniqueSuccessor() async throws {
        let oldFixture = try NativeCleanupPythonFixture(mode: .heldToolCall)
        let newFixture = try NativeCleanupPythonFixture(mode: .heldSuccessor)
        let locator = NativeCleanupSequenceLocator([oldFixture.location, newFixture.location])
        let supervisor = NativeRuntimeProcessSupervisor(locator: locator)
        let oldRequest = try workspaceRequest("reused-id")
        let oldTicket = try supervisor.reserveRun(requestID: oldRequest.requestID)
        let successorRequest = try workspaceRequest("unique-successor")
        let successorTicket = try supervisor.reserveRun(requestID: successorRequest.requestID)
        let handler = NativeCleanupHandlerGate()
        let oldStream = NativeCleanupStreamProbe()
        addTeardownBlock {
            await handler.release(.init(success: false, output: "cancelled"))
            try? oldFixture.releaseChild()
            try? newFixture.releaseTerminal()
            try? newFixture.releaseChild()
            _ = await oldTicket.cleanup(.cancel)
            _ = await successorTicket.cleanup(.cancel)
            defer { oldFixture.removeIfSuccessful(); newFixture.removeIfSuccessful() }
            try await oldFixture.waitForLifetimeRelease()
            try await newFixture.waitForLifetimeRelease()
        }

        let oldProducer = Task {
            do {
                for try await event in supervisor.events(for: oldRequest, ticket: oldTicket, toolHandler: { _, _ in
                    await handler.wait()
                }) {
                    await oldStream.record(event)
                }
                await oldStream.finish(error: nil)
            } catch {
                await oldStream.finish(error: error as? NativeRuntimeError)
            }
        }
        _ = try await oldFixture.waitForEvent(.toolCall)
        try await handler.waitUntilEntered()
        try await oldFixture.assertSignalUnblocked(SIGTERM)
        await supervisor.cancel(requestID: oldRequest.requestID)
        try await oldStream.waitUntilFinished()
        await oldProducer.value
        _ = try await oldFixture.waitForEvent(.term)
        try oldFixture.releaseChild()
        try await oldFixture.waitForLifetimeRelease()
        let pendingOldCleanup = try await boundedCleanup(oldTicket, .cancel)
        XCTAssertEqual(pendingOldCleanup, .pending)
        XCTAssertFalse(oldTicket.acknowledgeCleanup())

        XCTAssertThrowsError(try supervisor.reserveRun(requestID: oldRequest.requestID)) {
            XCTAssertEqual($0 as? NativeRuntimeError, .busy)
        }
        XCTAssertEqual(locator.locateCount, 1, "A pending cleanup owner must reject reuse before process location")

        let successorStream = NativeCleanupStreamProbe()
        let successorProducer = Task {
            do {
                for try await event in supervisor.events(for: successorRequest, ticket: successorTicket,
                                                         toolHandler: inertHandler) {
                    await successorStream.record(event)
                }
                await successorStream.finish(error: nil)
            } catch {
                await successorStream.finish(error: error as? NativeRuntimeError)
            }
        }
        _ = try await newFixture.waitForEvent(.accepted)
        try await successorStream.waitUntilAccepted()
        XCTAssertEqual(locator.locateCount, 2)

        // Returning the old handler executes its late callback. Settlement of
        // that exact owner is the causal fence for checking the successor pipe.
        await handler.release(.init(success: false, output: "late-old-result"))
        try await waitForCleanup(oldTicket, .cancel, expected: .settled)
        try newFixture.probeInput()
        let foreignBytes = try await newFixture.waitForEvent(.inputProbed)
        XCTAssertEqual(foreignBytes, "0")
        XCTAssertFalse(newFixture.hasEvent(.unexpectedInput))
        XCTAssertFalse(newFixture.hasEvent(.term))
        let successorFinishedEarly = await successorStream.isFinished
        XCTAssertFalse(successorFinishedEarly)

        try newFixture.releaseTerminal()
        try await successorStream.waitUntilFinished()
        await successorProducer.value
        let successorError = await successorStream.error
        let successorEvents = await successorStream.events
        XCTAssertNil(successorError)
        XCTAssertEqual(successorEvents, [
            .accepted,
            .completed(text: "successor", finishReason: "stop", usage: nil),
        ])
        try await waitForCleanup(successorTicket, .finish, expected: .settled)
        XCTAssertTrue(oldTicket.acknowledgeCleanup())
        XCTAssertTrue(successorTicket.acknowledgeCleanup())
        try oldFixture.assertReaped()
        try newFixture.assertReaped()
        try oldFixture.markSuccessful()
        try newFixture.markSuccessful()
    }

    func testPreAdmissionCancelAcknowledgesWithoutSpawnAndStaleTicketCannotCloseReuse() async throws {
        let fixture = try NativeCleanupPythonFixture(mode: .heldNormalResult)
        defer { fixture.remove() }
        let locator = NativeCleanupSequenceLocator([fixture.location])
        let supervisor = NativeRuntimeProcessSupervisor(locator: locator)
        let requestID = "cleanup-unlaunched-reuse"

        let oldTicket = try supervisor.reserveRun(requestID: requestID)
        _ = try await boundedCleanup(oldTicket, .cancel)
        try await waitForCleanup(oldTicket, .cancel, expected: .settled)
        XCTAssertTrue(oldTicket.acknowledgeCleanup())
        XCTAssertEqual(locator.locateCount, 0)

        let replacement = try supervisor.reserveRun(requestID: requestID)
        let staleSettlement = try await boundedCleanup(oldTicket, .cancel)
        XCTAssertEqual(staleSettlement, .settled)
        XCTAssertTrue(oldTicket.acknowledgeCleanup(), "Acknowledging an already released ticket is idempotent")
        XCTAssertThrowsError(try supervisor.reserveRun(requestID: requestID)) {
            XCTAssertEqual($0 as? NativeRuntimeError, .busy)
        }
        let untouchedReplacement = try await boundedCleanup(replacement, .finish)
        XCTAssertEqual(untouchedReplacement, .pending)
        XCTAssertEqual(locator.locateCount, 0)

        _ = try await boundedCleanup(replacement, .cancel)
        try await waitForCleanup(replacement, .cancel, expected: .settled)
        XCTAssertTrue(replacement.acknowledgeCleanup())
        XCTAssertEqual(locator.locateCount, 0)
    }

    private var inertHandler: NativeWorkspaceToolHandler {
        { _, _ in .init(success: false, output: "No tool call expected.") }
    }

    @MainActor
    func testLibraryRetainsRealChildAndHandlerAfterProducerReturns() async throws {
        let fixture = try NativeCleanupPythonFixture(mode: .heldToolCall)
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let router = NativeProviderRoutingRuntime(local: supervisor, resolve: { _, _ in nil })
        let request = try workspaceRequest("library-child-handler")
        let handler = NativeCleanupHandlerGate()
        let prepared = try router.prepareRun(for: request, toolHandler: { _, _ in
            await handler.wait()
        }, subscriptionBinding: nil, workspaceBinding: nil)
        addTeardownBlock {
            await handler.release(.init(success: false, output: "cancelled"))
            try? fixture.releaseChild()
            _ = await prepared.cleanup(.cancel)
            defer { fixture.removeIfSuccessful() }
            try await fixture.waitForLifetimeRelease()
        }

        let profile = NativeCleanupLibraryProfile()
        var library: NativeChatLibraryService? = NativeChatLibraryService(
            ownerID: profile.ownerID, profile: profile, storage: NativeChatThreadMemoryStorage())
        await library?.load()
        let thread = try await XCTUnwrap(library).createThread()
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
                                      selectionGeneration: 1, requestID: request.requestID)
        try XCTUnwrap(library).reserveRun(owner) { prepared }
        _ = try await XCTUnwrap(library).beginExecution(prompt: "inspect", userMessageID: UUID(),
            assistantMessageID: UUID(), provider: .developerDefault, owner: owner)
        let ownedLibrary = try XCTUnwrap(library)
        let producerReturned = expectation(description: "library producer returned")
        let producer = try ownedLibrary.startOwnedRun(owner) {
            defer { producerReturned.fulfill() }
            do { for try await _ in prepared.events() {} }
            catch { XCTAssertEqual(error as? NativeRuntimeError, .cancelled) }
            do { _ = try await ownedLibrary.terminalizeExecution(owner: owner, status: .cancelled) }
            catch { XCTFail("Terminal save failed: \(error)") }
        }
        _ = try await fixture.waitForEvent(.toolCall)
        try await handler.waitUntilEntered()
        ownedLibrary.cancelRun(owner)
        await fulfillment(of: [producerReturned], timeout: 3)
        await producer.value

        // The stream and library producer ended; neither proves physical cleanup.
        let firstDrain = await ownedLibrary.drain(threadID: owner.threadID)
        XCTAssertFalse(firstDrain)
        XCTAssertEqual(ownedLibrary.thread(id: owner.threadID)?.executions.first?.status, .cancelled)
        XCTAssertEqual(ownedLibrary.runtimeCleanupState(threadID: owner.threadID), .pending)
        XCTAssertFalse(ownedLibrary.isWriteRecoveryRequired)
        XCTAssertFalse(prepared.acknowledgeCleanup())
        library = nil

        try fixture.releaseChild()
        try await fixture.waitForLifetimeRelease()
        let childOnlyDrain = await ownedLibrary.drain(threadID: owner.threadID)
        XCTAssertFalse(childOnlyDrain, "Child exit discarded a still-owned native handler")
        XCTAssertTrue(ownedLibrary.isCurrent(owner))

        await handler.release(.init(success: false, output: "cancelled"))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await ownedLibrary.drain(threadID: owner.threadID)) {
            guard ContinuousClock.now < deadline else { throw NativeCleanupTestError.timedOut }
            await Task.yield()
        }
        XCTAssertFalse(ownedLibrary.isCurrent(owner))
        XCTAssertNil(ownedLibrary.runtimeCleanupState(threadID: owner.threadID))
        XCTAssertTrue(prepared.acknowledgeCleanup())
        try fixture.assertReaped()
        try fixture.markSuccessful()
    }

    @MainActor
    func testPaneStopUsesPreparedRouterAndRetainsRealChildHandlerCleanup() async throws {
        let fixture = try NativeCleanupPythonFixture(mode: .heldToolCall)
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let router = NativeProviderRoutingRuntime(local: supervisor, resolve: { _, _ in nil })
        let handler = NativeCleanupHandlerGate()
        let binding = try NativeWorkspaceRunBinding(
            configuration: NativeWorkspaceConfiguration(grantID: grantID, tools: ["listDirectory"]),
            handler: { _, _ in await handler.wait() })
        let profile = NativeCleanupLibraryProfile()
        let library = NativeChatLibraryService(ownerID: profile.ownerID, profile: profile,
                                               storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: router, provider: .developerDefault,
                                       workspaceBinding: { binding }, library: library)
        addTeardownBlock {
            await handler.release(.init(success: false, output: "cancelled"))
            try? fixture.releaseChild()
            await pane.retire().value
            defer { fixture.removeIfSuccessful() }
            try await fixture.waitForLifetimeRelease()
        }
        pane.draft = "inspect"
        XCTAssertTrue(pane.send())
        _ = try await fixture.waitForEvent(.toolCall)
        try await handler.waitUntilEntered()
        XCTAssertTrue(binding.publicationFence.authorize(grantID: grantID))
        pane.cancel()
        XCTAssertFalse(binding.publicationFence.authorize(grantID: grantID))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while pane.isRunning {
            guard ContinuousClock.now < deadline else { throw NativeCleanupTestError.timedOut }
            await Task.yield()
        }
        XCTAssertEqual(library.thread(id: thread.id)?.executions.first?.status, .cancelled)
        XCTAssertNil(pane.errorMessage)
        XCTAssertEqual(pane.runtimeCleanupMessage, NativeChatLibraryServiceError.runtimeCleanupPending.localizedDescription)
        pane.draft = "next"
        XCTAssertFalse(pane.canSend)
        let early = await library.drain(threadID: thread.id)
        XCTAssertFalse(early)
        // Pane closure returns while the library retains the original native
        // handler and process, through the same path normal chat sends use.
        await pane.retire().value
        try fixture.releaseChild()
        try await fixture.waitForLifetimeRelease()
        let childOnly = await library.drain(threadID: thread.id)
        XCTAssertFalse(childOnly)
        XCTAssertFalse(library.isWriteRecoveryRequired)
        await handler.release(.init(success: false, output: "cancelled"))
        let settledDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await library.drain(threadID: thread.id)) {
            guard ContinuousClock.now < settledDeadline else { throw NativeCleanupTestError.timedOut }
            await Task.yield()
        }
        XCTAssertNil(library.runtimeCleanupState(threadID: thread.id))
        try fixture.assertReaped()
        try fixture.markSuccessful()
    }

    private func workspaceRequest(_ suffix: String) throws -> NativeRuntimeGenerateRequest {
        try NativeRuntimeGenerateRequest(
            requestID: "cleanup-\(suffix)",
            prompt: "inspect",
            provider: .developerDefault,
            timeout: .seconds(10),
            workspace: NativeWorkspaceConfiguration(grantID: grantID, tools: ["listDirectory"])
        )
    }

    private func boundedCleanup(
        _ ticket: NativeRuntimeRunTicket,
        _ mode: NativeRuntimeCleanupMode
    ) async throws -> NativeRuntimeCleanupState {
        let completed = expectation(description: "bounded cleanup snapshot returned")
        let observation = NativeCleanupStateProbe()
        Task.detached {
            observation.set(await ticket.cleanup(mode))
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 2)
        guard let state = observation.value else {
            throw NativeCleanupTestError.snapshotTimedOut
        }
        return state
    }

    private func waitForCleanup(
        _ ticket: NativeRuntimeRunTicket,
        _ mode: NativeRuntimeCleanupMode,
        expected: NativeRuntimeCleanupState
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            if try await boundedCleanup(ticket, mode) == expected { return }
            guard ContinuousClock.now < deadline else { throw NativeCleanupTestError.timedOut }
            await Task.yield()
        }
    }

}

private actor NativeCleanupHandlerGate {
    private var entered = false
    private var cancellationObserved = false
    private var result: NativeWorkspaceToolResult?
    private var continuation: CheckedContinuation<NativeWorkspaceToolResult, Never>?

    func wait() async -> NativeWorkspaceToolResult {
        entered = true
        if let result { return result }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation = $0 }
        } onCancel: {
            Task { await self.recordCancellation() }
        }
    }

    func release(_ result: NativeWorkspaceToolResult) {
        guard self.result == nil else { return }
        self.result = result
        continuation?.resume(returning: result)
        continuation = nil
    }

    func waitUntilEntered() async throws {
        try await waitUntil { entered }
    }

    func waitUntilCancellationObserved() async throws {
        try await waitUntil { cancellationObserved }
    }

    private func recordCancellation() { cancellationObserved = true }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NativeCleanupTestError.timedOut }
            await Task.yield()
        }
    }
}

private actor NativeCleanupStreamProbe {
    private(set) var events: [NativeRuntimeEvent] = []
    private(set) var error: NativeRuntimeError?
    private(set) var isFinished = false

    func record(_ event: NativeRuntimeEvent) { events.append(event) }
    func finish(error: NativeRuntimeError?) {
        self.error = error
        isFinished = true
    }

    func waitUntilAccepted() async throws {
        try await waitUntil { events.contains(.accepted) }
    }

    func waitUntilCompleted() async throws {
        try await waitUntil { events.contains { if case .completed = $0 { true } else { false } } }
    }

    func waitUntilFinished() async throws {
        try await waitUntil { isFinished }
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NativeCleanupTestError.timedOut }
            await Task.yield()
        }
    }
}

private final class NativeCleanupSequenceLocator: NativeRuntimeExecutableLocating, @unchecked Sendable {
    private let lock = NSLock()
    private var locations: [NativeRuntimeExecutableLocation]
    private var count = 0

    init(_ locations: [NativeRuntimeExecutableLocation]) { self.locations = locations }

    var locateCount: Int { lock.withLock { count } }

    func locate() throws -> NativeRuntimeExecutableLocation {
        try lock.withLock {
            guard !locations.isEmpty else { throw NativeCleanupTestError.missingLocation }
            count += 1
            return locations.removeFirst()
        }
    }
}

private final class NativeCleanupStateProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: NativeRuntimeCleanupState?
    var value: NativeRuntimeCleanupState? { lock.withLock { stored } }
    func set(_ value: NativeRuntimeCleanupState) { lock.withLock { stored = value } }
}

private struct NativeCleanupPythonFixture {
    enum Mode: String { case heldToolCall = "held-tool", heldNormalResult = "held-result", heldSuccessor = "held-successor" }
    enum Event: String, CaseIterable {
        case launched, signalMask = "signal-mask", authenticated, accepted, toolCall = "tool-call", terminal, term
        case inputProbed = "input-probed", unexpectedInput = "unexpected-input"
    }

    let directory: URL
    let script: URL
    let marker: URL
    let mode: Mode

    init(mode: Mode) throws {
        self.mode = mode
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fusion-runtime-cleanup-\(UUID().uuidString)")
        script = directory.appendingPathComponent("fixture.py")
        marker = directory.appendingPathComponent("event")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data(Self.source.utf8).write(to: script, options: .atomic)
    }

    var location: NativeRuntimeExecutableLocation {
        .init(executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
              arguments: [script.path, mode.rawValue, marker.path])
    }

    var locator: StaticNativeRuntimeExecutableLocator {
        StaticNativeRuntimeExecutableLocator(location: location)
    }

    func hasEvent(_ event: Event) -> Bool {
        FileManager.default.fileExists(atPath: eventURL(event).path)
    }

    func waitForEvent(_ event: Event) async throws -> String {
        let url = eventURL(event)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: url.path) {
            guard ContinuousClock.now < deadline else {
                let observed = Event.allCases.compactMap { event -> String? in
                    let eventURL = eventURL(event)
                    guard FileManager.default.fileExists(atPath: eventURL.path) else { return nil }
                    let value = (try? String(contentsOf: eventURL, encoding: .utf8)) ?? "<unreadable>"
                    return "\(event.rawValue)=\(value)"
                }.sorted()
                throw NativeCleanupTestError.eventTimedOut(expected: event.rawValue, observed: observed)
            }
            await Task.yield()
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    func releaseChild() throws { try publishControl("release-child") }
    func releaseTerminal() throws { try publishControl("release-terminal") }
    func probeInput() throws { try publishControl("probe-input") }

    func assertSignalUnblocked(_ signalNumber: Int32) async throws {
        let snapshot = try await waitForEvent(.signalMask)
        let blocked = Set(snapshot.split(separator: ",").compactMap { Int32($0) })
        guard !blocked.contains(signalNumber) else {
            throw NativeCleanupTestError.inheritedBlockedSignal(signalNumber)
        }
    }

    func waitForLifetimeRelease() async throws {
        guard FileManager.default.fileExists(atPath: eventURL(.launched).path) else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while !(try lifetimeReleased()) {
            guard ContinuousClock.now < deadline else { throw NativeCleanupTestError.timedOut }
            await Task.yield()
        }
    }

    func assertReaped() throws {
        let pidText = try String(contentsOf: eventURL(.launched), encoding: .utf8)
        let pid = try XCTUnwrap(pid_t(pidText))
        var status: Int32 = 0
        errno = 0
        XCTAssertEqual(waitpid(pid, &status, WNOHANG), -1)
        XCTAssertEqual(errno, ECHILD)
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func markSuccessful() throws {
        try Data().write(to: directory.appendingPathComponent("test-succeeded"), options: .atomic)
    }

    func removeIfSuccessful() {
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("test-succeeded").path) else {
            FileHandle.standardError.write(Data("Preserved cleanup fixture diagnostics: \(directory.path)\n".utf8))
            return
        }
        remove()
    }

    private func eventURL(_ event: Event) -> URL {
        URL(fileURLWithPath: marker.path + "." + event.rawValue)
    }

    private var lifetimeURL: URL { URL(fileURLWithPath: marker.path + ".lifetime") }

    private func lifetimeReleased() throws -> Bool {
        let descriptor = Darwin.open(lifetimeURL.path, O_RDWR)
        guard descriptor >= 0 else {
            if errno == ENOENT { return false }
            throw NativeCleanupTestError.system(errno)
        }
        defer { Darwin.close(descriptor) }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(descriptor, LOCK_UN)
            return true
        }
        if errno == EWOULDBLOCK { return false }
        throw NativeCleanupTestError.system(errno)
    }

    private func publishControl(_ name: String) throws {
        let url = URL(fileURLWithPath: marker.path + "." + name)
        if !FileManager.default.fileExists(atPath: url.path) {
            try Data().write(to: url, options: .atomic)
        }
    }

    private static let source = #"""
import base64, fcntl, hashlib, hmac, json, os, select, signal, sys, time

mode = sys.argv[1]
marker = sys.argv[2]
signal.alarm(10)

def publish(name, value, replace=False):
    path = marker + "." + name
    if not replace and os.path.exists(path):
        return
    temporary = path + ".publishing"
    with open(temporary, "w") as receipt:
        receipt.write(str(value))
        receipt.flush()
        os.fsync(receipt.fileno())
    os.replace(temporary, path)

def mark(name, value="1"):
    publish(name, value)

mark("launched", os.getpid())
blocked_signals = signal.pthread_sigmask(signal.SIG_BLOCK, [])
mark("signal-mask", ",".join(str(int(value)) for value in sorted(blocked_signals, key=int)))
lifetime = open(marker + ".lifetime", "x+")
fcntl.flock(lifetime.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)

term_count = 0
def on_term(_signal, _frame):
    global term_count
    term_count += 1
    publish("term", term_count, replace=True)

signal.signal(signal.SIGTERM, on_term)
PROTOCOL = "fusion.native-runtime"
VERSION = 3

def emit(value):
    sys.stdout.write(json.dumps(value, separators=(",", ":")) + "\n")
    sys.stdout.flush()

def b64(value):
    return base64.urlsafe_b64encode(value).decode("ascii").rstrip("=")

def unb64(value):
    return base64.urlsafe_b64decode(value + "=" * ((4 - len(value) % 4) % 4))

def digest(key, value):
    return hmac.new(key, value.encode("utf-8"), hashlib.sha256).digest()

def base(kind):
    return {"protocol":PROTOCOL,"version":VERSION,"type":kind}

def response(payload, sequence, session_id, session_key):
    encoded = b64(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
    material = f"{PROTOCOL}|{VERSION}|response|{session_id}|{sequence}|{encoded}"
    return {**base("response"), "sessionId":session_id, "sequence":sequence,
            "payload":encoded, "mac":b64(digest(session_key, material))}

def read_request(sequence, session_id, session_key):
    line = sys.stdin.readline()
    if not line:
        os._exit(20)
    outer = json.loads(line)
    material = f"{PROTOCOL}|{VERSION}|request|{session_id}|{sequence}|{outer['payload']}"
    if (outer.get("protocol") != PROTOCOL or outer.get("version") != VERSION or
        outer.get("type") != "request" or outer.get("sessionId") != session_id or
        outer.get("sequence") != sequence or
        not hmac.compare_digest(outer["mac"], b64(digest(session_key, material)))):
        os._exit(21)
    return json.loads(unb64(outer["payload"]).decode("utf-8"))

secret = unb64(os.environ.pop("FUSION_NATIVE_RUNTIME_BOOTSTRAP_SECRET"))
child_nonce = b64(bytes(range(32)))
emit({**base("challenge"), "algorithm":"HMAC-SHA256", "childNonce":child_nonce})
auth = json.loads(sys.stdin.readline())
client_nonce = auth["clientNonce"]
proof = f"{PROTOCOL}|{VERSION}|client-auth|{auth['requestId']}|{child_nonce}|{client_nonce}"
if not hmac.compare_digest(auth["proof"], b64(digest(secret, proof))):
    os._exit(22)
salt = f"{child_nonce}|{client_nonce}".encode("utf-8")
info = f"{PROTOCOL}|{VERSION}|session-key".encode("utf-8")
prk = hmac.new(salt, secret, hashlib.sha256).digest()
session_key = hmac.new(prk, info + b"\x01", hashlib.sha256).digest()
session_id = b64(digest(session_key, f"{PROTOCOL}|{VERSION}|session-id"))
tools = ["listDirectory","readFile","readFileRange","searchFiles","createFile","replaceFile","editFile","createDirectory","movePath","trashPath","runCommand"]
ready = {"type":"ready", "requestId":auth["requestId"], "sessionId":session_id,
         "capabilities":{"generate":True,"cancel":True,"tools":True,"filesystem":False,
             "toolNames":["proposeNativeFile"],
             "fileProposals":{"version":1,"modes":["create","replace"],"maximumTextUTF8Bytes":16384,"maximumProposalsPerTurn":1},
             "workspaceTools":{"version":6,"maximumFileUTF8Bytes":262144,"maximumFragmentUTF8Bytes":16384,"maximumReadContextUTF8BytesPerTurn":1048576,"maximumResultUTF8BytesPerTurn":8388608,"maximumFrameBytes":4194304,"approvalToolNames":["createFile","replaceFile","editFile","createDirectory","movePath","trashPath","runCommand"],"toolNames":tools,"maximumResultUTF8Bytes":2097152,"maximumCallsPerTurn":96,"maximumApprovalWaitMs":600000,"maximumExecutionWaitMs":605000}},
         "limits":{"maxFrameBytes":65536,
             "turnOutputBudget":{"version":1,"minimumTokens":64,"maximumTokens":65536},
             "contextPolicy":{"version":1,"accountingPolicy":"estimated-openai-compatible-body-v1"}}}
emit(response(ready, 1, session_id, session_key))
request = read_request(1, session_id, session_key)
request_id = request["requestId"]
grant_id = request["workspace"]["grantId"]
mark("authenticated", request_id)
emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
mark("accepted", request_id)

if mode == "held-tool":
    call = {"type":"tool-call", "requestId":request_id,
            "callId":"11111111-2222-3333-4444-555555555555",
            "grantId":grant_id, "toolName":"listDirectory", "arguments":{"path":"."}}
    emit(response(call, 3, session_id, session_key))
    mark("tool-call")
    while not os.path.exists(marker + ".release-child"):
        time.sleep(0.002)
elif mode == "held-result":
    emit(response({"type":"result", "requestId":request_id, "text":"complete", "finishReason":"stop"}, 3, session_id, session_key))
    mark("terminal")
    while not os.path.exists(marker + ".release-child"):
        time.sleep(0.002)
elif mode == "held-successor":
    fcntl.fcntl(sys.stdin.fileno(), fcntl.F_SETFL, os.O_NONBLOCK)
    unexpected_bytes = 0
    while not os.path.exists(marker + ".release-terminal"):
        readable, _, _ = select.select([sys.stdin], [], [], 0.01)
        if readable:
            data = os.read(sys.stdin.fileno(), 65536)
            unexpected_bytes += len(data)
            if data:
                mark("unexpected-input", unexpected_bytes)
        if os.path.exists(marker + ".probe-input") and not os.path.exists(marker + ".input-probed"):
            mark("input-probed", unexpected_bytes)
    emit(response({"type":"result", "requestId":request_id, "text":"successor", "finishReason":"stop"}, 3, session_id, session_key))
    mark("terminal")
os._exit(0)
"""#
}

private enum NativeCleanupTestError: Error {
    case eventTimedOut(expected: String, observed: [String])
    case inheritedBlockedSignal(Int32)
    case missingLocation
    case snapshotTimedOut
    case timedOut
    case system(Int32)
}

private actor NativeCleanupLibraryProfile: NativeDeviceProfileProviding {
    nonisolated let ownerID = LocalProfileID()
    private var sequence: UInt64 = 0
    func bootstrap() -> LocalProfileID { ownerID }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == self.ownerID else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}
