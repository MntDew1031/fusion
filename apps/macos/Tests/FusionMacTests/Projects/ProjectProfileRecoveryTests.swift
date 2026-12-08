import Foundation
import FusionCore
import Observation
import XCTest
@testable import FusionMac

@MainActor
final class ProjectProfileRecoveryTests: XCTestCase {
    func testMetadataOnlyServicesDoNotAcquireLanguageServiceAuthority() async {
        let h = RecoveryHarness()
        let window = h.services.makeWindow()
        XCTAssertNil(window.languageServices)
        await window.close()
    }

    func testExplicitLanguageServiceInjectionCreatesDormantWindowCoordinator() async {
        let h = RecoveryHarness(), language = DormantLanguageAccess()
        let services = NativeProjectServices(profileID: h.access.profile, access: h.access,
                                             languageServiceAccess: language)
        let window = services.makeWindow()
        XCTAssertEqual(window.languageServices?.windowID, window.windowID)
        XCTAssertEqual(window.languageServices?.phase, .disabled)
        XCTAssertTrue(window.languageServices?.isSettled == true)
        XCTAssertFalse(window.languageServices?.canEnable == true)
        let calls = await language.calls
        XCTAssertEqual(calls, 0)
        await window.close()
    }

    func testConfirmationIsExactObservableOwnerGateAndCancelKeepsRoots() async throws {
        let h = RecoveryHarness(), owner = h.services.makeWindow(), other = h.services.makeWindow()
        try await h.open(owner)
        let selected = owner.selection, changed = RecoveryObservedFlag()
        withObservationTracking { _ = owner.canChooseFolder; _ = owner.isConfirmingProfileRecovery } onChange: { changed.set() }
        let id = try XCTUnwrap(h.services.requestProfileRecovery(from: owner.windowID))
        XCTAssertTrue(changed.value); XCTAssertTrue(owner.isConfirmingProfileRecovery)
        XCTAssertNil(owner.chooseFolder()); XCTAssertNotNil(other.chooseFolder())
        XCTAssertFalse(h.services.confirmProfileRecovery(UUID()))
        XCTAssertFalse(h.services.cancelProfileRecoveryConfirmation(UUID()))
        let record = try h.record()
        await owner.forget(record)
        let forgets = await h.gates.count("forget")
        XCTAssertEqual(forgets, 0)
        XCTAssertTrue(h.services.cancelProfileRecoveryConfirmation(id))
        XCTAssertTrue(owner.canChooseFolder); XCTAssertEqual(owner.selection, selected)
        XCTAssertFalse(h.services.confirmProfileRecovery(id))
        await owner.close(); await other.close()
    }

    func testOwnerCloseBeforeConfirmationDoesNotReloadAndStaleConfirmFails() async throws {
        let h = RecoveryHarness(), owner = h.services.makeWindow(), other = h.services.makeWindow()
        try await h.open(other)
        let prior = other.selection
        let id = try XCTUnwrap(h.services.requestProfileRecovery(from: owner.windowID))
        await owner.close()
        XCTAssertEqual(h.services.recoveryState, .idle)
        XCTAssertFalse(h.services.confirmProfileRecovery(id)); XCTAssertEqual(other.selection, prior)
        let begins = await h.gates.count("begin")
        XCTAssertEqual(begins, 0)
        await other.close()
    }

