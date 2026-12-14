import AppKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeMemoryGalaxySessionTests: XCTestCase {
    @MainActor
    func testRetirementDuringRootOpenRejectsCompletionAndFutureSelection() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let opened = expectation(description: "root opener entered")
        let opener = GalaxyOpeningGate(opened)
        let session = NativeMemoryGalaxySession(profileID: LocalProfileID(), windowID: UUID(), rootOpener: opener)
        let pending = Task { try await session.select(root) }
        await fulfillment(of: [opened], timeout: 5)
        session.retire()
        XCTAssertTrue(session.isRetired)
        XCTAssertTrue(session.isBusy)
        opener.release()
        do { try await pending.value; XCTFail("A retired opening must not publish its lease") }
        catch { XCTAssertEqual(error as? NativeMemoryGalaxyError, .cancelled) }
        do { try await session.select(root); XCTFail("Retired selection admission reopened") }
        catch { XCTAssertEqual(error as? NativeMemoryGalaxyError, .unavailable) }
        let settled = await session.cleanup()
        XCTAssertTrue(settled)
        XCTAssertEqual(opener.openCount, 1)
    }

    @MainActor
    func testRetiredValidationAndNoteActionRemainBusyUntilFilesystemReturns() async throws {
        for action in [false, true] {
            let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
            let entered = expectation(description: "validation entered")
            let opener = GalaxyValidationGate(entered)
            let session = NativeMemoryGalaxySession(profileID: LocalProfileID(), windowID: UUID(), rootOpener: opener)
            try await session.select(root)
            let pending = Task {
                if action { _ = try await session.noteURL(relativePath: "shared/a.md") }
                else { try await session.validateSelection() }
            }
            await fulfillment(of: [entered], timeout: 5)
            XCTAssertTrue(session.isBusy)
            session.retire()
            XCTAssertTrue(session.isBusy, "Retirement must retain pending filesystem ownership")
            XCTAssertNil(session.makeQuitPreparation())
            opener.release()
            do { try await pending.value; XCTFail("A retired operation published") }
            catch { XCTAssertEqual(error as? NativeMemoryGalaxyError, .cancelled) }
            let settled = await session.cleanup()
            XCTAssertTrue(settled)
            XCTAssertNotNil(session.makeQuitPreparation())
        }
    }

    @MainActor
    func testOtherWindowForgetOrReplacementSynchronouslyRevokesDelayedPublication() async throws {
        for forget in [true, false] {
            let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
            let suite = "fusion.galaxy260.test.\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let profile = LocalProfileID()
            let bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: GalaxySessionBookmarkScope())
            let record = try await bookmarks.remember(root, profile: profile, intent: bookmarks.beginIntent(profile))
            let started = expectation(description: "other window builder entered")
            let runtime = GalaxyBuildingGate(started)
            let session = NativeMemoryGalaxySession(profileID: profile, windowID: UUID(), runtime: runtime)
            let store = NativeMemoryGalaxyStore(loader: session)
            try await session.select(root)
            _ = try bookmarks.observe(record, owner: session) { [weak session, weak store] in
                session?.invalidateSelection(); store?.setUnavailable(.savedVaultUnavailable)
            }
            store.beginSelection()
            await fulfillment(of: [started], timeout: 5)
            if forget { bookmarks.forget(profile) }
            else { _ = try await bookmarks.remember(root, profile: profile, intent: bookmarks.beginIntent(profile)) }
            XCTAssertEqual(store.phase, .failed(.savedVaultUnavailable), "No SwiftUI render callback may be required")
            XCTAssertNil(store.result)
            await runtime.release()
            let settled = await session.cleanup()
            XCTAssertTrue(settled)
            XCTAssertNil(store.result)
            do { _ = try await session.load(selectionGeneration: 2); XCTFail("Revoked record restored selection") }
            catch { XCTAssertEqual(error as? NativeMemoryGalaxyError, .notSelected) }
        }
    }

    @MainActor
    func testRetirementDuringLoadClosesAdmissionSynchronouslyAndRetainsPendingReader() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let started = expectation(description: "builder entered")
        let runtime = GalaxyBuildingGate(started)
        let session = NativeMemoryGalaxySession(profileID: LocalProfileID(), windowID: UUID(), runtime: runtime)
        try await session.select(root)
        let pending = Task { try await session.load(selectionGeneration: 1) }
        await fulfillment(of: [started], timeout: 5)
        session.retire()
        XCTAssertTrue(session.isRetired)
        XCTAssertTrue(session.isBusy)
        do { _ = try await session.load(selectionGeneration: 2); XCTFail("Retired load admission reopened") }
        catch { XCTAssertEqual(error as? NativeMemoryGalaxyError, .unavailable) }
        await runtime.release()
        do { _ = try await pending.value; XCTFail("Retired load published") }
        catch { XCTAssertEqual(error as? NativeMemoryGalaxyError, .cancelled) }
        let settled = await session.cleanup()
        XCTAssertTrue(settled)
        let calls = await runtime.calls
        XCTAssertEqual(calls, 1)
    }

    @MainActor
    func testRetainedRetiredOwnerCanPrepareQuitAfterDelayedCleanupActuallySettles() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let started = expectation(description: "retained builder entered")
        let runtime = GalaxyBuildingGate(started)
        let session = NativeMemoryGalaxySession(profileID: LocalProfileID(), windowID: UUID(), runtime: runtime)
        try await session.select(root)
        let pending = Task { try await session.load(selectionGeneration: 1) }
        await fulfillment(of: [started], timeout: 5)
        let coordinator = NativeQuitCoordinator { _, _ in XCTFail("Read-only cleanup must not ask to discard work") }
        let id = UUID()
        let registration = coordinator.register(id: id, owner: session,
            refusalReason: { session.quitRefusalReason }, prepare: { session.makeQuitPreparation() })
        session.retire()
        let refused = expectation(description: "bounded closed cleanup remains incomplete")
        coordinator.retainClosedWindow(id: id, registrationID: registration, owner: session) {
            let settled = await session.cleanup()
            XCTAssertFalse(settled)
            refused.fulfill()
            return settled
        }
        await fulfillment(of: [refused], timeout: 8)
        XCTAssertEqual(coordinator.requestTermination { _ in XCTFail("Busy owner cannot accept Quit") }, .terminateCancel)
        await runtime.release()
        do { _ = try await pending.value; XCTFail("Retired load published") } catch {}
        let settled = await session.cleanup()
        XCTAssertTrue(settled)
        XCTAssertTrue(session.isRetired)
        do { try await session.select(root); XCTFail("Retirement must survive settlement") } catch {}
        do { _ = try await session.load(selectionGeneration: 2); XCTFail("Retired load admission reopened") } catch {}
        let accepted = expectation(description: "retained registration accepts later Quit")
        XCTAssertEqual(coordinator.requestTermination { result in
            XCTAssertTrue(result); accepted.fulfill()
        }, .terminateLater)
        await fulfillment(of: [accepted], timeout: 5)
        XCTAssertTrue(session.isRetired)
        let calls = await runtime.calls
        XCTAssertEqual(calls, 1)
    }

    @MainActor
    func testRefusedQuitAfterDrainClearsGraphAndRequiresExplicitVaultReselection() async throws {
        try await withLoadedGalaxy { root, session, store in
            store.select("note:shared/a.md")
            XCTAssertEqual(store.selectedID, "note:shared/a.md")
            let coordinator = NativeQuitCoordinator { _, _ in XCTFail("Read-only Galaxy must not ask to discard work") }
            coordinator.register(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, owner: session,
                prepare: { session.makeQuitPreparation(onWillDrain: { store.clearSelection() }) })
            let other = NSObject()
            defer { withExtendedLifetime(other) {} }
            coordinator.register(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, owner: other,
                prepare: { NativeQuitPreparation(hasUnsavedChanges: false, isCurrent: { true },
                    freeze: { true }, cancel: {}, drain: { false }) })
            let refused = expectation(description: "Later participant refuses Quit after Galaxy drains")
            XCTAssertEqual(coordinator.requestTermination { accepted in
                XCTAssertFalse(accepted); refused.fulfill()
            }, .terminateLater)
            await fulfillment(of: [refused], timeout: 5)
            XCTAssertEqual(coordinator.state, .idle)
            XCTAssertEqual(store.phase, .choose)
            XCTAssertNil(store.result)
            XCTAssertNil(store.selectedID)
            XCTAssertFalse(store.hasSelection)
            do { _ = try await session.load(selectionGeneration: store.selectionGeneration); XCTFail("Quit cancellation reconstructed vault authority") }
            catch { XCTAssertEqual(error as? NativeMemoryGalaxyError, .notSelected) }
            store.refresh()
            XCTAssertEqual(store.phase, .choose)
            try await session.select(root)
            store.beginSelection()
            try await waitUntilReady(store)
            XCTAssertTrue(store.hasSelection)
            XCTAssertEqual(store.result?.noteCount, 1)
        }
    }

    @MainActor
    func testQuitCancelledBeforeDrainPreservesGraphAndVaultSelection() async throws {
        try await withLoadedGalaxy { _, session, store in
            let snapshot = try XCTUnwrap(store.result?.snapshotId)
            var drainCallbacks = 0
            let coordinator = NativeQuitCoordinator { _, _ in XCTFail("Read-only Galaxy must not ask to discard work") }
            coordinator.register(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, owner: session,
                prepare: { session.makeQuitPreparation(onWillDrain: { drainCallbacks += 1; store.clearSelection() }) })
            let other = NSObject()
            defer { withExtendedLifetime(other) {} }
            coordinator.register(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, owner: other,
                prepare: { NativeQuitPreparation(hasUnsavedChanges: false, isCurrent: { true },
                    freeze: { true }, cancel: {}, drain: { XCTFail("Drain started despite failed quiescence"); return false },
                    quiesce: { false }) })
            let refused = expectation(description: "Quit refuses before any drain")
            XCTAssertEqual(coordinator.requestTermination { accepted in
                XCTAssertFalse(accepted); refused.fulfill()
            }, .terminateLater)
            await fulfillment(of: [refused], timeout: 5)
            XCTAssertEqual(coordinator.state, .idle)
            XCTAssertEqual(drainCallbacks, 0)
            XCTAssertEqual(store.phase, .ready)
            XCTAssertTrue(store.hasSelection)
            XCTAssertEqual(store.result?.snapshotId, snapshot)
            let refreshed = try await session.load(selectionGeneration: store.selectionGeneration + 1)
            XCTAssertEqual(refreshed.noteCount, 1)
        }
    }

    @MainActor
    func testStaleReadsRetryToStableGraphWithoutFallbackWarning() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let io = GalaxyRetryReadFileSystem()
        io.failNextReads(2, error: NativeMemoryGalaxyError.stale)
        let session = sourceSession(reader: .init(content: io))
        try await session.select(root)
        let result = try await session.load(selectionGeneration: 1)
        XCTAssertEqual(result.noteCount, 1)
        XCTAssertEqual(io.readCount, 3)
        XCTAssertFalse(session.vaultChangedDuringScan)
        await session.clearSelection()
        XCTAssertFalse(session.isBusy)
    }

    @MainActor
    func testStaleReadsRetainPublishedGraphOnlyForCurrentSelection() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let io = GalaxyRetryReadFileSystem()
        let session = sourceSession(reader: .init(content: io))
        try await session.select(root)
        let published = try await session.load(selectionGeneration: 1)
        io.failNextReads(3, error: NativeMemoryGalaxyError.stale)
        let retained = try await session.load(selectionGeneration: 2)
        XCTAssertEqual(retained.snapshotId, published.snapshotId)
        XCTAssertEqual(io.readCount, 4)
        XCTAssertTrue(session.vaultChangedDuringScan)
        // A later stable refresh replaces the retained result and clears warning.
        let refreshed = try await session.load(selectionGeneration: 3)
        XCTAssertNotEqual(refreshed.snapshotId, published.snapshotId)
        XCTAssertFalse(session.vaultChangedDuringScan)
        await session.clearSelection()
        XCTAssertFalse(session.isBusy)
    }

    @MainActor
    func testReselectingSameURLCannotReusePreviousSelectionGraph() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let io = GalaxyRetryReadFileSystem()
        let session = sourceSession(reader: .init(content: io))
        try await session.select(root)
        _ = try await session.load(selectionGeneration: 1)
        // Even the same URL is a new authority, not a continuation of the cache.
        try await session.select(root)
        io.failNextReads(3, error: NativeMemoryGalaxyError.stale)
        do { _ = try await session.load(selectionGeneration: 1); XCTFail("A previous selection graph leaked") }
        catch { XCTAssertEqual(error as? NativeMemoryGalaxyError, .stale) }
        XCTAssertEqual(io.readCount, 4)
        XCTAssertFalse(session.vaultChangedDuringScan)
        await session.clearSelection()
        XCTAssertFalse(session.isBusy)
    }

    @MainActor
    func testPermissionFailureCannotRetryOrReturnRetainedGraph() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let io = GalaxyRetryReadFileSystem()
        let session = sourceSession(reader: .init(content: io))
        try await session.select(root)
        _ = try await session.load(selectionGeneration: 1)
        io.failNextReads(3, error: ProjectError.permissionLost)
        do { _ = try await session.load(selectionGeneration: 2); XCTFail("Permission failure returned a retained graph") }
        catch { XCTAssertEqual(error as? NativeMemoryGalaxyError, .unavailable) }
        XCTAssertEqual(io.readCount, 2, "Only stale reads may be retried")
        XCTAssertFalse(session.vaultChangedDuringScan)
        await session.clearSelection()
        XCTAssertFalse(session.isBusy)
    }

    @MainActor private static var unsettledSessions = [NativeMemoryGalaxySession]()

    @MainActor private func withLoadedGalaxy(
        _ body: @MainActor (URL, NativeMemoryGalaxySession, NativeMemoryGalaxyStore) async throws -> Void
    ) async throws {
        let root = try fixture()
        let session = sourceSession()
        let store = NativeMemoryGalaxyStore(loader: session)
        var failure: Error?
        do {
            try await session.select(root)
            store.beginSelection()
            try await waitUntilReady(store)
            try await body(root, session, store)
        } catch { failure = error }
        store.clearSelection()
        await session.clearSelection()
        let settled = await session.cleanup()
        XCTAssertTrue(settled, "Keep an unsettled fixture root and its owner intact")
        if settled { try FileManager.default.removeItem(at: root) }
        else { Self.unsettledSessions.append(session) }
        if let failure { throw failure }
    }

    @MainActor private func sourceSession(reader: NativeMemoryGalaxySnapshotReader = .init()) -> NativeMemoryGalaxySession {
        var repository = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { repository.deleteLastPathComponent() }
        let locator = StaticNativeRuntimeExecutableLocator(location: .init(
            executableURL: NativeMemoryFixtureNode.executableURL,
            arguments: ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types",
                        "--import=./scripts/register-ts-test-loader.mjs", "apps/macos/Runtime/cli.ts"],
            currentDirectoryURL: repository))
        return NativeMemoryGalaxySession(profileID: LocalProfileID(), windowID: UUID(), reader: reader,
                                         runtime: NativeMemoryGalaxyRuntime(locator: locator))
    }

    @MainActor private func waitUntilReady(_ store: NativeMemoryGalaxyStore) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while store.phase == .loading && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard store.phase == .ready else {
            XCTFail("Galaxy setup did not reach ready: \(store.phase)")
            throw NativeMemoryGalaxyError.unavailable
        }
        XCTAssertEqual(store.result?.noteCount, 1)
    }

    private func fixture() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-galaxy-retire-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("shared"), withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: root.appendingPathComponent("shared/a.md"))
        return root
    }
}

