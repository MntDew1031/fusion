import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class ProjectAccessRecoveryTests: XCTestCase {
    func testHeldOldProfileLoadSettlesAndRecoveryCannotRebindCanonicalOwner() async throws {
        let waiting = expectation(description: "recovery waits for old profile read")
        let h = try RecoveryActorHarness(waiting: waiting); defer { try? h.fixture.remove() }
        let foreign = LocalProfileID()
        try await h.storage.seed(.init(profileID: foreign, revision: 1, grants: []))
        let hold = await h.gates.holdNext("load")
        let old = Task { try await h.service.loadProfile() }
        await h.gates.wait("load", 1)
        let recovery = UUID()
        try await h.service.beginProfileRecovery(recoveryID: recovery)
        let draining = Task { try await h.service.drainProfileRecovery(recoveryID: recovery) }
        await fulfillment(of: [waiting], timeout: 2)
        let reads = await h.gates.count("load"); XCTAssertEqual(reads, 1)
        do { _ = try await h.service.loadProfile(); XCTFail("Admission reopened") } catch {}
        await h.gates.release(hold)
        do { _ = try await old.value; XCTFail("Old read adopted owner") }
        catch { XCTAssertEqual(error as? ProjectError, .cancelled) }
        _ = try await draining.value
        do {
            _ = try await h.service.reloadProfileAfterClosingRoots(recoveryID: recovery)
            XCTFail("Recovery rebound the canonical device owner")
        } catch { XCTAssertEqual(error as? ProjectError, .profileConflict) }
        let preserved = try await h.storage.document()
        XCTAssertEqual(preserved?.profileID, foreign)
        let finalReads = await h.gates.count("load"), writes = await h.gates.count("replace")
        XCTAssertEqual(finalReads, 2); XCTAssertEqual(writes, 0)
        XCTAssertEqual(h.bookmarks.counts(), [0, 0, 0, 0])
    }

    func testRecoveryWithoutProjectDocumentKeepsInjectedCanonicalOwner() async throws {
        let h = try RecoveryActorHarness(); defer { try? h.fixture.remove() }
        let recovery = UUID()
        try await h.service.beginProfileRecovery(recoveryID: recovery)
        _ = try await h.service.drainProfileRecovery(recoveryID: recovery)

        let snapshot = try await h.service.reloadProfileAfterClosingRoots(recoveryID: recovery)

        XCTAssertEqual(snapshot.profileID, h.profileID)
        XCTAssertTrue(snapshot.remembered.isEmpty)
        try await h.service.completeProfileRecovery(recoveryID: recovery)
    }

    func testRememberedValidationBeforeChildOrAttachAdmissionIsPartOfActualDrain() async throws {
        for attaching in [false, true] {
            let waiting = expectation(description: "recovery waits for unleased metadata validation")
            let h = try RecoveryActorHarness(waiting: waiting); defer { try? h.fixture.remove() }
            let selected = try await h.open(remembered: true)
            let before = await h.gates.count("load"), hold = await h.gates.holdNext("load")
            let old = Task {
                if attaching { _ = try await h.service.attach(grantID: selected.grantID, to: UUID()) }
                else {
                    let lease = try await h.service.childLease(grantID: selected.grantID, windowID: selected.windowID)
                    await lease.close()
                }
            }
            await h.gates.wait("load", before + 1)
            let recovery = UUID()
            try await h.service.beginProfileRecovery(recoveryID: recovery)
            let draining = Task { try await h.service.drainProfileRecovery(recoveryID: recovery) }
            await fulfillment(of: [waiting], timeout: 2)
            let reads = await h.gates.count("load"); XCTAssertEqual(reads, before + 1)
            await h.gates.release(hold)
            do { try await old.value; XCTFail("Late validation admitted old authority") } catch {}
            _ = try await draining.value
            let snapshot = try await h.service.reloadProfileAfterClosingRoots(recoveryID: recovery)
            XCTAssertEqual(snapshot.remembered.count, 1)
            XCTAssertEqual(snapshot.remembered.first?.initialState, .needsReselection)
            try await h.service.completeProfileRecovery(recoveryID: recovery)
            XCTAssertEqual(h.budget.snapshot().reservations, 0)
            XCTAssertEqual(h.bookmarks.counts(), [1, 1, 1, 0])
        }
    }

    func testCommittedPreparationRollsBackExactRecordBeforeSnapshot() async throws {
        let waiting = expectation(description: "recovery waits for committed preparation")
        let h = try RecoveryActorHarness(waiting: waiting); defer { try? h.fixture.remove() }
        let hold = await h.gates.holdNext("replace")
        let old = Task { try await h.service.prepareSelection(pickerURL: h.folder, windowID: UUID(), requestID: UUID(), persistence: .remembered) }
        await h.gates.wait("replace", 1)
        let committed = try await h.storage.document()
        XCTAssertEqual(committed?.grants.count, 1)
        let recovery = UUID()
        try await h.service.beginProfileRecovery(recoveryID: recovery)
        let draining = Task { try await h.service.drainProfileRecovery(recoveryID: recovery) }
        await fulfillment(of: [waiting], timeout: 2)
        await h.gates.release(hold)
        do { _ = try await old.value; XCTFail("Cancelled prepare returned") } catch {}
        let outcome = try await draining.value
        XCTAssertFalse(outcome.cleanupWarning)
        let snapshot = try await h.service.reloadProfileAfterClosingRoots(recoveryID: recovery)
        XCTAssertTrue(snapshot.remembered.isEmpty)
        try await h.service.completeProfileRecovery(recoveryID: recovery)
        let removes = await h.gates.count("remove"), writes = await h.gates.count("replace")
        XCTAssertEqual(removes, 1); XCTAssertEqual(writes, 1)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testHeldAuthorizedForgetSettlesBeforeSnapshotWithoutBeingRebound() async throws {
        let waiting = expectation(description: "recovery waits for old Forget")
        let h = try RecoveryActorHarness(waiting: waiting); defer { try? h.fixture.remove() }
        _ = try await h.open(remembered: true)
        let document = try await h.storage.document(), record = try XCTUnwrap(document?.grants.first)
        let hold = await h.gates.holdNext("remove")
        let old = Task { try await h.service.forget(record) }
        await h.gates.wait("remove", 1)
        let recovery = UUID()
        try await h.service.beginProfileRecovery(recoveryID: recovery)
        let draining = Task { try await h.service.drainProfileRecovery(recoveryID: recovery) }
        await fulfillment(of: [waiting], timeout: 2)
        await h.gates.release(hold)
        do { try await old.value; XCTFail("Old Forget continued into new authority epoch") }
        catch { XCTAssertEqual(error as? ProjectError, .cancelled) }
        let outcome = try await draining.value; XCTAssertFalse(outcome.cleanupWarning)
        let snapshot = try await h.service.reloadProfileAfterClosingRoots(recoveryID: recovery)
        XCTAssertTrue(snapshot.remembered.isEmpty); XCTAssertEqual(snapshot.profileID, record.ownerID)
        try await h.service.completeProfileRecovery(recoveryID: recovery)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testRetainedChildPreventsSnapshotUntilActualDescriptorAndScopeRelease() async throws {
        let h = try RecoveryActorHarness(); defer { try? h.fixture.remove() }
        let selected = try await h.open()
        let child = try await h.service.childLease(grantID: selected.grantID, windowID: selected.windowID)
        let recovery = UUID()
        try await h.service.beginProfileRecovery(recoveryID: recovery)
        _ = try await h.service.drainProfileRecovery(recoveryID: recovery)
        do { _ = try await h.service.reloadProfileAfterClosingRoots(recoveryID: recovery); XCTFail("Read before worker disposal") }
        catch { XCTAssertEqual(error as? ProjectProfileRecoveryError, .notQuiescent) }
        let reads = await h.gates.count("load"); XCTAssertEqual(reads, 0)
        XCTAssertGreaterThanOrEqual(fcntl(child.descriptor, F_GETFD), 0)
        XCTAssertEqual(h.bookmarks.counts(), [1, 0, 0, 0])
        do { try await child.validate(); XCTFail("Revoked child valid") } catch {}
        await child.close()
        let snapshot = try await h.service.reloadProfileAfterClosingRoots(recoveryID: recovery)
        XCTAssertEqual(snapshot.profileID, selected.profileID); XCTAssertTrue(snapshot.remembered.isEmpty)
        try await h.service.completeProfileRecovery(recoveryID: recovery)
        XCTAssertEqual(h.bookmarks.counts(), [1, 1, 0, 0]); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testUnknownAndCorruptMetadataStayUntouchedAndFreshRetryDoesNotReplayCleanup() async throws {
        for bytes in [Data("{\"schemaVersion\":2}".utf8), Data("invalid".utf8)] {
            let h = try RecoveryActorHarness(); defer { try? h.fixture.remove() }
            await h.storage.seedBytes(bytes)
            let recovery = UUID()
            try await h.service.beginProfileRecovery(recoveryID: recovery)
            try await h.service.beginProfileRecovery(recoveryID: recovery)
            _ = try await h.service.drainProfileRecovery(recoveryID: recovery)
            do { _ = try await h.service.reloadProfileAfterClosingRoots(recoveryID: recovery); XCTFail("Invalid metadata reset") } catch {}
            let preserved = await h.storage.rawBytes(); XCTAssertEqual(preserved, bytes)
            do { try await h.service.completeProfileRecovery(recoveryID: recovery); XCTFail("Failure unlocked") } catch {}
            do { try await h.service.beginProfileRecovery(recoveryID: UUID()); XCTFail("Foreign recovery accepted") } catch {}
            let owner = h.profileID
            try await h.storage.seed(.init(profileID: owner, revision: 1, grants: []))
            _ = try await h.service.drainProfileRecovery(recoveryID: recovery)
            let snapshot = try await h.service.reloadProfileAfterClosingRoots(recoveryID: recovery)
            XCTAssertEqual(snapshot.profileID, owner)
            try await h.service.completeProfileRecovery(recoveryID: recovery)
            do { try await h.service.completeProfileRecovery(recoveryID: recovery); XCTFail("Duplicate release accepted") } catch {}
            let reads = await h.gates.count("load"), writes = await h.gates.count("replace"), removes = await h.gates.count("remove")
            XCTAssertEqual(reads, 2); XCTAssertEqual(writes, 0); XCTAssertEqual(removes, 0)
        }
    }

    func testFailedPendingRollbackSettlesWithWarningAndPreservesSavedRecord() async throws {
        let h = try RecoveryActorHarness(); defer { try? h.fixture.remove() }
        _ = try await h.service.prepareSelection(pickerURL: h.folder, windowID: UUID(), requestID: UUID(), persistence: .remembered)
        let original = await h.storage.rawBytes()
        await h.gates.failNext("remove", .metadataCorrupt)
        let recovery = UUID()
        try await h.service.beginProfileRecovery(recoveryID: recovery)
        let outcome = try await h.service.drainProfileRecovery(recoveryID: recovery)
        XCTAssertTrue(outcome.cleanupWarning)
        let snapshot = try await h.service.reloadProfileAfterClosingRoots(recoveryID: recovery)
        XCTAssertEqual(snapshot.remembered.count, 1)
        let after = await h.storage.rawBytes(); XCTAssertEqual(after, original)
        _ = try await h.service.drainProfileRecovery(recoveryID: recovery)
        let removes = await h.gates.count("remove"); XCTAssertEqual(removes, 1, "Settled cleanup is not retried implicitly")
        try await h.service.completeProfileRecovery(recoveryID: recovery)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testIndependentlyFinishingPreparationReportsRollbackWarningBeforeDrainWakes() async throws {
        let waiting = expectation(description: "pending prepare has not finished")
        let h = try RecoveryActorHarness(waiting: waiting); defer { try? h.fixture.remove() }
        let hold = await h.gates.holdNext("replace")
        let preparing = Task { try await h.service.prepareSelection(pickerURL: h.folder, windowID: UUID(), requestID: UUID(), persistence: .remembered) }
        await h.gates.wait("replace", 1)
        await h.gates.failNext("remove", .metadataCorrupt)
        let recovery = UUID()
        try await h.service.beginProfileRecovery(recoveryID: recovery)
        let draining = Task { try await h.service.drainProfileRecovery(recoveryID: recovery) }
        await fulfillment(of: [waiting], timeout: 2)
        await h.gates.release(hold)
        let outcome = try await draining.value
        XCTAssertTrue(outcome.cleanupWarning, "Warning is published before pending completion wakes the drain")
        do { _ = try await preparing.value; XCTFail("Unfinished rollback treated as success") }
        catch { XCTAssertEqual(error as? ProjectAccessError, .cleanupFailed) }
        let snapshot = try await h.service.reloadProfileAfterClosingRoots(recoveryID: recovery)
        XCTAssertEqual(snapshot.remembered.count, 1)
        try await h.service.completeProfileRecovery(recoveryID: recovery)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }
}

private struct RecoveryActorHarness {
    let fixture: ProjectDirectoryFixture
    let folder: URL
    let gates = RecoveryTestGates()
    let storage: RecoveryMetadataStorage
    let bookmarks = RecoveryBookmarks()
    let budget = ProjectResourceBudget()
    let profileID = LocalProfileID()
    let service: ProjectAccessService
    init(waiting: XCTestExpectation? = nil) throws {
        fixture = try ProjectDirectoryFixture(); folder = try fixture.makeDirectory("selected")
        storage = RecoveryMetadataStorage(gates: gates)
        service = ProjectAccessService(storage: storage, bookmarks: bookmarks,
            opener: RecoveryRootOpener(), budget: budget, profileID: profileID,
            checkpoint: { point in if case .profileRecoveryWaiting = point { waiting?.fulfill() } })
    }
    func open(remembered: Bool = false) async throws -> ProjectSelectionContext {
        let selection = try await service.prepareSelection(pickerURL: folder, windowID: UUID(), requestID: UUID(),
            persistence: remembered ? .remembered : .sessionOnly)
        _ = try await service.publishSelection(selection); try await service.acknowledgeSelection(selection)
        return selection
    }
}

/// In-memory byte store exercises the official strict codec and exact-record CAS.
/// Gates model delayed persistence callbacks; there are no saved bookmark files.
private actor RecoveryMetadataStorage: ProjectGrantStoring {
    let gates: RecoveryTestGates
    private var bytes: Data?
    init(gates: RecoveryTestGates) { self.gates = gates }
    func seed(_ document: ProjectGrantDocument) throws { bytes = try document.encoded() }
    func seedBytes(_ data: Data) { bytes = data }
    func rawBytes() -> Data? { bytes }
    func document() throws -> ProjectGrantDocument? { try bytes.map(ProjectGrantDocument.decode) }
    func load() async throws -> ProjectGrantDocument? {
        let old = bytes
        try await gates.visit("load")
        return try old.map(ProjectGrantDocument.decode)
    }
    func replace(_ record: ProjectGrantRecord, expecting prior: ProjectGrantRecord?) async throws -> Bool {
        let document = try document()
        if let document, document.profileID != record.ownerID { throw ProjectError.profileConflict }
        guard document?.grants.first(where: { $0.id == record.id }) == prior else { return false }
        let grants = (document?.grants ?? []).filter { $0.id != record.id } + [record]
        bytes = try ProjectGrantDocument(profileID: record.ownerID, revision: (document?.revision ?? 0) + 1, grants: grants).encoded()
        try await gates.visit("replace")
        return true
    }
    func remove(_ prior: ProjectGrantRecord) async throws -> Bool {
        try await gates.visit("remove")
        guard let document = try document(), document.profileID == prior.ownerID, document.grants.contains(prior) else { return false }
        bytes = try ProjectGrantDocument(profileID: document.profileID, revision: document.revision + 1,
            grants: document.grants.filter { $0.id != prior.id }).encoded()
        return true
    }
}

private final class RecoveryBookmarks: SecurityScopedBookmarking, @unchecked Sendable {
    private let lock = NSLock()
    private var values = [0, 0, 0, 0]
    func counts() -> [Int] { lock.lock(); defer { lock.unlock() }; return values }
    func start(_ url: URL) -> Bool { lock.lock(); defer { lock.unlock() }; values[0] += 1; return true }
    func stop(_ url: URL) { lock.lock(); defer { lock.unlock() }; values[1] += 1 }
    func createReadWrite(_ url: URL) throws -> Data { try createReadOnly(url) }
    func createReadOnly(_ url: URL) throws -> Data { lock.lock(); defer { lock.unlock() }; values[2] += 1; return Data([1]) }
    func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
        lock.lock(); defer { lock.unlock() }; values[3] += 1; throw ProjectError.rootContinuityUnproven
    }
}

private struct RecoveryRootOpener: ProjectSelectedRootOpening {
    func open(_ pickerURL: URL, budget: ProjectResourceBudget) throws -> ProjectOpenedRoot {
        let reserved = try budget.reserve([.init(.fileDescriptor)])
        let descriptor = Darwin.open(pickerURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { reserved.release(); throw ProjectError.permissionLost }
        do { return try ProjectOpenedRoot(descriptor: descriptor, reservation: reserved) }
        catch { Darwin.close(descriptor); reserved.release(); throw error }
    }
}
