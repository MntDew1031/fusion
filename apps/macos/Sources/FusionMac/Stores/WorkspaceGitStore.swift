import Foundation
import Observation

/// A window retains these owners even when the Code canvas is hidden. There is
/// at most one active native Git operation per window, including an unsettled mint.
@MainActor
@Observable
final class WorkspaceGitStore {
    struct Receipt: Equatable {
        struct Binding: Equatable { let paneID: UUID; let sessionID: UUID; let readRevision: UUID }
        let storeID: UUID
        let paneIDs: Set<UUID>?
        let bindings: [Binding]
        let recoveryRevision: UUID
        let requiresDrain: Bool
    }
    struct ChangeSummary: Equatable {
        let branch: String
        let status: String

        init(_ changes: NativeGitChangesPresentation) {
            branch = changes.branch
            status = changes.statusSummary
        }
    }

    private var lastClosedSummary: (selection: ProjectSelectionContext, value: ChangeSummary)?

    func changeSummary(for selection: ProjectSelectionContext?) -> ChangeSummary? {
        guard let selection else { return nil }
        let current = sessions.values.filter { $0.selection == selection }
            .sorted { $0.paneID.uuidString < $1.paneID.uuidString }
            .compactMap(\.changes).first
        if let current { return ChangeSummary(current) }
        return lastClosedSummary?.selection == selection ? lastClosedSummary?.value : nil
    }

    private let id = UUID()
    @ObservationIgnored private var owners: [UUID: NativeGitSession] = [:]
    private var notification = 0
    @ObservationIgnored private var notifying = false
    var isInputFrozen: Bool { _ = notification; return retired || holdID != nil }
    @ObservationIgnored private var issueText: String?
    var issue: String? { _ = notification; return issueText }
    var sessions: [UUID: NativeGitSession] { _ = notification; return owners }
    @ObservationIgnored private var holdID: UUID?
    @ObservationIgnored private var retired = false
    @ObservationIgnored private var draining = false
    @ObservationIgnored private var admitting = false
    @ObservationIgnored private var retirementRevision = UUID()
    @ObservationIgnored private var recoveryRevision = UUID()
    @ObservationIgnored private var recoveryWorker: (any NativeGitRecoveryOperating)?
    @ObservationIgnored private var recoveryTask: Task<Void, Never>?
    private(set) var recoverySnapshot: NativeGitIndexRecoverySnapshot?
    private(set) var recoveryMessage: String?
    var isRecovering: Bool { _ = notification; return recoveryWorker != nil }

    var canRecover: Bool { canRead && !isRecovering }

    /// The window reserves admission before constructing the operation. Keep the
    /// worker through its actual return, even if view or window retirement occurs
    /// during an observable state change. Only app-owned storage is inspected.
    @discardableResult
    func recover(request: NativeGitRecoveryOperation.Request,
                 onFolderLocated: ((URL) -> Void)? = nil,
                 makeOperation: () -> any NativeGitRecoveryOperating) -> Bool {
        guard canRecover else { return false }
        if case .locateFolder(let snapshot) = request {
            guard recoverySnapshot == snapshot else { return false }
        }
        if case .remove(let snapshot, let entry) = request {
            guard recoverySnapshot == snapshot, snapshot.entries.contains(entry), entry.canRemove else { return false }
        }
        if case .resume(let operationID, let digest) = request {
            guard recoverySnapshot?.cleanups.contains(where: {
                $0.operationID == operationID && $0.manifestFile.sha256 == digest
            }) == true else { return false }
        }
        if case .removePreparation(let snapshot, let preparation) = request {
            guard recoverySnapshot == snapshot, snapshot.preparations.contains(preparation) else { return false }
        }
        admitting = true
        defer { admitting = false }
        recoveryRevision = UUID()
        let worker = makeOperation()
        recoveryWorker = worker
        let admitted = !retired && holdID == nil && !draining
        if !admitted { worker.cancel() }
        recoveryTask = Task { [self, worker] in
            let outcome = await worker.result()
            // Production result returns only after physical closure. A broken
            // adapter must not remove an unsettled owner from quit receipts.
            guard worker.isSettled else {
                recoveryMessage = "Recovery cleanup is still running. Keep this window open."
                changed()
                return
            }
            var verifiedFolder: URL?
            switch outcome {
            case .inventory(let snapshot): recoverySnapshot = snapshot; recoveryMessage = nil
            case .folder(let folder): verifiedFolder = folder; recoveryMessage = nil
            case .removed:
                recoverySnapshot = nil
                recoveryMessage = "Backup removed. Refresh to inspect the remaining backups."
            case .preparationRemoved:
                recoverySnapshot = nil
                recoveryMessage = "Unpublished preparation cleared. The backup is unchanged. Refresh to inspect recovery again."
            case .failed(let failure, let requiresInspection):
                recoverySnapshot = nil
                recoveryMessage = Self.recoveryFailureMessage(failure) +
                    (requiresInspection ? " Inspect recovery again before retrying cleanup." : "")
            }
            recoveryWorker = nil
            recoveryTask = nil
            changed()
            if let verifiedFolder, canRecover { onFolderLocated?(verifiedFolder) }
        }
        changed()
        return admitted
    }

