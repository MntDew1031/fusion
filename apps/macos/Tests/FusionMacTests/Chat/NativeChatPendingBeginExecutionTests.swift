import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatPendingBeginExecutionTests: XCTestCase {
    func testPendingBeginFreezesRecordsBeforeReservationAndCannotBeReused() async throws {
        let profileID = LocalProfileID()
        let profile = PendingBeginProfile(profileID)
        let clock = PendingBeginClock(Date(timeIntervalSince1970: 2_000_000_000))
        let storage = NativeChatThreadMemoryStorage()
        let library = NativeChatLibraryService(
            ownerID: profileID, profile: profile, storage: storage, now: { clock.read() }
        )
        await library.load()
        let thread = try await library.createThread()
        let owner = NativeChatRunOwner(
            paneID: UUID(), threadID: thread.id, selectionGeneration: 1,
            requestID: "pending-begin-test"
        )
        let userID = UUID(), assistantID = UUID()
        let pending = try library.makePendingBeginExecution(
            prompt: "Frozen prompt", userMessageID: userID,
            assistantMessageID: assistantID, provider: .developerDefault, owner: owner
        )
        let capturedMessage = pending.userMessage
        let capturedExecution = pending.context.runningExecution
        clock.set(Date(timeIntervalSince1970: 2_000_000_100))

        try library.reserveRun(owner)
        let (committed, context) = try await library.beginExecution(pending)
        XCTAssertEqual(context.userMessage, capturedMessage)
        XCTAssertEqual(context.runningExecution, capturedExecution)
        XCTAssertEqual(context.owner, owner)
        XCTAssertEqual(context.assistantMessageID, assistantID)
        XCTAssertEqual(committed.messages, [capturedMessage])
        XCTAssertEqual(committed.executions, [capturedExecution])
        XCTAssertLessThan(capturedExecution.startedAtMilliseconds, 2_000_000_100_000)

        do {
            _ = try await library.beginExecution(pending)
            XCTFail("A consumed pending begin was accepted twice")
        } catch {
            XCTAssertEqual(error as? NativeChatLibraryServiceError, .staleSelection)
        }
        XCTAssertEqual(library.thread(id: thread.id)?.messages, [capturedMessage])
        let readBack = try await storage.load(ownerID: profileID)
        XCTAssertEqual(readBack.threads.first?.messages, [capturedMessage])
        XCTAssertEqual(readBack.threads.first?.executions, [capturedExecution])
    }

    func testPendingBeginAllowsTitleOnlyRebind() async throws {
        let profileID = LocalProfileID()
        let storage = NativeChatThreadMemoryStorage()
        let library = NativeChatLibraryService(
            ownerID: profileID, profile: PendingBeginProfile(profileID), storage: storage
        )
        await library.load()
        let thread = try await library.createThread()
        let owner = NativeChatRunOwner(
            paneID: UUID(), threadID: thread.id, selectionGeneration: 1,
            requestID: "pending-title-test"
        )
        let pending = try library.makePendingBeginExecution(
            prompt: "Keep this payload", userMessageID: UUID(),
            assistantMessageID: UUID(), provider: .developerDefault, owner: owner
        )
        let renamed = try await library.rename(
            threadID: thread.id, expectedRevision: thread.revision, title: "New title"
        )
        try library.reserveRun(owner)
        let (committed, _) = try await library.beginExecution(pending)
        XCTAssertEqual(committed.title, renamed.title)
        XCTAssertEqual(committed.messages, [pending.userMessage])
        XCTAssertEqual(committed.executions, [pending.context.runningExecution])
        let readBack = try await storage.load(ownerID: profileID)
        XCTAssertEqual(readBack.threads.first?.messages, [pending.userMessage])
    }
}

private actor PendingBeginProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0

    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private final class PendingBeginClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ date: Date) { self.date = date }
    func read() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return date
    }
    func set(_ date: Date) {
        lock.lock()
        defer { lock.unlock() }
        self.date = date
    }
}
