import Foundation
import FusionCore
import Observation
import OSLog

/// Record a fixed stage and an allowlisted error code. File names, text and
/// NSError descriptions may contain personal data and are never logged here.
enum ProjectSourceSaveDiagnostics {
    private static let logger = Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "SourceSave")

    static func record(_ error: any Error, stage: StaticString) {
        let reason: String
        switch error {
        case let failure as ProjectFileWriteConsentError: reason = "consent.\(failure.rawValue)"
        case let failure as ProjectFileWriteAccessError: reason = "file-access.\(failure.rawValue)"
        case let failure as ProjectFileWriteObservationError: reason = "observation.\(failure.rawValue)"
        case let failure as ProjectFileWriteOperationError: reason = "operation.\(failure.rawValue)"
        case let failure as ProjectAccessError: reason = "access.\(failure.rawValue)"
        case let failure as ProjectGrantStorageError: reason = "grant-store.\(failure.rawValue)"
        case let failure as ProjectFileWriteRecoveryStoreError: reason = "recovery-store.\(failure.rawValue)"
        case let failure as ProjectFileWriteRecoveryRecordError: reason = "recovery-record.\(failure.rawValue)"
        case let failure as ProjectFileWritePostCommitFailure: reason = "post-commit.\(failure.rawValue)"
        default:
            let native = error as NSError
            switch native.domain {
            case NSPOSIXErrorDomain: reason = "posix.\(native.code)"
            case NSCocoaErrorDomain: reason = "cocoa.\(native.code)"
            default: reason = "other"
            }
        }
        logger.error("Source save failed during \(String(describing: stage), privacy: .public) (\(reason, privacy: .public))")
    }
}

protocol ProjectSourceSaveExecuting: Sendable {
    func prepare() async throws
    func execute(_ operation: ProjectFileWriteOperation) async throws -> ProjectFileWriteOperation.TerminalObservation
}

final class ProjectSourceSaveRuntime: ProjectSourceSaveExecuting, @unchecked Sendable {
    private let bootstrap: ProjectFileWriteRecoveryBootstrap
    private let writer: ProjectFileWriter
    init(appRoot: URL? = nil, budget: ProjectResourceBudget) {
        let bootstrap = ProjectFileWriteRecoveryBootstrap(appRoot: appRoot, budget: budget)
        self.bootstrap = bootstrap
        writer = ProjectFileWriter(coordinatorFactory: ProjectFileWriteCoordinatorFactory(),
            worker: ProjectFileWriteCommitWorker(store: ProjectFileWriteRecoveryStore(appRoot: bootstrap.appRoot, budget: budget)))
    }
    func prepare() async throws {
        let task = Task.detached { [bootstrap] in try bootstrap.prepare() }
        _ = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
    func execute(_ operation: ProjectFileWriteOperation) async throws -> ProjectFileWriteOperation.TerminalObservation {
        try await writer.execute(operation)
    }
}

/// One in-flight save per window. It retains the exact original buffer through
/// every asynchronous ownership transfer, cancellation and terminal drain.
@MainActor
@Observable
final class ProjectSourceSaveController {
    enum State: Equatable {
        case idle, preparing, choosingFolder, saving, cancelling, saved, cancelled, failed, needsProjectAccess, conflict, uncertain, uncertaintyAcknowledged
    }
    private(set) var state: State = .idle
    private(set) var bufferID: UUID?
    private(set) var paneID: UUID?
    private(set) var displayName: String?
    @ObservationIgnored private weak var owner: ProjectWindowStore?
    @ObservationIgnored private let access: any ProjectFileWriteAccessServing
    @ObservationIgnored private let runtime: any ProjectSourceSaveExecuting
    @ObservationIgnored let picker: any ProjectSourceSaveFolderPicking
    @ObservationIgnored private let broker: ProjectFileWriteConsentBroker
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var runID: UUID?
    @ObservationIgnored private var cancellationRequested = false
    @ObservationIgnored private var admissionSuspended = false
    @ObservationIgnored private var retired = false
    @ObservationIgnored private var activeOperation: ProjectFileWriteOperation?