    func cancelRecovery() { recoveryWorker?.cancel() }
    func waitForRecovery() async { await recoveryTask?.value }

    private static func recoveryFailureMessage(_ failure: NativeGitRecoveryOperation.Failure) -> String {
        switch failure {
        case .cancelled: "Recovery was cancelled."
        case .timedOut: "Recovery exceeded its time limit."
        case .busy: "Another Git operation is using recovery storage. Try again after it finishes."
        case .changed: "The backup changed since it was displayed. Refresh before choosing it again."
        case .unsafeStorage: "Fusion could not verify the recovery folder. Its contents have been preserved."
        case .tooLarge: "Recovery storage exceeds the supported inspection limit."
        case .unavailable: "Recovery could not finish. Remaining evidence has been preserved."
        }
    }

    var canRead: Bool {
        _ = notification
        return !retired && holdID == nil && !draining && !admitting && !isRecovering && !owners.values.contains { !$0.isSettled }
    }

    @discardableResult
    func read(paneID: UUID, makeSession: () -> NativeGitSession?) -> Bool {
        guard canRead else { return false }
        admitting = true
        defer { admitting = false }
        let retirement = retirementRevision
        if let current = owners[paneID], current.isCurrent {
            current.refresh(); return true
        }
        owners[paneID]?.retire()
        guard let session = makeSession(), session.paneID == paneID else { return false }
        // Store the session before its first lease mint or observable result.
        owners[paneID] = session
        changed()
        guard !retired, retirementRevision == retirement, holdID == nil, !draining,
              owners[paneID] === session, session.isCurrent else {
            session.retire()
            return false
        }
        session.refresh()
        return true
    }

    func canRefresh(paneID: UUID) -> Bool {
        _ = notification
        return !retired && holdID == nil && !draining && !admitting && !isRecovering &&
            !owners.contains(where: { $0.key != paneID && !$0.value.isSettled }) &&
            owners[paneID]?.isCurrent == true && owners[paneID]?.phase != .cleanupIncomplete &&
            owners[paneID]?.isMutating != true
    }

    func refresh(paneID: UUID) {
        guard canRefresh(paneID: paneID) else { return }
        owners[paneID]?.refresh()
    }

    func canSelectPreview(paneID: UUID) -> Bool {
        canRefresh(paneID: paneID) && owners[paneID]?.canSelectPreview == true
    }

    @discardableResult
    func selectPreview(paneID: UUID, rowID: NativeGitChangesPresentation.Row.ID) -> Bool {
        guard canSelectPreview(paneID: paneID) else { return false }
        return owners[paneID]?.selectPreview(rowID: rowID) ?? false
    }

    func canMutate(paneID: UUID, selection: NativeGitSession.MutationSelection?) -> Bool {
        _ = notification
        return !retired && holdID == nil && !draining && !admitting && !isRecovering &&
            !owners.values.contains { !$0.isSettled } && owners[paneID]?.canMutate(selection: selection) == true
    }

    @discardableResult
    func mutate(paneID: UUID, selection: NativeGitSession.MutationSelection?) -> Bool {
        guard canMutate(paneID: paneID, selection: selection), let session = owners[paneID] else { return false }
        admitting = true
        defer { admitting = false }
        return session.mutate(selection: selection)
    }

    func canStageAll(paneID: UUID) -> Bool {
        _ = notification
        return !retired && holdID == nil && !draining && !admitting && !isRecovering &&
            !owners.values.contains { !$0.isSettled } && owners[paneID]?.canStageAll() == true
    }