private final class GalaxyOpeningGate: ProjectSelectedRootOpening, @unchecked Sendable {
    private let condition = NSCondition()
    private var released = false
    private var count = 0
    private let entered: XCTestExpectation
    private let base = ProjectSelectedRootOpener()
    init(_ entered: XCTestExpectation) { self.entered = entered }
    var openCount: Int { condition.lock(); defer { condition.unlock() }; return count }
    func open(_ url: URL, budget: ProjectResourceBudget) throws -> ProjectOpenedRoot {
        condition.lock(); count += 1; entered.fulfill()
        while !released { condition.wait() }
        condition.unlock()
        return try base.open(url, budget: budget)
    }
    func validate(_ url: URL, opened: ProjectOpenedRoot, budget: ProjectResourceBudget) throws { try base.validate(url, opened: opened, budget: budget) }
    func release() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
}

private actor GalaxyBuildingGate: NativeMemoryGalaxyBuilding {
    let entered: XCTestExpectation
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var calls = 0
    init(_ entered: XCTestExpectation) { self.entered = entered }
    func build(_ input: MemoryGalaxySnapshotV2, operation: NativeMemoryGalaxyOperation) async throws -> Data {
        calls += 1
        await withCheckedContinuation { continuation = $0; entered.fulfill() }
        try operation.check()
        throw NativeMemoryGalaxyError.unavailable
    }
    func release() { continuation?.resume(); continuation = nil }
}