    init(access: any ProjectFileWriteAccessServing, runtime: any ProjectSourceSaveExecuting,
         picker: any ProjectSourceSaveFolderPicking, budget: ProjectResourceBudget) {
        self.access = access; self.runtime = runtime; self.picker = picker
        broker = ProjectFileWriteConsentBroker(budget: budget)
    }
    func bind(owner: ProjectWindowStore) { guard self.owner == nil else { return }; self.owner = owner }
    var isBusy: Bool {
        switch state {
        case .preparing, .choosingFolder, .saving, .cancelling: return true
        default: return runID != nil
        }
    }
    var canPresent: Bool { !retired && !admissionSuspended && !isBusy && !needsReview }
    var needsReview: Bool { state == .uncertain }

    func canSave(bufferID: UUID, paneID: UUID) -> Bool {
        guard canPresent, let owner, owner.isSourceSaveEligible(bufferID: bufferID, paneID: paneID),
              let buffer = owner.editors.pane(paneID: paneID)?.buffers.first(where: { $0.id == bufferID }) else { return false }
        return buffer.isModified && !buffer.session.isEditingSuspended && !buffer.session.isComposing
    }

    @discardableResult
    func save(bufferID: UUID, paneID: UUID) -> Bool {
        guard canSave(bufferID: bufferID, paneID: paneID), let owner, let selection = owner.selection,
              let buffer = owner.editors.pane(paneID: paneID)?.buffers.first(where: { $0.id == bufferID }),
              let ticket = buffer.makeFileWriteConsentOwnerTicket(selection: selection,
                paneID: paneID, bufferID: bufferID, documentID: buffer.document.id,
                sourceGeneration: buffer.sourceGeneration) else { return false }
        let id = UUID(); runID = id; cancellationRequested = false
        self.bufferID = bufferID; self.paneID = paneID; displayName = buffer.displayName
        // Cmd-S / the Save button is the explicit one-file intent. The broker
        // still validates its exact tuple, and the access service may reuse the
        // matching live write root without granting the controller a URL.
        do {
            let consent = try broker.request(ticket: ticket)
            let authorization = try broker.confirmConsent(id: consent.id)
            state = .preparing
            task = Task { [self, buffer] in
                await run(id: id, buffer: buffer, paneID: paneID, selection: selection, authorization: authorization)
            }
            return true
        } catch {
            ProjectSourceSaveDiagnostics.record(error, stage: "consent")
            state = .failed; runID = nil
            return false
        }
    }

    func cancel() {
        guard isBusy else { return }
        cancellationRequested = true
        if let activeOperation { _ = activeOperation.requestCancellation(expecting: activeOperation.key) }
        task?.cancel()
        state = .cancelling
    }
    func suspendAndCancel(retiring: Bool = false) {
        admissionSuspended = true
        if retiring { retired = true }
        cancel()
    }
    func resumeAdmission() { if !retired { admissionSuspended = false } }
    @discardableResult
    func drain() async -> Bool {
        await task?.value
        return !needsReview
    }
    /// Acknowledgment only releases the UI review hold. It never changes editor
    /// bytes, filesystem authority, or the runtime's retained recovery witness.
    func acknowledgeReview() {
        guard !isBusy, state == .uncertain else { return }
        state = .uncertaintyAcknowledged
    }
    func dismissStatus() { if !isBusy && state != .uncertain && state != .uncertaintyAcknowledged { state = .idle; bufferID = nil; paneID = nil } }

