import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class ProjectRepositoryIndexWriteLeaseTests: XCTestCase {
    func testLeaseIsIndependentlyScopedSingleUseAndRetainsClosedProjectDescriptors() async throws {
        let h = try Harness(); defer { h.remove() }
        let (store, pane) = try await h.open()
        let scope = try h.scope(store, pane), authorization = try scope.authorizeOperation()
        let owner = Owner()
        let lease = try await h.service.indexWriteLease(authorization: authorization, owner: owner)
        XCTAssertEqual(h.scoping.snapshot().starts, 1)
        XCTAssertEqual(h.scoping.snapshot().urls, [h.folder])
        XCTAssertEqual(lease.selection, store.selection)
        XCTAssertEqual(lease.intent, authorization.intent)
        do { try await lease.validate(); XCTFail("Unclaimed lease validated") } catch {}
        try await lease.claim(); try await lease.validate()
        do { try await lease.claim(); XCTFail("Duplicate lease claim") } catch {}
        do { _ = try await h.service.indexWriteLease(authorization: authorization, owner: Owner()); XCTFail("Duplicate mint") } catch {}
        let actualKey = try NativeGitRepositoryWriterRegistry.Key(root: .read(lease.descriptor), gitDirectory: .read(lease.gitDescriptor))
        XCTAssertEqual(lease.repositoryKey, actualKey)
        await store.close()
        do { try await lease.validate(); XCTFail("Closed window kept write authority") } catch {}
        XCTAssertThrowsError(try lease.serviceLiveness.validate())
        XCTAssertGreaterThanOrEqual(fcntl(lease.descriptor, F_GETFD), 0)
        XCTAssertGreaterThanOrEqual(fcntl(lease.gitDescriptor, F_GETFD), 0)
        XCTAssertEqual(h.scoping.snapshot().stops, 0)
        XCTAssertEqual(h.bookmarks.stops, 0)
        await lease.closeAfterDrain(); await lease.closeAfterDrain()
        XCTAssertEqual(h.scoping.snapshot().stops, 1)
        XCTAssertEqual(h.bookmarks.stops, 1)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
        XCTAssertEqual(try Data(contentsOf: h.folder.appendingPathComponent("saved.txt")), Data("original\n".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: h.git.path), [])
    }

    func testDroppedExternalOwnerIsRetainedUntilPhysicalCleanupThenReleasedWithLeaseStillAlive() async throws {
        let h = try Harness(); defer { h.remove() }
        let (store, pane) = try await h.open(), scope = try h.scope(store, pane)
        var owner: Owner? = Owner(); weak var retained = owner
        let lease = try await h.service.indexWriteLease(authorization: scope.authorizeOperation(), owner: try XCTUnwrap(owner))
        owner = nil
        XCTAssertNotNil(retained)
        try await lease.claim(); await store.close()
        XCTAssertNotNil(retained)
        await lease.closeAfterDrain()
        XCTAssertNil(retained, "A closed lease must not form an operation/lease/admission ownership cycle")
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testSameGrantABARevokesServiceLeafWithoutReleasingAccess() async throws {
        let h = try Harness(); defer { h.remove() }
        let (store, pane) = try await h.open(), scope = try h.scope(store, pane)
        let lease = try await h.service.indexWriteLease(authorization: scope.authorizeOperation(), owner: Owner())
        try await lease.claim()
        let replacement = try await h.service.attach(grantID: lease.selection.grantID, to: store.windowID)
        XCTAssertNotEqual(replacement, lease.selection)
        XCTAssertThrowsError(try lease.serviceLiveness.withAdmission {})
        do { try await lease.validate(); XCTFail("Same-grant replacement revived write access") } catch {}
        XCTAssertGreaterThanOrEqual(fcntl(lease.gitDescriptor, F_GETFD), 0)
        XCTAssertEqual(h.scoping.snapshot().stops, 0)
        await store.close(); await lease.closeAfterDrain()
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testGitDirectoryReplacementIsDetectedWhileOriginalDescriptorStaysOwned() async throws {
        let h = try Harness(); defer { h.remove() }
        let (store, pane) = try await h.open(), scope = try h.scope(store, pane)
        let lease = try await h.service.indexWriteLease(authorization: scope.authorizeOperation(), owner: Owner())
        try await lease.claim()
        let original = try ProjectDescriptorIdentity.read(lease.gitDescriptor)
        try FileManager.default.moveItem(at: h.git, to: h.folder.appendingPathComponent("old-git"))
        try FileManager.default.createDirectory(at: h.git, withIntermediateDirectories: false)
        do { try await lease.validate(); XCTFail("Replaced .git accepted") } catch {}
        XCTAssertThrowsError(try lease.serviceLiveness.withAdmission {})
        try FileManager.default.removeItem(at: h.git)
        try FileManager.default.moveItem(at: h.folder.appendingPathComponent("old-git"), to: h.git)
        do { try await lease.validate(); XCTFail("Restoring .git revived a stale operation") } catch {}
        XCTAssertThrowsError(try lease.serviceLiveness.withAdmission {})
        XCTAssertEqual(try ProjectDescriptorIdentity.read(lease.gitDescriptor), original)
        XCTAssertEqual(h.scoping.snapshot().stops, 0)
        await store.close(); await lease.closeAfterDrain()
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testUnsupportedGitFileOrSymlinkClosesOnlyItsPartialAdmission() async throws {
        for symlink in [false, true] {
            let h = try Harness(); defer { h.remove() }
            try FileManager.default.removeItem(at: h.git)
            if symlink { try FileManager.default.createSymbolicLink(at: h.git, withDestinationURL: h.folder) }
            else { try Data("gitdir: elsewhere\n".utf8).write(to: h.git) }
            let (store, pane) = try await h.open(), scope = try h.scope(store, pane)
            do { _ = try await h.service.indexWriteLease(authorization: scope.authorizeOperation(), owner: Owner()); XCTFail("Unsupported metadata target opened") } catch {}
            XCTAssertEqual(h.scoping.snapshot().starts, 1); XCTAssertEqual(h.scoping.snapshot().stops, 1)
            XCTAssertEqual(h.bookmarks.stops, 0, "Original selected project remains usable")
            await store.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testColdRememberedServiceCannotUseLiveAuthorizationOrResolveReadOnlyBookmark() async throws {
        let h = try Harness(); defer { h.remove() }
        let (store, pane) = try await h.open(remember: true), scope = try h.scope(store, pane)
        let coldBookmarks = Bookmarks(), coldScope = Scoping()
        let cold = ProjectAccessService(storage: h.storage, bookmarks: coldBookmarks,
            budget: h.budget, indexSecurityScoping: coldScope, profileID: h.profileID)
        let records = try await cold.rememberedGrants()
        XCTAssertEqual(records.count, 1)
        do { _ = try await cold.indexWriteLease(authorization: scope.authorizeOperation(), owner: Owner()); XCTFail("Cold metadata recreated write access") } catch {}
        XCTAssertEqual(coldScope.snapshot().starts, 0)
        XCTAssertEqual(coldBookmarks.starts, 0); XCTAssertEqual(coldBookmarks.resolves, 0)
        await store.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testRestoredLegacyReadOnlyGrantCannotMintIndexLeaseOrOpenWriteScope() async throws {
        let h = try Harness(); defer { h.remove() }
        let (store, pane) = try await h.restore(mode: .readOnly)
        let scope = try h.scope(store, pane)
        let before = h.budget.snapshot()
        let fileBefore = try Data(contentsOf: h.folder.appendingPathComponent("saved.txt"))
        let gitBefore = try FileManager.default.contentsOfDirectory(atPath: h.git.path)

        do {
            _ = try await h.service.indexWriteLease(
                authorization: scope.authorizeOperation(), owner: Owner())
            XCTFail("A restored read-only bookmark minted index-write authority")
        } catch {
            XCTAssertEqual(error as? ProjectAccessError, .writeUpgradeRequired)
        }

        XCTAssertEqual(h.scoping.snapshot().starts, 0)
        XCTAssertEqual(h.scoping.snapshot().stops, 0)
        XCTAssertEqual(h.budget.snapshot().reservations, before.reservations)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), before.count(.fileDescriptor))
        XCTAssertEqual(try Data(contentsOf: h.folder.appendingPathComponent("saved.txt")), fileBefore)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: h.git.path), gitBefore)
        XCTAssertEqual(h.bookmarks.starts, 1)
        XCTAssertEqual(h.bookmarks.resolves, 1)
        await store.close()
        XCTAssertEqual(h.bookmarks.stops, 1)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testRestoredRememberedReadWriteGrantMintsAndBalancesExplicitIndexLease() async throws {
        let h = try Harness(); defer { h.remove() }
        let (store, pane) = try await h.restore(mode: .readWrite)
        let scope = try h.scope(store, pane)
        let authorization = try scope.authorizeOperation()
        let lease = try await h.service.indexWriteLease(authorization: authorization, owner: Owner())

        XCTAssertEqual(lease.selection, store.selection)
        XCTAssertEqual(lease.intent, authorization.intent)
        XCTAssertEqual(h.scoping.snapshot().starts, 1)
        XCTAssertEqual(h.scoping.snapshot().stops, 0)
        try await lease.claim()
        try await lease.validate()
        await store.close()
        XCTAssertEqual(h.bookmarks.stops, 0, "The retained index child keeps the restored root alive")
        await lease.closeAfterDrain()

        XCTAssertEqual(h.scoping.snapshot().stops, 1)
        XCTAssertEqual(h.bookmarks.starts, 1)
        XCTAssertEqual(h.bookmarks.resolves, 1)
        XCTAssertEqual(h.bookmarks.stops, 1)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
        XCTAssertEqual(try Data(contentsOf: h.folder.appendingPathComponent("saved.txt")), Data("original\n".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: h.git.path), [])
    }

    func testCancelledBeforeAdmissionConsumesMintWithoutStartingWriteScope() async throws {
        let h = try Harness(); defer { h.remove() }
        let (store, pane) = try await h.open(), scope = try h.scope(store, pane)
        let authorization = try scope.authorizeOperation()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await h.service.indexWriteLease(authorization: authorization, owner: Owner())
        }
        do { _ = try await task.value; XCTFail("Cancelled admission succeeded") } catch {}
        XCTAssertEqual(h.scoping.snapshot().starts, 0)
        XCTAssertThrowsError(try authorization.claimMint())
        await store.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testDeniedScopeAndExhaustedBudgetDoNotLeakOrUpgradeAccess() async throws {
        for exhaustBudget in [false, true] {
            let h = try Harness(); defer { h.remove() }
            let (store, pane) = try await h.open(), scope = try h.scope(store, pane)
            var reservations: [ProjectResourceBudget.Reservation] = []
            if exhaustBudget {
                for _ in 0..<32 {
                    do { reservations.append(try h.budget.reserve([.init(.rootScope)])) }
                    catch { break }
                }
            } else { h.scoping.deny() }
            do { _ = try await h.service.indexWriteLease(authorization: scope.authorizeOperation(), owner: Owner()); XCTFail("Unavailable scope admitted") } catch {}
            XCTAssertEqual(h.scoping.snapshot().starts, exhaustBudget ? 0 : 1)
            XCTAssertEqual(h.scoping.snapshot().stops, 0, "A failed scope start has no matching stop")
            reservations.forEach { $0.release() }
            await store.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testRecoveryWaitsForPendingScopeStartAndItsLateFailureCleanup() async throws {
        let h = try Harness(); defer { h.remove() }
        let (store, pane) = try await h.open(), scope = try h.scope(store, pane)
        let entered = expectation(description: "Independent scope start is executing")
        let gate = DispatchSemaphore(value: 0); defer { gate.signal() }
        h.scoping.onStart {
            entered.fulfill(); XCTAssertEqual(gate.wait(timeout: .now() + 5), .success)
        }
        let factory = Task { try await h.service.indexWriteLease(authorization: scope.authorizeOperation(), owner: Owner()) }
        await fulfillment(of: [entered], timeout: 3)
        let recovery = UUID()
        try await h.service.beginProfileRecovery(recoveryID: recovery)
        let started = expectation(description: "Recovery drain started"), finished = Flag()
        let drain = Task {
            started.fulfill()
            let result = try await h.service.drainProfileRecovery(recoveryID: recovery)
            finished.mark(); return result
        }
        await fulfillment(of: [started], timeout: 1)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(finished.value)
        XCTAssertEqual(h.bookmarks.stops, 0)
        gate.signal()
        do { _ = try await factory.value; XCTFail("Revocation lost to late scope return") } catch {}
        _ = try await drain.value
        XCTAssertTrue(finished.value)
        XCTAssertEqual(h.scoping.snapshot().starts, 1); XCTAssertEqual(h.scoping.snapshot().stops, 1)
        _ = try await h.service.reloadProfileAfterClosingRoots(recoveryID: recovery)
        try await h.service.completeProfileRecovery(recoveryID: recovery)
        await store.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testConcurrentCloseAndRecoveryJoinPhysicalScopeStop() async throws {
        let h = try Harness(); defer { h.remove() }
        let (store, pane) = try await h.open(), scope = try h.scope(store, pane)
        let lease = try await h.service.indexWriteLease(authorization: scope.authorizeOperation(), owner: Owner())
        try await lease.claim()
        let recovery = UUID(); try await h.service.beginProfileRecovery(recoveryID: recovery)
        let entered = expectation(description: "Independent scope stop is executing")
        let gate = DispatchSemaphore(value: 0); defer { gate.signal() }
        h.scoping.onStop { entered.fulfill(); XCTAssertEqual(gate.wait(timeout: .now() + 5), .success) }
        let first = Task { await lease.closeAfterDrain() }
        await fulfillment(of: [entered], timeout: 3)
        let secondDone = Flag(), drainDone = Flag()
        let second = Task { await lease.closeAfterDrain(); secondDone.mark() }
        let drain = Task { _ = try await h.service.drainProfileRecovery(recoveryID: recovery); drainDone.mark() }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(secondDone.value); XCTAssertFalse(drainDone.value)
        XCTAssertEqual(h.bookmarks.stops, 0)
        XCTAssertThrowsError(try lease.serviceLiveness.validate())
        gate.signal()
        await first.value; await second.value; try await drain.value
        XCTAssertEqual(h.scoping.snapshot().stops, 1)
        XCTAssertEqual(h.bookmarks.stops, 1)
        await store.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    private final class Owner: NativeGitRepositoryWriterOwner, @unchecked Sendable {
        var isSettled: Bool { false } // Synthetic pending operation; no subprocess/publication claim.
    }
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock(); private var set = false
        var value: Bool { lock.withLock { set } }
        func mark() { lock.withLock { set = true } }
    }
    private final class Scoping: ProjectRepositoryIndexSecurityScoping, @unchecked Sendable {
        struct Counts { var starts = 0; var stops = 0; var urls: [URL] = [] }
        private let lock = NSLock(); private var counts = Counts(); private var denied = false
        private var startHook: (@Sendable () -> Void)?, stopHook: (@Sendable () -> Void)?
        func snapshot() -> Counts { lock.withLock { counts } }
        func deny() { lock.withLock { denied = true } }
        func onStart(_ hook: @escaping @Sendable () -> Void) { lock.withLock { startHook = hook } }
        func onStop(_ hook: @escaping @Sendable () -> Void) { lock.withLock { stopHook = hook } }
        func start(_ url: URL, permit: ProjectRepositoryIndexAccessPermit) -> Bool {
            let state = lock.withLock { counts.starts += 1; counts.urls.append(url); return (startHook, !denied) }
            XCTAssertFalse(Thread.isMainThread); state.0?(); return state.1
        }
        func stop(_ url: URL) {
            let hook = lock.withLock { counts.stops += 1; return stopHook }
            XCTAssertFalse(Thread.isMainThread); hook?()
        }
    }
    private final class Bookmarks: SecurityScopedBookmarking, @unchecked Sendable {
        private let lock = NSLock(); private var started = 0, stopped = 0, resolved = 0
        private var resolution: ProjectBookmarkResolution?
        var starts: Int { lock.withLock { started } }
        var stops: Int { lock.withLock { stopped } }
        var resolves: Int { lock.withLock { resolved } }
        func setResolution(_ url: URL, stale: Bool = false) {
            lock.withLock { resolution = ProjectBookmarkResolution(url: url, isStale: stale) }
        }
        func start(_ url: URL) -> Bool { lock.withLock { started += 1 }; return true }
        func stop(_ url: URL) { lock.withLock { stopped += 1 } }
        func createReadWrite(_ url: URL) throws -> Data { try createReadOnly(url) }
        func createReadOnly(_ url: URL) -> Data { Data([1]) }
        func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
            try lock.withLock {
                resolved += 1
                guard data == Data([1]), let resolution else {
                    throw ProjectError.rootContinuityUnproven
                }
                return resolution
            }
        }
    }
    /// Real local APFS descriptors and service/window lifecycle, injected OS
    /// scope seam. This is not sandbox-entitlement or installed write proof.
    @MainActor private struct Harness {
        let fixture: ProjectDirectoryFixture
        let folder: URL, git: URL
        let budget = ProjectResourceBudget(), bookmarks = Bookmarks(), scoping = Scoping()
        let profileID = LocalProfileID()
        let storage: ProjectGrantStorage
        let service: ProjectAccessService
        init() throws {
            fixture = try ProjectDirectoryFixture(); folder = try fixture.makeDirectory("selected")
            git = folder.appendingPathComponent(".git")
            try FileManager.default.createDirectory(at: git, withIntermediateDirectories: false)
            try Data("original\n".utf8).write(to: folder.appendingPathComponent("saved.txt"))
            storage = ProjectGrantStorage(rootURL: fixture.root.appendingPathComponent("metadata"), budget: budget)
            service = ProjectAccessService(storage: storage, bookmarks: bookmarks, budget: budget,
                indexSecurityScoping: scoping, profileID: profileID)
        }
        func remove() { try? fixture.remove() }
        func open(remember: Bool = false) async throws -> (ProjectWindowStore, UUID) {
            let store = ProjectWindowStore(access: service, reader: LocalDirectoryReader(budget: budget), budget: budget)
            let pane = UUID(); await store.syncPanes([pane])
            let request = try XCTUnwrap(store.chooseFolder())
            store.pickerCompleted(.success([folder]), request: request)
            store.rememberAccess = remember; store.confirmConsent()
            await store.waitForOpening()
            XCTAssertNotNil(store.selection, store.errorMessage ?? "")
            return (store, pane)
        }
        func restore(mode: ProjectAccessMode) async throws -> (ProjectWindowStore, UUID) {
            let date = Date(timeIntervalSince1970: 1_000)
            let record = try ProjectGrantRecord(ownerID: profileID, revision: 1, mode: mode,
                bookmark: Data([1]), displayName: folder.lastPathComponent,
                createdAt: date, updatedAt: date)
            let inserted = try await storage.replace(record, expecting: nil)
            XCTAssertTrue(inserted)
            bookmarks.setResolution(folder)
            let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(
                folder, displayName: folder.lastPathComponent))
            let store = ProjectWindowStore(
                access: service, reader: LocalDirectoryReader(budget: budget), budget: budget)
            let pane = UUID()
            await store.syncPanes([pane])
            let restored = await store.restoreProject(reference)
            XCTAssertTrue(restored, store.errorMessage ?? "")
            XCTAssertEqual(store.selection?.grantID, record.id)
            XCTAssertEqual(store.selection?.persistence, .remembered)
            return (store, pane)
        }
        func scope(_ store: ProjectWindowStore, _ pane: UUID) throws -> ProjectRepositoryIndexActionScope {
            let intent = try NativeGitIndexMutationIntent(action: .stage, rawPath: Data("saved.txt".utf8),
                statusOperationID: UUID(), statusGeneration: UUID(), sessionID: UUID())
            return try XCTUnwrap(.request(in: store, paneID: pane, intent: intent) { true })
        }
    }
}
