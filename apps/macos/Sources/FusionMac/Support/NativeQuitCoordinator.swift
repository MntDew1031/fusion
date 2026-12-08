import AppKit
import Observation

/// Runtime closures only: no source text, paths, credentials or persistence.
/// isCurrent compares the complete snapshot before freeze, and the receipt of
/// this attempt's controlled detach/freeze afterward. cancel must be idempotent.
/// freeze synchronously closes UI admission for every participant. quiesce then
/// awaits reversible actor-owned holds; it must not stop a process or drop input.
/// cancelQuiescence releases only this attempt's holds before cancel reopens UI.
@MainActor
struct NativeQuitPreparation {
    let save: @MainActor () async -> Bool
    let keep: @MainActor () async -> Bool
    let hasUnsavedChanges: Bool
    let isCurrent: @MainActor () -> Bool
    let freeze: @MainActor () -> Bool
    let cancel: @MainActor () -> Void
    let quiesce: @MainActor () async -> Bool
    let cancelQuiescence: @MainActor () async -> Void
    let drain: @MainActor () async -> Bool
    let commitClose: @MainActor () async -> Void
    let finish: @MainActor () -> Void

    init(hasUnsavedChanges: Bool, isCurrent: @escaping @MainActor () -> Bool,
         freeze: @escaping @MainActor () -> Bool, cancel: @escaping @MainActor () -> Void,
         drain: @escaping @MainActor () async -> Bool, finish: @escaping @MainActor () -> Void = {},
         quiesce: @escaping @MainActor () async -> Bool = { true },
         cancelQuiescence: @escaping @MainActor () async -> Void = {},
         save: @escaping @MainActor () async -> Bool = { true },
         keep: @escaping @MainActor () async -> Bool = { true },
         commitClose: @escaping @MainActor () async -> Void = {}) {
        self.save = save; self.keep = keep; self.commitClose = commitClose
        self.hasUnsavedChanges = hasUnsavedChanges; self.isCurrent = isCurrent
        self.freeze = freeze; self.cancel = cancel; self.drain = drain; self.finish = finish
        self.quiesce = quiesce; self.cancelQuiescence = cancelQuiescence
    }
}

enum NativeQuitDecision: Equatable { case save, keep, dontSave, cancel }

/// Review, explicit document saving, global admission freeze, awaited reversible quiescence, then drain.
/// No destructive drain starts until every exact captured owner is quiescent.
@MainActor @Observable
final class NativeQuitCoordinator {
    enum State: Equatable { case idle, reviewing(UUID), saving(UUID), quiescing(UUID), draining(UUID), cancelling(UUID), accepted(UUID) }
    private(set) var state: State = .idle
    private(set) var errorMessage: String?
    var isQuitting: Bool { state != .idle }

    @ObservationIgnored private let present: @MainActor (UUID, @escaping @MainActor (NativeQuitDecision) -> Void) -> Void
    @ObservationIgnored private var registry: [UUID: Registration] = [:]
    @ObservationIgnored private var registryGeneration = UUID()
    @ObservationIgnored private var current: Attempt?
    @ObservationIgnored private var work: Task<Void, Never>?

    init(present: @escaping @MainActor (UUID, @escaping @MainActor (NativeQuitDecision) -> Void) -> Void) {
        self.present = present
    }

    func dismissError() { errorMessage = nil }

    @discardableResult
    func register(id: UUID, owner: AnyObject,
                  refusalReason: @escaping @MainActor () -> String? = { nil },
                  updateRefusalReason: @escaping @MainActor () -> String? = { nil },
                  prepare: @escaping @MainActor () -> NativeQuitPreparation?) -> UUID {
        let registrationID = UUID()
        registry[id] = Registration(id: registrationID, owner: owner, prepare: prepare,
            refusalReason: refusalReason, updateRefusalReason: updateRefusalReason)
        registryGeneration = UUID()
        return registrationID
    }

    func unregister(id: UUID, registrationID: UUID) {
        guard registry[id]?.id == registrationID else { return }
        registry.removeValue(forKey: id)
        registryGeneration = UUID()
    }

    /// A native window can close outside its normal approval route. Keep that
    /// exact owner in the application registry if its bounded cleanup fails;
    /// its closed-window preparation must retry settlement on the next Quit.
    func retainClosedWindow(id: UUID, registrationID: UUID, owner: AnyObject,
                            drain: @escaping @MainActor () async -> Bool) {
        guard let registration = registry[id], registration.id == registrationID,
              registration.owner === owner, registration.closedCleanup == nil else { return }
        registration.retainedClosedOwner = owner
        registration.closedCleanup = Task { [weak self, registration] in
            let settled = await drain()
            registration.closedCleanup = nil
            guard let self, self.registry[id] === registration else { return }
            if settled { self.unregister(id: id, registrationID: registrationID) }
            else {
                self.errorMessage = "A closed workspace still has unfinished local cleanup. Fusion will check it again before quitting."
            }
        }
    }