    @discardableResult
    func stageAll(paneID: UUID) -> Bool {
        guard canStageAll(paneID: paneID), let session = owners[paneID] else { return false }
        admitting = true
        defer { admitting = false }
        return session.stageAll()
    }

    func canCommitAll(paneID: UUID, message: String) -> Bool {
        _ = notification
        return !retired && holdID == nil && !draining && !admitting && !isRecovering &&
            !owners.values.contains { !$0.isSettled } && owners[paneID]?.canCommitAll(message: message) == true
    }

    @discardableResult
    func commitAll(paneID: UUID, message: String) -> Bool {
        guard canCommitAll(paneID: paneID, message: message), let session = owners[paneID] else { return false }
        admitting = true
        defer { admitting = false }
        return session.commitAll(message: message)
    }

    func cancel(paneID: UUID) { owners[paneID]?.cancel() }

    func capture(paneIDs: Set<UUID>? = nil) -> Receipt {
        let owners = self.owners.filter { paneIDs?.contains($0.key) ?? true }
        return Receipt(storeID: id, paneIDs: paneIDs, bindings: owners
            .map { Receipt.Binding(paneID: $0.key, sessionID: $0.value.id, readRevision: $0.value.readRevision) }
            .sorted { $0.paneID.uuidString < $1.paneID.uuidString },
            recoveryRevision: recoveryRevision,
            requiresDrain: owners.values.contains { !$0.isSettled } || recoveryWorker?.isSettled == false)
    }

    func matches(_ receipt: Receipt) -> Bool {
        receipt.storeID == id && recoveryRevision == receipt.recoveryRevision &&
            capture(paneIDs: receipt.paneIDs).bindings == receipt.bindings
    }

    /// This hold only closes refresh admission. The project owner's subsequent
    /// access retirement may revoke and cancel reads during quit preparation;
    /// physical cleanup is still joined by the native drain barrier.
    func freeze(_ receipt: Receipt, attemptID: UUID) -> Bool {
        guard !retired, !admitting, matches(receipt), holdID == nil || holdID == attemptID else { return false }
        holdID = attemptID
        owners.values.forEach { $0.holdRefresh(true) }
        changed()
        return holdID == attemptID && !retired && matches(receipt)
    }

    func thaw(attemptID: UUID) {
        guard holdID == attemptID else { return }
        owners.values.forEach { $0.holdRefresh(false) }
        holdID = nil; changed()
    }

    func drain(_ receipt: Receipt, attemptID: UUID) async -> Bool {
        guard holdID == attemptID, matches(receipt) else { return false }
        let owners = receipt.bindings.compactMap { self.owners[$0.paneID] }
        // Close admission for all captured owners before the first await.
        owners.forEach { $0.cancel() }
        let recovery = recoveryWorker
        recovery?.cancel()
        var settled = true
        for owner in owners { if !(await owner.drain()) { settled = false } }
        if let recovery, !(await recovery.drain()) { settled = false }
        if !settled { issueText = "Git is still finishing cleanup. Keep this window open and try again." }
        changed()
        return settled && holdID == attemptID && matches(receipt)
    }

    func retire(paneIDs: Set<UUID>) {
        retirementRevision = UUID()
        for (paneID, session) in owners where paneIDs.contains(paneID) {
            if let changes = session.changes {
                lastClosedSummary = (session.selection, ChangeSummary(changes))
            }
            session.retire()
        }
        // Settled entries may be discarded; every unresolved owner stays here
        // and remains in the window's next close/quit receipt.
        owners = owners.filter { !paneIDs.contains($0.key) || !$0.value.isSettled }
        changed()
    }

    func finishCleanup(paneID: UUID) async {
        guard holdID == nil, !draining, let session = owners[paneID] else { return }
        draining = true
        defer { draining = false }
        let settled = await session.drain()
        issueText = settled ? nil : "Git is still finishing cleanup. Keep this window open and try again."
        changed()
    }

    func finishClosedWindow() async -> Bool {
        retired = true; changed()
        let owners = Array(self.owners.values)
        owners.forEach { $0.retire() }
        let recovery = recoveryWorker
        recovery?.cancel()
        var settled = true
        for owner in owners { if !(await owner.drain()) { settled = false } }
        if let recovery, !(await recovery.drain()) { settled = false }
        if settled { self.owners.removeAll() }
        else { issueText = "Git cleanup is still pending for this window." }
        changed()
        return settled
    }

    private func changed() {
        guard !notifying else { return }
        notifying = true
        notification &+= 1
        notifying = false
    }
}