    func testAllPickerConsentAndLateCallbacksAreInvalidatedSynchronously() async throws {
        let h = RecoveryHarness(), owner = h.services.makeWindow()
        let picking = h.services.makeWindow(), consenting = h.services.makeWindow()
        let pickID = try XCTUnwrap(picking.chooseFolder())
        let consentID = try h.consent(consenting)
        XCTAssertNil(h.services.requestProfileRecovery(from: consenting.windowID))
        let hold = await h.gates.holdNext("begin")
        let generation = picking.profileRecoveryGeneration
        let id = try XCTUnwrap(h.services.requestProfileRecovery(from: owner.windowID))
        XCTAssertTrue(h.services.confirmProfileRecovery(id))
        XCTAssertNotEqual(picking.profileRecoveryGeneration, generation)
        XCTAssertFalse(picking.isChoosingFolder); XCTAssertFalse(consenting.isShowingConsent)
        XCTAssertNil(picking.requestID); XCTAssertNil(consenting.consentURL)
        picking.pickerCompleted(.success([h.url]), request: pickID)
        consenting.pickerCompleted(.success([h.url]), request: consentID); consenting.confirmConsent()
        XCTAssertNil(picking.chooseFolder()); XCTAssertNil(consenting.chooseFolder())
        await h.gates.wait("begin", 1); await h.gates.release(hold)
        await h.services.waitForProfileRecovery()
        let prepares = await h.gates.count("prepare")
        XCTAssertEqual(prepares, 0); XCTAssertEqual(h.services.recoveryState, .idle)
        XCTAssertEqual(picking.phase, .idle); XCTAssertNil(picking.selection)
        await owner.close(); await picking.close(); await consenting.close()
    }

    func testPendingPrepareAndAcknowledgementCannotRestoreOldAuthorityDuringRecovery() async throws {
        for hook in ["prepare", "ack"] {
            let h = RecoveryHarness(), owner = h.services.makeWindow(), busy = h.services.makeWindow()
            try await h.open(busy)
            let before = await h.gates.count(hook), hold = await h.gates.holdNext(hook)
            _ = try h.consent(busy); busy.rememberAccess = true; busy.confirmConsent()
            await h.gates.wait(hook, before + 1)
            if hook == "ack" { await h.gates.failNext("ack", .cancelled) }
            let id = try XCTUnwrap(h.services.requestProfileRecovery(from: owner.windowID))
            XCTAssertTrue(h.services.confirmProfileRecovery(id))
            await h.gates.wait("begin", 1)
            XCTAssertNil(busy.selection); XCTAssertTrue(busy.trees.isEmpty)
            let reloads = await h.gates.count("reload")
            XCTAssertEqual(reloads, 0)
            await h.gates.release(hold); await h.services.waitForProfileRecovery()
            XCTAssertEqual(h.services.recoveryState, .idle)
            XCTAssertNil(busy.selection); XCTAssertTrue(busy.canChooseFolder)
            let pending = await h.access.pendingCount()
            XCTAssertEqual(pending, 0)
            await owner.close(); await busy.close()
        }
    }

    func testLateRecentsAndForgetCannotResetRecoveryPhaseOrPublishOldRecords() async throws {
        for hook in ["recents", "forget"] {
            let h = RecoveryHarness(), owner = h.services.makeWindow(), busy = h.services.makeWindow()
            let old = try h.record()
            await h.access.setRecords([old])
            let hold = await h.gates.holdNext(hook)
            let operation = Task {
                if hook == "recents" { await busy.loadRecents() } else { await busy.forget(old) }
            }
            await h.gates.wait(hook, 1)
            let id = try XCTUnwrap(h.services.requestProfileRecovery(from: owner.windowID))
            XCTAssertTrue(h.services.confirmProfileRecovery(id))
            await h.gates.wait("begin", 1)
            XCTAssertEqual(busy.phase, .recoveringProfile)
            let reads = await h.gates.count("reload")
            XCTAssertEqual(reads, 0)
            await h.gates.release(hold); await operation.value
            await h.services.waitForProfileRecovery()
            XCTAssertEqual(busy.phase, .idle); XCTAssertTrue(busy.remembered.isEmpty)
            await owner.close(); await busy.close()
        }
    }

