import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeChatStopDrainTests: XCTestCase {
    func testStopAllCancelsDetachedChatAndPersistsBothTypedOutcomes() async throws {
        let profile = StopDrainProfile()
        let storage = StopDrainStorage(failPersistence: false)
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile, storage: storage)
        await library.load()
        let first = try await library.createThread(), second = try await library.createThread()
        let firstRuntime = StopDrainRuntime(), secondRuntime = StopDrainRuntime()
        let foreground = NativeChatPaneStore(paneID: UUID(), runtime: firstRuntime,
            provider: .developerDefault, library: library)
        let detached = NativeChatPaneStore(paneID: UUID(), runtime: secondRuntime,
            provider: .developerDefault, library: library)
        foreground.select(threadID: first.id); foreground.draft = "Foreground fixture"
        detached.select(threadID: second.id); detached.draft = "Detached fixture"
        XCTAssertTrue(foreground.send()); XCTAssertTrue(detached.send())
        do {
            try await wait {
                let firstStarted = await firstRuntime.started
                let secondStarted = await secondRuntime.started
                return firstStarted && secondStarted
            }
            XCTAssertTrue(detached.detachRunningPresentation())
            XCTAssertTrue(library.hasActiveAgentRuns, "Detached producers remain visible to Stop All")
            library.beginAgentRunStop()
            XCTAssertTrue(library.isStoppingAgentRuns)
            XCTAssertFalse(library.canStartRun(threadID: first.id))
            try await wait { await firstRuntime.cancelEntered }
            try await wait { await secondRuntime.cancelEntered }
            let pendingDrain = await library.drainAgentRunStop()
            XCTAssertFalse(pendingDrain, "Unreleased runtime ownership cannot claim a completed stop")
            // Always release both fixtures before assertions can leave this test.
            detached.cancel()
            await firstRuntime.release(); await secondRuntime.release()
            try await wait { await library.drainAgentRunStop() }
            library.endAgentRunStop()
            XCTAssertFalse(library.isStoppingAgentRuns)
            XCTAssertTrue(library.canStartRun(threadID: first.id))
            let saved = try await storage.load(ownerID: profile.owner)
            XCTAssertEqual(saved.threads.flatMap(\.executions).map(\.status), [.cancelled, .cancelled])
        } catch {
            foreground.cancel(); detached.cancel()
            await firstRuntime.release(); await secondRuntime.release()
            _ = await library.drain()
            foreground.retire(); detached.retire()
            throw error
        }
        foreground.retire(); detached.retire()
    }

    func testDurableCancellationRemainsBusyUntilProviderDrain() async throws {
        try await checkStop(failPersistence: false)
    }
    func testTerminalPersistenceErrorCannotEnableSendBeforeProviderDrain() async throws {
        try await checkStop(failPersistence: true)
    }
    private func checkStop(failPersistence: Bool) async throws {
        let profile = StopDrainProfile()
        let storage = StopDrainStorage(failPersistence: failPersistence)
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread()
        let runtime = StopDrainRuntime()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library)
        pane.select(threadID: thread.id)
        pane.draft = "Test Stop"
        XCTAssertTrue(pane.send())
        do {
            try await wait { await runtime.started }
            pane.cancel()
            try await wait { await runtime.cancelEntered }
            try await wait { await storage.terminalAttempts > 0 }
            if failPersistence { try await wait { pane.errorMessage != nil } }
            XCTAssertFalse(pane.isRunning, "Pane completion is independent from retained provider ownership")
            try await wait { !library.hasActiveAgentRuns }
            XCTAssertFalse(library.hasActiveAgentRuns,
                "Retained provider cleanup and failed persistence are not running producers")
            pane.draft = "Blocked while draining"
            XCTAssertFalse(pane.canSend)
            XCTAssertEqual(library.runtimeCleanupState(threadID: thread.id), .pending)
            if failPersistence {
                XCTAssertNil(pane.runtimeCleanupMessage, "The durable persistence failure remains the primary message")
            } else {
                XCTAssertEqual(pane.state, .idle)
                XCTAssertEqual(pane.runtimeCleanupMessage,
                               NativeChatLibraryServiceError.runtimeCleanupPending.localizedDescription)
            }
            await runtime.release()
            if failPersistence {
                try await wait { library.runtimeCleanupState(threadID: thread.id) == .settled }
                XCTAssertEqual(pane.errorMessage, NativeChatLibraryServiceError.terminalPersistenceFailed.localizedDescription)
                XCTAssertEqual(pane.state, .failed)
            } else {
                try await wait { await library.drain(threadID: thread.id) }
                XCTAssertNil(pane.errorMessage)
                XCTAssertEqual(pane.state, .idle)
                XCTAssertNil(pane.runtimeCleanupMessage)
                XCTAssertTrue(pane.canSend)
                let document = try await storage.load(ownerID: profile.owner)
                XCTAssertEqual(document.threads.first?.executions.first?.status, .cancelled)
            }
        } catch {
            await runtime.release()
            pane.retire()
            throw error
        }
        pane.retire()
    }
    private func wait(_ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

private actor StopDrainRuntime: LegacyPreparedTestRuntime {
    private(set) var started = false
    private(set) var cancelEntered = false
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var stream: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.begin(continuation) }
        }
    }
    private func begin(_ continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        stream = continuation; started = true
        continuation.yield(.accepted)
    }
    func cancel(requestID: String) async {
        cancelEntered = true
        if !released { await withCheckedContinuation { waiters.append($0) } }
        stream?.finish(throwing: NativeRuntimeError.cancelled); stream = nil
    }
    func release() { released = true; for waiter in waiters { waiter.resume() }; waiters.removeAll() }
}

private actor StopDrainProfile: NativeDeviceProfileProviding {
    nonisolated let owner = LocalProfileID()
    private var sequence: UInt64 = 0
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try .init(sequence: sequence)
    }
}

private actor StopDrainStorage: NativeChatThreadStoring {
    let base = NativeChatThreadMemoryStorage()
    let failPersistence: Bool
    private(set) var terminalAttempts = 0
    init(failPersistence: Bool) { self.failPersistence = failPersistence }
    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument { try await base.load(ownerID: ownerID) }
    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation) async throws -> NativeChatStorageMutationResult {
        if mutation.kind == .terminalExecution {
            terminalAttempts += 1
            if failPersistence { throw NativeChatLibraryError.unavailable }
        }
        return try await base.mutate(ownerID: ownerID, mutationID: mutationID, mutation: mutation)
    }
}
