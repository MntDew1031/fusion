import Darwin
import Foundation

enum NativeChatGPTConnectionError: Error, Equatable {
    case unavailable, changedRegistration, cleanupIncomplete
}

/// Minted only after an explicit, durably recorded registration creation. Copies share one claim.
final class NativeChatGPTNewRegistrationPermit: @unchecked Sendable, CustomStringConvertible {
    private let lock = NSLock()
    private let serviceID: UUID
    private let registrationID: UUID
    private let hostID: String
    private var consumed = false
    private var retryDisabled = false
    private var retryOffered = false
    private var successor: NativeChatGPTNewRegistrationPermit?
    private let priorNamespace: NativeChatGPTNamespaceLease?
    private let priorAttemptID: UUID?
    fileprivate let reauthorization: Bool
    fileprivate init(serviceID: UUID, registrationID: UUID, hostID: String,
                     priorNamespace: NativeChatGPTNamespaceLease? = nil, priorAttemptID: UUID? = nil, reauthorization: Bool = false) {
        self.serviceID = serviceID; self.registrationID = registrationID; self.hostID = hostID
        self.reauthorization = reauthorization
        self.priorNamespace = priorNamespace; self.priorAttemptID = priorAttemptID
    }
    var hasRetry: Bool { lock.withLock { !retryDisabled && successor != nil } }
    func invalidateRetry() { lock.withLock { retryDisabled = true; successor = nil } }
    fileprivate func offerRetry(attemptID: UUID, namespace: NativeChatGPTNamespaceLease) {
        lock.withLock {
            guard consumed, !retryDisabled, !retryOffered else { return }
            retryOffered = true
            successor = .init(serviceID: serviceID, registrationID: registrationID, hostID: hostID,
                              priorNamespace: namespace, priorAttemptID: attemptID)
        }
    }
    fileprivate func takeRetry(serviceID: UUID, registrationID: UUID, hostID: String) throws -> NativeChatGPTNewRegistrationPermit {
        try lock.withLock {
            guard self.serviceID == serviceID, self.registrationID == registrationID,
                  self.hostID.utf8.elementsEqual(hostID.utf8) else { throw NativeChatGPTConnectionError.changedRegistration }
            guard consumed, !retryDisabled, let successor else { throw NativeChatGPTConnectionError.unavailable }
            self.successor = nil
            return successor
        }
    }
    fileprivate func checkRetryNamespace(_ lease: NativeChatGPTNamespaceLease) throws {
        if let priorNamespace {
            guard priorAttemptID != nil else { throw NativeChatGPTConnectionError.unavailable }
            try lease.checkSameNamespace(as: priorNamespace)
        }
    }
    fileprivate func consume(serviceID: UUID, registrationID: UUID, hostID: String) throws -> Bool {
        try lock.withLock {
            guard self.serviceID == serviceID, self.registrationID == registrationID,
                  self.hostID.utf8.elementsEqual(hostID.utf8) else { throw NativeChatGPTConnectionError.changedRegistration }
            guard !consumed else { return false }
            consumed = true
            return true
        }
    }
    var description: String { "NativeChatGPTNewRegistrationPermit([redacted])" }
}

/// Inert composition. Only explicit method calls access the supplied namespace, transport or vault.
/// The caller drains its private Codex store before signOut; ordinary Stop uses account retirement.
struct NativeChatGPTConnectionServices: Sendable {
    struct CreatedRegistration: Sendable {
        let creation: NativeChatGPTRegistrationStore.Creation
        let permit: NativeChatGPTNewRegistrationPermit
    }
    private let serviceID = UUID()
    private let rootURL: URL
    private let transport: any NativeHTTPTransport
    private let vault: NativeChatGPTCredentialVault
    private let now: @Sendable () -> Date

    init(rootURL: URL, transport: any NativeHTTPTransport, vault: NativeChatGPTCredentialVault,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.rootURL = rootURL; self.transport = transport; self.vault = vault; self.now = now
    }

    static func production(rootURL: URL) -> Self {
        Self(rootURL: rootURL, transport: CookieFreeNativeHTTPTransport(),
             vault: NativeChatGPTCredentialVault(backend: SystemNativeChatGPTKeychainBackend()))
    }

