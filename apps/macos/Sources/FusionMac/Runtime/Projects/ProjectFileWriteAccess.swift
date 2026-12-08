import Foundation
import FusionCore

/// Complete inert equality for one selected source-save target. It contains no
/// URL, bookmark, scope object or descriptor and cannot recreate authority.
struct ProjectFileWriteAccessKey: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let authorizationID: UUID
    let context: ProjectFileWriteConsentContext
    let attemptKey: EditorWriteAttemptKey
    let profileEpoch: UUID
    let rootEpoch: UUID
    let rawPath: ProjectRelativePath
    let leaf: ProjectRawName
    let oldSourceIdentity: ProjectFileIdentity
    let selectedParentIdentity: ProjectDescriptorIdentity
    let selectedFileIdentity: ProjectDescriptorIdentity
    var description: String { "ProjectFileWriteAccessKey([redacted])" }
    var debugDescription: String { description }
}

struct ProjectFileWriteSelectionKey: Equatable, Sendable, CustomStringConvertible {
    let authorizationID: UUID
    let requestID: UUID
    let generation: UUID
    var description: String { "ProjectFileWriteSelectionKey([redacted])" }
}

protocol ProjectFileWriteAccessServing: Sendable {
    func beginFileWriteSelection(authorization: ProjectFileWriteAuthorization) async throws
        -> ProjectFileWriteSelectionRequest
    func selectApprovedProjectFolder(for request: ProjectFileWriteSelectionRequest,
                                     context: ProjectFileWriteConsentContext) async throws
        -> ProjectFileWriteSelectionCallback?
    func fileWriteLease(selection: ProjectFileWriteSelectionCallback) async throws
        -> ProjectFileWriteAccessLease
}

extension ProjectFileWriteAccessServing {
    func selectApprovedProjectFolder(for request: ProjectFileWriteSelectionRequest,
                                     context: ProjectFileWriteConsentContext) async throws
        -> ProjectFileWriteSelectionCallback? { nil }
}

/// This is the only boundary that accepts an approved project-root URL. It is
/// sealed to one authorization/request/generation and produces one callback at most.
final class ProjectFileWriteSelectionRequest: @unchecked Sendable, CustomStringConvertible {
    let key: ProjectFileWriteSelectionKey
    private let storage: ProjectFileWriteSelectionStorage

    fileprivate init(key: ProjectFileWriteSelectionKey, storage: ProjectFileWriteSelectionStorage) {
        self.key = key; self.storage = storage
    }

    func selectedProjectFolder(_ url: URL) throws -> ProjectFileWriteSelectionCallback {
        try storage.select(url: url, key: key)
        return ProjectFileWriteSelectionCallback(key: key, storage: storage)
    }

    @discardableResult
    func cancelUnclaimed() async -> Bool {
        await storage.cancel(expected: .request, key: key)
    }

    deinit { storage.cancelFromDeinit(expected: .request, key: key) }
    var description: String { "ProjectFileWriteSelectionRequest([redacted])" }
}

/// Sealed representation of one picker callback. A callback from another
/// service, request, generation, or a prior use is rejected before scope start.
final class ProjectFileWriteSelectionCallback: @unchecked Sendable, CustomStringConvertible {
    let key: ProjectFileWriteSelectionKey
    private let storage: ProjectFileWriteSelectionStorage

    fileprivate init(key: ProjectFileWriteSelectionKey, storage: ProjectFileWriteSelectionStorage) {
        self.key = key; self.storage = storage
    }

    @discardableResult
    func cancelUnclaimed() async -> Bool {
        await storage.cancel(expected: .callback, key: key)
    }

    fileprivate func claim(serviceID: UUID) throws -> ProjectFileWriteSelectionPayload {
        try storage.claim(serviceID: serviceID, key: key)
    }

    deinit { storage.cancelFromDeinit(expected: .callback, key: key) }
    var description: String { "ProjectFileWriteSelectionCallback([redacted])" }
}

private enum ProjectFileWriteSelectionStage: Equatable { case request, callback, claimed, cancelled }

/// Service-registered pre-admission lifetime. Construction remains sealed to
/// this file, while ProjectAccessService can revoke and join the exact object.
final class ProjectFileWriteSelectionStorage: @unchecked Sendable {
    private let lock = NSLock()
    private let serviceID: UUID
    let key: ProjectFileWriteSelectionKey
    let context: ProjectFileWriteConsentContext
    private weak var service: ProjectAccessService?
    private var stage: ProjectFileWriteSelectionStage = .request
    private var authorization: ProjectFileWriteAuthorization?
    private var mint: ProjectFileWriteAuthorization.Mint?
    private var selectedProjectFolderURL: URL?

    fileprivate init(serviceID: UUID, key: ProjectFileWriteSelectionKey,
         authorization: ProjectFileWriteAuthorization,
         mint: ProjectFileWriteAuthorization.Mint,
         service: ProjectAccessService) {
        self.serviceID = serviceID; self.key = key
        context = mint.context
        self.authorization = authorization; self.mint = mint
        self.service = service
    }

    func select(url: URL, key suppliedKey: ProjectFileWriteSelectionKey) throws {
        lock.lock(); defer { lock.unlock() }
        guard suppliedKey == key, stage == .request else {
            throw ProjectAccessError.staleSelection
        }
        selectedProjectFolderURL = url
        stage = .callback
    }

    func claim(serviceID suppliedServiceID: UUID,
               key suppliedKey: ProjectFileWriteSelectionKey) throws -> ProjectFileWriteSelectionPayload {
        lock.lock(); defer { lock.unlock() }
        guard suppliedServiceID == serviceID, suppliedKey == key,
              stage == .callback, let authorization, let mint, let selectedProjectFolderURL else {
            throw ProjectAccessError.staleSelection
        }
        stage = .claimed
        self.authorization = nil; self.mint = nil; self.selectedProjectFolderURL = nil
        return ProjectFileWriteSelectionPayload(key: key, authorization: authorization,
            mint: mint, selectedProjectFolderURL: selectedProjectFolderURL, selection: self)
    }

