import Foundation
import FusionCore

/// Exact, inert owner equality. It has no OS target or write capability.
struct ProjectFileWriteConsentContext: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let selection: ProjectSelectionContext
    let paneID: UUID
    let bufferID: UUID
    let documentID: UUID
    let sourceGeneration: UUID
    let attemptOwnerGeneration: UUID
    let preconditionID: UUID
    let revision: UInt64
    let source: EditorSourceBinding
    var description: String { "ProjectFileWriteConsentContext([redacted])" }
    var debugDescription: String { description }
}

enum ProjectFileWriteConsentError: String, Error, Equatable, Sendable {
    case busy, retired, staleCallback, staleOwner
}

/// An unforgeable proof that the broker already owns the complete frozen S0
/// save envelope. The ticket can name this type, but only this file can create
/// one, and no broker API exposes it. Holding the permit retains the exact
/// reservation across the synchronous byte-capture boundary.
final class ProjectFileWriteCapturePermit {
    private let reservation: ProjectResourceBudget.Reservation

    fileprivate init(reservation: ProjectResourceBudget.Reservation) {
        self.reservation = reservation
    }
}

final class ProjectFileWriteAuthorization: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    final class Mint: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let authorizationID: UUID
        let context: ProjectFileWriteConsentContext
        let key: EditorWriteAttemptKey
        let sourceLiveness: ProjectFileWriteLivenessLeaf
        private let lock = NSLock()
        private var owner: ProjectFileWriteOperationOwner?

        fileprivate init(authorizationID: UUID, context: ProjectFileWriteConsentContext,
                         owner: ProjectFileWriteOperationOwner,
                         sourceLiveness: ProjectFileWriteLivenessLeaf) {
            self.authorizationID = authorizationID; self.context = context
            self.sourceLiveness = sourceLiveness
            self.owner = owner
            key = owner.attemptKey
        }
        func transferOperationOwner(expecting accessKey: ProjectFileWriteAccessKey)
            throws -> ProjectFileWriteOperationOwner {
            lock.lock(); defer { lock.unlock() }
            guard authorizationID == accessKey.authorizationID,
                  context == accessKey.context,
                  key == accessKey.attemptKey,
                  let owner, owner.attemptKey == accessKey.attemptKey else {
                throw ProjectFileWriteOperationError.staleOperation
            }
            self.owner = nil
            return owner
        }
        var description: String { "ProjectFileWriteAuthorization.Mint([redacted])" }
        var debugDescription: String { description }
    }

    let id: UUID
    let context: ProjectFileWriteConsentContext
    let attemptKey: EditorWriteAttemptKey
    private let storage: Storage
    private let ownerTicket: ProjectFileWriteConsentOwnerTicket
    private let ownerValidationCheckpoint: @MainActor @Sendable () -> Void
    private let didTransfer: @MainActor @Sendable (UUID) -> Void
    private let didInvalidate: @MainActor @Sendable (UUID) -> Void

    fileprivate init(id: UUID, context: ProjectFileWriteConsentContext,
                     operationOwner: ProjectFileWriteOperationOwner,
                     ownerTicket: ProjectFileWriteConsentOwnerTicket,
                     ownerValidationCheckpoint: @escaping @MainActor @Sendable () -> Void,
                     didTransfer: @escaping @MainActor @Sendable (UUID) -> Void,
                     didInvalidate: @escaping @MainActor @Sendable (UUID) -> Void) {
        self.id = id
        self.context = context
        attemptKey = operationOwner.attemptKey
        storage = Storage(owner: operationOwner)
        self.ownerTicket = ownerTicket
        self.ownerValidationCheckpoint = ownerValidationCheckpoint
        self.didTransfer = didTransfer
        self.didInvalidate = didInvalidate
    }

    func claimMint() async throws -> Mint { try await claimOnMainActor() }

    /// Validation is not authority and does not release a claimed operation.
    /// S1b uses it before lease publication and on every claimed access check.
    func validateOwner() async throws {
        try Task.checkCancellation()
        let current = await MainActor.run { ownerTicket.matchesCurrent(context) }
        guard current else { throw ProjectFileWriteConsentError.staleOwner }
        try Task.checkCancellation()
    }

    /// Once the immutable S0 attempt has transferred, later text revisions are
    /// intentionally allowed. Detach, session close, source-generation change
    /// or source tuple change still invalidates the operation.
    func validatePostMintSourceOwner() async throws {
        try Task.checkCancellation()
        let current = await MainActor.run { ownerTicket.matchesPostMintSourceOwner(context) }
        guard current else { throw ProjectFileWriteConsentError.staleOwner }
        try Task.checkCancellation()
    }

    /// Retirement/cancellation and the final owner check share MainActor; there
    /// is no suspension between validation, unique claim and broker transfer.
    @MainActor
    private func claimOnMainActor() throws -> Mint {
        do {
            try Task.checkCancellation()
            guard ownerTicket.matchesCurrent(context, checkpoint: ownerValidationCheckpoint) else {
                throw ProjectFileWriteConsentError.staleOwner
            }
            try Task.checkCancellation()
            let mint = try storage.claim(
                authorizationID: id, context: context,
                sourceLiveness: ownerTicket.sourceLiveness)
            didTransfer(id)
            return mint
        } catch {
            storage.revoke()
            didInvalidate(id)
            throw error
        }
    }

    fileprivate func revoke() { storage.revoke() }
    var description: String { "ProjectFileWriteAuthorization([redacted])" }
    var debugDescription: String { description }

    private final class Storage: @unchecked Sendable {
        private let lock = NSLock()
        private var owner: ProjectFileWriteOperationOwner?
        private var claimed = false
        init(owner: ProjectFileWriteOperationOwner) { self.owner = owner }
        func claim(authorizationID: UUID, context: ProjectFileWriteConsentContext,
                   sourceLiveness: ProjectFileWriteLivenessLeaf) throws -> Mint {
            lock.lock(); defer { lock.unlock() }
            guard !claimed, let owner else { throw ProjectAccessError.staleSelection }
            claimed = true
            self.owner = nil
            return Mint(authorizationID: authorizationID, context: context,
                        owner: owner, sourceLiveness: sourceLiveness)
        }
        func revoke() {
            lock.lock()
            owner = nil
            lock.unlock()
        }
    }
}

