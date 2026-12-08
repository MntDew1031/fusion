import Foundation
import FusionCore
@testable import FusionMac
import XCTest

@MainActor
final class NativeDeviceStartupQuitTests: XCTestCase {
    func testQuitRefusalDistinguishesLocalDataHoldFromCancelledQuitCleanup() async throws {
        let owner = LocalProfileID()
        let profile = DeviceQuitProfile(owner: owner)
        let chat = NativeChatLibraryService(ownerID: owner, profile: profile,
            storage: NativeChatThreadMemoryStorage())
        let factory = DeviceQuitGatedFactory(chat: chat)
        let device = NativeDeviceServices(projectStorage: DeviceQuitProjectStore(), profileStore: profile,
            chatServiceFactory: { try await factory.make(owner: $0) })
        let starting = Task { await device.start() }
        await factory.waitUntilEntered()
        let delegate = NativeApplicationDelegate()
        delegate.bindDeviceServices(device)
        let held = try XCTUnwrap(device.prepareForNativeQuit())
        XCTAssertTrue(held.freeze())
        XCTAssertEqual(delegate.quitCoordinator.requestTermination { _ in XCTFail("Refusal must be synchronous") }, .terminateCancel)
        XCTAssertEqual(delegate.quitCoordinator.errorMessage,
            "Fusion's local data service is already preparing to close. Wait for that Quit attempt to finish or cancel it, then try again.")
        held.cancel()
        XCTAssertEqual(delegate.quitCoordinator.requestTermination { _ in XCTFail("Refusal must be synchronous") }, .terminateCancel)
        XCTAssertEqual(delegate.quitCoordinator.errorMessage,
            "Fusion is still reopening local data after a cancelled Quit. Wait for that work to finish, then try Quit again.")
        await factory.release()
        await starting.value
        await device.start()
        XCTAssertNil(device.nativeQuitRefusalReason)
    }

    func testFreezeWhileFactoryPendingRetainsOneServiceForCancelRetry() async throws {
        let owner = LocalProfileID()
        let profile = DeviceQuitProfile(owner: owner)
        let chat = NativeChatLibraryService(
            ownerID: owner,
            profile: profile,
            storage: NativeChatThreadMemoryStorage()
        )
        let factory = DeviceQuitGatedFactory(chat: chat)
        let device = NativeDeviceServices(
            projectStorage: DeviceQuitProjectStore(),
            profileStore: profile,
            chatServiceFactory: { try await factory.make(owner: $0) }
        )
        let preparation = try XCTUnwrap(device.prepareForNativeQuit())

        let starting = Task { @MainActor in await device.start() }
        await factory.waitUntilEntered()
        XCTAssertTrue(preparation.isCurrent())
        XCTAssertTrue(preparation.freeze())
        XCTAssertTrue(preparation.isCurrent())
        await device.start()
        XCTAssertEqual(factory.callCount, 1)
        XCTAssertNil(device.profileID)
        XCTAssertNil(device.projects)
        XCTAssertNil(device.chats)

        let drainResult = DeviceQuitResultBox()
        let draining = Task { @MainActor in
            await drainResult.markStarted()
            let result = await preparation.drain()
            await drainResult.finish(result)
            return result
        }
        await drainResult.waitUntilStarted()
        let completedWhileGated = await drainResult.isFinished
        XCTAssertFalse(completedWhileGated)

        await factory.release()
        await starting.value
        let drained = await draining.value
        XCTAssertTrue(drained)
        XCTAssertEqual(device.state, .failed(NativeChatLibraryServiceError.shuttingDown.localizedDescription))
        XCTAssertNil(device.profileID)
        XCTAssertNil(device.projects)
        XCTAssertNil(device.chats)
        XCTAssertEqual(chat.state, .shuttingDown)
        XCTAssertEqual(factory.callCount, 1)

        preparation.cancel()
        await device.start()

        XCTAssertEqual(device.state, .ready)
        let published = try XCTUnwrap(device.chats)
        XCTAssertTrue(published === chat)
        XCTAssertEqual(factory.callCount, 1)
        _ = try await published.createThread()
    }

