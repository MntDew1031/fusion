import Foundation
import Observation

/// Cancels only registered app-owned work. Registration is not a process lookup
/// or a grant of execution authority; each participant retains its own proof.
@MainActor @Observable
final class NativeAgentRunStopCoordinator {
    private(set) var isStopping = false
    private(set) var isDraining = false
    private(set) var errorMessage: String?
    private var registrationRevision: UInt64 = 0
    private var isCommandPending = false
    @ObservationIgnored private var registrations: [UUID: Registration] = [:]
    @ObservationIgnored private var enrolled: [UUID: Participant] = [:]
    @ObservationIgnored private var enrollmentRevision = UUID()
    @ObservationIgnored private var work: Task<Bool, Never>?

    @discardableResult
    func register(id: UUID, owner: AnyObject,
                  isActive: @escaping @MainActor () -> Bool = { false },
                  begin: @escaping @MainActor () -> Void,
                  drain: @escaping @MainActor () async -> Bool,
                  end: @escaping @MainActor () -> Void) -> UUID {
        let registration = Registration(owner: owner, isActive: isActive, begin: begin, drain: drain, end: end)
        registrations[id] = registration
        registrationRevision &+= 1
        if isStopping { enroll(registration, owner: owner) }
        return registration.id
    }

    func unregister(id: UUID, registrationID: UUID) {
        guard registrations[id]?.id == registrationID else { return }
        registrations.removeValue(forKey: id)
        registrationRevision &+= 1
        // An enrolled owner remains retained until its cleanup proof settles.
    }

    /// Activity is presentation only. Retained cleanup ownership is not a live
    /// producer, but a failed global stop remains available for an explicit retry.
    func canStopAll(isQuitting: Bool) -> Bool {
        _ = registrationRevision
        guard !isQuitting, !isDraining, !isCommandPending else { return false }
        return isStopping || registrations.values.contains { $0.owner != nil && $0.isActive() }
    }

    @discardableResult
    func stopFromCommand(isQuitting: Bool,
                         presentFailure: @escaping @MainActor (String) -> Void) -> Task<Bool, Never>? {
        guard canStopAll(isQuitting: isQuitting) else { return nil }
        isCommandPending = true
        let attempt = stopAll()
        return Task { [self] in
            defer { isCommandPending = false }
            let settled = await attempt.value
            if !settled, let errorMessage { presentFailure(errorMessage) }
            return settled
        }
    }

    @discardableResult
    func stopAll() -> Task<Bool, Never> {
        if let work { return work }
        isStopping = true
        errorMessage = nil
        for (id, registration) in Array(registrations) {
            if let owner = registration.owner { enroll(registration, owner: owner) }
            else { registrations.removeValue(forKey: id) }
        }
        // Every participant has synchronously closed admission before this task
        // can suspend on any individual producer or cleanup receipt.
        isDraining = true
        let task = Task { [self] in
            defer { work = nil; isDraining = false }
            let revision = enrollmentRevision
            let participants = Array(enrolled.values)
            var settled = true
            for participant in participants {
                if !(await participant.registration.drain()) { settled = false }
            }
            guard settled, revision == enrollmentRevision else {
                errorMessage = "Some agent runs are still stopping, or their cleanup could not be verified. New runs remain paused. Retry Stop all."
                return false
            }
            isStopping = false
            enrolled.removeAll()
            for participant in participants { participant.registration.end() }
            return true
        }
        work = task
        return task
    }

    private func enroll(_ registration: Registration, owner: AnyObject) {
        guard enrolled[registration.id] == nil else { return }
        enrolled[registration.id] = Participant(owner: owner, registration: registration)
        enrollmentRevision = UUID()
        registration.begin()
    }

    private final class Registration {
        let id = UUID()
        weak var owner: AnyObject?
        let isActive: @MainActor () -> Bool
        let begin: @MainActor () -> Void
        let drain: @MainActor () async -> Bool
        let end: @MainActor () -> Void
        init(owner: AnyObject, isActive: @escaping @MainActor () -> Bool, begin: @escaping @MainActor () -> Void,
             drain: @escaping @MainActor () async -> Bool, end: @escaping @MainActor () -> Void) {
            self.owner = owner; self.isActive = isActive; self.begin = begin; self.drain = drain; self.end = end
        }
    }
    private struct Participant {
        let owner: AnyObject
        let registration: Registration
    }
}
