import Foundation
import FusionCore

protocol NativeGitRecoveryOperating: Sendable {
    var operationID: UUID { get }
    var isSettled: Bool { get }
    func result() async -> NativeGitRecoveryOperation.Outcome
    func cancel()
    func drain() async -> Bool
}

/// App-private maintenance, never repository authority. The application owner
/// must register this operation before result() and retain it through settlement.
/// A view disappearing or a bounded drain expiring cannot close a worker's files.
final class NativeGitRecoveryOperation: NativeGitRecoveryOperating, @unchecked Sendable {
    enum Request: Sendable {
        case inspect
        case locateFolder(NativeGitIndexRecoverySnapshot)
        case remove(NativeGitIndexRecoverySnapshot, NativeGitIndexRecoverySnapshot.Entry)
        case resume(operationID: UUID, manifestSHA256: Data)
        case removePreparation(NativeGitIndexRecoverySnapshot, NativeGitIndexRecoverySnapshot.Preparation)

        var changesStorage: Bool {
            switch self {
            case .inspect, .locateFolder: return false
            case .remove, .resume, .removePreparation: return true
            }
        }
    }
    enum Failure: Error, Equatable, Sendable {
        case cancelled, timedOut, busy, changed, unsafeStorage, tooLarge, unavailable
    }
    enum Outcome: Equatable, Sendable {
        case inventory(NativeGitIndexRecoverySnapshot)
        case folder(URL)
        case removed
        case preparationRemoved
        // Cancellation is not proof of rollback. Once maintenance starts, an
        // interrupted action always requires fresh inventory before retry.
        case failed(Failure, requiresInspection: Bool)
    }
    struct TestHooks: Sendable {
        var storageCheckpoint: (@Sendable (NativeGitIndexRecoveryStore.Boundary) throws -> Void)?
    }

    let operationID: UUID
    private let request: Request
    private let rootURL: URL
    private let repository: NativeGitIndexRecoveryLocation.Repository?
    private let budget: ProjectResourceBudget
    private let deadline: ContinuousClock.Instant
    private let hooks: TestHooks
    private let lock = NSLock()
    private var task: Task<Outcome, Never>?
    private var cancelled = false
    private var settled = false
    private var drainDeadline: ContinuousClock.Instant?

    init(rootURL: URL, request: Request, budget: ProjectResourceBudget,
         repository: NativeGitIndexRecoveryLocation.Repository? = nil,
         operationID: UUID = UUID(), deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(30)),
         hooksForTesting: TestHooks = .init()) {
        self.rootURL = rootURL; self.request = request; self.budget = budget
        self.repository = repository
        self.operationID = operationID; self.deadline = deadline; hooks = hooksForTesting
    }

    var isSettled: Bool { lock.withLock { settled } }

    private func sharedTask() -> Task<Outcome, Never> {
        lock.withLock {
            if let task { return task }
            let created = Task { [self] in
                await withCheckedContinuation { continuation in
                    // Filesystem calls are synchronous and may block. Keep them
                    // off the main actor and Swift's cooperative executor.
                    DispatchQueue.global(qos: .utility).async { [self] in
                        let outcome = runWorker()
                        lock.withLock { settled = true }
                        continuation.resume(returning: outcome)
                    }
                }
            }
            task = created
            return created
        }
    }

    func result() async -> Outcome {
        if Task.isCancelled { cancel() }
        let shared = sharedTask()
        return await withTaskCancellationHandler { await shared.value } onCancel: { self.cancel() }
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            if drainDeadline == nil { drainDeadline = .now.advanced(by: .seconds(5)) }
        }
        _ = sharedTask()
    }

    func drain() async -> Bool {
        cancel()
        while !isSettled {
            let end = lock.withLock { drainDeadline! }
            if ContinuousClock.now >= end { return isSettled }
            // Caller cancellation neither spins nor abandons the actual worker.
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) {
                    continuation.resume()
                }
            }
        }
        return true
    }

    private func check() throws {
        try lock.withLock {
            if cancelled { throw Failure.cancelled }
            if ContinuousClock.now >= deadline { throw Failure.timedOut }
        }
    }

    private func runWorker() -> Outcome {
        var started = false
        do {
            try check()
            let resolvedRoot: URL
            if let repository {
                resolvedRoot = try NativeGitIndexRecoveryLocation.resolve(preferredRoot: rootURL,
                    repository: repository, budget: budget, check: check)
            } else {
                resolvedRoot = rootURL
            }
            try check()
            let store = NativeGitIndexRecoveryStore(rootURL: resolvedRoot, budget: budget) { [hooks] boundary in
                try hooks.storageCheckpoint?(boundary)
            }
            // This is the only thread that touches the store, including closure.
            // Settlement is published outside this function, after defer runs.
            defer { store.closeAfterDrain() }
            started = true
            switch request {
            case .inspect:
                return .inventory(try store.inspect(check: check))
            case .locateFolder(let snapshot):
                try store.verifyFolder(identity: snapshot.rootIdentity, check: check)
                return .folder(resolvedRoot)
            case .remove(let snapshot, let entry):
                guard snapshot.entries.contains(entry) else { throw Failure.changed }
                try store.removeTerminal(entry, rootIdentity: snapshot.rootIdentity, check: check)
                return .removed
            case .resume(let operationID, let digest):
                try store.resumeRemoval(operationID: operationID, manifestSHA256: digest, check: check)
                return .removed
            case .removePreparation(let snapshot, let preparation):
                guard snapshot.preparations.contains(preparation) else { throw Failure.changed }
                try store.removePreparation(preparation, rootIdentity: snapshot.rootIdentity, check: check)
                return .preparationRemoved
            }
        } catch {
            let failure: Failure
            if let known = error as? Failure { failure = known }
            else if let known = error as? NativeGitIndexRecoveryStore.Failure {
                switch known {
                case .busy: failure = .busy
                case .changed: failure = .changed
                case .unsafeStorage: failure = .unsafeStorage
                case .limit: failure = .tooLarge
                case .invalidState, .io: failure = .unavailable
                }
            } else { failure = .unavailable }
            return .failed(failure, requiresInspection: started && request.changesStorage)
        }
    }
}