    fileprivate func cancel(expected: ProjectFileWriteSelectionStage,
                            key suppliedKey: ProjectFileWriteSelectionKey) async -> Bool {
        guard let cleanup = claimCancellation(expected: expected, key: suppliedKey) else {
            return false
        }
        if let service {
            await service.finishFileWriteSelectionCancellation(key: key, cleanup: cleanup)
        } else {
            cleanup.release()
        }
        return true
    }

    fileprivate func cancelFromDeinit(expected: ProjectFileWriteSelectionStage,
                                      key suppliedKey: ProjectFileWriteSelectionKey) {
        guard let cleanup = claimCancellation(expected: expected, key: suppliedKey) else { return }
        let service = service, key = key
        Task {
            if let service {
                await service.finishFileWriteSelectionCancellation(key: key, cleanup: cleanup)
            } else {
                cleanup.release()
            }
        }
    }

    func claimRecoveryCancellation() -> ProjectFileWriteSelectionCleanup? {
        claimCancellation(expected: nil, key: key)
    }

    private func claimCancellation(expected: ProjectFileWriteSelectionStage?,
                                   key suppliedKey: ProjectFileWriteSelectionKey)
        -> ProjectFileWriteSelectionCleanup? {
        lock.lock(); defer { lock.unlock() }
        guard suppliedKey == key,
              (expected == nil && (stage == .request || stage == .callback) ||
               expected == .request && stage == .request ||
               expected == .callback && stage == .callback),
              let authorization, let mint else { return nil }
        let cleanup = ProjectFileWriteSelectionCleanup(
            authorization: authorization, mint: mint,
            selectedProjectFolderURL: selectedProjectFolderURL)
        stage = .cancelled
        self.authorization = nil; self.mint = nil; selectedProjectFolderURL = nil
        return cleanup
    }
}

/// Unique cleanup transfer for one cancelled selection. Releasing its fields is
/// the exact point at which the S0 save slot and retained-byte envelope return.
final class ProjectFileWriteSelectionCleanup: @unchecked Sendable {
    private let lock = NSLock()
    private var authorization: ProjectFileWriteAuthorization?
    private var mint: ProjectFileWriteAuthorization.Mint?
    private var selectedProjectFolderURL: URL?

    fileprivate init(authorization: ProjectFileWriteAuthorization,
                     mint: ProjectFileWriteAuthorization.Mint,
                     selectedProjectFolderURL: URL?) {
        self.authorization = authorization; self.mint = mint
        self.selectedProjectFolderURL = selectedProjectFolderURL
    }

    func release() {
        lock.lock()
        authorization = nil; mint = nil; selectedProjectFolderURL = nil
        lock.unlock()
    }

    deinit { release() }
}

/// Concrete, one-use callback payload. Only the sealed callback can construct
/// it and only the matching ProjectAccessService admission consumes it.
struct ProjectFileWriteSelectionPayload: @unchecked Sendable {
    let key: ProjectFileWriteSelectionKey
    let authorization: ProjectFileWriteAuthorization
    let mint: ProjectFileWriteAuthorization.Mint
    let selectedProjectFolderURL: URL
    let selection: ProjectFileWriteSelectionStorage

    fileprivate init(key: ProjectFileWriteSelectionKey,
                     authorization: ProjectFileWriteAuthorization,
                     mint: ProjectFileWriteAuthorization.Mint,
                     selectedProjectFolderURL: URL,
                     selection: ProjectFileWriteSelectionStorage) {
        self.key = key; self.authorization = authorization
        self.mint = mint
        self.selectedProjectFolderURL = selectedProjectFolderURL
        self.selection = selection
    }
}

/// Unforgeable proof that the exact sealed callback was claimed by the single
/// service-owned admission path. Scope and O_RDWR construction require it.
final class ProjectFileWriteAccessAdmissionPermit {
    private let payload: ProjectFileWriteSelectionPayload
    fileprivate init(payload: ProjectFileWriteSelectionPayload) { self.payload = payload }
}

protocol ProjectFileWriteSecurityScoping: Sendable {
    func startProjectFolderAccess(_ url: URL,
                                  permit: ProjectFileWriteAccessAdmissionPermit) -> Bool
    func stopProjectFolderAccess(_ url: URL)
}

struct ProjectFileWriteURLSecurityScoping: ProjectFileWriteSecurityScoping {
    func startProjectFolderAccess(_ url: URL,
                                  permit: ProjectFileWriteAccessAdmissionPermit) -> Bool {
        defer { withExtendedLifetime(permit) {} }
        return url.startAccessingSecurityScopedResource()
    }
    func stopProjectFolderAccess(_ url: URL) { url.stopAccessingSecurityScopedResource() }
}

