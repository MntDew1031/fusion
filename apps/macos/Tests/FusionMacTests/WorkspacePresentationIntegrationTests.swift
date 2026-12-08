import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspacePresentationIntegrationTests: XCTestCase {
    func testRestoredLayoutConstructsExactPanesAndResolvesSameAndDifferentChatSelectionsOnBind() async throws {
        let owner = LocalProfileID(), profile = PresentationIntegrationProfile(owner)
        let chatStorage = NativeChatThreadMemoryStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: chatStorage)
        await library.load()
        let firstThread = try await library.createThread()
        let secondThread = try await library.createThread()

        let firstChat = PaneInstance(id: UUID(), kind: .chat)
        let secondChat = PaneInstance(id: UUID(), kind: .chat)
        let thirdChat = PaneInstance(id: UUID(), kind: .chat)
        let code = PaneInstance(id: UUID(), kind: .code)
        let terminal = PaneInstance(id: UUID(), kind: .terminal)
        let layout = try WorkspaceLayout(
            panes: [firstChat, secondChat, thirdChat, code, terminal],
            focusedPaneID: firstChat.id
        )
        let sceneID = UUID()
        let scene = try WorkspaceScenePresentation(
            sceneID: sceneID,
            revision: 4,
            layout: layout,
            chatSelections: [
                WorkspaceChatSelection(paneID: firstChat.id, threadID: firstThread.id),
                WorkspaceChatSelection(paneID: secondChat.id, threadID: firstThread.id),
                WorkspaceChatSelection(paneID: thirdChat.id, threadID: secondThread.id)
            ]
        )
        let saved = try WorkspacePresentationDocument(
            profileID: owner, revision: 9, preferredSceneID: sceneID, scenes: [scene]
        )
        let (presentationStorage, session) = await presentationSession(owner: owner, document: saved)
        let runtime = PresentationIntegrationRuntime()
        var runtimeCreations = 0
        var helperResolutions = 0
        let terminals = WorkspaceTerminalStore(resolveHelper: {
            helperResolutions += 1
            throw PresentationIntegrationFailure.unexpectedTerminalLaunch
        })

        let workspace = WorkspaceStore(
            makeChatRuntime: { runtimeCreations += 1; return runtime },
            terminals: terminals,
            presentationSession: session
        )

        XCTAssertEqual(workspace.layout, layout, "Restored identities must be installed before pane stores are built")
        XCTAssertEqual(runtimeCreations, 3)
        XCTAssertNotNil(workspace.chatStore(for: firstChat.id))
        XCTAssertNotNil(workspace.chatStore(for: secondChat.id))
        XCTAssertNotNil(workspace.chatStore(for: thirdChat.id))
        XCTAssertNil(workspace.chatStore(for: code.id))
        XCTAssertNil(workspace.chatStore(for: terminal.id))
        XCTAssertEqual(terminals.occupiedCount, 0)
        XCTAssertTrue(terminals.renderers.isEmpty)
        XCTAssertEqual(helperResolutions, 0)
        let requestsBeforeBinding = await runtime.requestCount()
        XCTAssertEqual(requestsBeforeBinding, 0)

        workspace.bindChatLibrary(library)

        XCTAssertEqual(workspace.chatStore(for: firstChat.id)?.selectedThreadID, firstThread.id)
        XCTAssertEqual(workspace.chatStore(for: secondChat.id)?.selectedThreadID, firstThread.id)
        XCTAssertEqual(workspace.chatStore(for: thirdChat.id)?.selectedThreadID, secondThread.id)
        let requestsAfterBinding = await runtime.requestCount()
        XCTAssertEqual(requestsAfterBinding, 0, "Restoring presentation must not start provider work")
        XCTAssertEqual(helperResolutions, 0, "Restoring a Terminal placeholder must not resolve or launch a helper")
        let unchangedPresentation = await presentationStorage.load()
        XCTAssertEqual(unchangedPresentation, saved)

        _ = await workspace.finishNativeClose()?.value
    }

    func testMissingAndExplicitEmptyRestoredSelectionsStayEmptyAcrossLibraryRebind() async throws {
        let owner = LocalProfileID(), profile = PresentationIntegrationProfile(owner)
        let chatStorage = NativeChatThreadMemoryStorage()
        let firstLibrary = NativeChatLibraryService(ownerID: owner, profile: profile, storage: chatStorage)
        await firstLibrary.load()
        let deleted = try await firstLibrary.createThread()
        let recent = try await firstLibrary.createThread()
        let confirmation = try XCTUnwrap(firstLibrary.makeDeleteConfirmation(threadID: deleted.id))
        try await firstLibrary.delete(confirmation)
        XCTAssertEqual(firstLibrary.recentThreads.map(\.id), [recent.id])

        let missingPane = PaneInstance(id: UUID(), kind: .chat)
        let emptyPane = PaneInstance(id: UUID(), kind: .chat)
        let layout = try WorkspaceLayout(
            panes: [missingPane, emptyPane], focusedPaneID: missingPane.id
        )
        let sceneID = UUID()
        let scene = try WorkspaceScenePresentation(
            sceneID: sceneID,
            revision: 1,
            layout: layout,
            chatSelections: [
                WorkspaceChatSelection(paneID: missingPane.id, threadID: deleted.id),
                WorkspaceChatSelection(paneID: emptyPane.id, threadID: nil)
            ]
        )
        let document = try WorkspacePresentationDocument(
            profileID: owner, revision: 1, preferredSceneID: sceneID, scenes: [scene]
        )
        let (_, session) = await presentationSession(owner: owner, document: document)
        let workspace = WorkspaceStore(
            makeChatRuntime: { PresentationIntegrationRuntime() },
            presentationSession: session
        )

        workspace.bindChatLibrary(firstLibrary)
        XCTAssertNil(workspace.chatStore(for: missingPane.id)?.selectedThreadID)
        XCTAssertNil(workspace.chatStore(for: emptyPane.id)?.selectedThreadID)

        let rebound = NativeChatLibraryService(ownerID: owner, profile: profile, storage: chatStorage)
        await rebound.load()
        XCTAssertEqual(rebound.recentThreads.map(\.id), [recent.id])
        workspace.bindChatLibrary(rebound)
        XCTAssertNil(workspace.chatStore(for: missingPane.id)?.selectedThreadID,
                     "A deleted restored ID must not fall back to the most recent chat")
        XCTAssertNil(workspace.chatStore(for: emptyPane.id)?.selectedThreadID,
                     "An explicit restored nil must not become a fresh default on rebind")

        _ = await workspace.finishNativeClose()?.value
    }

    func testFreshDefaultSelectsRecentAndSelectionAndDeletionPersistAfterScheduledFlush() async throws {
        let owner = LocalProfileID(), profile = PresentationIntegrationProfile(owner)
        let chatStorage = NativeChatThreadMemoryStorage()
        let clock = PresentationIntegrationClock()
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: chatStorage, now: { clock.now() }
        )
        await library.load()
        let older = try await library.createThread()
        clock.advance()
        let recent = try await library.createThread()
        XCTAssertGreaterThan(recent.updatedAtMilliseconds, older.updatedAtMilliseconds,
                             "This fixture requires distinct recency, not the UUID tie-breaker")
        XCTAssertEqual(library.recentThreads.first?.id, recent.id)

        let (presentationStorage, session) = await presentationSession(owner: owner, document: nil)
        let workspace = WorkspaceStore(
            makeChatRuntime: { PresentationIntegrationRuntime() },
            presentationSession: session
        )
        let paneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        workspace.bindChatLibrary(library)
        XCTAssertEqual(workspace.chatStore(for: paneID)?.selectedThreadID, recent.id,
                       "Only a genuinely fresh pane adopts the most recent chat")

        workspace.selectChat(threadID: older.id)
        try await eventually {
            guard await session.flush(), let saved = await presentationStorage.load(),
                  let scene = saved.scenes.first(where: { $0.sceneID == session.sceneID }) else { return false }
            return scene.chatSelections == [WorkspaceChatSelection(paneID: paneID, threadID: older.id)]
        }

        let deletion = try XCTUnwrap(library.makeDeleteConfirmation(threadID: older.id))
        try await library.delete(deletion)
        XCTAssertNil(workspace.chatStore(for: paneID)?.selectedThreadID)
        XCTAssertEqual(workspace.chatStore(for: paneID)?.draft, "")
        try await eventually {
            guard await session.flush(), let saved = await presentationStorage.load(),
                  let scene = saved.scenes.first(where: { $0.sceneID == session.sceneID }) else { return false }
            return scene.chatSelections == [WorkspaceChatSelection(paneID: paneID, threadID: nil)] &&
                scene.composerDrafts.isEmpty
        }

        _ = await workspace.finishNativeClose()?.value
    }

    func testFinishNativeClosePersistsLiveSelectionBeforeRetiringPaneStores() async throws {
        let owner = LocalProfileID(), profile = PresentationIntegrationProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let thread = try await library.createThread()
        let (presentationStorage, session) = await presentationSession(owner: owner, document: nil)
        let workspace = WorkspaceStore(
            makeChatRuntime: { PresentationIntegrationRuntime() },
            presentationSession: session
        )
        let expectedLayout = workspace.layout
        let paneID = try XCTUnwrap(expectedLayout.panes.first(where: { $0.kind == .chat })?.id)

        workspace.bindChatLibrary(library)
        XCTAssertEqual(workspace.chatStore(for: paneID)?.selectedThreadID, thread.id)
        let close = try XCTUnwrap(workspace.finishNativeClose())
        _ = await close.value

        let stored = await presentationStorage.load()
        let saved = try XCTUnwrap(stored)
        let scene = try XCTUnwrap(saved.scenes.first(where: { $0.sceneID == session.sceneID }))
        XCTAssertEqual(scene.layout, expectedLayout)
        XCTAssertEqual(scene.chatSelections, [WorkspaceChatSelection(paneID: paneID, threadID: thread.id)])
        XCTAssertTrue(workspace.isClosed)
    }

    func testQuitDrainFlushesQueuedLatestLayoutAfterLibraryBeginsShutdown() async throws {
        let owner = LocalProfileID(), profile = PresentationIntegrationProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let thread = try await library.createThread()
        let (presentationStorage, session) = await presentationSession(owner: owner, document: nil)
        let workspace = WorkspaceStore(
            makeChatRuntime: { PresentationIntegrationRuntime() },
            presentationSession: session
        )
        workspace.nativeCloseIsProtected = { true }
        workspace.bindChatLibrary(library)

        workspace.add(.chat)
        let expectedLayout = workspace.layout
        let expectedSelections = expectedLayout.panes.filter { $0.kind == .chat }.map {
            WorkspaceChatSelection(paneID: $0.id, threadID: thread.id)
        }
        XCTAssertEqual(expectedSelections.count, 2)

        let shutdownID = UUID()
        library.beginShutdown(attemptID: shutdownID)
        let preparation = try XCTUnwrap(workspace.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        let didDrain = await preparation.drain()
        XCTAssertTrue(didDrain)

        let stored = await presentationStorage.load()
        let saved = try XCTUnwrap(stored)
        let scene = try XCTUnwrap(saved.scenes.first(where: { $0.sceneID == session.sceneID }))
        XCTAssertEqual(scene.layout, expectedLayout)
        XCTAssertEqual(scene.chatSelections, expectedSelections)

        preparation.finish()
        _ = await workspace.finishNativeClose()?.value
    }

    private func presentationSession(
        owner: LocalProfileID,
        document: WorkspacePresentationDocument?
    ) async -> (WorkspacePresentationMemoryStorage, WorkspacePresentationSession) {
        let storage = WorkspacePresentationMemoryStorage(document)
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await coordinator.load()
        return (storage, coordinator.claim(sceneID: document?.preferredSceneID))
    }

    private func eventually(
        timeout: Duration = .seconds(2),
        _ condition: @escaping @MainActor () async -> Bool
    ) async throws {
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: timeout)
        while !(await condition()) {
            guard clock.now < deadline else { throw PresentationIntegrationFailure.timedOut }
            await Task.yield()
        }
    }
}

private enum PresentationIntegrationFailure: Error {
    case timedOut
    case unexpectedTerminalLaunch
}

/// The two creations can otherwise land in the same wall-clock millisecond;
/// equal timestamps intentionally sort by UUID instead of creation order.
private final class PresentationIntegrationClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = Date(timeIntervalSince1970: 2_000_000_000)

    func now() -> Date { lock.withLock { instant } }
    func advance() { lock.withLock { instant.addTimeInterval(1) } }
}

private actor PresentationIntegrationProfile: NativeDeviceProfileProviding {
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

private actor PresentationIntegrationRuntime: NativeChatRuntime {
    private var requests = 0

    nonisolated func events(
        for request: NativeRuntimeGenerateRequest
    ) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await self.recordRequest()
                continuation.finish()
            }
        }
    }

    func cancel(requestID: String) {}
    func requestCount() -> Int { requests }
    private func recordRequest() { requests += 1 }
}