    func snapshot() async throws -> NativeChatGPTRegistrationStore.Snapshot? {
        try Task.checkCancellation()
        guard rootURL.isFileURL, rootURL.host == nil || rootURL.host == "",
              rootURL.query == nil, rootURL.fragment == nil else { throw NativeChatGPTConnectionError.unavailable }
        var info = stat()
        if lstat(rootURL.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw NativeChatGPTConnectionError.unavailable
        }
        let lease = try NativeChatGPTNamespaceLease(rootURL: rootURL, createRoot: false)
        let result: Result<NativeChatGPTRegistrationStore.Snapshot?, Error>
        do {
            _ = try NativeSubscriptionRunDirectory.sweep(runsRoot: rootURL.appendingPathComponent("runs", isDirectory: true),
                vendor: .codex)
            let value = try await NativeChatGPTRegistrationStore(lease: lease).load()
            try Task.checkCancellation()
            result = .success(value)
        } catch { result = .failure(error) }
        try Self.release(lease)
        return try result.get()
    }

    func createRegistration() async throws -> CreatedRegistration {
        try Task.checkCancellation()
        let lease = try NativeChatGPTNamespaceLease(rootURL: rootURL)
        let result: Result<NativeChatGPTRegistrationStore.Creation, Error>
        do {
            let value = try await NativeChatGPTRegistrationStore(lease: lease).createRegistration()
            try Task.checkCancellation()
            result = .success(value)
        } catch { result = .failure(error) }
        try Self.release(lease)
        let value = try result.get()
        return CreatedRegistration(creation: value, permit: NativeChatGPTNewRegistrationPermit(
            serviceID: serviceID, registrationID: value.id, hostID: value.hostID))
    }

    /// Explicit Connect grants one identity-bound authorization attempt without replacing the registration.
    func reauthorizationPermit(expectedHostID: String, registrationID: UUID) async throws -> NativeChatGPTNewRegistrationPermit {
        let lease = try NativeChatGPTNamespaceLease(rootURL: rootURL, createRoot: false)
        do {
            let snapshot = try await Self.match(NativeChatGPTRegistrationStore(lease: lease), expectedHostID: expectedHostID, registrationID: registrationID)
            guard snapshot.entry.status == .active else { throw NativeChatGPTConnectionError.unavailable }
            try Task.checkCancellation()
        } catch { try Self.release(lease); throw error }
        try Self.release(lease)
        return NativeChatGPTNewRegistrationPermit(serviceID: serviceID, registrationID: registrationID,
                                                  hostID: expectedHostID, reauthorization: true)
    }

    func acknowledgeUnifiedChatGPT(expectedHostID: String, registrationID: UUID) async throws -> UUID {
        let lease = try NativeChatGPTNamespaceLease(rootURL: rootURL, createRoot: false)
        let original: UUID
        do {
            let metadata = NativeChatGPTRegistrationStore(lease: lease)
            _ = try await Self.match(metadata, expectedHostID: expectedHostID, registrationID: registrationID)
            try Task.checkCancellation()
            original = try await metadata.acknowledgeUnifiedChatGPT(id: registrationID)
            try Task.checkCancellation()
        } catch { try Self.release(lease); throw error }
        try Self.release(lease)
        return original
    }

