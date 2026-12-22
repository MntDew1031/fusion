import Foundation

/// A captured credential admission carries no native project, tool or approval authority.
struct NativeChatGPTRunAdmission: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let id: UUID
    let identity: NativeChatGPTAccountIdentity
    let model: NativeCodexModel
    let reasoningEffort: String?
    fileprivate let generation: UUID
    fileprivate let epoch: UUID
    fileprivate let validUntil: Date
    var description: String { "NativeChatGPTRunAdmission([redacted])" }
    var debugDescription: String { description }
}

/// Owns one registration’s protocol work. Its composition owner holds the namespace
/// lease and provides protected persistence until every owned operation has joined.
actor NativeChatGPTAccountSession {
    enum State: Equatable, Sendable {
        case signedOut, authorizing, ready, refreshing, refreshUncertain, authorizationRequired, revoking, cleanupIncomplete
        case retiring, retired
    }
    enum Opening: Sendable, Equatable { case newRegistration, restore, reauthorize }
    private enum Persistence: Sendable {
        case protected(UUID, String, NativeChatGPTCredentialVault)
        #if DEBUG && !FUSION_RELEASE_BUILD
        case fixture(@Sendable (NativeChatGPTCredentials?) throws -> Void)
        #endif
    }
    private(set) var state: State = .signedOut
    private let client: NativeChatGPTProtocolClient
    private let catalog: NativeChatGPTCatalogClient
    private let persistence: Persistence
    private let ownershipCheck: @Sendable () throws -> Void
    private let now: @Sendable () -> Date
    private var journal: NativeChatGPTCredentialRecord?
    private var boundIdentity: NativeChatGPTAccountIdentity?
    var reauthorizationIdentity: NativeChatGPTAccountIdentity? { boundIdentity }
    var hasKnownSignOutAuthority: Bool { credentials != nil && !lostRotation }
    private var authorizationAvailable = false
    private var authorizationAttemptID: UUID?
    private var timedOutAttemptID: UUID?
    private var authorizationWriteAttempted = false
    private var retiredRetryAttemptID: UUID?
    private var unpersistedReplacement = false
    private var replacementRequiresRevocation = false
    private var attempt: NativeChatGPTAuthorizationAttempt?
    private var credentials: NativeChatGPTCredentials?
    private var generation = UUID()
    private var epoch = UUID()
    private var catalogIntent = UUID()
    private var catalogTasks: [UUID: Task<[NativeCodexModel], Error>] = [:]
    private struct PendingOperation {
        let id: UUID
        let task: Task<NativeChatGPTCredentials, Error>
        let authorizationCancellation: NativeRuntimeCancellationToken?
        var rotationPublicationAttempted = false
    }
    private var pending: PendingOperation?
    private var admissions: [UUID: NativeChatGPTRunAdmission] = [:]
    private var running: Set<UUID> = []
    private var launchCredentials: [UUID: NativeChatGPTLaunchCredential] = [:]
    private var lostRotation = false

    init(client: NativeChatGPTProtocolClient, catalog: NativeChatGPTCatalogClient,
         registrationID: UUID, hostID: String, vault: NativeChatGPTCredentialVault, opening: Opening,
         checkOwnership: @escaping @Sendable () throws -> Void,
         now: @escaping @Sendable () -> Date = { Date() }) throws {
        self.client = client; self.catalog = catalog; self.now = now; self.ownershipCheck = checkOwnership
        self.persistence = .protected(registrationID, hostID, vault)
        _ = try NativeChatGPTCredentialRecord(authorizationPending: registrationID, hostID: hostID)
        try checkOwnership()
        let stored = try vault.load(registrationID: registrationID, expectedHostID: hostID)
        try checkOwnership()
        if opening == .newRegistration {
            guard stored == nil else { throw NativeChatGPTSessionError.alreadyActive }
            authorizationAvailable = true
        } else if let stored {
            journal = stored; boundIdentity = stored.identity; epoch = stored.epoch
            if opening == .reauthorize {
                credentials = try stored.credentialsForReauthorization()
                guard boundIdentity != nil else { throw NativeChatGPTSessionError.unavailable }
                authorizationAvailable = true
                return
            }
            switch stored.phase {
            case .authorizationRequired: credentials = try stored.credentialsForReauthorization(); state = .authorizationRequired
            case .reauthorizationPending: lostRotation = true; state = .cleanupIncomplete
            case .ready: credentials = try stored.restoreReadyCredentials(); state = .ready
            case .authorizationPending: lostRotation = true; state = .cleanupIncomplete
            case .rotationPending: lostRotation = true; state = .refreshUncertain
            case .revocationPending: credentials = try stored.credentialsForRevocation(); state = .cleanupIncomplete
            }
        } else {
            guard opening != .reauthorize else { throw NativeChatGPTSessionError.unavailable }
            state = .authorizationRequired
        }
    }

    #if DEBUG && !FUSION_RELEASE_BUILD
    /// Legacy protocol fixtures only. Production owners must use the protected initializer above.
    init(fixtureClient client: NativeChatGPTProtocolClient, catalog: NativeChatGPTCatalogClient,
         persist: @escaping @Sendable (NativeChatGPTCredentials?) throws -> Void,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.client = client; self.catalog = catalog; self.persistence = .fixture(persist); self.now = now
        self.ownershipCheck = {}; authorizationAvailable = true
    }
    #endif

    func begin(_ value: NativeChatGPTAuthorizationAttempt) throws -> URL {
        try Task.checkCancellation()
        try checkCurrentOwner()
        guard authorizationAvailable, state == .signedOut, pending == nil, running.isEmpty else { throw NativeChatGPTSessionError.alreadyActive }
        if case let .protected(_, hostID, _) = persistence {
            guard value.hostID.utf8.elementsEqual(hostID.utf8),
                  boundIdentity == nil || value.expectedIdentity == boundIdentity else { throw NativeChatGPTSessionError.unavailable }
        }
        let url = try value.authorizationURL()
        generation = UUID(); attempt = value; state = .authorizing
        authorizationAttemptID = generation
        return url
    }

    func markAuthorizationTimedOut() {
        guard isProtected, state == .authorizing, authorizationAvailable,
              !authorizationWriteAttempted, let authorizationAttemptID else { return }
        timedOutAttemptID = authorizationAttemptID
    }

    func takeRetiredPreExchangeRetryAttempt() -> UUID? {
        guard state == .retired else { return nil }
        let value = retiredRetryAttemptID; retiredRetryAttemptID = nil
        return value
    }

    func complete(callback: URL) async throws -> NativeChatGPTAccountIdentity {
        try Task.checkCancellation()
        try checkCurrentOwner()
        guard state == .authorizing, pending == nil, var owned = attempt else { throw NativeChatGPTSessionError.unavailable }
        let code: NativeChatGPTAuthorizationCode
        do { code = try owned.consumeCallback(callback, now: now()) }
        catch {
            attempt = owned.isConsumed ? nil : owned
            state = owned.isConsumed ? .signedOut : .authorizing
            throw error
        }
        attempt = nil
        let cancellation = NativeRuntimeCancellationToken()
        let id = UUID(), owner = generation, client = client
        authorizationWriteAttempted = true
        do { try writeAuthorizationPending(id) }
        catch { state = .cleanupIncomplete; throw NativeChatGPTSessionError.cleanupIncomplete }
        let check = ownershipCheck
        let task = Task {
            try check()
            return try await client.exchange(code, cancellation: cancellation, beforeTokenOperation: check)
        }
        pending = .init(id: id, task: task, authorizationCancellation: cancellation)
        do {
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: { cancellation.cancel() }
            guard generation == owner, pending?.id == id else { throw NativeChatGPTSessionError.staleOperation }
            try retain(result); pending = nil
            guard state == .authorizing else { throw NativeChatGPTSessionError.staleOperation }
            guard !cancellation.isCancelled, !Task.isCancelled else {
                state = .cleanupIncomplete
                try writePending(.revocationPending, credentials: result, operationID: UUID())
                throw CancellationError()
            }
            do { try writeReady(result) } catch { state = .cleanupIncomplete; throw NativeChatGPTSessionError.cleanupIncomplete }
            state = .ready
            return result.identity
        } catch {
            if generation == owner, pending?.id == id {
                pending = nil
                lostRotation = (error as? NativeChatGPTSessionError) == .tokenOutcomeUnknown
                state = lostRotation || isProtected ? .cleanupIncomplete : .signedOut
            }
            throw error
        }
    }

    func models() async throws -> [NativeCodexModel] {
        try checkCurrentOwner()
        guard state == .ready, let credentials, credentials.expiresAt > now() else { throw NativeChatGPTSessionError.unavailable }
        let owner = generation, tokenEpoch = epoch, intent = UUID()
        catalogIntent = intent
        let catalog = catalog
        let task = Task { try await catalog.models(accessToken: credentials.accessToken) }
        catalogTasks[intent] = task
        defer { catalogTasks.removeValue(forKey: intent) }
        let values = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        try Task.checkCancellation()
        try checkCurrentOwner()
        guard state == .ready, generation == owner, epoch == tokenEpoch, catalogIntent == intent,
              credentials.expiresAt > now() else { throw NativeChatGPTSessionError.staleOperation }
        return values
    }

    func prepareRun(modelID: String, reasoningEffort: String? = nil, minimumValidity: TimeInterval) async throws -> NativeChatGPTRunAdmission {
        try checkCurrentOwner()
        guard minimumValidity.isFinite, (1...1800).contains(minimumValidity) else { throw NativeChatGPTSessionError.unavailable }
        let owner = generation, tokenEpoch = epoch
        let models = try await models()
        try checkCurrentOwner()
        guard state == .ready, generation == owner, epoch == tokenEpoch, let credentials,
              let model = models.first(where: { $0.id.utf8.elementsEqual(modelID.utf8) }),
              reasoningEffort.map({ model.supports(reasoningEffort: $0) }) ?? true,
              credentials.expiresAt > now().addingTimeInterval(minimumValidity) else { throw NativeChatGPTSessionError.unavailable }
        let admission = NativeChatGPTRunAdmission(id: UUID(), identity: credentials.identity, model: model, reasoningEffort: reasoningEffort,
            generation: owner, epoch: tokenEpoch, validUntil: credentials.expiresAt.addingTimeInterval(-minimumValidity))
        admissions[admission.id] = admission
        return admission
    }

    /// Called exactly once at child construction. No token is returned for a stale admission.
    func consume(_ admission: NativeChatGPTRunAdmission) throws -> String {
        try checkCurrentOwner()
        guard let owned = admissions.removeValue(forKey: admission.id), state == .ready,
              owned.generation == generation, owned.epoch == epoch, owned.validUntil > now(),
              let credentials, owned.identity == credentials.identity else { throw NativeChatGPTSessionError.staleOperation }
        running.insert(owned.id)
        return credentials.accessToken
    }

    func settle(_ id: UUID, confirmed: Bool) {
        admissions.removeValue(forKey: id)
        guard running.contains(id) else { return }
        launchCredentials.removeValue(forKey: id)?.revoke()
        if confirmed { running.remove(id) }
        else {
            if state != .revoking, state != .retiring { state = .cleanupIncomplete }
            admissions.removeAll()
            launchCredentials.values.forEach { $0.revoke() }
        }
    }

    /// A typed provider rejection removes restart authority as well as the live Send ticket.
    func authenticationRejected() {
        guard state == .ready, let credentials else { return }
        state = .authorizationRequired; admissions.removeAll()
        launchCredentials.values.forEach { $0.revoke() }
        do { try writePending(.authorizationRequired, credentials: credentials, operationID: UUID()) }
        catch { state = .cleanupIncomplete }
    }

    /// Explicit expiry-triggered renewal only; no guessed early-refresh scheduling.
    func refresh() async throws {
        try Task.checkCancellation()
        try checkCurrentOwner()
        guard running.isEmpty, let credentials else { throw NativeChatGPTSessionError.unavailable }
        if state == .ready, credentials.expiresAt > now() { return }
        let operation: PendingOperation
        if state == .refreshing, let pending { operation = pending }
        else {
            guard state == .ready, credentials.expiresAt <= now() else { throw NativeChatGPTSessionError.unavailable }
            admissions.removeAll(); catalogIntent = UUID(); state = .refreshing
            launchCredentials.values.forEach { $0.revoke() }
            let id = UUID(), client = client, check = ownershipCheck, owner = generation
            operation = .init(id: id, task: Task {
                try check()
                return try await client.refresh(credentials, beforeTokenOperation: {
                    try await self.prepareRefreshTokenOperation(id: id, owner: owner, credentials: credentials)
                })
            }, authorizationCancellation: nil)
            pending = operation
        }
        let owner = generation
        do {
            let result = try await operation.task.value
            guard generation == owner else { throw NativeChatGPTSessionError.staleOperation }
            if pending?.id == operation.id {
                try retain(result); pending = nil
                guard state == .refreshing else { throw NativeChatGPTSessionError.staleOperation }
                do { try writeReady(result) } catch { state = .cleanupIncomplete; throw NativeChatGPTSessionError.cleanupIncomplete }
                state = .ready
            } else if state != .ready { throw NativeChatGPTSessionError.staleOperation }
            try Task.checkCancellation()
        } catch {
            if generation == owner, pending?.id == operation.id {
                let publicationAttempted = pending?.rotationPublicationAttempted != false
                pending = nil
                if (error as? NativeChatGPTSessionError) == .tokenOutcomeUnknown {
                    lostRotation = true; state = .refreshUncertain
                } else if (error as? NativeChatGPTSessionError) == .tokenRejected {
                    state = .authorizationRequired
                    do { try writePending(.authorizationRequired, credentials: credentials, operationID: UUID()) }
                    catch { state = .cleanupIncomplete }
                }
                else if !publicationAttempted, state == .refreshing {
                    try checkCurrentOwner()
                    state = .ready
                }
                else { state = isProtected ? .cleanupIncomplete : .ready }
            }
            throw error
        }
    }

    private func prepareRefreshTokenOperation(id: UUID, owner: UUID, credentials: NativeChatGPTCredentials) throws {
        try Task.checkCancellation()
        guard generation == owner, state == .refreshing, pending?.id == id,
              pending?.rotationPublicationAttempted == false else { throw NativeChatGPTSessionError.staleOperation }
        try checkCurrentOwner()
        // A failed save/readback may have published the marker; only this operation's proof permits preflight recovery.
        pending?.rotationPublicationAttempted = true
        do { try writePending(.rotationPending, credentials: credentials, operationID: id) }
        catch { state = .cleanupIncomplete; throw NativeChatGPTSessionError.cleanupIncomplete }
        try checkCurrentOwner()
    }

    /// Explicit OAuth sign-out only. Runtime retirement uses retire(), never this method.
    func disconnect() async throws {
        _ = try await stopOwnedWork(as: .revoking)
        guard running.isEmpty, !lostRotation else { state = .cleanupIncomplete; throw NativeChatGPTSessionError.cleanupIncomplete }
        let owner = generation
        do {
            try checkCurrentOwner()
            if let credentials {
                try writePending(.revocationPending, credentials: credentials, operationID: UUID())
                try await client.revoke(credentials, beforeTokenOperation: ownershipCheck)
                guard generation == owner, state == .revoking else { throw NativeChatGPTSessionError.staleOperation }
            }
            try removePersisted()
            self.credentials = nil; epoch = UUID(); state = .signedOut
        } catch {
            if generation == owner { state = .cleanupIncomplete }
            throw NativeChatGPTSessionError.cleanupIncomplete
        }
    }

    /// Retires runtime ownership while retaining protected restart state. No revoke or deletion.
    func retire() async throws {
        let retryAttempt = state == .authorizing ? timedOutAttemptID : nil
        let receivedReplacement = try await stopOwnedWork(as: .retiring)
        guard running.isEmpty else { state = .cleanupIncomplete; throw NativeChatGPTSessionError.cleanupIncomplete }
        if receivedReplacement || unpersistedReplacement, let credentials {
            do {
                if replacementRequiresRevocation {
                    try writePending(.revocationPending, credentials: credentials, operationID: UUID())
                } else { try writeReady(credentials) }
            } catch { state = .cleanupIncomplete; throw NativeChatGPTSessionError.cleanupIncomplete }
        }
        // An uncertain pending marker remains blocked on restart; retired means local work joined.
        if let retryAttempt, retryAttempt == authorizationAttemptID, isProtected, authorizationAvailable,
           !authorizationWriteAttempted, !receivedReplacement, !unpersistedReplacement,
           !replacementRequiresRevocation, !lostRotation, journal == nil, boundIdentity == nil,
           credentials == nil, pending == nil, running.isEmpty, admissions.isEmpty,
           catalogTasks.isEmpty, launchCredentials.isEmpty {
            retiredRetryAttemptID = retryAttempt
        }
        state = .retired
    }

    private func stopOwnedWork(as stopping: State) async throws -> Bool {
        guard state != .revoking, state != .retiring, state != .retired else { throw NativeChatGPTSessionError.unavailable }
        generation = UUID(); catalogIntent = UUID(); attempt = nil; admissions.removeAll(); state = stopping
        launchCredentials.values.forEach { $0.revoke() }
        let owner = generation
        let catalogs = Array(catalogTasks.values)
        catalogs.forEach { $0.cancel() }
        for task in catalogs { _ = await task.result }
        guard generation == owner, state == stopping else { throw NativeChatGPTSessionError.staleOperation }
        var receivedReplacement = false
        if let operation = pending {
            do {
                let result = try await operation.task.value
                guard generation == owner, state == stopping else { throw NativeChatGPTSessionError.staleOperation }
                try retain(result); receivedReplacement = true
                // The completion waiter may have lost its generation to this drain. Its
                // cancellation still determines whether the joined sign-in may restore ready.
                if operation.authorizationCancellation?.isCancelled == true {
                    replacementRequiresRevocation = true
                }
            } catch {
                guard generation == owner, state == stopping else { throw NativeChatGPTSessionError.staleOperation }
                lostRotation = (error as? NativeChatGPTSessionError) == .tokenOutcomeUnknown
            }
            pending = nil
        }
        return receivedReplacement
    }

    private var isProtected: Bool {
        if case .protected = persistence { return true }
        return false
    }

    private func checkCurrentOwner() throws {
        do { try ownershipCheck() }
        catch {
            admissions.removeAll(); launchCredentials.values.forEach { $0.revoke() }
            if state != .revoking, state != .retiring, state != .retired { state = .cleanupIncomplete }
            throw NativeChatGPTSessionError.unavailable
        }
    }

    private func retain(_ value: NativeChatGPTCredentials) throws {
        guard boundIdentity == nil || boundIdentity == value.identity else {
            state = .cleanupIncomplete
            throw NativeChatGPTSessionError.staleOperation
        }
        boundIdentity = value.identity; credentials = value; unpersistedReplacement = true
    }

    private func writeAuthorizationPending(_ operationID: UUID) throws {
        try checkCurrentOwner()
        switch persistence {
        case let .protected(registrationID, hostID, vault):
            authorizationAvailable = false
            let value: NativeChatGPTCredentialRecord
            if let credentials, boundIdentity != nil {
                value = try NativeChatGPTCredentialRecord(registrationID: registrationID, hostID: hostID, credentials: credentials,
                    epoch: epoch).markPending(.reauthorizationPending, operationID: operationID)
            } else {
                value = try NativeChatGPTCredentialRecord(authorizationPending: registrationID, hostID: hostID, operationID: operationID)
            }
            try vault.save(value)
            try checkCurrentOwner()
            journal = value
            unpersistedReplacement = false
        #if DEBUG && !FUSION_RELEASE_BUILD
        case .fixture: break
        #endif
        }
    }

    private func writePending(_ phase: NativeChatGPTCredentialRecord.Phase,
                              credentials: NativeChatGPTCredentials, operationID: UUID) throws {
        if phase == .revocationPending { replacementRequiresRevocation = true }
        try checkCurrentOwner()
        switch persistence {
        case let .protected(registrationID, hostID, vault):
            let value = try NativeChatGPTCredentialRecord(registrationID: registrationID, hostID: hostID,
                credentials: credentials, epoch: epoch).markPending(phase, operationID: operationID)
            try checkCurrentOwner()
            try vault.save(value)
            try checkCurrentOwner()
            journal = value
            if phase == .revocationPending { unpersistedReplacement = false }
        #if DEBUG && !FUSION_RELEASE_BUILD
        case .fixture: break
        #endif
        }
    }

    private func writeReady(_ credentials: NativeChatGPTCredentials) throws {
        try checkCurrentOwner()
        switch persistence {
        case let .protected(registrationID, hostID, vault):
            let value = try NativeChatGPTCredentialRecord(registrationID: registrationID, hostID: hostID, credentials: credentials)
            try checkCurrentOwner()
            try vault.save(value)
            try checkCurrentOwner()
            journal = value; epoch = value.epoch
            unpersistedReplacement = false
        #if DEBUG && !FUSION_RELEASE_BUILD
        case let .fixture(persist): try persist(credentials); epoch = UUID(); unpersistedReplacement = false
        #endif
        }
    }

    private func removePersisted() throws {
        try checkCurrentOwner()
        switch persistence {
        case let .protected(registrationID, hostID, vault):
            try vault.remove(registrationID: registrationID, expectedHostID: hostID, expectedIdentity: journal?.identity)
            try checkCurrentOwner()
            journal = nil
        #if DEBUG && !FUSION_RELEASE_BUILD
        case let .fixture(persist): try persist(nil)
        #endif
        }
    }

}