private final class GalaxyValidationGate: ProjectSelectedRootOpening, @unchecked Sendable {
    private let condition = NSCondition()
    private var released = false
    private let entered: XCTestExpectation
    private let base = ProjectSelectedRootOpener()
    init(_ entered: XCTestExpectation) { self.entered = entered }
    func open(_ url: URL, budget: ProjectResourceBudget) throws -> ProjectOpenedRoot { try base.open(url, budget: budget) }
    func validate(_ url: URL, opened: ProjectOpenedRoot, budget: ProjectResourceBudget) throws {
        condition.lock(); entered.fulfill()
        while !released { condition.wait() }
        condition.unlock()
        try base.validate(url, opened: opened, budget: budget)
    }
    func release() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
}

private struct GalaxySessionBookmarkScope: SecurityScopedBookmarking {
    func start(_ url: URL) -> Bool { true }
    func stop(_ url: URL) {}
    func createReadOnly(_ url: URL) throws -> Data { Data(url.path.utf8) }
    func createReadWrite(_ url: URL) throws -> Data { throw NativeMemoryGalaxyError.unsafeRoot }
    func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
        .init(url: URL(fileURLWithPath: String(decoding: data, as: UTF8.self)), isStale: false)
    }
}

/// Injects bounded per-file read failures while preserving actual fixture metadata
/// and descriptor ownership. It never accesses anything outside the test vault.
private final class GalaxyRetryReadFileSystem: ProjectContentFileSystem, @unchecked Sendable {
    private let base = ProjectContentPOSIXFileSystem()
    private let lock = NSLock()
    private var remainingFailures = 0
    private var failure: (any Error)?
    private var count = 0
    var readCount: Int { lock.withLock { count } }
    func failNextReads(_ count: Int, error: any Error) {
        lock.withLock { remainingFailures = count; failure = error }
    }
    func metadata(of fd: Int32) throws -> ProjectContentMetadata { try base.metadata(of: fd) }
    func metadata(at name: Data, in fd: Int32) throws -> ProjectContentMetadata { try base.metadata(at: name, in: fd) }
    func metadataIfPresent(at name: Data, in fd: Int32) throws -> ProjectContentMetadata? { try base.metadataIfPresent(at: name, in: fd) }
    func isLocalAPFS(_ fd: Int32) throws -> Bool { try base.isLocalAPFS(fd) }
    func openDirectory(at name: Data, in fd: Int32) throws -> Int32 { try base.openDirectory(at: name, in: fd) }
    func openFile(at name: Data, in fd: Int32) throws -> Int32 { try base.openFile(at: name, in: fd) }
    func close(_ fd: Int32) { base.close(fd) }
    func read(_ fd: Int32, offset: Int, count: Int) throws -> Data {
        let failure: (any Error)? = lock.withLock {
            self.count += 1
            guard remainingFailures > 0 else { return nil }
            remainingFailures -= 1
            return self.failure
        }
        if let failure { throw failure }
        return try base.read(fd, offset: offset, count: count)
    }
}