/// Returned only after a fresh exact project-folder selection, live-root
/// validation and source descriptor identity checks. It transfers authority
/// only into one sealed operation.
actor ProjectFileWriteAccessLease {
    nonisolated let key: ProjectFileWriteAccessKey
    private var owner: ProjectFileWriteAccessOwner?

    fileprivate init(key: ProjectFileWriteAccessKey, owner: ProjectFileWriteAccessOwner) {
        self.key = key; self.owner = owner
    }

    /// Transfers the exact S1a snapshot and S1b authority into one sealed S1c
    /// operation. A foreign expected key is rejected without consuming the lease.
    func claimOperation(expecting expectedKey: ProjectFileWriteAccessKey) async throws
        -> ProjectFileWriteOperation {
        try await claimOperation(expecting: expectedKey, terminalCapturedCheckpoint: {})
    }

    /// Internal content-free lifecycle checkpoint used only for deterministic
    /// release-ordering tests. It cannot inspect or mutate operation state.
    func claimOperation(
        expecting expectedKey: ProjectFileWriteAccessKey,
        terminalCapturedCheckpoint: @escaping @Sendable () async -> Void
    ) async throws -> ProjectFileWriteOperation {
        guard expectedKey == key else { throw ProjectFileWriteOperationError.staleOperation }
        guard let owner else { throw ProjectFileWriteAccessError.alreadyClaimed }
        self.owner = nil
        do {
            return try await owner.makeOperation(
                expecting: expectedKey,
                terminalCapturedCheckpoint: terminalCapturedCheckpoint)
        } catch {
            await owner.closeIfUnclaimed()
            throw error
        }
    }

    @discardableResult
    func cancelUnclaimed() async -> Bool {
        guard let owner else { return false }
        self.owner = nil
        return await owner.closeIfUnclaimed()
    }

    deinit {
        if let owner { Task { await owner.closeIfUnclaimed() } }
    }
}

/// Private service-owned work lifetime used only by the sealed operation path.
/// No folder-scoped lease can expose its descriptors to a module caller.
fileprivate final class ProjectFileWriteAccessBorrow: @unchecked Sendable,
    CustomStringConvertible {
    fileprivate let key: ProjectFileWriteAccessKey
    fileprivate let parentDescriptor: Int32
    fileprivate let fileDescriptor: Int32
    private let id: UUID
    private let claimGeneration: UUID
    private let owner: ProjectFileWriteAccessOwner
    private let lock = NSLock()
    private var closed = false

    fileprivate init(key: ProjectFileWriteAccessKey, parentDescriptor: Int32,
                     fileDescriptor: Int32, id: UUID, claimGeneration: UUID,
                     owner: ProjectFileWriteAccessOwner) {
        self.key = key; self.parentDescriptor = parentDescriptor
        self.fileDescriptor = fileDescriptor; self.id = id
        self.claimGeneration = claimGeneration; self.owner = owner
    }

    fileprivate func validate() async throws {
        try await owner.validateBorrow(id: id, claimGeneration: claimGeneration)
    }

    fileprivate func close() async {
        guard claimClose() else { return }
        await owner.finishBorrow(id: id, claimGeneration: claimGeneration)
    }

    deinit {
        let shouldClose = claimClose()
        if shouldClose {
            let owner = owner, id = id, generation = claimGeneration
            Task { await owner.finishBorrow(id: id, claimGeneration: generation) }
        }
    }

    private func claimClose() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return false }
        closed = true
        return true
    }

    var description: String { "ProjectFileWriteAccessBorrow([redacted])" }
}

/// Operation-only ownership of one access generation. It never exposes the
/// selected URL or either descriptor to ProjectFileWriteOperation.
final class ProjectFileWriteTransferredAccess: @unchecked Sendable {
    let key: ProjectFileWriteAccessKey
    private let claimGeneration: UUID
    private let operationGeneration: UUID
    private let owner: ProjectFileWriteAccessOwner

    fileprivate init(key: ProjectFileWriteAccessKey, claimGeneration: UUID,
                     operationGeneration: UUID, owner: ProjectFileWriteAccessOwner) {
        self.key = key
        self.claimGeneration = claimGeneration
        self.operationGeneration = operationGeneration
        self.owner = owner
    }

    func validate() async throws {
        try await owner.validateOperation(
            operationGeneration: operationGeneration,
            claimGeneration: claimGeneration)
    }

    func borrowOnce() async throws -> ProjectFileWriteOperationBorrow {
        try await owner.borrowForOperation(
            operationGeneration: operationGeneration,
            claimGeneration: claimGeneration)
    }

    func closeAfterDrain() async -> Bool {
        await owner.closeOperationAfterDrain(
            operationGeneration: operationGeneration,
            claimGeneration: claimGeneration)
    }

    func releaseServiceRetention() async -> Bool {
        await owner.releaseOperationRetention(operationGeneration: operationGeneration)
    }

    deinit {
        let owner = owner, operationGeneration = operationGeneration
        let claimGeneration = claimGeneration
        Task {
            await owner.requestOperationClose(
                operationGeneration: operationGeneration,
                claimGeneration: claimGeneration)
        }
    }
}