/// A single child launch captured from the account owner's current admission.
final class NativeChatGPTLaunchCredential: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private let lock = NSLock()
    private var accessToken: String?
    private let validUntil: Date
    private let now: @Sendable () -> Date
    private let checkOwnership: @Sendable () throws -> Void

    fileprivate init(accessToken: String, validUntil: Date, now: @escaping @Sendable () -> Date,
                     checkOwnership: @escaping @Sendable () throws -> Void) throws {
        guard NativeChatGPTCatalogClient.validBearer(accessToken) else {
            throw NativeCodexTransportError.invalidRequest
        }
        self.accessToken = accessToken; self.validUntil = validUntil; self.now = now; self.checkOwnership = checkOwnership
    }

    func takeAccessTokenForSpawn() throws -> String {
        try lock.withLock {
            let token = accessToken
            accessToken = nil
            try checkOwnership()
            guard let token, validUntil > now() else { throw NativeCodexTransportError.invalidRequest }
            return token
        }
    }

    func revoke() { lock.withLock { accessToken = nil } }

    var description: String { "NativeChatGPTLaunchCredential([redacted])" }
    var debugDescription: String { description }
}

extension NativeChatGPTAccountSession {
    /// The caller owns settlement even when child construction subsequently fails.
    func consumeLaunchCredential(_ admission: NativeChatGPTRunAdmission) throws -> NativeChatGPTLaunchCredential {
        let credential = try NativeChatGPTLaunchCredential(accessToken: consume(admission),
            validUntil: admission.validUntil, now: now, checkOwnership: ownershipCheck)
        launchCredentials[admission.id] = credential
        return credential
    }
}