    func testReaderShutdownIsAwaitedAndNewWindowsPanesRemainBlockedUntilFreshReaderBound() async throws {
        let h = RecoveryHarness(), owner = h.services.makeWindow(), workspace = WorkspaceStore()
        workspace.projects = owner; workspace.add(.code)
        let paneIDs = workspace.layout.panes.filter { $0.kind == .code }.map(\.id)
        await owner.syncPanes(paneIDs); try await h.open(owner)
        workspace.drafts[workspace.layout.panes[0].id] = "unchanged draft"
        let layout = workspace.layout, drafts = workspace.drafts, oldTrees = owner.trees
        let shutdown = await h.gates.holdNext("reader0.shutdown")
        let id = try XCTUnwrap(h.services.requestProfileRecovery(from: owner.windowID))
        XCTAssertTrue(h.services.confirmProfileRecovery(id)); XCTAssertFalse(h.services.confirmProfileRecovery(id))
        await h.gates.wait("reader0.shutdown", 1)
        let added = h.services.makeWindow(), extra = UUID()
        await added.syncPanes([extra]); await added.setShowHidden(true)
        XCTAssertNil(added.chooseFolder()); XCTAssertTrue(added.trees.isEmpty)
        let reads = await h.gates.count("reload")
        XCTAssertEqual(reads, 0)
        await h.gates.release(shutdown); await h.services.waitForProfileRecovery()
        XCTAssertEqual(h.readers.count, 2)
        XCTAssertTrue(owner.canChooseFolder); XCTAssertTrue(added.canChooseFolder)
        XCTAssertEqual(Set(owner.trees.keys), Set(paneIDs)); XCTAssertNotNil(added.trees[extra])
        XCTAssertTrue(added.trees.values.allSatisfy(\.showHidden))
        XCTAssertTrue(owner.trees.values.allSatisfy { $0.context == nil && $0.directories.isEmpty })
        XCTAssertTrue(paneIDs.allSatisfy { owner.trees[$0] !== oldTrees[$0] })
        XCTAssertEqual(workspace.layout, layout); XCTAssertEqual(workspace.drafts, drafts)
        let starts = await h.gates.count("reader1.start")
        XCTAssertEqual(starts, 0)
        await owner.close(); await added.close()
    }

    func testNewWindowDuringActorReleaseIsBoundBeforeGlobalUnlockAndOwnerCloseCannotCancelRecovery() async throws {
        let h = RecoveryHarness(), owner = h.services.makeWindow(), other = h.services.makeWindow()
        let held = await h.gates.holdNext("complete")
        let id = try XCTUnwrap(h.services.requestProfileRecovery(from: owner.windowID))
        XCTAssertTrue(h.services.confirmProfileRecovery(id))
        await h.gates.wait("complete", 1)
        await owner.close()
        let new = h.services.makeWindow(), pane = UUID()
        await new.syncPanes([pane])
        XCTAssertNil(new.chooseFolder()); XCTAssertNil(other.chooseFolder())
        await h.gates.release(held); await h.services.waitForProfileRecovery()
        XCTAssertEqual(owner.phase, .closed); XCTAssertTrue(owner.trees.isEmpty)
        XCTAssertTrue(other.canChooseFolder); XCTAssertTrue(new.canChooseFolder)
        XCTAssertNotNil(new.trees[pane]); XCTAssertEqual(h.services.recoveryState, .idle)
        await other.close(); await new.close()
    }

    func testMetadataFailureHasFreshSingleUseRetryWithoutReplayingFailedDrain() async throws {
        let h = RecoveryHarness(), owner = h.services.makeWindow()
        await h.gates.failNext("reload", .metadataCorrupt)
        let id = try XCTUnwrap(h.services.requestProfileRecovery(from: owner.windowID))
        XCTAssertTrue(h.services.confirmProfileRecovery(id)); await h.services.waitForProfileRecovery()
        let failure = try XCTUnwrap(h.services.profileRecoveryFailure)
        XCTAssertFalse(owner.canChooseFolder); XCTAssertEqual(owner.phase, .profileRecoveryFailed)
        XCTAssertFalse(h.services.retryProfileRecovery(UUID()))
        let added = h.services.makeWindow(); XCTAssertFalse(added.canChooseFolder)
        XCTAssertTrue(h.services.retryProfileRecovery(failure.retryID))
        XCTAssertFalse(h.services.retryProfileRecovery(failure.retryID))
        await h.services.waitForProfileRecovery()
        XCTAssertEqual(h.services.recoveryState, .idle); XCTAssertTrue(owner.canChooseFolder)
        XCTAssertTrue(added.canChooseFolder); XCTAssertFalse(h.services.retryProfileRecovery(failure.retryID))
        let reloads = await h.gates.count("reload")
        XCTAssertEqual(reloads, 2)
        await owner.close(); await added.close()
    }