/// The operation's single controlled borrow. Descriptor and project-grant references
/// stay private to this access-layer type for the whole coordinator accessor.
final class ProjectFileWriteOperationBorrow: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    private var coordinated = false
    private var accessorActive = false
    private var capabilityCreated = false
    private let borrow: ProjectFileWriteAccessBorrow
    private let target: ProjectFileWriteAccessTarget
    private let projectGrant: ProjectFileWriteProjectGrant
    private let source: EditorSourceBinding
    private let sourceLiveness: ProjectFileWriteLivenessLeaf
    private let serviceLiveness: ProjectFileWriteLivenessLeaf

    fileprivate init(borrow: ProjectFileWriteAccessBorrow,
                     target: ProjectFileWriteAccessTarget,
                     projectGrant: ProjectFileWriteProjectGrant,
                     source: EditorSourceBinding,
                     sourceLiveness: ProjectFileWriteLivenessLeaf,
                     serviceLiveness: ProjectFileWriteLivenessLeaf) {
        self.borrow = borrow
        self.target = target
        self.projectGrant = projectGrant
        self.source = source
        self.sourceLiveness = sourceLiveness
        self.serviceLiveness = serviceLiveness
    }

    func validate() async throws { try await borrow.validate() }

    func coordinate(expecting expectedKey: ProjectFileWriteAccessKey,
                    using coordinator: any ProjectFileWriteCoordinating,
                    _ body: () throws -> Void) throws {
        lock.lock()
        guard !closed, !coordinated,
              borrow.key == expectedKey,
              borrow.key.selectedParentIdentity == target.parentIdentity,
              borrow.key.selectedFileIdentity == target.fileIdentity,
              borrow.parentDescriptor == target.parentDescriptor,
              borrow.fileDescriptor == target.fileDescriptor else {
            lock.unlock()
            throw ProjectFileWriteOperationError.staleOperation
        }
        coordinated = true
        lock.unlock()
        try projectGrant.coordinate(using: coordinator) { [self] in
            try projectGrant.validateSelectedRoot()
            try target.validate(source: source)
            lock.lock()
            guard !closed, !accessorActive else {
                lock.unlock()
                throw ProjectFileWriteOperationError.staleOperation
            }
            accessorActive = true
            lock.unlock()
            defer {
                lock.lock()
                accessorActive = false
                lock.unlock()
            }
            try body()
        }
    }

    /// Creates the sole selected-target capability while the exact synchronous
    /// coordinator accessor is active. It is invalidated before this call
    /// returns, and a missing or repeated admission poisons the attempt.
    func withExecutionCapability(
        operationAdmission: @escaping @Sendable () -> Bool,
        admissionRequired: Bool,
        sourceObserver: (any ProjectFileWriteSourceObserving)? = nil,
        observationRequired: Bool = false,
        snapshot: (baseline: UnsafeRawBufferPointer, proposed: UnsafeRawBufferPointer)? = nil,
        verifiedCleanup: ((ProjectFileWriteVerifiedCleanupProof) throws -> Void)? = nil,
        _ body: (ProjectFileWriteExecutionCapability) throws -> Void
    ) throws {
        lock.lock()
        guard !closed, accessorActive, !capabilityCreated else {
            lock.unlock()
            throw ProjectFileWriteOperationError.staleOperation
        }
        capabilityCreated = true
        lock.unlock()

        let owner = ProjectFileWriteExecutionCapabilityOwner(
            attemptKey: borrow.key.attemptKey,
            target: target,
            projectGrant: projectGrant,
            source: source,
            sourceObserver: sourceObserver,
            observationRequired: observationRequired,
            snapshot: snapshot,
            liveGate: ProjectFileWriteLiveOwnerGate(
                source: sourceLiveness,
                service: serviceLiveness,
                operationAdmission: operationAdmission))
        let capability = ProjectFileWriteExecutionCapability(owner: owner)
        do {
            try body(capability)
        } catch {
            _ = owner.invalidateAndClassify()
            throw error
        }
        let completion = owner.invalidateAndClassify()
        let accepted = admissionRequired
            ? completion == .admitted
            : completion != .poisonedBeforeAdmission
        guard accepted else {
            throw ProjectFileWriteOperationError.staleOperation
        }
        if let proof = owner.takeVerifiedCleanup() { try verifiedCleanup?(proof) }
    }

    func close() async {
        guard claimClose() else { return }
        await borrow.close()
    }

    deinit {
        let borrow = borrow
        let shouldClose = claimClose()
        if shouldClose { Task { await borrow.close() } }
    }

    private func claimClose() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return false }
        closed = true
        return true
    }
}

/// One synchronous, selected-target execution capability. T2 adds one bounded
/// source observation before the T1 non-mutating commit-admission event. No
/// URL, key, descriptor, scope, read grant or filesystem handle can escape.
final class ProjectFileWriteExecutionCapability: @unchecked Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    private let owner: ProjectFileWriteExecutionCapabilityOwner

    fileprivate init(owner: ProjectFileWriteExecutionCapabilityOwner) {
        self.owner = owner
    }

    func admitCommit(_ body: () throws -> Void) throws {
        try owner.admitCommit(body)
    }

    func observeSource(
        matching baseline: UnsafeRawBufferPointer
    ) throws -> ProjectFileWriteSourceObservation {
        try owner.observeSource(matching: baseline)
    }

    func executePreparedSave(store: ProjectFileWriteRecoveryStore) throws {
        try owner.executePreparedSave(store: store)
    }

    var description: String { "ProjectFileWriteExecutionCapability([redacted])" }
    var debugDescription: String { description }
}

/// Thread-confined mediation for each exact recovery/stage syscall. Only the
/// accessor owner can install it; no callback can carry it to another thread.
final class ProjectFileWriteMutationScope {
    private static let key = "Fusion.ProjectFileWriteMutationScope"
    private let owner: ProjectFileWriteExecutionCapabilityOwner
    private var nested = false
    fileprivate init(owner: ProjectFileWriteExecutionCapabilityOwner) { self.owner = owner }
    fileprivate func enter() {
        precondition(Thread.current.threadDictionary[Self.key] == nil)
        Thread.current.threadDictionary[Self.key] = self
    }
    fileprivate func leave() { Thread.current.threadDictionary.removeObject(forKey: Self.key) }
    static func perform<T>(_ body: () throws -> T) throws -> T {
        guard let scope = Thread.current.threadDictionary[key] as? ProjectFileWriteMutationScope else {
            return try body() // Standalone T3/T4 owners retain their own lifecycle gate.
        }
        if scope.nested { return try body() }
        scope.nested = true
        defer { scope.nested = false }
        return try scope.owner.performPreparationMutation(body)
    }
}

/// A commit permit can only be minted by the live T1 accessor owner in this
/// file. The prepared owner checks it before exposing the exchange closure.
final class ProjectFileWriteCommitPermit {
    private let owner: ProjectFileWriteExecutionCapabilityOwner
    fileprivate init(owner: ProjectFileWriteExecutionCapabilityOwner) { self.owner = owner }
    func validateRoot() throws { try owner.validateRecoveryRoot() }
    func admit(expecting key: EditorWriteAttemptKey, _ exchange: () throws -> Void) throws {
        try owner.admitPreparedCommit(expecting: key, exchange)
    }
}