/// Headless S1a consent admission only. No URL, bookmark, scope or filesystem
/// writer exists at this boundary. S1b separately validates the live service,
/// root and exact selected parent/file identity before returning an accessor.
@MainActor
final class ProjectFileWriteConsentBroker {
    enum State: Equatable, Sendable {
        case idle, validating, capturing, awaitingConsent, confirming, issued, retired
    }
    struct Consent: Identifiable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let id: UUID
        let context: ProjectFileWriteConsentContext
        var description: String { "ProjectFileWriteConsentBroker.Consent([redacted])" }
        var debugDescription: String { description }
    }
    /// Test seam around the synchronous capture boundary. It cannot construct,
    /// retain or return the mutable submission; the broker creates the sole
    /// authoritative submission only after the callback remains current.
    typealias AttemptCapture = @MainActor @Sendable () throws -> Void

    private(set) var state: State = .idle
    private(set) var consent: Consent?
    private let budget: ProjectResourceBudget
    private let captureAttempt: AttemptCapture
    private let validationCheckpoint: @MainActor @Sendable () -> Void
    private let confirmationCheckpoint: @MainActor @Sendable (UUID) -> Void
    private let claimOwnerValidationCheckpoint: @MainActor @Sendable () -> Void
    private var active: Active?
    private var pending: Pending?
    private var issued: ProjectFileWriteAuthorization?

    private struct Active {
        let id: UUID
        let generation: UUID
        let ownerTicket: ProjectFileWriteConsentOwnerTicket
        var reservation: ProjectResourceBudget.Reservation?
    }
    private struct Pending {
        let consent: Consent
        let generation: UUID
        let operationOwner: ProjectFileWriteOperationOwner
        let ownerTicket: ProjectFileWriteConsentOwnerTicket
    }

    init(budget: ProjectResourceBudget,
         validationCheckpoint: @escaping @MainActor @Sendable () -> Void = {},
         captureAttempt: @escaping AttemptCapture = {},
         confirmationCheckpoint: @escaping @MainActor @Sendable (UUID) -> Void = { _ in },
         claimOwnerValidationCheckpoint: @escaping @MainActor @Sendable () -> Void = {}) {
        self.budget = budget
        self.validationCheckpoint = validationCheckpoint
        self.captureAttempt = captureAttempt
        self.confirmationCheckpoint = confirmationCheckpoint
        self.claimOwnerValidationCheckpoint = claimOwnerValidationCheckpoint
    }

    deinit {
        active?.reservation?.release()
        issued?.revoke()
    }

    @discardableResult
    func request(ticket: ProjectFileWriteConsentOwnerTicket) throws -> Consent {
        guard state != .retired else { throw ProjectFileWriteConsentError.retired }
        guard state == .idle, active == nil, pending == nil, issued == nil else {
            throw ProjectFileWriteConsentError.busy
        }
        let id = UUID(), generation = UUID()
        active = Active(id: id, generation: generation, ownerTicket: ticket, reservation: nil)
        state = .validating
        guard ticket.consumeIfCurrent(checkpoint: validationCheckpoint) else {
            abortActive(id: id, generation: generation)
            throw state == .retired ? ProjectFileWriteConsentError.retired : .staleOwner
        }
        guard matchesActive(id: id, generation: generation, state: .validating) else {
            abortActive(id: id, generation: generation)
            throw state == .retired ? ProjectFileWriteConsentError.retired : .staleCallback
        }

        state = .capturing
        do {
            let reservation = try budget.reserve([
                .init(.activeSourceSave),
                .init(.retainedSourceSaveByte, ProjectLimits.maximumRetainedSourceSaveBytes),
            ])
            guard matchesActive(id: id, generation: generation, state: .capturing) else {
                reservation.release()
                throw state == .retired ? ProjectFileWriteConsentError.retired : .staleCallback
            }
            active?.reservation = reservation
            try captureAttempt()
            guard matchesActive(id: id, generation: generation, state: .capturing) else {
                abortActive(id: id, generation: generation)
                throw state == .retired ? ProjectFileWriteConsentError.retired : .staleCallback
            }
            let capturePermit = ProjectFileWriteCapturePermit(reservation: reservation)
            guard let capture = ticket.materializeCurrentPrecondition(using: capturePermit) else {
                abortActive(id: id, generation: generation)
                throw ProjectFileWriteConsentError.staleOwner
            }
            let context = capture.context, precondition = capture.precondition
            let operationOwner = try ProjectFileWriteOperationOwner(
                precondition: precondition,
                ownerGeneration: context.attemptOwnerGeneration,
                reservation: reservation, submittedFormat: capture.format)
            guard operationOwner.attemptKey.preconditionID == context.preconditionID,
                  operationOwner.attemptKey.documentID == context.documentID,
                  operationOwner.attemptKey.revision == context.revision,
                  operationOwner.attemptKey.source == context.source,
                  operationOwner.attemptKey.ownerGeneration == context.attemptOwnerGeneration else {
                abortActive(id: id, generation: generation)
                throw state == .retired ? ProjectFileWriteConsentError.retired : .staleCallback
            }
            let offered = Consent(id: id, context: context)
            active = nil
            pending = Pending(consent: offered, generation: generation,
                operationOwner: operationOwner, ownerTicket: ticket)
            consent = offered
            state = .awaitingConsent
            return offered
        } catch {
            abortActive(id: id, generation: generation)
            throw error
        }
    }

    func confirmConsent(id: UUID) throws -> ProjectFileWriteAuthorization {
        guard state == .awaitingConsent, let pending,
              pending.consent.id == id, consent?.id == id else {
            throw ProjectFileWriteConsentError.staleCallback
        }
        let generation = pending.generation
        state = .confirming
        guard pending.ownerTicket.matchesCurrent(pending.consent.context,
                                                 checkpoint: { confirmationCheckpoint(id) }) else {
            clearPending(id: id, generation: generation)
            throw state == .retired ? ProjectFileWriteConsentError.retired : .staleOwner
        }
        guard matchesPending(id: id, generation: generation, state: .confirming) else {
            throw state == .retired ? ProjectFileWriteConsentError.retired : .staleCallback
        }
        let authorization = ProjectFileWriteAuthorization(id: id, context: pending.consent.context,
            operationOwner: pending.operationOwner, ownerTicket: pending.ownerTicket,
            ownerValidationCheckpoint: claimOwnerValidationCheckpoint,
            didTransfer: { [weak self] id in self?.didTransfer(id) },
            didInvalidate: { [weak self] id in self?.didInvalidate(id) })
        self.pending = nil
        consent = nil
        issued = authorization
        state = .issued
        return authorization
    }

    @discardableResult
    func cancelConsent(id: UUID) -> Bool {
        guard state == .awaitingConsent || state == .confirming,
              let pending, pending.consent.id == id else { return false }
        clearPending(id: id, generation: pending.generation)
        return true
    }

    @discardableResult
    func cancelAuthorization(id: UUID) -> Bool {
        guard state == .issued, let issued, issued.id == id else { return false }
        issued.revoke()
        self.issued = nil
        state = .idle
        return true
    }

    func retire() {
        guard state != .retired else { return }
        // An injected validation/capture callback is synchronous. Invalidate it
        // now, but let its outer frame release only after the callback returns.
        if active != nil {
            state = .retired
            consent = nil
            return
        }
        pending = nil
        consent = nil
        issued?.revoke()
        issued = nil
        state = .retired
    }

    private func matchesActive(id: UUID, generation: UUID, state expected: State) -> Bool {
        state == expected && active?.id == id && active?.generation == generation
    }
    private func matchesPending(id: UUID, generation: UUID, state expected: State) -> Bool {
        state == expected && pending?.consent.id == id && pending?.generation == generation
    }
    private func abortActive(id: UUID, generation: UUID) {
        guard active?.id == id, active?.generation == generation else { return }
        active?.reservation?.release()
        active = nil
        if state != .retired { state = .idle }
    }
    private func clearPending(id: UUID, generation: UUID) {
        guard pending?.consent.id == id, pending?.generation == generation else { return }
        pending = nil
        consent = nil
        if state != .retired { state = .idle }
    }
    private func didTransfer(_ id: UUID) {
        guard state == .issued, issued?.id == id else { return }
        issued = nil
        state = .idle
    }
    private func didInvalidate(_ id: UUID) {
        guard state == .issued, issued?.id == id else { return }
        issued = nil
        state = .idle
    }
}