    func testNormalCloseHandoffRetiresStronglyHeldTreeBeforeActorBeginReturns() async throws {
        let h = RecoveryHarness(), owner = h.services.makeWindow(), closing = h.services.makeWindow()
        let pane = UUID()
        await closing.syncPanes([pane]); try await h.open(closing)
        await h.readers[0].returnMetadataPage()
        let oldTree = try XCTUnwrap(closing.trees[pane])
        oldTree.openRoot(); await oldTree.waitForPendingRequests()
        XCTAssertEqual(h.services.budget.snapshot().count(.loadedNode), 1)
        let closeHold = await h.gates.holdNext("close"), beginHold = await h.gates.holdNext("begin")
        let close = Task { await closing.close() }
        await h.gates.wait("close", 1)
        let id = try XCTUnwrap(h.services.requestProfileRecovery(from: owner.windowID))
        XCTAssertTrue(h.services.confirmProfileRecovery(id)); await h.gates.wait("begin", 1)
        await h.gates.release(closeHold); await close.value
        // Keep the closed store AND retired tree alive: cleanup cannot rely on deinit.
        XCTAssertEqual(closing.phase, .closed); XCTAssertNil(oldTree.context)
        XCTAssertTrue(oldTree.directories.isEmpty)
        XCTAssertEqual(h.services.budget.snapshot().count(.loadedNode), 0)
        let reads = await h.gates.count("reload"); XCTAssertEqual(reads, 0)
        await h.gates.release(beginHold); await h.services.waitForProfileRecovery()
        XCTAssertEqual(h.services.recoveryState, .idle); XCTAssertEqual(closing.phase, .closed)
        await owner.close()
    }

    func testHeldFirstPaneConfigurationCannotConfigureLaterPanesWithOldAuthority() async throws {
        let h = RecoveryHarness(), owner = h.services.makeWindow(), busy = h.services.makeWindow()
        try await h.open(busy)
        let first = UUID(), second = UUID(), hold = await h.gates.holdNext("reader0.cancel")
        let configuring = Task { await busy.syncPanes([first, second]) }
        await h.gates.wait("reader0.cancel", 1)
        let oldTree = try XCTUnwrap(busy.trees[first])
        XCTAssertNil(busy.trees[second])
        let id = try XCTUnwrap(h.services.requestProfileRecovery(from: owner.windowID))
        XCTAssertTrue(h.services.confirmProfileRecovery(id))
        await h.gates.release(hold); await configuring.value; await h.services.waitForProfileRecovery()
        XCTAssertNil(oldTree.context); XCTAssertEqual(Set(busy.trees.keys), Set([first, second]))
        XCTAssertTrue(busy.trees.values.allSatisfy { $0.context == nil })
        let cancels = await h.gates.count("reader0.cancel")
        XCTAssertEqual(cancels, 2, "Only first old configure plus its retirement; no second old pane")
        await owner.close(); await busy.close()
    }

    func testPaneAndHiddenChangesDuringFreshBindingAreAppliedBeforeUnlock() async throws {
        let h = RecoveryHarness(), owner = h.services.makeWindow()
        let first = UUID(), added = UUID()
        await owner.syncPanes([first]); await owner.setShowHidden(true)
        let hold = await h.gates.holdNext("reader1.cancel")
        let id = try XCTUnwrap(h.services.requestProfileRecovery(from: owner.windowID))
        XCTAssertTrue(h.services.confirmProfileRecovery(id)); await h.gates.wait("reader1.cancel", 1)
        await owner.syncPanes([first, added]); await owner.setShowHidden(false)
        XCTAssertNil(owner.chooseFolder())
        await h.gates.release(hold); await h.services.waitForProfileRecovery()
        XCTAssertEqual(Set(owner.trees.keys), Set([first, added]))
        XCTAssertTrue(owner.trees.values.allSatisfy { !$0.showHidden && $0.context == nil })
        XCTAssertTrue(owner.canChooseFolder); await owner.close()
    }