fileprivate final class ProjectFileWriteExecutionCapabilityOwner: @unchecked Sendable {
    private enum State: Equatable {
        case active, observing, observed, using, operationRefused, admitted, poisoned, invalidated
    }
    enum Completion: Equatable {
        case unused, operationRefused, admitted
        case poisonedBeforeAdmission, poisonedAfterAdmission
    }

    private let condition = NSCondition()
    private let attemptKey: EditorWriteAttemptKey
    private let target: ProjectFileWriteAccessTarget
    private let projectGrant: ProjectFileWriteProjectGrant
    private let source: EditorSourceBinding
    private let sourceObserver: (any ProjectFileWriteSourceObserving)?
    private let observationRequired: Bool
    private let snapshot: (baseline: UnsafeRawBufferPointer, proposed: UnsafeRawBufferPointer)?
    private var observedSource: ProjectFileWriteSourceObservation?
    private let liveGate: ProjectFileWriteLiveOwnerGate
    private var state: State = .active
    private var activeUses = 0
    private var verifiedCleanupProof: ProjectFileWriteVerifiedCleanupProof?
    private var admissionSucceeded = false

    init(attemptKey: EditorWriteAttemptKey,
         target: ProjectFileWriteAccessTarget,
         projectGrant: ProjectFileWriteProjectGrant,
         source: EditorSourceBinding,
         sourceObserver: (any ProjectFileWriteSourceObserving)?,
         observationRequired: Bool,
         snapshot: (baseline: UnsafeRawBufferPointer, proposed: UnsafeRawBufferPointer)?,
         liveGate: ProjectFileWriteLiveOwnerGate) {
        self.attemptKey = attemptKey; self.target = target
        self.projectGrant = projectGrant
        self.source = source
        self.sourceObserver = sourceObserver
        self.observationRequired = observationRequired
        self.snapshot = snapshot
        self.liveGate = liveGate
    }

    func observeSource(
        matching baseline: UnsafeRawBufferPointer
    ) throws -> ProjectFileWriteSourceObservation {
        condition.lock()
        guard state == .active, let sourceObserver else {
            state = .poisoned
            condition.broadcast()
            condition.unlock()
            throw ProjectFileWriteOperationError.staleOperation
        }
        state = .observing
        activeUses = 1
        condition.unlock()

        var succeeded = false
        defer {
            condition.lock()
            activeUses = 0
            if succeeded, state == .observing { state = .observed }
            condition.broadcast()
            condition.unlock()
        }
        do {
            try target.validate(source: source)
            let observation = try liveGate.observe {
                try sourceObserver.observe(
                    descriptor: target.fileDescriptor,
                    expectedIdentity: target.fileIdentity,
                    baseline: baseline)
            }
            try target.validate(source: source)
            condition.lock()
            observedSource = observation
            condition.unlock()
            succeeded = true
            return observation
        } catch {
            condition.lock()
            state = .poisoned
            condition.unlock()
            throw error
        }
    }

    func executePreparedSave(store: ProjectFileWriteRecoveryStore) throws {
        condition.lock()
        guard observationRequired, state == .observed,
              let snapshot, let sourceObservation = observedSource else {
            state = .poisoned
            condition.broadcast()
            condition.unlock()
            throw ProjectFileWriteOperationError.staleOperation
        }
        state = .using
        activeUses = 1
        condition.unlock()

        let mutationScope = ProjectFileWriteMutationScope(owner: self)
        mutationScope.enter()
        defer { mutationScope.leave() }
        let baseline = snapshot.baseline
        let proposed = snapshot.proposed
        let session: ProjectFileWriteRecoverySession
        do {
            // Frozen lock order is recovery session, then source, service and
            // finally S1c admission. Profile authority comes from the exact
            // sealed source binding, never from worker construction.
            session = try store.beginSession(profileID: source.profileID.rawValue)
        } catch {
            condition.lock()
            activeUses = 0
            state = .poisoned
            condition.broadcast()
            condition.unlock()
            throw error
        }
        defer {
            session.close()
            condition.lock()
            activeUses = 0
            if admissionSucceeded {
                if state == .using { state = .admitted }
            }
            condition.broadcast()
            condition.unlock()
        }
        do {
            do {
                try target.validate(source: source)
                // T2 has succeeded and all recovery/source/service ownership is
                // now live. The transaction identity is minted here, rather
                // than accepted from any injected worker or folder capability.
                let transactionID = store.nextTransactionID()
                // These read-only Data views borrow the S1a buffers. The exact
                // snapshot callback remains live until prepared/session drain,
                // and no view escapes the synchronous accessor.
                let baselineData = baseline.count == 0
                    ? Data()
                    : Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: baseline.baseAddress!), count: baseline.count, deallocator: .none)
                let proposalData = proposed.count == 0
                    ? Data()
                    : Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: proposed.baseAddress!), count: proposed.count, deallocator: .none)
                let contract = try ProjectFileWriteSourceContractCodec.encode(
                    path: source.relativePath, observation: sourceObservation)
                try session.withSelectedProjectGrant(projectGrant) { recoveryGrant in
                    let input = ProjectFileWriteRecoveryAttemptInput(
                        attemptKey: attemptKey,
                        transactionID: transactionID,
                        projectRootIdentity: recoveryGrant.rootIdentity,
                        sourceIdentity: try ProjectFileWriteRecoveryStore.identity(
                            target.fileDescriptor),
                        sourceParentIdentity: try ProjectFileWriteRecoveryStore.identity(
                            target.parentDescriptor),
                        baseline: baselineData,
                        proposal: proposalData,
                        sourceContract: contract)
                    let armed = try session.arm(input, using: recoveryGrant)
                    defer { armed.close() }
                    let prepared = try armed.prepareStage()
                    defer { prepared.close() }
                    let proof = try prepared.commit(
                        permit: ProjectFileWriteCommitPermit(owner: self),
                        source: sourceObservation,
                        baseline: baseline,
                        proposed: proposed)
                    condition.lock()
                    verifiedCleanupProof = proof
                    condition.unlock()
                }
            }
        } catch {
            condition.lock()
            if error as? ProjectFileWriteLiveOwnerGateError == .operationRefused {
                state = .operationRefused
            } else {
                state = .poisoned
            }
            condition.unlock()
            throw error
        }
    }

    func performPreparationMutation<T>(_ body: () throws -> T) throws -> T {
        condition.lock()
        let committed = admissionSucceeded
        let valid = state == .using && activeUses == 1
        condition.unlock()
        guard valid else { throw ProjectFileWriteOperationError.staleOperation }
        if committed { return try body() }
        return try liveGate.observe(body)
    }

    func validateRecoveryRoot() throws { try projectGrant.validateRecoveryRoot() }

    func admitPreparedCommit(expecting key: EditorWriteAttemptKey, _ exchange: () throws -> Void) throws {
        condition.lock()
        let allowed = key == attemptKey && state == .using && activeUses == 1 && !admissionSucceeded
        if !allowed { state = .poisoned }
        condition.unlock()
        guard allowed else { throw ProjectFileWriteOperationError.staleOperation }
        try liveGate.admitCommit {
            condition.lock()
            admissionSucceeded = true
            condition.unlock()
            try exchange()
        }
    }

    func admitCommit(_ body: () throws -> Void) throws {
        condition.lock()
        let ready = observationRequired ? state == .observed : state == .active
        guard ready else {
            state = .poisoned
            condition.broadcast()
            condition.unlock()
            throw ProjectFileWriteOperationError.staleOperation
        }
        state = .using
        activeUses = 1
        condition.unlock()

        var succeeded = false
        defer {
            condition.lock()
            activeUses = 0
            if succeeded {
                admissionSucceeded = true
                if state == .using { state = .admitted }
            }
            condition.broadcast()
            condition.unlock()
        }
        do {
            // The entire frozen root -> ancestor -> parent -> leaf chain and
            // both owned descriptors are revalidated immediately before the
            // source -> service -> operation admission sequence.
            try target.validate(source: source)
            try liveGate.admitCommit(body)
        } catch {
            condition.lock()
            if error as? ProjectFileWriteLiveOwnerGateError == .operationRefused {
                state = .operationRefused
            } else {
                state = .poisoned
            }
            condition.unlock()
            throw error
        }
        succeeded = true
    }

    /// Joins any admission that started before invalidation. This keeps the
    /// synchronous coordinator accessor and operation owner alive until an
    /// escaped concurrent call has returned, without allowing a later call.
    func takeVerifiedCleanup() -> ProjectFileWriteVerifiedCleanupProof? {
        condition.lock(); defer { condition.unlock() }
        guard state == .invalidated, activeUses == 0, admissionSucceeded else { return nil }
        let proof = verifiedCleanupProof; verifiedCleanupProof = nil; return proof
    }

    func invalidateAndClassify() -> Completion {
        condition.lock()
        while activeUses > 0 { condition.wait() }
        let completion: Completion
        switch state {
        case .active, .observed: completion = .unused
        case .operationRefused: completion = .operationRefused
        case .admitted: completion = .admitted
        case .observing, .using, .poisoned, .invalidated:
            completion = admissionSucceeded
                ? .poisonedAfterAdmission : .poisonedBeforeAdmission
        }
        state = .invalidated
        condition.broadcast()
        condition.unlock()
        return completion
    }
}

