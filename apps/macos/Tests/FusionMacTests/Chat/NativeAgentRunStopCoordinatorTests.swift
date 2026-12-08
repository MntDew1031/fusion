import Foundation
import FusionCore
import Observation
import XCTest
@testable import FusionMac

@MainActor final class NativeAgentRunStopCoordinatorTests: XCTestCase {
    func testFirstPromptAdmissionIsObservableBeforeTheChatProducerStarts() async throws {
        let profile = StopAdmissionProfile()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile,
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let workspace = WorkspaceStore(makeChatRuntime: { StopAdmissionRuntime() })
        workspace.nativeCloseIsProtected = { true }
        workspace.bindChatLibrary(library)
        let pane = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat })
        let chat = try XCTUnwrap(workspace.chatStore(for: pane.id))
        defer { _ = workspace.finishNativeClose() }
        XCTAssertFalse(workspace.hasActiveAgentRuns)
        let changed = expectation(description: "First prompt admission updates menu")
        withObservationTracking { _ = workspace.hasActiveAgentRuns } onChange: { changed.fulfill() }
        chat.draft = "Synthetic pending first prompt"
        workspace.sendChat(from: pane.id)
        XCTAssertTrue(workspace.hasActiveAgentRuns,
            "Thread creation is cancellable work even before a chat producer exists")
        await fulfillment(of: [changed], timeout: 1)
        await profile.release()
        let deadline = ContinuousClock.now + .seconds(3)
        while workspace.hasActiveAgentRuns, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(workspace.hasActiveAgentRuns)
        XCTAssertEqual(chat.messages.last?.content, "Complete")
    }

    func testCommandAdmissionObservesActivityAndDisablesIdleAndQuit() async {
        let coordinator = NativeAgentRunStopCoordinator(), owner = StopCommandActivity()
        coordinator.register(id: UUID(), owner: owner, isActive: { owner.isActive },
            begin: {}, drain: { true }, end: {})
        XCTAssertFalse(coordinator.canStopAll(isQuitting: false))
        let changed = expectation(description: "Menu observes newly active work")
        withObservationTracking {
            _ = coordinator.canStopAll(isQuitting: false)
        } onChange: { changed.fulfill() }
        owner.isActive = true
        await fulfillment(of: [changed], timeout: 1)
        XCTAssertTrue(coordinator.canStopAll(isQuitting: false))
        XCTAssertFalse(coordinator.canStopAll(isQuitting: true))
        owner.isActive = false
        XCTAssertFalse(coordinator.canStopAll(isQuitting: false),
            "Retaining a registered owner does not mean its producer is active")
    }

    func testFailedCommandAlertsOnceAndRetainsRetryWithoutActiveProducer() async throws {
        let coordinator = NativeAgentRunStopCoordinator(), owner = StopCommandActivity()
        let gate = StopCoordinatorGate()
        owner.isActive = true
        var settled = false, alerts: [String] = [], ended = 0
        coordinator.register(id: UUID(), owner: owner, isActive: { owner.isActive },
            begin: { owner.isActive = false }, drain: { await gate.wait(); return settled },
            end: { ended += 1 })
        let first = try XCTUnwrap(coordinator.stopFromCommand(isQuitting: false,
            presentFailure: { alerts.append($0) }))
        XCTAssertFalse(coordinator.canStopAll(isQuitting: false))
        XCTAssertNil(coordinator.stopFromCommand(isQuitting: false,
            presentFailure: { alerts.append($0) }), "One drain owns one failure presenter")
        await fulfillment(of: [gate.entered], timeout: 2)
        gate.release()
        let firstResult = await first.value
        XCTAssertFalse(firstResult)
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(ended, 0)
        XCTAssertTrue(coordinator.canStopAll(isQuitting: false), "Retained failed stop remains retryable")
        let retry = try XCTUnwrap(coordinator.stopFromCommand(isQuitting: false,
            presentFailure: { alerts.append($0) }))
        let retryResult = await retry.value
        XCTAssertFalse(retryResult)
        XCTAssertEqual(alerts.count, 2, "One additional explicit failed attempt presents one alert")
        settled = true
        let last = try XCTUnwrap(coordinator.stopFromCommand(isQuitting: false,
            presentFailure: { alerts.append($0) }))
        let lastResult = await last.value
        XCTAssertTrue(lastResult)
        XCTAssertEqual(alerts.count, 2)
        XCTAssertEqual(ended, 1)
        XCTAssertFalse(coordinator.canStopAll(isQuitting: false))
    }

    func testIdleAndQuittingCommandsDoNotFenceOwnersOrPresentAlerts() {
        let coordinator = NativeAgentRunStopCoordinator(), owner = StopCommandActivity()
        var began = 0, alerts = 0
        coordinator.register(id: UUID(), owner: owner, isActive: { owner.isActive },
            begin: { began += 1 }, drain: { true }, end: {})
        XCTAssertNil(coordinator.stopFromCommand(isQuitting: false, presentFailure: { _ in alerts += 1 }))
        owner.isActive = true
        XCTAssertNil(coordinator.stopFromCommand(isQuitting: true, presentFailure: { _ in alerts += 1 }))
        XCTAssertEqual(began, 0)
        XCTAssertEqual(alerts, 0)
    }

    func testAllOwnersAreFencedBeforeDrainAndFalseDoesNotThawAnyOwner() async {
        let coordinator = NativeAgentRunStopCoordinator()
        let first = NSObject(), second = NSObject()
        var events: [String] = [], allowFirst = false
        coordinator.register(id: UUID(), owner: first, begin: { events.append("begin1") }, drain: {
            XCTAssertEqual(Set(events.prefix(2)), ["begin1", "begin2"])
            events.append("drain1"); return allowFirst
        }, end: { events.append("end1") })
        coordinator.register(id: UUID(), owner: second, begin: { events.append("begin2") }, drain: {
            events.append("drain2"); return true
        }, end: { events.append("end2") })
        let stopping = coordinator.stopAll()
        XCTAssertEqual(Set(events), ["begin1", "begin2"])
        XCTAssertTrue(coordinator.isStopping)
        let early = await stopping.value
        XCTAssertFalse(early)
        XCTAssertTrue(events.contains("drain1")); XCTAssertTrue(events.contains("drain2"))
        XCTAssertFalse(events.contains("end1")); XCTAssertFalse(events.contains("end2"))
        XCTAssertTrue(coordinator.isStopping)
        allowFirst = true
        let settled = await coordinator.stopAll().value
        XCTAssertTrue(settled)
        XCTAssertFalse(coordinator.isStopping)
        XCTAssertEqual(events.filter { $0.hasPrefix("begin") }.count, 2)
        XCTAssertEqual(events.filter { $0.hasPrefix("end") }.count, 2)
    }

    func testNewRegistrationDuringDrainIsFencedAndOldUnregisterCannotRemoveReplacement() async {
        let coordinator = NativeAgentRunStopCoordinator(), owner = NSObject(), replacement = NSObject()
        let id = UUID()
        let gate = StopCoordinatorGate()
        var newBegins = 0, newDrains = 0
        let old = coordinator.register(id: id, owner: owner, begin: {}, drain: { await gate.wait(); return true }, end: {})
        let first = coordinator.stopAll()
        await fulfillment(of: [gate.entered], timeout: 2)
        coordinator.register(id: id, owner: replacement, begin: { newBegins += 1 }, drain: { newDrains += 1; return true }, end: {})
        coordinator.unregister(id: id, registrationID: old)
        XCTAssertEqual(newBegins, 1)
        gate.release()
        let firstResult = await first.value
        XCTAssertFalse(firstResult)
        let result = await coordinator.stopAll().value
        XCTAssertTrue(result)
        XCTAssertEqual(newDrains, 1)
    }
}

@MainActor @Observable private final class StopCommandActivity {
    var isActive = false
}

private actor StopAdmissionProfile: NativeDeviceProfileProviding {
    let owner = LocalProfileID()
    private var sequence: UInt64 = 0
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) async throws -> NativeChatMutationID {
        if !released { await withCheckedContinuation { waiters.append($0) } }
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try .init(sequence: sequence)
    }
    func release() {
        released = true
        let pending = waiters; waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private actor StopAdmissionRuntime: LegacyPreparedTestRuntime {
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { stream in
            stream.yield(.completed(text: "Complete", finishReason: "stop", usage: nil))
            stream.finish()
        }
    }
    func cancel(requestID: String) {}
}

@MainActor private final class StopCoordinatorGate {
    let entered = XCTestExpectation(description: "owned drain entered")
    private var hasEntered = false
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if !hasEntered { hasEntered = true; entered.fulfill() }
        if !released { await withCheckedContinuation { waiters.append($0) } }
    }
    func release() { released = true; let pending = waiters; waiters.removeAll(); pending.forEach { $0.resume() } }
}