    func makeAccount(expectedHostID: String, registrationID: UUID,
                     allowNew permit: NativeChatGPTNewRegistrationPermit? = nil) async throws -> any NativeCodexAccountConnecting {
        // Even a failed first factory call consumes authorization permission. Reconnect is restore only.
        let newRegistration = try permit?.consume(serviceID: serviceID, registrationID: registrationID, hostID: expectedHostID) ?? false
        try Task.checkCancellation()
        let lease = try NativeChatGPTNamespaceLease(rootURL: rootURL, createRoot: false)
        do {
            _ = try NativeSubscriptionRunDirectory.sweep(runsRoot: rootURL.appendingPathComponent("runs", isDirectory: true),
                vendor: .codex)
            if newRegistration { try permit?.checkRetryNamespace(lease) }
            let metadata = NativeChatGPTRegistrationStore(lease: lease)
            let snapshot = try await Self.match(metadata, expectedHostID: expectedHostID, registrationID: registrationID)
            let reauthorization = newRegistration && permit?.reauthorization == true
            guard !newRegistration || snapshot.entry.status == (reauthorization ? .active : .pending) else { throw NativeChatGPTConnectionError.changedRegistration }
            try Task.checkCancellation()
            let session = try makeSession(lease: lease, hostID: expectedHostID, registrationID: registrationID,
                                          opening: reauthorization ? .reauthorize : (newRegistration ? .newRegistration : .restore))
            try Task.checkCancellation()
            let owner = NativeChatGPTConnectionOwner(lease: lease, session: session,
                retryPermit: newRegistration ? permit : nil, metadata: metadata, snapshot: snapshot)
            let now = now, rootURL = rootURL
            let expectedIdentity = await session.reauthorizationIdentity
            let authorization: NativeChatGPTCodexAccount.Authorization? = newRegistration ? .init(callback: {
                try owner.checkCurrent()
                return try NativeChatGPTLoopbackCallback(now: now) { redirect in
                    try NativeChatGPTAuthorizationAttempt.make(hostID: expectedHostID, redirectURI: redirect, expectedIdentity: expectedIdentity, now: now())
                }
            }, didAuthorize: {
                try Task.checkCancellation(); try owner.checkCurrent()
                _ = try await metadata.markActive(id: registrationID)
                try Task.checkCancellation(); try owner.checkCurrent()
            }) : nil
            return NativeChatGPTCodexAccount(session: session, checkOwnership: { try owner.checkCurrent() },
                authorization: authorization, retireOwner: { await owner.retire() }, makeLaunch: { id, credential, forbidden in
                    try owner.checkCurrent()
                    let runRoot = rootURL.appendingPathComponent("runs", isDirectory: true)
                        .appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
                    let launch = try NativeCodexAccountLaunch.prepareChatGPT(stateRoot: runRoot,
                        credential: credential, forbiddenRoots: forbidden)
                    do { try owner.checkCurrent(); return launch }
                    catch {
                        if launch.lease.releaseAfterOwnedDrain() != .settled { owner.markUncertain() }
                        throw error
                    }
                })
        } catch { try Self.release(lease); throw error }
    }

    func retryAuthorizationPermit(expectedHostID: String, registrationID: UUID,
                                  after permit: NativeChatGPTNewRegistrationPermit) throws -> NativeChatGPTNewRegistrationPermit {
        try Task.checkCancellation()
        return try permit.takeRetry(serviceID: serviceID, registrationID: registrationID, hostID: expectedHostID)
    }

    /// Explicit OAuth sign-out. Pending initial/rotation outcomes remain blocked and are not called revoked.
    func signOut(expectedHostID: String, registrationID: UUID) async throws {
        try Task.checkCancellation()
        let lease = try NativeChatGPTNamespaceLease(rootURL: rootURL, createRoot: false)
        let metadata = NativeChatGPTRegistrationStore(lease: lease)
        let session: NativeChatGPTAccountSession
        do {
            _ = try await Self.match(metadata, expectedHostID: expectedHostID, registrationID: registrationID)
            try Task.checkCancellation()
            session = try makeSession(lease: lease, hostID: expectedHostID, registrationID: registrationID, opening: .restore)
            // Inspect the one authoritative restore read, not a separate existence probe.
            // Opaque active/pending metadata cannot prove missing credentials were never issued.
            guard await session.hasKnownSignOutAuthority else {
                switch await session.state {
                case .signedOut, .authorizationRequired: throw NativeChatGPTConnectionError.unavailable
                default: throw NativeChatGPTSessionError.cleanupIncomplete
                }
            }
            try Task.checkCancellation()
        } catch { try Self.release(lease); throw error }
        let owner = NativeChatGPTConnectionOwner(lease: lease, session: session)
        let result: Result<Void, Error>
        do {
            try await session.disconnect()
            try Task.checkCancellation(); try owner.checkCurrent()
            _ = try await metadata.markRetired(id: registrationID)
            result = .success(())
        } catch { result = .failure(error) }
        guard await owner.retire() == .settled else { throw NativeChatGPTConnectionError.cleanupIncomplete }
        try result.get()
    }

