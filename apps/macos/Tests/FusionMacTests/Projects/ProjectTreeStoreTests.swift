import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class ProjectTreeStoreTests: XCTestCase {
    func testAcknowledgedGrantKeepsExplorerLazyThenRealFirstPageAndSearchStayIndependent() async throws {
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let root = try fixture.flat(count: 300)
        let projects = ProjectSearchTestWindow(metadataRoot: fixture.root.appendingPathComponent("grants"))
        let paneID = UUID()
        await projects.owner.syncPanes([paneID])
        let request = try XCTUnwrap(projects.owner.chooseFolder())
        projects.owner.pickerCompleted(.success([root]), request: request)
        projects.owner.confirmConsent()
        await projects.owner.waitForOpening()

        let tree = try XCTUnwrap(projects.owner.trees[paneID])
        XCTAssertEqual(tree.context?.grantID, projects.owner.selection?.grantID)
        XCTAssertTrue(tree.directories.isEmpty)
        tree.openRoot()
        await tree.waitForPendingRequests()
        let firstPage = try XCTUnwrap(tree.directories[.root])
        XCTAssertEqual(firstPage.phase, .partial)
        XCTAssertFalse(firstPage.entries.isEmpty)
        XCTAssertNotNil(firstPage.nextCursor)

        let discovery = try XCTUnwrap(projects.owner.makeQuickOpenDiscovery(paneID: paneID, purpose: .explorer))
        var hits: [ProjectRepositorySearch.Hit] = []
        var status: ProjectRepositorySearch.Status?
        discovery.startRepositorySearch(query: "entry-00299.swift", mode: .names) { result, progress in
            hits = result
            status = progress.status
        }
        await discovery.waitForScan()
        XCTAssertEqual(status, .complete)
        XCTAssertEqual(hits.map(\.entry.displayName), ["entry-00299.swift"])
        XCTAssertTrue(discovery.contains(try XCTUnwrap(hits.first)))
        XCTAssertEqual(tree.directories[.root]?.entries.count, firstPage.entries.count)
        await discovery.retire().value
        await projects.close()
        XCTAssertEqual(projects.budget.snapshot().reservations, 0)
    }

    func testOpeningIsLazyAndEmptyPartialPageNeverBecomesEmptyDirectory() async throws {
        let reader = TreeReaderStub([.page([], partial: true), .page([.file("last.swift")])])
        let (tree, budget, _) = try await makeTree(reader)
        let initialRequests = await reader.requestCount()
        XCTAssertEqual(initialRequests, 0)
        tree.openRoot()
        await tree.waitForPendingRequests()
        XCTAssertEqual(tree.directories[.root]?.phase, .partial)
        XCTAssertTrue(tree.visibleRows.isEmpty)
        let firstPageRequests = await reader.requestCount()
        XCTAssertEqual(firstPageRequests, 1)
        tree.continueScanning(.root)
        await tree.waitForPendingRequests()
        XCTAssertEqual(tree.directories[.root]?.phase, .loaded)
        XCTAssertEqual(tree.visibleRows.map(\.entry.displayName), ["last.swift"])
        XCTAssertEqual(budget.snapshot().count(.loadedNode), 1)
        await tree.close()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testEmptyFinalContinuationPreservesEarlierRows() async throws {
        let reader = TreeReaderStub([.page([.file("first.swift")], partial: true), .page([])])
        let (tree, _, _) = try await makeTree(reader)
        tree.openRoot(); await tree.waitForPendingRequests()
        tree.continueScanning(.root); await tree.waitForPendingRequests()
        XCTAssertEqual(tree.directories[.root]?.phase, .loaded)
        XCTAssertEqual(tree.visibleRows.count, 1)
        XCTAssertNil(tree.directories[.root]?.nextCursor)
        await tree.close()
    }

    func testWrongPublicationBindingAndDuplicateRowsDoNotPopulateTree() async throws {
        let reader = TreeReaderStub([.wrongPane, .page([.file("same")], partial: true), .page([.file("same")])])
        let (tree, budget, _) = try await makeTree(reader)
        tree.openRoot(); await tree.waitForPendingRequests()
        XCTAssertEqual(tree.directories[.root]?.phase, .unavailable(.invalidPage))
        XCTAssertEqual(budget.snapshot().reservations, 0)
        await tree.refresh(.root); await tree.waitForPendingRequests()
        tree.continueScanning(.root); await tree.waitForPendingRequests()
        XCTAssertEqual(tree.directories[.root]?.phase, .unavailable(.directoryChanged))
        XCTAssertEqual(tree.visibleRows.count, 1)
        await tree.close()
    }

    func testNodeLimitPreservesUsefulRowsAndClosesUnacceptedContinuation() async throws {
        let reader = TreeReaderStub([.page([.file("first")], partial: true), .page([.file("second")], partial: true)])
        let (tree, budget, _) = try await makeTree(reader)
        tree.openRoot(); await tree.waitForPendingRequests()
        let otherPane = try budget.reserve([.init(.loadedNode, 19_999)], windowID: tree.windowID)
        tree.continueScanning(.root); await tree.waitForPendingRequests()
        XCTAssertEqual(tree.directories[.root]?.phase, .unavailable(.windowNodeLimit))
        XCTAssertEqual(tree.visibleRows.map(\.entry.displayName), ["first"])
        XCTAssertNil(tree.directories[.root]?.nextCursor)
        let closedCount = await reader.closedCount()
        XCTAssertEqual(closedCount, 1)
        otherPane.release()
        await tree.close()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testDuplicatePanesHaveIndependentExpansionAndSelection() async throws {
        let reader = TreeReaderStub([.page([.directory("src")]), .page([.directory("src")]), .page([.file("file.swift")])])
        let (first, budget, context) = try await makeTree(reader)
        let second = ProjectTreeStore(windowID: first.windowID, paneID: UUID(), reader: reader, budget: budget)
        await configure(second, context)
        first.openRoot(); await first.waitForPendingRequests()
        second.openRoot(); await second.waitForPendingRequests()
        let folder = try XCTUnwrap(first.visibleRows.first?.entry)
        first.select(folder)
        XCTAssertTrue(first.expand(folder))
        await first.waitForPendingRequests()
        XCTAssertEqual(first.visibleRows.count, 2)
        XCTAssertEqual(second.visibleRows.count, 1)
        XCTAssertNil(second.selection)
        XCTAssertEqual(budget.snapshot().count(.loadedNode, windowID: first.windowID), 3)
        await first.close()
        XCTAssertEqual(second.visibleRows.count, 1)
        XCTAssertEqual(budget.snapshot().count(.loadedNode), 1)
        await second.close()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testCollapseDiscardsLateChildPageAndBalancesLoadedRows() async throws {
        let hold = UUID()
        let reader = TreeReaderStub([.page([.directory("src")]), .held(hold, [.file("late.swift")], partial: true)])
        let (tree, budget, _) = try await makeTree(reader)
        tree.openRoot(); await tree.waitForPendingRequests()
        let folder = try XCTUnwrap(tree.visibleRows.first?.entry)
        XCTAssertTrue(tree.expand(folder))
        await reader.waitForRequests(2)
        await tree.collapse(folder.id.relativePath)
        await reader.resume(hold)
        await reader.waitForClosedCursors(1)
        XCTAssertEqual(tree.visibleRows.count, 1)
        XCTAssertNil(tree.directories[folder.id.relativePath])
        XCTAssertEqual(budget.snapshot().count(.loadedNode), 1)
        await tree.close()
    }

    func testRootSwitchRejectsOldGenerationAndClosesItsLateCursor() async throws {
        let hold = UUID()
        let reader = TreeReaderStub([.held(hold, [.file("old.swift")], partial: true), .page([.file("new.swift")])])
        let (tree, budget, oldContext) = try await makeTree(reader)
        tree.openRoot()
        await reader.waitForRequests(1)
        let newContext = ProjectTreeStore.Context(profileID: oldContext.profileID, grantID: ProjectGrantID(),
            grantRevision: 1, rootIdentity: try ProjectFileIdentity(bytes: Data([2])))
        await configure(tree, newContext)
        tree.openRoot(); await tree.waitForPendingRequests()
        await reader.resume(hold)
        await reader.waitForClosedCursors(1)
        XCTAssertEqual(tree.context, newContext)
        XCTAssertEqual(tree.visibleRows.map(\.entry.displayName), ["new.swift"])
        XCTAssertEqual(budget.snapshot().count(.loadedNode), 1)
        await tree.close()
    }

    func testRefreshKeepsOldRowsUntilReplacementSucceedsAndFailurePreservesThem() async throws {
        let hold = UUID()
        let reader = TreeReaderStub([.page([.file("old")]), .held(hold, [.file("replacement")]), .failure(.permissionLost)])
        let (tree, budget, _) = try await makeTree(reader)
        tree.openRoot(); await tree.waitForPendingRequests()
        await tree.refresh(.root)
        await reader.waitForRequests(2)
        XCTAssertEqual(tree.visibleRows.map(\.entry.displayName), ["old"])
        XCTAssertEqual(budget.snapshot().count(.loadedNode), 1)
        await reader.resume(hold)
        await tree.waitForPendingRequests()
        XCTAssertEqual(tree.visibleRows.map(\.entry.displayName), ["replacement"])
        XCTAssertEqual(budget.snapshot().count(.loadedNode), 1)
        await tree.refresh(.root); await tree.waitForPendingRequests()
        XCTAssertEqual(tree.directories[.root]?.phase, .unavailable(.permissionLost))
        XCTAssertEqual(tree.visibleRows.map(\.entry.displayName), ["replacement"])
        await tree.close()
    }

    func testExcludedDirectoriesRequireExplicitExpansionAndSpecialRowsNeverExpand() async throws {
        let reader = TreeReaderStub([.page([.directory("node_modules"), .entry("link", .symbolicLink), .entry("pipe", .special)]),
                                     .page([.file("package.swift")])])
        let (tree, _, _) = try await makeTree(reader)
        tree.openRoot(); await tree.waitForPendingRequests()
        let folder = try XCTUnwrap(tree.visibleRows.first?.entry)
        XCTAssertFalse(tree.expand(folder))
        XCTAssertFalse(tree.expand(tree.visibleRows[1].entry, includingExcluded: true))
        XCTAssertFalse(tree.expand(tree.visibleRows[2].entry, includingExcluded: true))
        let beforeExplicitExpand = await reader.requestCount()
        XCTAssertEqual(beforeExplicitExpand, 1)
        XCTAssertTrue(tree.expand(folder, includingExcluded: true))
        await tree.waitForPendingRequests()
        let lastBinding = await reader.lastBinding()
        XCTAssertTrue(try XCTUnwrap(lastBinding).filter.expandExcludedDirectories)
        await tree.close()
    }

    func testHiddenToggleReplacesGenerationAndExplicitEmptyResultIsEmpty() async throws {
        let reader = TreeReaderStub([.page([]), .page([.file(".hidden")])])
        let (tree, _, _) = try await makeTree(reader)
        tree.openRoot(); await tree.waitForPendingRequests()
        XCTAssertEqual(tree.directories[.root]?.phase, .empty)
        let oldGeneration = tree.generation
        await tree.setShowHidden(true); await tree.waitForPendingRequests()
        XCTAssertGreaterThan(tree.generation, oldGeneration)
        let lastBinding = await reader.lastBinding()
        XCTAssertTrue(try XCTUnwrap(lastBinding).filter.showHidden)
        XCTAssertEqual(tree.visibleRows.map(\.entry.displayName), [".hidden"])
        await tree.close()
    }

    func testSuspendedRefreshCannotOverrideCollapseAndNewExpansion() async throws {
        let hold = UUID()
        let reader = TreeReaderStub([.page([.file("old")], partial: true), .page([.file("new")])])
        let (tree, _, _) = try await makeTree(reader)
        tree.openRoot(); await tree.waitForPendingRequests()
        await reader.holdNextClose(hold)
        let refresh = Task { await tree.refresh(.root) }
        await reader.waitForCloseAttempts(1)
        await tree.collapse(.root)
        tree.openRoot(); await tree.waitForPendingRequests()
        await reader.resume(hold)
        await refresh.value
        await tree.waitForPendingRequests()
        let count = await reader.requestCount()
        XCTAssertEqual(count, 2)
        XCTAssertEqual(tree.visibleRows.map(\.entry.displayName), ["new"])
        XCTAssertEqual(tree.directories[.root]?.phase, .loaded)
        await tree.close()
    }

    func testFailedContinuationIsExplicitlyClosed() async throws {
        let reader = TreeReaderStub([.page([.file("keep")], partial: true), .failure(.directoryChanged)])
        let (tree, _, _) = try await makeTree(reader)
        tree.openRoot(); await tree.waitForPendingRequests()
        tree.continueScanning(.root); await tree.waitForPendingRequests()
        let closed = await reader.closedCount()
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(tree.visibleRows.map(\.entry.displayName), ["keep"])
        XCTAssertEqual(tree.directories[.root]?.phase, .unavailable(.directoryChanged))
        await tree.close()
    }

    func testHiddenToggleDuringRootResetCannotRestorePreviousGrant() async throws {
        let hold = UUID()
        let reader = TreeReaderStub([.page([.file(".new-hidden")])])
        let (tree, _, oldContext) = try await makeTree(reader)
        let newContext = ProjectTreeStore.Context(profileID: oldContext.profileID, grantID: ProjectGrantID(),
            grantRevision: 1, rootIdentity: try ProjectFileIdentity(bytes: Data([9])))
        await reader.holdNextCancel(hold)
        let switchRoot = Task { await self.configure(tree, newContext) }
        await reader.waitForCancelAttempts(2)
        XCTAssertTrue(tree.isResetting)
        await tree.setShowHidden(true)
        await reader.resume(hold)
        await switchRoot.value
        XCTAssertEqual(tree.context, newContext)
        XCTAssertTrue(tree.showHidden)
        tree.openRoot(); await tree.waitForPendingRequests()
        XCTAssertEqual(tree.visibleRows.map(\.entry.displayName), [".new-hidden"])
        await tree.close()
    }

    func testKeyboardCancelInitialRootInvalidatesImmediatelyAndRejectsLatePage() async throws {
        let hold = UUID()
        let reader = TreeReaderStub([.held(hold, [.file("late")], partial: true)])
        let (tree, budget, context) = try await makeTree(reader)
        tree.openRoot(); await reader.waitForRequests(1)
        XCTAssertNil(tree.selection)
        XCTAssertTrue(tree.cancelKeyboardLoading())
        XCTAssertEqual(tree.directories[.root]?.phase, .cancelled)
        XCTAssertFalse(tree.cancelKeyboardLoading())
        XCTAssertEqual(tree.context, context)
        await reader.resume(hold); await reader.waitForClosedCursors(1)
        XCTAssertEqual(tree.directories[.root]?.phase, .cancelled)
        XCTAssertTrue(tree.visibleRows.isEmpty)
        XCTAssertEqual(budget.snapshot().reservations, 0)
        await tree.close()
    }

    func testKeyboardCancelContinuationKeepsRowsAndClosesInputAndLateCursors() async throws {
        let hold = UUID()
        let reader = TreeReaderStub([.page([.file("keep")], partial: true), .held(hold, [.file("late")], partial: true)])
        let (tree, budget, _) = try await makeTree(reader)
        tree.openRoot(); await tree.waitForPendingRequests()
        let inputCursor = try XCTUnwrap(tree.directories[.root]?.nextCursor)
        tree.continueScanning(.root); await reader.waitForRequests(2)
        XCTAssertTrue(tree.cancelKeyboardLoading())
        XCTAssertEqual(tree.directories[.root]?.phase, .cancelled)
        XCTAssertEqual(tree.visibleRows.map(\.entry.displayName), ["keep"])
        XCTAssertNil(tree.directories[.root]?.nextCursor)
        await reader.waitForClosedCursors(1)
        let closed = await reader.closedIDs()
        XCTAssertEqual(closed, [inputCursor.id])
        await reader.resume(hold); await reader.waitForClosedCursors(2)
        XCTAssertEqual(tree.visibleRows.map(\.entry.displayName), ["keep"])
        XCTAssertEqual(tree.directories[.root]?.phase, .cancelled)
        XCTAssertEqual(budget.snapshot().count(.loadedNode), 1)
        await tree.close()
    }

    func testKeyboardCancelRefreshDuringOldCursorCloseCannotOverrideNewRefresh() async throws {
        let closeHold = UUID()
        let reader = TreeReaderStub([.page([.file("keep")], partial: true), .page([.file("new")])])
        let (tree, budget, _) = try await makeTree(reader)
        tree.openRoot(); await tree.waitForPendingRequests()
        await reader.holdNextClose(closeHold)
        let oldRefresh = Task { await tree.refresh(.root) }
        await reader.waitForCloseAttempts(1)
        XCTAssertEqual(tree.directories[.root]?.phase, .loading)
        XCTAssertTrue(tree.cancelKeyboardLoading())
        XCTAssertEqual(tree.directories[.root]?.phase, .cancelled)
        XCTAssertEqual(tree.visibleRows.map(\.entry.displayName), ["keep"])
        await tree.refresh(.root); await tree.waitForPendingRequests()
        await reader.resume(closeHold); await oldRefresh.value
        XCTAssertEqual(tree.visibleRows.map(\.entry.displayName), ["new"])
        XCTAssertEqual(tree.directories[.root]?.phase, .loaded)
        let requests = await reader.requestCount()
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(budget.snapshot().count(.loadedNode), 1)
        await tree.close()
    }

    func testKeyboardCancelPrefersSelectedLoadingChildOverLoadingRoot() async throws {
        let childHold = UUID(), rootHold = UUID()
        let reader = TreeReaderStub([.page([.directory("src")], partial: true),
            .held(childHold, [.file("child-late")], partial: true), .held(rootHold, [.file("root-next")])])
        let (tree, _, _) = try await makeTree(reader)
        tree.openRoot(); await tree.waitForPendingRequests()
        let folder = try XCTUnwrap(tree.visibleRows.first?.entry)
        tree.select(folder); XCTAssertTrue(tree.expand(folder))
        await reader.waitForRequests(2)
        tree.continueScanning(.root); await reader.waitForRequests(3)
        XCTAssertTrue(tree.cancelKeyboardLoading())
        XCTAssertEqual(tree.directories[folder.id.relativePath]?.phase, .cancelled)
        XCTAssertEqual(tree.directories[.root]?.phase, .loading)
        await reader.resume(childHold); await reader.waitForClosedCursors(1)
        await reader.resume(rootHold); await tree.waitForPendingRequests()
        XCTAssertEqual(tree.visibleRows.map(\.entry.displayName), ["src", "root-next"])
        XCTAssertEqual(tree.directories[.root]?.phase, .loaded)
        XCTAssertEqual(tree.directories[folder.id.relativePath]?.phase, .cancelled)
        XCTAssertFalse(tree.cancelKeyboardLoading())
        await tree.close()
    }

    func testKeyboardCancelDoesNotCancelSiblingPaneOrItsLateResult() async throws {
        let firstHold = UUID(), secondHold = UUID()
        let reader = TreeReaderStub([.held(firstHold, [.file("discard")], partial: true), .held(secondHold, [.file("other-pane")])])
        let (first, budget, context) = try await makeTree(reader)
        let second = ProjectTreeStore(windowID: first.windowID, paneID: UUID(), reader: reader, budget: budget)
        await configure(second, context)
        first.openRoot(); await reader.waitForRequests(1)
        second.openRoot(); await reader.waitForRequests(2)
        XCTAssertTrue(first.cancelKeyboardLoading())
        XCTAssertEqual(second.directories[.root]?.phase, .loading)
        await reader.resume(firstHold); await reader.waitForClosedCursors(1)
        await reader.resume(secondHold); await second.waitForPendingRequests()
        XCTAssertEqual(first.directories[.root]?.phase, .cancelled)
        XCTAssertEqual(second.visibleRows.map(\.entry.displayName), ["other-pane"])
        let cancels = await reader.cancelCount()
        XCTAssertEqual(cancels, 2, "Only the two original context resets may call pane cancellation")
        await first.close(); await second.close()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testKeyboardCancellationCursorCleanupCannotTouchNewRoot() async throws {
        let pageHold = UUID(), closeHold = UUID()
        let reader = TreeReaderStub([.page([.file("old")], partial: true),
            .held(pageHold, [.file("old-late")], partial: true), .page([.file("new")], partial: true)])
        let (tree, _, oldContext) = try await makeTree(reader)
        tree.openRoot(); await tree.waitForPendingRequests()
        let oldCursor = try XCTUnwrap(tree.directories[.root]?.nextCursor)
        tree.continueScanning(.root); await reader.waitForRequests(2)
        await reader.holdNextClose(closeHold)
        XCTAssertTrue(tree.cancelKeyboardLoading())
        await reader.waitForCloseAttempts(1)
        let next = ProjectTreeStore.Context(profileID: oldContext.profileID, grantID: ProjectGrantID(),
            grantRevision: 1, rootIdentity: try ProjectFileIdentity(bytes: Data([9])))
        await configure(tree, next)
        tree.openRoot(); await tree.waitForPendingRequests()
        let newCursor = try XCTUnwrap(tree.directories[.root]?.nextCursor)
        await reader.resume(closeHold); await reader.waitForClosedCursors(1)
        await reader.resume(pageHold); await reader.waitForClosedCursors(2)
        let closed = await reader.closedIDs()
        XCTAssertTrue(closed.contains(oldCursor.id))
        XCTAssertFalse(closed.contains(newCursor.id))
        XCTAssertEqual(tree.context, next)
        XCTAssertEqual(tree.directories[.root]?.nextCursor, newCursor)
        XCTAssertEqual(tree.visibleRows.map(\.entry.displayName), ["new"])
        await tree.close()
    }

    func testKeyboardCancelWithoutActiveLoadIsNoOpIncludingDormantContinuation() async throws {
        let reader = TreeReaderStub([.page([.directory("src")], partial: true)])
        let (tree, budget, _) = try await makeTree(reader)
        XCTAssertFalse(tree.cancelKeyboardLoading())
        tree.openRoot(); await tree.waitForPendingRequests()
        let folder = try XCTUnwrap(tree.visibleRows.first?.entry)
        tree.select(folder)
        let cursor = tree.directories[.root]?.nextCursor, generation = tree.generation
        XCTAssertFalse(tree.cancelKeyboardLoading())
        XCTAssertEqual(tree.directories[.root]?.phase, .partial)
        XCTAssertEqual(tree.directories[.root]?.nextCursor, cursor)
        XCTAssertEqual(tree.generation, generation)
        XCTAssertEqual(tree.selection, folder.id)
        XCTAssertEqual(budget.snapshot().count(.loadedNode), 1)
        let closed = await reader.closedCount()
        XCTAssertEqual(closed, 0)
        await tree.close()
    }

    private func makeTree(_ reader: TreeReaderStub) async throws -> (ProjectTreeStore, ProjectResourceBudget, ProjectTreeStore.Context) {
        let budget = ProjectResourceBudget()
        let context = ProjectTreeStore.Context(profileID: LocalProfileID(), grantID: ProjectGrantID(),
            grantRevision: 1, rootIdentity: try ProjectFileIdentity(bytes: Data([1])))
        let tree = ProjectTreeStore(windowID: UUID(), paneID: UUID(), reader: reader, budget: budget)
        await configure(tree, context)
        return (tree, budget, context)
    }

    private func configure(_ tree: ProjectTreeStore, _ context: ProjectTreeStore.Context) async {
        let windowID = tree.windowID
        await tree.setContext(context, leaseProvider: { TreeRootLease(context: context, windowID: windowID) })
    }
}

private actor TreeRootLease: ProjectReaderRootLease {
    nonisolated let profileID: LocalProfileID
    nonisolated let grantID: ProjectGrantID
    nonisolated let grantRevision: UInt64
    nonisolated let windowID: UUID
    nonisolated let rootIdentity: ProjectFileIdentity
    nonisolated let descriptor: Int32 = -1 // Stub reader performs no filesystem calls.
    init(context: ProjectTreeStore.Context, windowID: UUID) {
        profileID = context.profileID; grantID = context.grantID; grantRevision = context.grantRevision
        rootIdentity = context.rootIdentity; self.windowID = windowID
    }
    func validate() async throws {}
    func close() async {}
}

private actor TreeReaderStub: ProjectDirectoryReading {
    struct Entry: Sendable {
        let name: String
        let kind: ProjectEntryKind
        static func file(_ name: String) -> Self { Entry(name: name, kind: .regularFile) }
        static func directory(_ name: String) -> Self { Entry(name: name, kind: .directory) }
        static func entry(_ name: String, _ kind: ProjectEntryKind) -> Self { Entry(name: name, kind: kind) }
    }
    enum Reply: Sendable {
        case page([Entry], partial: Bool = false)
        case held(UUID, [Entry], partial: Bool = false)
        case failure(ProjectError)
        case wrongPane
    }
    private var replies: [Reply]
    private var bindings: [ProjectCursorBinding] = []
    private var holds: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var closed: Set<UUID> = []
    private var requestWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var closeWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var closeAttempts = 0
    private var closeAttemptWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var closeHold: UUID?
    private var cancelHold: UUID?
    private var cancelAttempts = 0
    private var responding: [UUID: ProjectCursorBinding] = [:]
    private var responseWaiters: [(Set<UUID>, CheckedContinuation<Void, Never>)] = []
    private var cancelAttemptWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    init(_ replies: [Reply]) { self.replies = replies }

    func start(root: any ProjectReaderRootLease, binding: ProjectCursorBinding) async throws -> DirectoryPage {
        await root.close() // Synthetic lease only; concrete lifetime belongs to C/D tests.
        return try await respond(binding)
    }
    func next(_ cursor: DirectoryCursor, expecting binding: ProjectCursorBinding) async throws -> DirectoryPage { try await respond(binding) }
    func close(_ cursor: DirectoryCursor) async {
        closeAttempts += 1
        let attemptsReady = closeAttemptWaiters.filter { $0.0 <= closeAttempts }
        closeAttemptWaiters.removeAll { $0.0 <= closeAttempts }
        attemptsReady.forEach { $0.1.resume() }
        if let id = closeHold {
            closeHold = nil
            await withCheckedContinuation { holds[id] = $0 }
        }
        closed.insert(cursor.id)
        let ready = closeWaiters.filter { $0.0 <= closed.count }
        closeWaiters.removeAll { $0.0 <= closed.count }
        ready.forEach { $0.1.resume() }
    }
    func cancel(windowID: UUID, paneID: UUID) async {
        // Deliberately allows late page results; may gate reset for race tests.
        cancelAttempts += 1
        let ready = cancelAttemptWaiters.filter { $0.0 <= cancelAttempts }
        cancelAttemptWaiters.removeAll { $0.0 <= cancelAttempts }
        ready.forEach { $0.1.resume() }
        if let id = cancelHold {
            cancelHold = nil
            await withCheckedContinuation { holds[id] = $0 }
        }
    }
    func quiesce(windowID: UUID, paneID: UUID) async {
        let captured = Set(responding.filter { $0.value.windowID == windowID && $0.value.paneID == paneID }.map(\.key))
        await cancel(windowID: windowID, paneID: paneID)
        if captured.contains(where: { responding[$0] != nil }) {
            await withCheckedContinuation { responseWaiters.append((captured, $0)) }
        }
    }
    func shutdown() async {}
    func requestCount() -> Int { bindings.count }
    func lastBinding() -> ProjectCursorBinding? { bindings.last }
    func closedCount() -> Int { closed.count }
    func closedIDs() -> Set<UUID> { closed }
    func cancelCount() -> Int { cancelAttempts }
    func resume(_ id: UUID) { holds.removeValue(forKey: id)?.resume() }
    func holdNextClose(_ id: UUID) { closeHold = id }
    func holdNextCancel(_ id: UUID) { cancelHold = id }
    func waitForCancelAttempts(_ count: Int) async {
        if cancelAttempts < count { await withCheckedContinuation { cancelAttemptWaiters.append((count, $0)) } }
    }
    func waitForCloseAttempts(_ count: Int) async {
        if closeAttempts < count { await withCheckedContinuation { closeAttemptWaiters.append((count, $0)) } }
    }
    func waitForRequests(_ count: Int) async {
        if bindings.count < count { await withCheckedContinuation { requestWaiters.append((count, $0)) } }
    }
    func waitForClosedCursors(_ count: Int) async {
        if closed.count < count { await withCheckedContinuation { closeWaiters.append((count, $0)) } }
    }

    private func respond(_ binding: ProjectCursorBinding) async throws -> DirectoryPage {
        let workID = UUID()
        responding[workID] = binding
        defer {
            responding.removeValue(forKey: workID)
            let ready = responseWaiters.filter { ids, _ in ids.allSatisfy { responding[$0] == nil } }
            responseWaiters.removeAll { ids, _ in ids.allSatisfy { responding[$0] == nil } }
            ready.forEach { $0.1.resume() }
        }
        bindings.append(binding)
        let ready = requestWaiters.filter { $0.0 <= bindings.count }
        requestWaiters.removeAll { $0.0 <= bindings.count }
        ready.forEach { $0.1.resume() }
        guard !replies.isEmpty else { throw ProjectError.invalidPage }
        let reply = replies.removeFirst()
        switch reply {
        case .failure(let error): throw error
        case .wrongPane:
            let wrong = try ProjectCursorBinding(profileID: binding.profileID, windowID: binding.windowID,
                paneID: UUID(), grantID: binding.grantID, grantRevision: binding.grantRevision,
                relativePath: binding.relativePath, directoryIdentity: binding.directoryIdentity,
                filter: binding.filter, generation: binding.generation)
            return try DirectoryPage(binding: wrong, entries: [], nextCursor: nil, completeness: .complete)
        case .page(let entries, let partial): return try page(binding, entries, partial)
        case .held(let id, let entries, let partial):
            await withCheckedContinuation { holds[id] = $0 }
            return try page(binding, entries, partial)
        }
    }

    private func page(_ binding: ProjectCursorBinding, _ entries: [Entry], _ partial: Bool) throws -> DirectoryPage {
        let values = try entries.map { entry in
            try ProjectEntry(id: ProjectNodeID(grantID: binding.grantID,
                relativePath: binding.relativePath.appending(ProjectRawName(bytes: Data(entry.name.utf8)))),
                kind: entry.kind, fileIdentity: ProjectFileIdentity(bytes: Data(entry.name.utf8)))
        }
        return try DirectoryPage(binding: binding, entries: values, nextCursor: partial ? DirectoryCursor(binding: binding) : nil,
                                 completeness: partial ? .partial : .complete)
    }
}