    func testCancelledQuitKeepsWorkspaceReadyWhileRetainedTerminalNeedsRecovery() async throws {
        let ownerID = LocalProfileID()
        let profile = DeviceQuitProfile(owner: ownerID)
        let storage = DeviceQuitTerminalFaultStorage()
        let chat = NativeChatLibraryService(ownerID: ownerID, profile: profile, storage: storage)
        let factory = DeviceQuitFixedFactory(chat: chat)
        let device = NativeDeviceServices(
            projectStorage: DeviceQuitProjectStore(),
            profileStore: profile,
            chatServiceFactory: { try factory.make(owner: $0) }
        )
        await device.start()
        let publishedProjects = try XCTUnwrap(device.projects)
        let publishedChats = try XCTUnwrap(device.chats)
        XCTAssertTrue(publishedChats === chat)

        let created = try await chat.createThread()
        let runOwner = NativeChatRunOwner(
            paneID: quitUUID(10),
            threadID: created.id,
            selectionGeneration: 1,
            requestID: "quit-terminal"
        )
        try chat.reserveRun(runOwner)
        let (running, _) = try await chat.beginExecution(
            prompt: "retain this running response",
            userMessageID: quitUUID(11),
            assistantMessageID: quitUUID(12),
            provider: .developerDefault,
            owner: runOwner
        )
        await storage.enableTerminalFailure()
        do {
            _ = try await chat.terminalizeExecution(owner: runOwner, status: .cancelled)
            XCTFail("Faulted terminal unexpectedly committed")
        } catch NativeChatLibraryError.unavailable {}

        let preparation = try XCTUnwrap(device.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        let drained = await preparation.drain()
        XCTAssertFalse(drained)
        preparation.cancel()
        let cancelled = await chat.cancelShutdownAndWait()
        XCTAssertFalse(cancelled)
        await device.start()

        XCTAssertEqual(device.state, .ready)
        XCTAssertEqual(device.profileID, ownerID)
        XCTAssertTrue(device.projects === publishedProjects)
        XCTAssertTrue(device.chats === publishedChats)
        XCTAssertNotNil(chat.recoveryReason)
        XCTAssertFalse(chat.canMutate)
        XCTAssertEqual(chat.thread(id: created.id), running)

        await storage.disableTerminalFailure()
        await chat.retryRecovery()
        let thawed = await chat.cancelShutdownAndWait()
        XCTAssertTrue(thawed)
        await device.start()

        XCTAssertEqual(device.state, .ready)
        XCTAssertTrue(device.projects === publishedProjects)
        XCTAssertTrue(device.chats === publishedChats)
        XCTAssertNil(chat.recoveryReason)
        XCTAssertTrue(chat.canMutate)
        XCTAssertFalse(chat.isCurrent(runOwner))
        let durable = try await storage.load(ownerID: ownerID)
        let terminal = try XCTUnwrap(durable.threads.first(where: { $0.id == created.id }))
        XCTAssertEqual(terminal.executions.first?.status, .cancelled)
        let terminalCommitCount = await storage.terminalCommitCount
        XCTAssertEqual(terminalCommitCount, 1)
        _ = try await chat.createThread()
    }

    private func quitUUID(_ byte: UInt8) -> UUID {
        UUID(uuid: (0xE0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
    }
}

private actor DeviceQuitProjectStore: ProjectGrantStoring {
    func load() -> ProjectGrantDocument? { nil }
    func replace(_: ProjectGrantRecord, expecting _: ProjectGrantRecord?) -> Bool { false }
    func remove(_: ProjectGrantRecord) -> Bool { false }
}

private actor DeviceQuitProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var highWater: UInt64 = 0
    init(owner: LocalProfileID) { self.owner = owner }
    func bootstrap() async throws -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) async throws -> NativeChatMutationID {
        guard ownerID == owner, highWater < .max else { throw NativeDeviceProfileError.ownerConflict }
        highWater += 1
        return try NativeChatMutationID(sequence: highWater)
    }
    func readChatMutationSequence(for ownerID: LocalProfileID) async throws -> UInt64 {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        return highWater
    }
}

@MainActor
private final class DeviceQuitGatedFactory {
    let chat: NativeChatLibraryService
    private let gate = DeviceQuitAsyncGate()
    private(set) var callCount = 0
    init(chat: NativeChatLibraryService) { self.chat = chat }
    func make(owner: LocalProfileID) async throws -> NativeChatLibraryService {
        guard owner == chat.ownerID else { throw NativeDeviceProfileError.ownerConflict }
        callCount += 1
        await gate.enterAndWait()
        return chat
    }
    func waitUntilEntered() async { await gate.waitUntilEntered() }
    func release() async { await gate.release() }
}

@MainActor
private final class DeviceQuitFixedFactory {
    let chat: NativeChatLibraryService
    private(set) var callCount = 0
    init(chat: NativeChatLibraryService) { self.chat = chat }
    func make(owner: LocalProfileID) throws -> NativeChatLibraryService {
        guard owner == chat.ownerID else { throw NativeDeviceProfileError.ownerConflict }
        callCount += 1
        return chat
    }
}

private actor DeviceQuitAsyncGate {
    private var entered = false
    private var released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    func enterAndWait() async {
        entered = true
        let observers = entryWaiters
        entryWaiters.removeAll()
        observers.forEach { $0.resume() }
        if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
    }
    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }
    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private actor DeviceQuitResultBox {
    private var started = false
    private var result: Bool?
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    var isFinished: Bool { result != nil }
    func markStarted() {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }
    func finish(_ value: Bool) { result = value }
}

private actor DeviceQuitTerminalFaultStorage: NativeChatThreadStoring {
    private let base = NativeChatThreadMemoryStorage()
    private var terminalFailureEnabled = false
    private(set) var terminalCommitCount = 0

    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument {
        try await base.load(ownerID: ownerID)
    }

    func mutate(
        ownerID: LocalProfileID,
        mutationID: NativeChatMutationID,
        mutation: NativeChatStorageMutation
    ) async throws -> NativeChatStorageMutationResult {
        try await mutate(
            ownerID: ownerID,
            mutationID: mutationID,
            mutation: mutation,
            authorization: nil
        )
    }

    func mutate(
        ownerID: LocalProfileID,
        mutationID: NativeChatMutationID,
        mutation: NativeChatStorageMutation,
        authorization: NativeChatCompletionAuthorization?
    ) async throws -> NativeChatStorageMutationResult {
        if mutation.kind == .terminalExecution, terminalFailureEnabled {
            throw NativeChatLibraryError.unavailable
        }
        let result = try await base.mutate(
            ownerID: ownerID,
            mutationID: mutationID,
            mutation: mutation,
            authorization: authorization
        )
        if mutation.kind == .terminalExecution, !result.replayed {
            terminalCommitCount += 1
        }
        return result
    }

    func enableTerminalFailure() { terminalFailureEnabled = true }
    func disableTerminalFailure() { terminalFailureEnabled = false }
}
