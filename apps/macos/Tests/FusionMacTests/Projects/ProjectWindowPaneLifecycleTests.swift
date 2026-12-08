import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class ProjectWindowPaneLifecycleTests: XCTestCase {
    func testOlderRemovalBatchCannotRemovePaneRetainedByNewerLayout() async throws {
        let reader = PaneLifecycleReader()
        let store = ProjectWindowStore(access: PaneLifecycleAccess(), reader: reader, budget: ProjectResourceBudget())
        let first = UUID(), second = UUID()
        await store.syncPanes([first, second])
        let original = store.trees
        await reader.holdNextCancellation()
        let removing = Task { await store.syncPanes([]) }
        // Dictionary iteration order is irrelevant: discover which first close
        // is held, then keep the other member of that captured removal batch.
        let closing = await reader.waitForHeldPane()
        let retained = closing == first ? second : first
        await store.syncPanes([retained])
        XCTAssertTrue(store.trees[retained] === original[retained])
        await reader.releaseHeldCancellation()
        await removing.value
        XCTAssertEqual(Set(store.trees.keys), [retained])
        XCTAssertTrue(store.trees[retained] === original[retained])
        await store.close()
    }

    func testWindowCloseWhileOldPaneCleanupWaitsCannotRecreateTrees() async {
        let reader = PaneLifecycleReader()
        let store = ProjectWindowStore(access: PaneLifecycleAccess(), reader: reader, budget: ProjectResourceBudget())
        let ids = [UUID(), UUID()]
        await store.syncPanes(ids)
        await reader.holdNextCancellation()
        let removing = Task { await store.syncPanes([]) }
        _ = await reader.waitForHeldPane()
        var closed = false
        let closing = Task { let outcome = await store.close(); closed = true; return outcome }
        while store.phase != .closed { await Task.yield() }
        XCTAssertFalse(closed, "The removed pane still owns a suspended close operation")
        await reader.releaseHeldCancellation()
        await removing.value
        let outcome = await closing.value
        XCTAssertFalse(outcome.cleanupWarning)
        await store.syncPanes(ids)
        XCTAssertEqual(store.phase, .closed)
        XCTAssertTrue(store.trees.isEmpty)
    }

    func testReorderingRetainsPaneStoreIdentityAndDoesNotCancelItsRequests() async {
        let reader = PaneLifecycleReader()
        let store = ProjectWindowStore(access: PaneLifecycleAccess(), reader: reader, budget: ProjectResourceBudget())
        let first = UUID(), second = UUID()
        await store.syncPanes([first, second])
        let originals = store.trees
        let before = await reader.cancellationCount()
        await store.syncPanes([second, first])
        XCTAssertTrue(store.trees[first] === originals[first])
        XCTAssertTrue(store.trees[second] === originals[second])
        let after = await reader.cancellationCount()
        XCTAssertEqual(after, before)
        await store.close()
    }
}

private actor PaneLifecycleReader: ProjectDirectoryReading {
    private var shouldHold = false
    private var heldPane: UUID?
    private var heldCancellation: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<UUID, Never>] = []
    private var cancellations = 0

    func holdNextCancellation() { shouldHold = true }
    func cancellationCount() -> Int { cancellations }
    func waitForHeldPane() async -> UUID {
        if let heldPane { return heldPane }
        return await withCheckedContinuation { waiters.append($0) }
    }
    func releaseHeldCancellation() {
        heldPane = nil
        let continuation = heldCancellation
        heldCancellation = nil
        continuation?.resume()
    }
    func cancel(windowID: UUID, paneID: UUID) async {
        cancellations += 1
        guard shouldHold else { return }
        shouldHold = false
        heldPane = paneID
        let waiting = waiters; waiters.removeAll()
        for waiter in waiting { waiter.resume(returning: paneID) }
        await withCheckedContinuation { heldCancellation = $0 }
    }
    func start(root: any ProjectReaderRootLease, binding: ProjectCursorBinding) async throws -> DirectoryPage {
        await root.close()
        throw ProjectError.permissionLost
    }
    func next(_ cursor: DirectoryCursor, expecting binding: ProjectCursorBinding) async throws -> DirectoryPage {
        throw ProjectError.invalidCursor
    }
    func close(_ cursor: DirectoryCursor) async {}
    func quiesce(windowID: UUID, paneID: UUID) async {
        // No enumeration is retained by this fake; its cancellation gate models
        // the scoped close barrier used by the pane-lifecycle interleavings.
        await cancel(windowID: windowID, paneID: paneID)
    }
    func shutdown() async {}
}

private actor PaneLifecycleAccess: ProjectAccessServing {
    private let profile = LocalProfileID()
    func loadProfile() async throws -> LocalProfileID { profile }
    func rememberedGrants() async throws -> [ProjectGrantRecord] { [] }
    func prepareSelection(pickerURL: URL, windowID: UUID, requestID: UUID,
                          persistence: ProjectGrantPersistence) async throws -> ProjectSelectionContext {
        throw ProjectError.permissionLost
    }
    func publishSelection(_ selection: ProjectSelectionContext) async throws -> ProjectSelectionContext {
        throw ProjectError.permissionLost
    }
    func acknowledgeSelection(_ selection: ProjectSelectionContext) async throws {}
    func cancelSelection(requestID: UUID, windowID: UUID) async throws {}
    func childLease(grantID: ProjectGrantID, windowID: UUID) async throws -> any ProjectReaderRootLease {
        throw ProjectError.permissionLost
    }
    func closeWindow(_ windowID: UUID) async throws {}
    func forget(_ prior: ProjectGrantRecord) async throws {}
}