actor ProjectFileWriteAccessOwner: ProjectFileWriteAccessRetaining {
    private var resources: ProjectFileWriteAccessResources?
    private let service: ProjectAccessService
    private let accessID: UUID
    private let retentionReleaseCheckpoint: @Sendable () async -> Void
    private var claimed = false
    private var claimGeneration: UUID?
    private var operationGeneration: UUID?
    private var operationBorrowCreated = false
    private var deferServiceRetentionRelease = false
    private var localCleanupFinished = false
    private var serviceRetentionReleased = false
    private var serviceRetentionReleaseTask: Task<Void, Never>?
    private var activeBorrows: Set<UUID> = []
    private var closeRequested = false
    private var cleanupTask: Task<Void, Never>?
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []

    fileprivate init(
        resources: ProjectFileWriteAccessResources,
        retentionReleaseCheckpoint: @escaping @Sendable () async -> Void
    ) {
        self.resources = resources
        service = resources.service
        accessID = resources.liveToken.accessID
        self.retentionReleaseCheckpoint = retentionReleaseCheckpoint
    }

    func validateUnclaimed() async throws { try await validate(claimGeneration: nil, borrowID: nil) }
    func validateClaim(_ generation: UUID) async throws {
        try await validate(claimGeneration: generation, borrowID: nil)
    }
    func validateBorrow(id: UUID, claimGeneration generation: UUID) async throws {
        try await validate(claimGeneration: generation, borrowID: id)
    }

    func validateOperation(operationGeneration expectedOperation: UUID,
                           claimGeneration expectedClaim: UUID) async throws {
        guard operationGeneration == expectedOperation else {
            throw ProjectFileWriteAccessError.closed
        }
        try await validateClaim(expectedClaim)
        guard operationGeneration == expectedOperation else {
            throw ProjectFileWriteAccessError.closed
        }
    }

    private func validate(claimGeneration expectedGeneration: UUID?, borrowID: UUID?) async throws {
        guard let resources, !closeRequested else { throw ProjectFileWriteAccessError.closed }
        if let expectedGeneration {
            guard claimed, claimGeneration == expectedGeneration else {
                throw ProjectFileWriteAccessError.closed
            }
            if let borrowID, !activeBorrows.contains(borrowID) {
                throw ProjectFileWriteAccessError.closed
            }
        } else {
            guard !claimed else { throw ProjectFileWriteAccessError.closed }
        }
        try Task.checkCancellation()
        try await resources.authorization.validatePostMintSourceOwner()
        try await resources.service.validateFileWriteAccess(token: resources.liveToken,
                                                             child: resources.child)
        try resources.target.validate(source: resources.key.context.source)
        try await resources.authorization.validatePostMintSourceOwner()
        try await resources.service.validateFileWriteAccess(token: resources.liveToken,
                                                             child: resources.child)
        guard self.resources === resources, !closeRequested,
              self.claimGeneration == expectedGeneration || expectedGeneration == nil else {
            throw ProjectFileWriteAccessError.closed
        }
        if let borrowID, !activeBorrows.contains(borrowID) {
            throw ProjectFileWriteAccessError.closed
        }
        try Task.checkCancellation()
    }

    func makeOperation(
        expecting expectedKey: ProjectFileWriteAccessKey,
        terminalCapturedCheckpoint: @escaping @Sendable () async -> Void
    ) async throws -> ProjectFileWriteOperation {
        try await validateUnclaimed()
        guard let resources, resources.key == expectedKey,
              !claimed, !closeRequested, cleanupTask == nil else {
            throw ProjectFileWriteOperationError.staleOperation
        }
        try Task.checkCancellation()
        let operationOwner = try resources.mint.transferOperationOwner(expecting: expectedKey)
        let claim = UUID(), operation = UUID()
        claimed = true
        claimGeneration = claim
        operationGeneration = operation
        deferServiceRetentionRelease = true
        let access = ProjectFileWriteTransferredAccess(
            key: resources.key, claimGeneration: claim,
            operationGeneration: operation, owner: self)
        do {
            return try operationOwner.seal(
                access: access, generation: operation,
                terminalCapturedCheckpoint: terminalCapturedCheckpoint)
        } catch {
            closeRequested = true
            await beginCleanup()
            // Transfer construction failure owns no published operation. Preserve
            // the same local -> S1a -> service release order as a real operation.
            operationOwner.releaseUnsealed()
            _ = await releaseOperationRetention(operationGeneration: operation)
            throw error
        }
    }

    func borrowForOperation(operationGeneration expectedOperation: UUID,
                            claimGeneration expectedClaim: UUID) async throws
        -> ProjectFileWriteOperationBorrow {
        try await validateOperation(
            operationGeneration: expectedOperation, claimGeneration: expectedClaim)
        guard let resources, operationGeneration == expectedOperation,
              claimGeneration == expectedClaim, !operationBorrowCreated,
              !closeRequested else { throw ProjectFileWriteAccessError.closed }
        operationBorrowCreated = true
        let id = UUID()
        activeBorrows.insert(id)
        let borrow = ProjectFileWriteAccessBorrow(
            key: resources.key,
            parentDescriptor: resources.target.parentDescriptor,
            fileDescriptor: resources.target.fileDescriptor,
            id: id, claimGeneration: expectedClaim, owner: self)
        return ProjectFileWriteOperationBorrow(
            borrow: borrow, target: resources.target, projectGrant: resources.projectGrant,
            source: resources.key.context.source,
            sourceLiveness: resources.mint.sourceLiveness,
            serviceLiveness: resources.liveToken.serviceLiveness)
    }

    @discardableResult
    func closeIfUnclaimed() async -> Bool {
        guard !claimed, !closeRequested else { return false }
        closeRequested = true
        await beginCleanup()
        return true
    }

    func closeOperationAfterDrain(operationGeneration expectedOperation: UUID,
                                  claimGeneration expectedClaim: UUID) async -> Bool {
        guard operationGeneration == expectedOperation,
              claimGeneration == expectedClaim else { return false }
        closeRequested = true
        if activeBorrows.isEmpty {
            await beginCleanup()
            return localCleanupFinished
        }
        await withCheckedContinuation { closeWaiters.append($0) }
        return localCleanupFinished
    }

    func requestOperationClose(operationGeneration expectedOperation: UUID,
                               claimGeneration expectedClaim: UUID) async {
        guard operationGeneration == expectedOperation,
              claimGeneration == expectedClaim else { return }
        closeRequested = true
        if activeBorrows.isEmpty { await beginCleanup() }
    }

    func releaseOperationRetention(operationGeneration expectedOperation: UUID) async -> Bool {
        guard operationGeneration == expectedOperation,
              deferServiceRetentionRelease, localCleanupFinished,
              !serviceRetentionReleased else { return false }
        await releaseServiceRetentionIfNeeded()
        return serviceRetentionReleased
    }

    func finishBorrow(id: UUID, claimGeneration generation: UUID) async {
        guard claimed, claimGeneration == generation, activeBorrows.remove(id) != nil else { return }
        if closeRequested, activeBorrows.isEmpty { await beginCleanup() }
    }

    private func beginCleanup() async {
        if cleanupTask == nil {
            guard closeRequested, activeBorrows.isEmpty, let resources else { return }
            self.resources = nil
            let box = CleanupBox(resources)
            cleanupTask = Task {
                box.resources?.closeLocalResources()
                if let child = box.resources?.child { await child.close() }
                // Local scope, descriptors, authorization and Mint leave before
                // either normal or operation-mode service retention is removed.
                box.resources = nil
            }
        }
        await cleanupTask?.value
        await finishCleanupIfNeeded()
    }

    private func finishCleanupIfNeeded() async {
        if !localCleanupFinished { localCleanupFinished = true }
        if !deferServiceRetentionRelease {
            await releaseServiceRetentionIfNeeded()
        }
        guard localCleanupFinished,
              deferServiceRetentionRelease || serviceRetentionReleased else { return }
        let waiters = closeWaiters
        closeWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func releaseServiceRetentionIfNeeded() async {
        guard !serviceRetentionReleased else { return }
        let task: Task<Void, Never>
        if let serviceRetentionReleaseTask {
            task = serviceRetentionReleaseTask
        } else {
            let checkpoint = retentionReleaseCheckpoint
            let service = service
            let accessID = accessID
            let created = Task {
                await checkpoint()
                await service.releaseRetainedFileWriteAccess(id: accessID)
            }
            serviceRetentionReleaseTask = created
            task = created
        }
        await task.value
        serviceRetentionReleased = true
    }

    private final class CleanupBox: @unchecked Sendable {
        var resources: ProjectFileWriteAccessResources?
        init(_ resources: ProjectFileWriteAccessResources) { self.resources = resources }
    }
}

private final class ProjectFileWriteAccessResources: @unchecked Sendable {
    let key: ProjectFileWriteAccessKey
    let mint: ProjectFileWriteAuthorization.Mint
    let authorization: ProjectFileWriteAuthorization
    let liveToken: ProjectFileWriteAccessLiveToken
    let child: any ProjectReaderRootLease
    let target: ProjectFileWriteAccessTarget
    let projectGrant: ProjectFileWriteProjectGrant
    let service: ProjectAccessService
    private let lock = NSLock()
    private var locallyClosed = false

    init(key: ProjectFileWriteAccessKey, mint: ProjectFileWriteAuthorization.Mint,
         authorization: ProjectFileWriteAuthorization, liveToken: ProjectFileWriteAccessLiveToken,
         child: any ProjectReaderRootLease, target: ProjectFileWriteAccessTarget,
         projectGrant: ProjectFileWriteProjectGrant, service: ProjectAccessService) {
        self.key = key; self.mint = mint; self.authorization = authorization
        self.liveToken = liveToken; self.child = child; self.target = target
        self.projectGrant = projectGrant; self.service = service
    }

    func closeLocalResources() {
        lock.lock()
        guard !locallyClosed else { lock.unlock(); return }
        locallyClosed = true; lock.unlock()
        target.close(); projectGrant.close()
    }

    deinit { closeLocalResources() }
}

struct ProjectFileWriteAccessAdmission: Sendable {
    let liveToken: ProjectFileWriteAccessLiveToken
    let child: any ProjectReaderRootLease
    let target: ProjectFileWriteAccessTarget
    let projectGrant: ProjectFileWriteProjectGrant
}

extension ProjectAccessService {
    func beginFileWriteSelection(authorization: ProjectFileWriteAuthorization) async throws
        -> ProjectFileWriteSelectionRequest {
        let claimID = try beginFileWriteSelectionClaim(context: authorization.context)
        do {
            let mint = try await authorization.claimMint()
            let key = ProjectFileWriteSelectionKey(authorizationID: authorization.id,
                                                   requestID: UUID(), generation: UUID())
            let storage = ProjectFileWriteSelectionStorage(serviceID: fileWriteServiceID,
                key: key, authorization: authorization, mint: mint, service: self)
            do {
                try registerFileWriteSelection(storage, claimID: claimID)
            } catch {
                // Release the claimed envelope before removing the recovery
                // marker; quiescence can never precede this exact release.
                storage.claimRecoveryCancellation()?.release()
                throw error
            }
            return ProjectFileWriteSelectionRequest(key: key, storage: storage)
        } catch {
            finishFileWriteSelectionClaim(id: claimID)
            throw error
        }
    }

    func fileWriteLease(selection: ProjectFileWriteSelectionCallback) async throws
        -> ProjectFileWriteAccessLease {
        try await fileWriteLease(selection: selection, retentionReleaseCheckpoint: {})
    }

    func fileWriteLease(
        selection: ProjectFileWriteSelectionCallback,
        retentionReleaseCheckpoint: @escaping @Sendable () async -> Void
    ) async throws -> ProjectFileWriteAccessLease {
        let payload = try selection.claim(serviceID: fileWriteServiceID)
        let accessID = try transitionFileWriteSelectionToAdmission(payload.selection)
        let permit = ProjectFileWriteAccessAdmissionPermit(payload: payload)
        // On failure the full S0 reservation is retained until scope,
        // descriptors and the registered child have unwound.
        defer { withExtendedLifetime(payload) {} }
        let context = payload.mint.context
        var admission: ProjectFileWriteAccessAdmission?
        do {
            try await payload.authorization.validatePostMintSourceOwner()
            let admitted = try await prepareFileWriteAccess(payload: payload,
                                                            accessID: accessID,
                                                            permit: permit)
            admission = admitted
            try await payload.authorization.validatePostMintSourceOwner()
            try await validateFileWriteAccess(token: admitted.liveToken, child: admitted.child)
            try admitted.target.validate(source: context.source)
            let key = ProjectFileWriteAccessKey(authorizationID: payload.authorization.id,
                context: context, attemptKey: payload.mint.key,
                profileEpoch: admitted.liveToken.profileEpoch,
                rootEpoch: admitted.liveToken.rootEpoch,
                rawPath: context.source.relativePath,
                leaf: admitted.target.leaf,
                oldSourceIdentity: context.source.fileIdentity,
                selectedParentIdentity: admitted.target.parentIdentity,
                selectedFileIdentity: admitted.target.fileIdentity)
            let resources = ProjectFileWriteAccessResources(key: key, mint: payload.mint,
                authorization: payload.authorization, liveToken: admitted.liveToken,
                child: admitted.child, target: admitted.target,
                projectGrant: admitted.projectGrant,
                service: self)
            let owner = ProjectFileWriteAccessOwner(
                resources: resources,
                retentionReleaseCheckpoint: retentionReleaseCheckpoint)
            try retainFileWriteAccess(owner, id: admitted.liveToken.accessID)
            admission = nil
            return ProjectFileWriteAccessLease(key: key, owner: owner)
        } catch {
            admission?.target.close(); admission?.projectGrant.close()
            if let child = admission?.child { await child.close() }
            releaseUnadmittedFileWriteOperation(id: accessID)
            throw error
        }
    }
}

extension ProjectAccessService: ProjectFileWriteAccessServing {}