    private func run(id: UUID, buffer: EditorBufferStore, paneID: UUID,
                     selection: ProjectSelectionContext, authorization: ProjectFileWriteAuthorization) async {
        var request: ProjectFileWriteSelectionRequest?
        var callback: ProjectFileWriteSelectionCallback?
        var lease: ProjectFileWriteAccessLease?
        var operation: ProjectFileWriteOperation?
        var terminal: ProjectFileWriteOperation.TerminalObservation?
        var failure: (any Error)?
        var stage: StaticString = "prepare"
        let generation = buffer.sourceGeneration
        func ownerIsCurrent() -> Bool {
            guard runID == id, let owner else { return false }
            return owner.selection == selection && owner.editors.pane(paneID: paneID)?.buffers.first(where: { $0.id == buffer.id }) === buffer &&
                owner.isSourceSaveEligible(bufferID: buffer.id, paneID: paneID) && buffer.sourceGeneration == generation
        }
        do {
            try Task.checkCancellation()
            guard !cancellationRequested, ownerIsCurrent() else { throw ProjectFileWriteConsentError.staleOwner }
            try await runtime.prepare()
            try Task.checkCancellation()
            guard ownerIsCurrent() else { throw ProjectFileWriteConsentError.staleOwner }
            stage = "request"
            let opened = try await access.beginFileWriteSelection(authorization: authorization)
            request = opened
            try Task.checkCancellation()
            guard ownerIsCurrent() else { throw ProjectFileWriteConsentError.staleOwner }
            stage = "approved folder"
            guard let selectedCallback = try await access.selectApprovedProjectFolder(
                for: opened, context: authorization.context) else {
                throw ProjectAccessError.writeUpgradeRequired
            }
            callback = selectedCallback
            try Task.checkCancellation()
            guard !cancellationRequested, ownerIsCurrent() else {
                throw ProjectFileWriteConsentError.staleOwner
            }
            stage = "write lease"
            let granted = try await access.fileWriteLease(selection: selectedCallback)
            lease = granted
            try Task.checkCancellation()
            guard ownerIsCurrent() else { throw ProjectFileWriteConsentError.staleOwner }
            stage = "operation admission"
            let claimed = try await granted.claimOperation(expecting: granted.key)
            operation = claimed; activeOperation = claimed
            try Task.checkCancellation()
            guard ownerIsCurrent(), owner?.enrollSourceSaveReconciliation(operation: claimed,
                bufferID: buffer.id, paneID: paneID) == true else { throw ProjectFileWriteConsentError.staleOwner }
            state = .saving
            try Task.checkCancellation()
            stage = "execution"
            terminal = try await runtime.execute(claimed)
        } catch { failure = error }

        // This path deliberately ignores task cancellation until every owned
        // stage joins. A verified result can win a late Cancel; public terminal
        // reports alone never clean the editor.
        var reconciled = false
        if let operation {
            if terminal == nil {
                _ = operation.requestCancellation(expecting: operation.key)
                terminal = await operation.terminalObservation()
            }
            reconciled = buffer.consumeSourceSaveResult(from: operation)
            buffer.discardSourceSaveReconciliation(for: operation)
        }
        if let lease { _ = await lease.cancelUnclaimed() }
        if let callback { _ = await callback.cancelUnclaimed() }
        if let request { _ = await request.cancelUnclaimed() }
        _ = broker.cancelAuthorization(id: authorization.id)
        activeOperation = nil
        guard runID == id else { return }
        if reconciled { state = .saved }
        else if terminal?.commitMayHaveHappened == true || failure is ProjectFileWritePostCommitFailure { state = .uncertain }
        else if cancellationRequested || failure is CancellationError { state = .cancelled }
        else if failure as? ProjectAccessError == .writeUpgradeRequired { state = .needsProjectAccess }
        else if failure as? ProjectFileWriteOperationError == .sourceChanged ||
                    failure as? ProjectFileWriteAccessError == .sourceChanged { state = .conflict }
        else {
            if let failure { ProjectSourceSaveDiagnostics.record(failure, stage: stage) }
            else { ProjectSourceSaveDiagnostics.record(ProjectFileWriteOperationError.coordinationFailed, stage: "result reconciliation") }
            state = .failed
        }
        task = nil; runID = nil
    }
}