    func testRetryAfterReaderBindingFailureDrainsThatReaderBeforeReplacingAgain() async throws {
        let h = RecoveryHarness(), owner = h.services.makeWindow(), pane = UUID()
        await owner.syncPanes([pane])
        await h.gates.failNext("complete", .metadataCorrupt)
        let id = try XCTUnwrap(h.services.requestProfileRecovery(from: owner.windowID))
        XCTAssertTrue(h.services.confirmProfileRecovery(id)); await h.services.waitForProfileRecovery()
        let failure = try XCTUnwrap(h.services.profileRecoveryFailure)
        XCTAssertEqual(h.readers.count, 2)
        let failedTree = try XCTUnwrap(owner.trees[pane]), hold = await h.gates.holdNext("reader1.shutdown")
        XCTAssertTrue(h.services.retryProfileRecovery(failure.retryID))
        await h.gates.wait("reader1.shutdown", 1)
        XCTAssertFalse(owner.canChooseFolder)
        let reads = await h.gates.count("reload"); XCTAssertEqual(reads, 1)
        await h.gates.release(hold); await h.services.waitForProfileRecovery()
        XCTAssertEqual(h.readers.count, 3); XCTAssertTrue(owner.trees[pane] !== failedTree)
        XCTAssertNil(failedTree.context); XCTAssertNil(owner.trees[pane]?.context)
        XCTAssertTrue(owner.canChooseFolder); XCTAssertFalse(h.services.retryProfileRecovery(failure.retryID))
        await owner.close()
    }

    func testCleanupWarningSurvivesSuccessfulRecoveryAndForgetWorksOnlyAfterUnlock() async throws {
        let h = RecoveryHarness(), owner = h.services.makeWindow()
        await h.access.setCleanupWarning()
        let held = await h.gates.holdNext("reload"), record = try h.record()
        let id = try XCTUnwrap(h.services.requestProfileRecovery(from: owner.windowID))
        XCTAssertTrue(h.services.confirmProfileRecovery(id)); await h.gates.wait("reload", 1)
        await owner.forget(record)
        let before = await h.gates.count("forget")
        XCTAssertEqual(before, 0)
        await h.gates.release(held); await h.services.waitForProfileRecovery()
        XCTAssertTrue(h.services.cleanupWarning?.contains("saved access may remain") == true)
        await owner.forget(record)
        let after = await h.gates.count("forget")
        XCTAssertEqual(after, 1)
        await owner.close()
    }

    func testTypedProfileConflictAndStaleWorkspaceForgetIntentAfterCompleteRecovery() async throws {
        let h = RecoveryHarness(), owner = h.services.makeWindow(), other = h.services.makeWindow()
        await h.gates.failNext("profile", .profileConflict)
        await other.loadRecents()
        XCTAssertEqual(other.profileStatus, .conflict); XCTAssertTrue(h.services.hasProfileConflict)
        let workspace = WorkspaceStore(); workspace.projects = other
        workspace.requestProjectForget(try h.record())
        let intent = try XCTUnwrap(workspace.pendingProjectForget), oldGeneration = other.profileRecoveryGeneration
        let id = try XCTUnwrap(h.services.requestProfileRecovery(from: owner.windowID))
        XCTAssertTrue(h.services.confirmProfileRecovery(id)); await h.services.waitForProfileRecovery()
        XCTAssertNotEqual(oldGeneration, other.profileRecoveryGeneration)
        // Do not run view onChange/dismissal; delayed affirmative action is stale.
        XCTAssertNil(workspace.confirmProjectForget(intent.id))
        let forgets = await h.gates.count("forget")
        XCTAssertEqual(forgets, 0); XCTAssertFalse(h.services.hasProfileConflict)
        await owner.close(); await other.close()
    }
}

private actor DormantLanguageAccess: ProjectLanguageServiceReadServing {
    private(set) var calls = 0
    func languageServiceReadLease(authorization: ProjectLanguageServiceReadAuthorization) async throws -> any ProjectLanguageServiceReadLease {
        calls += 1
        throw ProjectAccessError.staleSelection
    }
}