    private func makeSession(lease: NativeChatGPTNamespaceLease, hostID: String, registrationID: UUID,
                             opening: NativeChatGPTAccountSession.Opening) throws -> NativeChatGPTAccountSession {
        try NativeChatGPTAccountSession(client: NativeChatGPTProtocolClient(transport: transport, now: now),
            catalog: NativeChatGPTCatalogClient(transport: transport), registrationID: registrationID,
            hostID: hostID, vault: vault, opening: opening, checkOwnership: { try lease.checkCurrent() }, now: now)
    }
    private static func match(_ metadata: NativeChatGPTRegistrationStore, expectedHostID: String,
                              registrationID: UUID) async throws -> NativeChatGPTRegistrationStore.Snapshot {
        guard let value = try await metadata.load(), value.entry.id == registrationID,
              value.hostID.utf8.elementsEqual(expectedHostID.utf8), value.entry.status != .retired else {
            throw NativeChatGPTConnectionError.changedRegistration
        }
        return value
    }
    private static func release(_ lease: NativeChatGPTNamespaceLease) throws {
        guard lease.releaseAfterOwnedDrain() == .settled else { throw NativeChatGPTConnectionError.cleanupIncomplete }
    }
}

/// Retains the exact session and namespace until the composed adapter has joined all its other roots.
/// Unknown cleanup intentionally keeps this owner alive; it never unlocks by deinitializing a failed owner.
private final class NativeChatGPTConnectionOwner: @unchecked Sendable {
    private let lock = NSLock()
    private let lease: NativeChatGPTNamespaceLease
    private let session: NativeChatGPTAccountSession
    private let retryPermit: NativeChatGPTNewRegistrationPermit?
    private let metadata: NativeChatGPTRegistrationStore?
    private let snapshot: NativeChatGPTRegistrationStore.Snapshot?
    private var retirement: Task<NativeRuntimeCleanupState, Never>?
    private var uncertain = false
    private var retained: NativeChatGPTConnectionOwner?
    init(lease: NativeChatGPTNamespaceLease, session: NativeChatGPTAccountSession,
         retryPermit: NativeChatGPTNewRegistrationPermit? = nil,
         metadata: NativeChatGPTRegistrationStore? = nil, snapshot: NativeChatGPTRegistrationStore.Snapshot? = nil) {
        self.lease = lease; self.session = session
        self.retryPermit = retryPermit; self.metadata = metadata; self.snapshot = snapshot
        retained = self
    }
    func checkCurrent() throws {
        guard lock.withLock({ !uncertain && retirement == nil }) else { throw NativeChatGPTConnectionError.unavailable }
        try lease.checkCurrent()
    }
    func markUncertain() { lock.withLock { uncertain = true } }
    func retire() async -> NativeRuntimeCleanupState {
        let task = lock.withLock { () -> Task<NativeRuntimeCleanupState, Never> in
            if let retirement { return retirement }
            let task = Task { [self] in
                let result: NativeRuntimeCleanupState
                do {
                    try await session.retire()
                    let retryAttempt = await session.takeRetiredPreExchangeRetryAttempt()
                    if retryAttempt != nil, retryPermit != nil {
                        guard let metadata, let snapshot, snapshot.entry.status == .pending,
                              try await metadata.load() == snapshot else { throw NativeChatGPTConnectionError.changedRegistration }
                        try lease.checkCurrent()
                    }
                    result = lock.withLock { uncertain } ? .ownershipUnknown : lease.releaseAfterOwnedDrain()
                    if result == .settled, let retryAttempt { retryPermit?.offerRetry(attemptID: retryAttempt, namespace: lease) }
                } catch { result = .ownershipUnknown }
                if result == .settled { lock.withLock { retained = nil } }
                return result
            }
            retirement = task
            return task
        }
        return await task.value
    }
}
