import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatArchivePagingPaneTests: XCTestCase {
    func test74WRetrySourceOnEarlierPageIsHiddenButManualSameTextRemainsVisible() async throws {
        for explicitRetry in [false, true] {
            let threadID = UUID()
            let source = try message("Same text", at: 101)
            let replacement = try NativeChatMessageRecord(role: .user, content: "Same text",
                createdAt: Date(timeIntervalSince1970: 103), retrySourceMessageID: explicitRetry ? source.id : nil)
            let active = try makeThread(id: threadID, messages: [replacement])
            let failure = try NativeChatExecutionRecord(executionID: "earlier-failure", userMessageID: source.id,
                startedAtMilliseconds: 101_000, completedAtMilliseconds: 102_000, providerKind: "custom",
                providerID: "fixture", modelID: "fixture", status: .error, failureCode: .providerFailedWithoutOutput)
            let archived = try NativeChatThreadRecord(id: threadID, title: "Archive",
                createdAt: Date(timeIntervalSince1970: 100), updatedAt: Date(timeIntervalSince1970: 102),
                messages: [source], executions: [failure])
            let (library, pane, pager) = try await makePane(threads: [active], selectedThreadID: threadID,
                outcomes: [.success(.init(chunk: archived, earlier: nil, hasNewerMessages: true))])
            defer { _ = library; _ = pane.retire(); withExtendedLifetime(pager) {} }
            XCTAssertTrue(pane.canLoadEarlierArchiveHistory)
            pane.loadEarlierArchiveHistory()
            try await eventually { !pane.isLoadingEarlierArchiveHistory }
            XCTAssertEqual(pager.callCount, 1)
            XCTAssertEqual(transcriptMessages(pane).count, explicitRetry ? 1 : 2)
            let terminals = pane.transcriptItems.filter { if case .terminal = $0 { return true }; return false }
            XCTAssertEqual(terminals.count, explicitRetry ? 0 : 1)
        }
    }

    func testEmptyTailArchivePagePrependsReadOnlyMessagesAndExhaustsPaging() async throws {
        let threadID = UUID()
        let active = try makeThread(id: threadID, messages: [])
        let archived = try makeThread(id: threadID, messages: [
            try message("archived", at: 101)
        ])
        let (library, pane, pager) = try await makePane(
            threads: [active],
            selectedThreadID: threadID,
            outcomes: [.success(.init(chunk: archived, earlier: nil, hasNewerMessages: false))]
        )
        defer { _ = library; _ = pane.retire() }

        XCTAssertTrue(pane.canLoadEarlierArchiveHistory)
        pane.loadEarlierArchiveHistory()
        try await eventually { !pane.isLoadingEarlierArchiveHistory }

        XCTAssertEqual(transcriptMessages(pane), ["archived"])
        XCTAssertTrue(pane.messages.isEmpty, "archive presentation must never enter inference history")
        XCTAssertFalse(pane.hasEarlierArchiveHistory)
        XCTAssertFalse(pane.showsArchiveHistoryPaging)
        XCTAssertEqual(pager.callCount, 1)
    }

    func testTailResolutionDoesNotConcatenateDuplicateTranscriptItems() async throws {
        let threadID = UUID()
        let current = try makeThread(id: threadID, messages: [
            try message("current", at: 101)
        ])
        let (library, pane, pager) = try await makePane(
            threads: [current],
            selectedThreadID: threadID,
            outcomes: [.success(.init(chunk: current, earlier: nil, hasNewerMessages: false))]
        )
        defer { _ = library; _ = pane.retire() }

        pane.loadEarlierArchiveHistory()
        try await eventually { !pane.isLoadingEarlierArchiveHistory }

        XCTAssertEqual(transcriptMessages(pane), ["current"])
        XCTAssertEqual(pane.transcriptItems.count, 1)
        XCTAssertEqual(pager.callCount, 1)
    }

    func testArchivePagingFailureKeepsRetryAvailableAndRetryPublishesPage() async throws {
        let threadID = UUID()
        let active = try makeThread(id: threadID, messages: [])
        let archived = try makeThread(id: threadID, messages: [
            try message("recovered archive", at: 101)
        ])
        let (library, pane, pager) = try await makePane(
            threads: [active],
            selectedThreadID: threadID,
            outcomes: [
                .failure(NativeChatLibraryServiceError.notReady),
                .success(.init(chunk: archived, earlier: nil, hasNewerMessages: false)),
            ]
        )
        defer { _ = library; _ = pane.retire() }

        pane.loadEarlierArchiveHistory()
        try await eventually { pane.archiveHistoryErrorMessage != nil }
        XCTAssertTrue(pane.canLoadEarlierArchiveHistory)
        XCTAssertTrue(pane.showsArchiveHistoryPaging)

        pane.loadEarlierArchiveHistory()
        try await eventually { !pane.isLoadingEarlierArchiveHistory && pane.archiveHistoryErrorMessage == nil }

        XCTAssertEqual(transcriptMessages(pane), ["recovered archive"])
        XCTAssertEqual(pager.callCount, 2)
    }

    func testCancelledOrFailedPageKeepsVisibleContentAndUnsentDraft() async throws {
        for failure in [CancellationError() as any Error, NativeChatLibraryServiceError.notReady] {
            let threadID = UUID()
            let active = try makeThread(id: threadID, messages: [
                try message("Useful visible answer", at: 101)
            ])
            let (library, pane, pager) = try await makePane(
                threads: [active], selectedThreadID: threadID, outcomes: [.failure(failure)]
            )
            defer { _ = library; _ = pane.retire() }
            pane.draft = "Keep my unsent question"
            let before = pane.transcriptItems

            pane.loadEarlierArchiveHistory()
            try await eventually { pager.callCount == 1 && !pane.isLoadingEarlierArchiveHistory }

            XCTAssertEqual(pane.transcriptItems, before)
            XCTAssertEqual(pane.draft, "Keep my unsent question")
            XCTAssertTrue(pane.canLoadEarlierArchiveHistory)
            XCTAssertEqual(library.thread(id: threadID), active)
        }
    }

    func testTerminalArchiveFailureGuidesReopenWithoutOfferingRetry() async throws {
        let threadID = UUID()
        let active = try makeThread(id: threadID, messages: [])
        let (library, pane, pager) = try await makePane(
            threads: [active],
            selectedThreadID: threadID,
            outcomes: [.failure(NativeChatLibraryError.unsafeStorage)]
        )
        defer { _ = library; _ = pager; _ = pane.retire() }

        pane.loadEarlierArchiveHistory()
        try await eventually { pane.archiveHistoryErrorMessage != nil }

        XCTAssertEqual(
            pane.archiveHistoryErrorMessage,
            "Archived history is unavailable in this session. Reopen Fusion to verify and reload it."
        )
        XCTAssertFalse(pane.archiveHistoryRetryAvailable)
        XCTAssertFalse(pane.canLoadEarlierArchiveHistory)
        XCTAssertTrue(pane.showsArchiveHistoryPaging)
    }

    func testArchivedTerminalPresentationNeverOffersRetry() throws {
        let user = try message("old request", at: 101)
        let execution = try NativeChatExecutionRecord(
            executionID: "archived-run",
            userMessageID: user.id,
            startedAtMilliseconds: 101_000,
            completedAtMilliseconds: 102_000,
            providerKind: "local",
            providerID: "archive",
            modelID: "archived-model",
            status: .cancelled
        )
        let thread = try NativeChatThreadRecord(
            title: "Archive",
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 102),
            messages: [user],
            executions: [execution]
        )

        let items = NativeChatTranscriptPresenter.items(for: thread, allowsRetry: false)
        guard case .terminal(_, let presentation) = try XCTUnwrap(items.last) else {
            return XCTFail("Expected archived terminal presentation")
        }
        XCTAssertFalse(presentation.isRetryEligible)
    }

    func testEarlierHistoryIntentDisablesQueuedFollowToLatest() {
        var controller = ChatTranscriptFollowController()
        let first = ChatTranscriptScrollSignal(
            transcriptRevision: 1,
            streamingRevision: 0,
            hasError: false
        )
        XCTAssertNotNil(controller.observeContent(first))

        controller.preservePositionForEarlierContent()
        let prepended = ChatTranscriptScrollSignal(
            transcriptRevision: 2,
            streamingRevision: 0,
            hasError: false
        )
        XCTAssertNil(controller.observeContent(prepended))
        XCTAssertFalse(controller.isFollowing)

        let nextThread = ChatTranscriptScrollSignal(
            transcriptRevision: 3,
            streamingRevision: 0,
            hasError: false
        )
        XCTAssertNotNil(controller.resetForSelection(nextThread))
        XCTAssertTrue(controller.isFollowing)
    }

    func testThreadWithoutArchiveDoesNotOfferPagingOrReadTheSource() async throws {
        let threadID = UUID()
        let active = try makeThread(id: threadID, messages: [try message("current", at: 101)])
        let pager = ArchivePagingPagerStub(outcomes: [])
        pager.hasArchivedHistory = false
        let (library, pane, _) = try await makePane(
            threads: [active], selectedThreadID: threadID, pager: pager
        )
        defer { _ = library; _ = pager; _ = pane.retire() }

        XCTAssertFalse(pane.showsArchiveHistoryPaging)
        XCTAssertFalse(pane.canLoadEarlierArchiveHistory)
        pane.loadEarlierArchiveHistory()
        XCTAssertEqual(pager.callCount, 0)
    }

    func testSelectionChangeRejectsLateArchivePageFromPreviousThread() async throws {
        let firstID = UUID(), secondID = UUID()
        let first = try makeThread(id: firstID, messages: [])
        let second = try makeThread(id: secondID, messages: [
            try message("second thread", at: 201)
        ], createdAt: 200)
        let late = try makeThread(id: firstID, messages: [
            try message("late first thread archive", at: 101)
        ])
        let pager = ArchivePagingPagerStub(outcomes: [])
        pager.holdNextRequest = true
        let (library, pane, _) = try await makePane(
            threads: [first, second],
            selectedThreadID: firstID,
            pager: pager
        )
        defer { _ = library; _ = pane.retire() }

        pane.loadEarlierArchiveHistory()
        try await eventually { pager.hasHeldRequest }
        pane.select(threadID: secondID)
        XCTAssertFalse(pane.isLoadingEarlierArchiveHistory)
        pager.resumeHeld(with: .success(.init(chunk: late, earlier: nil, hasNewerMessages: false)))
        try await Task.sleep(for: .milliseconds(20))

        XCTAssertEqual(pane.selectedThreadID, secondID)
        XCTAssertEqual(transcriptMessages(pane), ["second thread"])
        XCTAssertNil(pane.archiveHistoryErrorMessage)
    }

    private func makePane(
        threads: [NativeChatThreadRecord],
        selectedThreadID: UUID,
        outcomes: [Result<NativeChatLogicalHistoryPage, Error>] = [],
        pager suppliedPager: ArchivePagingPagerStub? = nil
    ) async throws -> (NativeChatLibraryService, NativeChatPaneStore, ArchivePagingPagerStub) {
        let owner = LocalProfileID()
        let storage = NativeChatThreadMemoryStorage(
            document: try NativeChatLibraryDocument(ownerID: owner, threads: threads)
        )
        let library = NativeChatLibraryService(
            ownerID: owner,
            profile: ArchivePagingProfile(owner),
            storage: storage
        )
        await library.load()
        let pager = suppliedPager ?? ArchivePagingPagerStub(outcomes: outcomes)
        let pane = NativeChatPaneStore(
            paneID: UUID(),
            runtime: ArchivePagingRuntime(),
            provider: .developerDefault,
            library: library,
            archivePager: pager,
            initialSelection: .restored(nil)
        )
        pane.select(threadID: selectedThreadID)
        return (library, pane, pager)
    }

    private func makeThread(
        id: UUID,
        messages: [NativeChatMessageRecord],
        createdAt seconds: TimeInterval = 100
    ) throws -> NativeChatThreadRecord {
        let createdAt = Date(timeIntervalSince1970: seconds)
        let updatedAt = Date(timeIntervalSince1970: max(seconds, Double(messages.last?.createdAtMilliseconds ?? 0) / 1_000))
        return try NativeChatThreadRecord(
            id: id,
            title: "Archive",
            createdAt: createdAt,
            updatedAt: updatedAt,
            messages: messages
        )
    }

    private func message(_ content: String, at seconds: TimeInterval) throws -> NativeChatMessageRecord {
        try NativeChatMessageRecord(
            role: .user,
            content: content,
            createdAt: Date(timeIntervalSince1970: seconds)
        )
    }

    private func transcriptMessages(_ pane: NativeChatPaneStore) -> [String] {
        pane.transcriptItems.compactMap { item in
            guard case .message(let message, _) = item else { return nil }
            return message.content
        }
    }

    private func eventually(
        timeout: Duration = .seconds(2),
        _ condition: @escaping @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() {
            guard clock.now < deadline else { throw ArchivePagingTestError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor
private final class ArchivePagingPagerStub: NativeChatArchivePaging {
    var supportsReadOnlyArchivePaging = true
    var hasArchivedHistory = true
    var holdNextRequest = false
    private(set) var callCount = 0
    private(set) var hasHeldRequest = false
    private var outcomes: [Result<NativeChatLogicalHistoryPage, Error>]
    private var held: CheckedContinuation<NativeChatLogicalHistoryPage, Error>?

    init(outcomes: [Result<NativeChatLogicalHistoryPage, Error>]) {
        self.outcomes = outcomes
    }

    func hasEarlierArchivedHistory(threadID: UUID) -> Bool { hasArchivedHistory }

    func readOnlyArchivePage(
        threadID: UUID,
        before cursor: NativeChatLogicalHistoryPageCursor?
    ) async throws -> NativeChatLogicalHistoryPage {
        callCount += 1
        if holdNextRequest {
            holdNextRequest = false
            hasHeldRequest = true
            return try await withCheckedThrowingContinuation { held = $0 }
        }
        guard !outcomes.isEmpty else { throw ArchivePagingTestError.unexpectedRequest }
        return try outcomes.removeFirst().get()
    }

    func resumeHeld(with result: Result<NativeChatLogicalHistoryPage, Error>) {
        hasHeldRequest = false
        let continuation = held
        held = nil
        continuation?.resume(with: result)
    }
}

private actor ArchivePagingProfile: NativeDeviceProfileProviding {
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

private struct ArchivePagingRuntime: NativeChatRuntime {
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func cancel(requestID: String) async {}
}

private enum ArchivePagingTestError: Error {
    case timedOut
    case unexpectedRequest
}