@MainActor
final class RecoveryHarness {
    let gates = RecoveryTestGates()
    let access: RecoveryAccessStub
    let services: NativeProjectServices
    let url = URL(fileURLWithPath: "/synthetic/recovery-only")
    private let factory: RecoveryReaderFactory
    var readers: [RecoveryReaderStub] { factory.readers }
    init() {
        access = RecoveryAccessStub(gates: gates)
        factory = RecoveryReaderFactory(gates: gates)
        let factory = factory
        services = NativeProjectServices(
            profileID: access.profile, access: access, readerFactory: { _ in factory.make() }
        )
    }
    func record() throws -> ProjectGrantRecord {
        try ProjectGrantRecord(ownerID: access.profile, revision: 1, bookmark: Data([1]), displayName: "synthetic",
                               createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1))
    }
    func consent(_ store: ProjectWindowStore) throws -> UUID {
        let id = try XCTUnwrap(store.chooseFolder())
        store.pickerCompleted(.success([url]), request: id)
        return id
    }
    func open(_ store: ProjectWindowStore) async throws {
        _ = try consent(store); store.confirmConsent(); await store.waitForOpening()
        XCTAssertNotNil(store.selection)
    }
}

actor RecoveryTestGates {
    private var counts: [String: Int] = [:]
    private var queued: [String: [UUID]] = [:]
    private var held: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var waiters: [String: [(Int, CheckedContinuation<Void, Never>)]] = [:]
    private var failures: [String: [ProjectError]] = [:]
    func holdNext(_ name: String) -> UUID { let id = UUID(); queued[name, default: []].append(id); return id }
    func failNext(_ name: String, _ error: ProjectError) { failures[name, default: []].append(error) }
    func count(_ name: String) -> Int { counts[name, default: 0] }
    func wait(_ name: String, _ count: Int) async {
        if counts[name, default: 0] < count { await withCheckedContinuation { waiters[name, default: []].append((count, $0)) } }
    }
    func release(_ id: UUID) { held.removeValue(forKey: id)?.resume() }
    func visit(_ name: String) async throws {
        counts[name, default: 0] += 1
        if var ids = queued[name], !ids.isEmpty {
            let id = ids.removeFirst(); queued[name] = ids
            await withCheckedContinuation { held[id] = $0; notify(name) }
        } else { notify(name) }
        if var errors = failures[name], !errors.isEmpty {
            let error = errors.removeFirst(); failures[name] = errors; throw error
        }
    }
    private func notify(_ name: String) {
        let ready = waiters[name, default: []].filter { $0.0 <= counts[name, default: 0] }
        waiters[name] = waiters[name, default: []].filter { $0.0 > counts[name, default: 0] }
        ready.forEach { $0.1.resume() }
    }
}