    func requestTermination(forUpdate: Bool = false, prepareToAccept: @escaping @MainActor () -> Bool = { true },
                            reply: @escaping @MainActor (Bool) -> Void) -> NSApplication.TerminateReply {
        if case .accepted = state { return .terminateNow }
        guard current == nil else { return .terminateLater }
        for (id, registration) in registry where registration.owner == nil {
            registry.removeValue(forKey: id); registryGeneration = UUID()
        }
        if forUpdate, let reason = updateRefusalReason() {
            errorMessage = reason
            return .terminateCancel
        }
        let generation = registryGeneration
        var participants: [Participant] = []
        for id in registry.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            let registration = registry[id]
            guard let owner = registration?.owner, let preparation = registration?.prepare() else {
                // Cancellation can change another owner's state; keep the exact refusal first.
                let reason = registration?.refusalReason()
                    ?? "A Fusion service or workspace could not prepare to quit. Keep Fusion open and try again after its current operation finishes."
                participants.forEach { $0.preparation.cancel() }
                errorMessage = reason
                return .terminateCancel
            }
            participants.append(Participant(owner: owner, preparation: preparation, refusalReason: registration?.refusalReason))
        }
        guard registryGeneration == generation, participants.allSatisfy({ $0.preparation.isCurrent() }) else {
            participants.forEach { $0.preparation.cancel() }
            errorMessage = "A workspace changed. Review its current work before quitting."
            return .terminateCancel
        }
        if forUpdate, participants.contains(where: { $0.preparation.hasUnsavedChanges }) {
            participants.forEach { $0.preparation.cancel() }
            errorMessage = "Save your unsaved work before restarting to update."
            return .terminateCancel
        }
        let attempt = Attempt(generation: generation, participants: participants,
            prepareToAccept: prepareToAccept, reply: reply)
        current = attempt; state = .reviewing(attempt.id); errorMessage = nil
        // A presenter must run only AFTER
        // applicationShouldTerminate has returned terminateLater to AppKit.
        work = Task { [self, attempt] in
            guard current === attempt, state == .reviewing(attempt.id) else { return }
            // Input may have changed after the delegate returned but before
            // this deferred task runs. Do not move focus away from new marked text.
            guard matches(attempt) else { rejectChanged(attempt); return }
            if forUpdate, let reason = updateRefusalReason() {
                errorMessage = reason
                complete(attempt, accepted: false)
                return
            }
            if participants.contains(where: { $0.preparation.hasUnsavedChanges }) {
                present(attempt.id) { [weak self] decision in self?.resolve(attemptID: attempt.id, decision: decision) }
            } else {
                resolve(attemptID: attempt.id, decision: .dontSave)
            }
        }
        return .terminateLater
    }

    /// The app delegate invokes this only on real accepted termination. Returning
    /// true to AppKit never eagerly disposes sessions during a cancellable review.
    func applicationWillTerminate() {
        guard let attempt = current, attempt.replied, state == .accepted(attempt.id) else { return }
        current = nil
        for participant in attempt.participants { participant.preparation.finish() }
    }

    private func resolve(attemptID: UUID, decision: NativeQuitDecision) {
        guard let attempt = current, attempt.id == attemptID, state == .reviewing(attemptID) else { return }
        guard decision != .cancel else { complete(attempt, accepted: false); return }
        guard matches(attempt) else { rejectChanged(attempt); return }
        if decision == .save || decision == .keep {
            state = .saving(attempt.id)
            work = Task { [self, attempt] in
                for participant in attempt.participants {
                    guard current === attempt, matches(attempt) else { rejectChanged(attempt); return }
                    let persist = decision == .save ? participant.preparation.save : participant.preparation.keep
                    let saved = await persist()
                    guard current === attempt else { return }
                    guard saved, matches(attempt) else {
                        errorMessage = decision == .save
                            ? "Save did not finish. Fusion remains open with your unsaved work."
                            : "Fusion could not keep all drafts. The windows remain open with your unsaved work."
                        complete(attempt, accepted: false)
                        return
                    }
                }
                beginClosing(attempt)
            }
        } else { beginClosing(attempt) }
    }

    private func beginClosing(_ attempt: Attempt) {
        state = .quiescing(attempt.id) // Consumes the exact presentation callback.
        guard matches(attempt) else { rejectChanged(attempt); return }
        for participant in attempt.participants {
            guard participant.preparation.freeze() else { rejectChanged(attempt); return }
        }
        // A later participant's synchronous freeze may invalidate an earlier
        // one. No drain starts until the complete frozen set has been checked.
        guard matches(attempt) else { rejectChanged(attempt); return }
        work = Task { [self, attempt] in
            // Task scheduling itself yields. Revalidate before acquiring the
            // first actor hold, then after each await, across the complete set.
            guard current === attempt, matches(attempt) else { rejectChanged(attempt); return }
            for participant in attempt.participants {
                attempt.didBeginQuiescence = true
                let ready = await participant.preparation.quiesce()
                guard current === attempt else { return }
                guard ready, matches(attempt) else { rejectChanged(attempt); return }
            }
            guard matches(attempt) else { rejectChanged(attempt); return }
            state = .draining(attempt.id)
            var success = true
            var refusalReasons: [String] = []
            for participant in attempt.participants {
                let drained = await participant.preparation.drain()
                if !drained, let reason = participant.refusalReason?(), !refusalReasons.contains(reason) { refusalReasons.append(reason) }
                success = drained && success
            }
            guard current === attempt else { return }
            if !success {
                errorMessage = refusalReasons.isEmpty
                    ? "Local work could not finish closing. Your copies and drafts are retained."
                    : refusalReasons.joined(separator: "\n")
            }
            else if !matches(attempt) { errorMessage = "A workspace changed. Your copies and drafts are retained."; success = false }
            if success {
                // Retire kept drafts only after every captured owner has drained.
                for participant in attempt.participants {
                    await participant.preparation.commitClose()
                    guard current === attempt, matches(attempt) else { rejectChanged(attempt); return }
                }
            }
            complete(attempt, accepted: success)
        }
    }

    private func updateRefusalReason() -> String? {
        registry.values.lazy.compactMap { registration in
            registration.owner == nil ? nil : registration.updateRefusalReason()
        }.first
    }

    private func matches(_ attempt: Attempt) -> Bool {
        registryGeneration == attempt.generation && attempt.participants.allSatisfy { $0.preparation.isCurrent() }
    }
    private func rejectChanged(_ attempt: Attempt) {
        errorMessage = "A workspace changed. Review its current work before quitting."
        complete(attempt, accepted: false)
    }
    private func complete(_ attempt: Attempt, accepted: Bool) {
        guard current === attempt, !attempt.replied else { return }
        var accepted = accepted
        if accepted, !attempt.prepareToAccept() {
            accepted = false
            errorMessage = "The update could not start. Fusion remains open with its staged update."
        }
        if !accepted, attempt.didBeginQuiescence {
            guard !attempt.isCancellingQuiescence else { return }
            attempt.isCancellingQuiescence = true
            state = .cancelling(attempt.id)
            // Include a failed/partially acquired hold and later participants.
            // Their rollback is idempotent and bound to this exact attempt.
            // Retain the attempt and UI freeze until every release has finished.
            work = Task { [self, attempt] in
                for participant in attempt.participants {
                    await participant.preparation.cancelQuiescence()
                }
                finishReply(attempt, accepted: false)
            }
            return
        }
        finishReply(attempt, accepted: accepted)
    }
    private func finishReply(_ attempt: Attempt, accepted: Bool) {
        guard current === attempt, !attempt.replied else { return }
        attempt.replied = true
        if accepted {
            state = .accepted(attempt.id)
        } else {
            // Include the failed freeze itself: it may have acquired a partial
            // hold. Every preparation's cancel is explicitly idempotent.
            for participant in attempt.participants { participant.preparation.cancel() }
            current = nil; state = .idle
        }
        attempt.reply(accepted)
    }

    private final class Registration {
        let id: UUID
        weak var owner: AnyObject?
        var retainedClosedOwner: AnyObject?
        var closedCleanup: Task<Void, Never>?
        let prepare: @MainActor () -> NativeQuitPreparation?
        let refusalReason: @MainActor () -> String?
        let updateRefusalReason: @MainActor () -> String?
        init(id: UUID, owner: AnyObject, prepare: @escaping @MainActor () -> NativeQuitPreparation?,
             refusalReason: @escaping @MainActor () -> String?,
             updateRefusalReason: @escaping @MainActor () -> String?) {
            self.id = id
            self.owner = owner
            self.prepare = prepare
            self.refusalReason = refusalReason
            self.updateRefusalReason = updateRefusalReason
        }
    }
    private struct Participant {
        // Weak registrations must not let an owner disappear during an await.
        let owner: AnyObject
        let preparation: NativeQuitPreparation
        let refusalReason: (@MainActor () -> String?)?
    }
    private final class Attempt {
        let id = UUID()
        let generation: UUID
        let participants: [Participant]
        let prepareToAccept: @MainActor () -> Bool
        let reply: @MainActor (Bool) -> Void
        var replied = false
        var didBeginQuiescence = false
        var isCancellingQuiescence = false
        init(generation: UUID, participants: [Participant], prepareToAccept: @escaping @MainActor () -> Bool,
             reply: @escaping @MainActor (Bool) -> Void) {
            self.generation = generation; self.participants = participants
            self.prepareToAccept = prepareToAccept; self.reply = reply
        }
    }
}