actor RecoveryAccessStub: ProjectProfileRecovering {
    nonisolated let profile = LocalProfileID()
    let gates: RecoveryTestGates
    private var records: [ProjectGrantRecord] = []
    private var pending: [UUID: ProjectSelectionContext] = [:]
    private var selected: [UUID: ProjectSelectionContext] = [:]
    private var cleanupWarning = false
    init(gates: RecoveryTestGates) { self.gates = gates }
    func setRecords(_ records: [ProjectGrantRecord]) { self.records = records }
    func setCleanupWarning() { cleanupWarning = true }
    func pendingCount() -> Int { pending.count }
    func loadProfile() async throws -> LocalProfileID { try await gates.visit("profile"); return profile }
    func rememberedGrants() async throws -> [ProjectGrantRecord] { let old = records; try await gates.visit("recents"); return old }
    func prepareSelection(pickerURL: URL, windowID: UUID, requestID: UUID,
                          persistence: ProjectGrantPersistence) async throws -> ProjectSelectionContext {
        let value = ProjectSelectionContext(requestID: requestID, windowID: windowID, profileID: profile,
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: try ProjectFileIdentity(bytes: Data([1])),
            displayName: "synthetic", persistence: persistence)
        pending[requestID] = value
        try await gates.visit("prepare")
        return value // Deliberately allow late returns to challenge UI epochs.
    }
    func publishSelection(_ selection: ProjectSelectionContext) async throws -> ProjectSelectionContext {
        try await gates.visit("publish"); selected[selection.windowID] = selection; return selection
    }
    func acknowledgeSelection(_ selection: ProjectSelectionContext) async throws {
        try await gates.visit("ack"); pending.removeValue(forKey: selection.requestID)
    }
    func cancelSelection(requestID: UUID, windowID: UUID) async throws {
        try await gates.visit("cancel")
        if pending[requestID]?.windowID == windowID { pending.removeValue(forKey: requestID) }
        if selected[windowID]?.requestID == requestID { selected.removeValue(forKey: windowID) }
    }
    func childLease(grantID: ProjectGrantID, windowID: UUID) async throws -> any ProjectReaderRootLease {
        guard let selection = selected[windowID], selection.grantID == grantID else { throw ProjectError.cancelled }
        return RecoveryNoopLease(selection: selection)
    }
    func closeWindow(_ windowID: UUID) async throws {
        try await gates.visit("close")
        selected.removeValue(forKey: windowID)
        pending = pending.filter { $0.value.windowID != windowID }
    }
    func forget(_ prior: ProjectGrantRecord) async throws { try await gates.visit("forget"); records.removeAll { $0 == prior } }
    func beginProfileRecovery(recoveryID: UUID) async throws { try await gates.visit("begin") }
    func drainProfileRecovery(recoveryID: UUID) async throws -> ProjectProfileDrainOutcome {
        try await gates.visit("drain"); return .init(cleanupWarning: cleanupWarning)
    }
    func reloadProfileAfterClosingRoots(recoveryID: UUID) async throws -> ProjectProfileSnapshot {
        try await gates.visit("reload"); return .init(profileID: profile, remembered: [])
    }
    func completeProfileRecovery(recoveryID: UUID) async throws { try await gates.visit("complete") }
}

@MainActor private final class RecoveryReaderFactory {
    let gates: RecoveryTestGates
    var readers: [RecoveryReaderStub] = []
    init(gates: RecoveryTestGates) { self.gates = gates }
    func make() -> RecoveryReaderStub {
        let reader = RecoveryReaderStub(label: "reader\(readers.count)", gates: gates)
        readers.append(reader); return reader
    }
}

actor RecoveryReaderStub: ProjectDirectoryReading {
    let label: String
    let gates: RecoveryTestGates
    private var returnsMetadata = false
    init(label: String, gates: RecoveryTestGates) { self.label = label; self.gates = gates }
    func returnMetadataPage() { returnsMetadata = true }
    func start(root: any ProjectReaderRootLease, binding: ProjectCursorBinding) async throws -> DirectoryPage {
        await root.close(); try await gates.visit(label + ".start")
        guard returnsMetadata else { throw ProjectError.cancelled }
        let path = try binding.relativePath.appending(ProjectRawName(bytes: Data("synthetic.txt".utf8)))
        let entry = try ProjectEntry(id: .init(grantID: binding.grantID, relativePath: path), kind: .regularFile)
        return try DirectoryPage(binding: binding, entries: [entry], nextCursor: nil, completeness: .complete)
    }
    func next(_ cursor: DirectoryCursor, expecting: ProjectCursorBinding) async throws -> DirectoryPage { throw ProjectError.invalidCursor }
    func close(_ cursor: DirectoryCursor) async { try? await gates.visit(label + ".close") }
    func cancel(windowID: UUID, paneID: UUID) async { try? await gates.visit(label + ".cancel") }
    func quiesce(windowID: UUID, paneID: UUID) async { await cancel(windowID: windowID, paneID: paneID) }
    func shutdown() async { try? await gates.visit(label + ".shutdown") }
}

private struct RecoveryNoopLease: ProjectReaderRootLease {
    let selection: ProjectSelectionContext
    var profileID: LocalProfileID { selection.profileID }
    var grantID: ProjectGrantID { selection.grantID }
    var grantRevision: UInt64 { selection.grantRevision }
    var windowID: UUID { selection.windowID }
    var rootIdentity: ProjectFileIdentity { selection.rootIdentity }
    let descriptor: Int32 = -1 // No kernel worker or filesystem operation uses this fake.
    func validate() async throws {}
    func close() async {}
}

private final class RecoveryObservedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var changed = false
    func set() { lock.lock(); changed = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return changed }
}
