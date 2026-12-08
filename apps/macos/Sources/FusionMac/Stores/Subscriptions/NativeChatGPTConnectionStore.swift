import AppKit
import Observation
import SwiftUI

/// Presentation and quit ownership for the Fusion-owned ChatGPT registration.
@MainActor @Observable
final class NativeChatGPTConnectionStore {
    struct Backend: Sendable {
        let snapshot: @Sendable () async throws -> NativeChatGPTRegistrationStore.Snapshot?
        let create: @Sendable () async throws -> NativeChatGPTConnectionServices.CreatedRegistration
        let account: @Sendable (String, UUID, NativeChatGPTNewRegistrationPermit?) async throws -> any NativeCodexAccountConnecting
        let signOut: @Sendable (String, UUID) async throws -> Void
        let acknowledgeMerged: @Sendable (String, UUID) async throws -> UUID
        let reauthorize: @Sendable (String, UUID) async throws -> NativeChatGPTNewRegistrationPermit
        let retryPermit: @Sendable (String, UUID, NativeChatGPTNewRegistrationPermit) throws -> NativeChatGPTNewRegistrationPermit
        init(snapshot: @escaping @Sendable () async throws -> NativeChatGPTRegistrationStore.Snapshot?,
             create: @escaping @Sendable () async throws -> NativeChatGPTConnectionServices.CreatedRegistration,
             account: @escaping @Sendable (String, UUID, NativeChatGPTNewRegistrationPermit?) async throws -> any NativeCodexAccountConnecting,
             signOut: @escaping @Sendable (String, UUID) async throws -> Void,
             acknowledgeMerged: @escaping @Sendable (String, UUID) async throws -> UUID = { _, _ in throw NativeChatGPTConnectionError.unavailable },
             reauthorize: @escaping @Sendable (String, UUID) async throws -> NativeChatGPTNewRegistrationPermit = { _, _ in throw NativeChatGPTConnectionError.unavailable },
             retryPermit: @escaping @Sendable (String, UUID, NativeChatGPTNewRegistrationPermit) throws -> NativeChatGPTNewRegistrationPermit = { _, _, _ in throw NativeChatGPTConnectionError.unavailable }) {
            self.snapshot = snapshot; self.create = create; self.account = account; self.signOut = signOut
            self.retryPermit = retryPermit; self.acknowledgeMerged = acknowledgeMerged; self.reauthorize = reauthorize
        }
        init(_ services: NativeChatGPTConnectionServices) {
            snapshot = { try await services.snapshot() }
            create = { try await services.createRegistration() }
            account = { try await services.makeAccount(expectedHostID: $0, registrationID: $1, allowNew: $2) }
            signOut = { try await services.signOut(expectedHostID: $0, registrationID: $1) }
            acknowledgeMerged = { try await services.acknowledgeUnifiedChatGPT(expectedHostID: $0, registrationID: $1) }
            reauthorize = { try await services.reauthorizationPermit(expectedHostID: $0, registrationID: $1) }
            retryPermit = { try services.retryAuthorizationPermit(expectedHostID: $0, registrationID: $1, after: $2) }
        }
    }
    enum MergedState: Equatable {
        case checking, disconnected, signInAgain, connecting, connected(plan: String?)
    }
    private var unified = false
    private var migrationFinished = false
    private var requiresExplicitConnect = false
    private var admittedID: UUID?
    private(set) var legacyMigrationRegistrationID: UUID?
    var activeMergedRegistrationID: UUID? {
        guard quitID == nil, !cleanupIncomplete, subscription?.isConnected == true,
              !unified || (migrationFinished && !busy && !requiresExplicitConnect && admittedID == registrationID) else { return nil }
        return registrationID
    }
    var mergedState: MergedState {
        if unified && !migrationFinished { return .checking }
        if busy { return .connecting }
        if activeMergedRegistrationID != nil, case .connected(let plan) = subscription?.state { return .connected(plan: plan) }
        if let diagnostic = subscription?.connectionDiagnostic,
           diagnostic.phase == .cleanup || diagnostic.phase == .listener ||
           (diagnostic.phase == .reply && diagnostic.category != .authorizationRejected) { return .disconnected }
        if registrationID != nil || requiresExplicitConnect || cleanupIncomplete || operationDiagnostic != nil { return .signInAgain }
        return .disconnected
    }
    var canConnectMerged: Bool {
        !busy && quitID == nil && !cleanupIncomplete && (!unified || migrationFinished) && activeMergedRegistrationID == nil
    }
    var canDisconnectMerged: Bool { !busy && quitID == nil && !cleanupIncomplete && registrationID != nil }

    private(set) var registrationID: UUID?
    private(set) var subscription: NativeCodexSubscriptionStore?
    private var hostID: String?
    private var message: String?
    private var operationDiagnostic: NativeChatGPTConnectionDiagnostic?
    /// Narrows a failing work phase to the old connection being checked.
    private var failurePhase: NativeChatGPTConnectionDiagnostic.Phase?
    private var restored = false
    private var quitID: UUID?
    private var revision = UUID()
    private var cleanupIncomplete = false
    @ObservationIgnored private var authorizationPermit: NativeChatGPTNewRegistrationPermit?
    private let loginTimeout: Duration
    @ObservationIgnored private let backend: Backend
    private let projectCatalogLoader: (@Sendable () async throws -> [NativeCodexModel])?
    @ObservationIgnored private let openBrowser: @MainActor (URL) -> Bool
    private final class Work {
        let id = UUID()
        var task: Task<Void, Never>?
        var observer: Task<Void, Never>?
    }
    // Admission depends on this occupancy. Publishing the joined nil transition
    // lets an already-mounted picker observe Connected and the current catalog.
    private var work: Work?
    var busy: Bool { work != nil || subscription?.isConnecting == true }
    var canSignIn: Bool { !busy && quitID == nil && !cleanupIncomplete && registrationID == nil }
    var canRetrySignIn: Bool {
        !busy && quitID == nil && !cleanupIncomplete && subscription?.loginTimedOut == true
            && authorizationPermit?.hasRetry == true
    }
    var canReconnectSavedAccount: Bool {
        !busy && quitID == nil && !cleanupIncomplete && registrationID != nil
            && authorizationPermit == nil && subscription?.canConnect == true
    }
    var connectionDiagnostic: NativeChatGPTConnectionDiagnostic? {
        operationDiagnostic ?? subscription?.connectionDiagnostic
    }
    var status: String? {
        if cleanupIncomplete {
            return diagnosed("Account cleanup is incomplete. This connection is unavailable; its saved state has been retained.",
                             fallback: .init(phase: .cleanup, category: .cleanupIncomplete))
        }
        if let message { return diagnosed(message) }
        if canRetrySignIn { return "ChatGPT sign-in timed out before credentials were exchanged. Retry to open a new browser sign-in for this connection." }
        switch subscription?.state {
        case .connecting, .verifyingAccount: return "Verifying the ChatGPT connection…"
        case .awaitingBrowser: return "Finish signing in with ChatGPT in your browser within three minutes."
        case .connected: return "Connected to ChatGPT. Account plan is not reported."
        case .disconnecting: return "Stopping this ChatGPT connection…"
        case .failed: return diagnosed("ChatGPT could not connect. Saved account state is retained; no other connection will be used.")
        default: return registrationID == nil ? nil : "Saved ChatGPT connection unavailable."
        }
    }
    private func diagnosed(_ message: String, fallback: NativeChatGPTConnectionDiagnostic? = nil) -> String {
        guard let diagnostic = connectionDiagnostic ?? fallback else { return message }
        return message + " " + diagnostic.message
    }
    init(backend: Backend, openBrowser: @escaping @MainActor (URL) -> Bool, loginTimeout: Duration = .seconds(180),
         projectCatalogLoader: (@Sendable () async throws -> [NativeCodexModel])? = nil) {
        self.backend = backend; self.openBrowser = openBrowser
        self.loginTimeout = loginTimeout
        self.projectCatalogLoader = projectCatalogLoader
    }
    convenience init() {
        let root = NativeSubscriptionStartupRestorer.accountDirectory("ChatGPT")
        self.init(backend: Backend(.production(rootURL: root)), openBrowser: { NSWorkspace.shared.open($0) },
                  projectCatalogLoader: { try await NativeCodexProjectCatalog.load() })
    }
    func isRegistered(_ id: UUID) -> Bool { registrationID == id }
    func connection(for id: UUID) -> NativeCodexSubscriptionStore? {
        guard registrationID == id, quitID == nil, !cleanupIncomplete,
              !unified || activeMergedRegistrationID == id else { return nil }
        return subscription
    }
    func catalogGeneration(for id: UUID) -> UUID? {
        guard let store = connection(for: id), let ticket = store.chatAdmissionID else { return nil }
        return UUID(uuidString: ticket)
    }
    func startUnifiedMigration(legacy: NativeCodexSubscriptionStore) {
        guard !restored, work == nil, quitID == nil else { return }
        unified = true; restored = true; requiresExplicitConnect = true
        start(phase: .registration) { owner in
            defer { owner.migrationFinished = true }
            let saved = try await owner.backend.snapshot()
            try owner.checkWork()
            owner.legacyMigrationRegistrationID = saved?.legacyMigrationRegistrationID
            if let saved, saved.entry.status != .retired {
                owner.hostID = saved.hostID; owner.registrationID = saved.entry.id
            }
            if let saved, saved.entry.status == .active, saved.entry.unifiedChatGPT == true {
                owner.requiresExplicitConnect = false; owner.admittedID = saved.entry.id
                let store = owner.installStore(hostID: saved.hostID, id: saved.entry.id, permit: nil)
                store.reconnectSavedAccount()
                try await store.waitForConnectionAttempt()
                try owner.checkWork()
                return
            }
            let legacyConnected: Bool
            owner.failurePhase = .migrationCodex
            do {
                legacyConnected = try await legacy.restoreAccountForMigration()
                if case .failed = legacy.state { throw NativeChatGPTConnectionError.unavailable }
            } catch {
                if await legacy.disconnectState() != .settled { owner.cleanupIncomplete = true }
                throw error
            }
            guard await legacy.disconnectState() == .settled else { throw NativeChatGPTConnectionError.cleanupIncomplete }
            owner.failurePhase = nil
            try owner.checkWork()
            var fusionConnected = false
            if let saved, saved.entry.status == .active {
                owner.failurePhase = .migrationChatGPTInFusion
                let store = owner.installStore(hostID: saved.hostID, id: saved.entry.id, permit: nil)
                do {
                    fusionConnected = try await store.restoreAccountForMigration()
                    if case .failed = store.state { throw NativeChatGPTConnectionError.unavailable }
                }
                catch {
                    if await store.disconnectState() != .settled { owner.cleanupIncomplete = true }
                    throw error
                }
                guard await store.disconnectState() == .settled else { throw NativeChatGPTConnectionError.cleanupIncomplete }
                owner.failurePhase = nil
                try owner.checkWork()
                if fusionConnected && legacyConnected { try await owner.admitMerged(hostID: saved.hostID, id: saved.entry.id) }
            }
            if owner.registrationID == nil && !legacyConnected { owner.requiresExplicitConnect = false }
        }
    }

    func connectMerged() {
        guard canConnectMerged else { return }
        if !unified {
            if canSignIn { signIn() } else if canRetrySignIn { retrySignIn() } else { reconnectSavedAccount() }
            return
        }
        start(phase: .signIn) { owner in
            owner.requiresExplicitConnect = true; owner.admittedID = nil
            let host: String, id: UUID
            if let savedHost = owner.hostID, let savedID = owner.registrationID {
                host = savedHost; id = savedID
                if let prior = owner.subscription {
                    guard await prior.disconnectState() == .settled else { throw NativeChatGPTConnectionError.cleanupIncomplete }
                }
                try owner.checkWork()
                if owner.subscription?.loginTimedOut == true, let permit = owner.authorizationPermit, permit.hasRetry {
                    let successor = try owner.backend.retryPermit(host, id, permit)
                    owner.authorizationPermit = successor
                    let retry = owner.installStore(hostID: host, id: id, permit: successor)
                    retry.connect()
                    try await retry.waitForConnectionAttempt()
                    guard retry.isConnected else { return }
                    guard await retry.disconnectState() == .settled else { throw NativeChatGPTConnectionError.cleanupIncomplete }
                    try await owner.admitMerged(hostID: host, id: id)
                    return
                }
                // First verify the saved registration. A healthy one needs no new browser consent.
                let restored = owner.installStore(hostID: host, id: id, permit: nil)
                let connected = try await restored.restoreAccountForMigration()
                guard await restored.disconnectState() == .settled else { throw NativeChatGPTConnectionError.cleanupIncomplete }
                try owner.checkWork()
                if !connected {
                    let permit = try await owner.backend.reauthorize(host, id)
                    try owner.checkWork()
                    owner.authorizationPermit = permit
                    let authorizing = owner.installStore(hostID: host, id: id, permit: permit)
                    authorizing.connect()
                    try await authorizing.waitForConnectionAttempt()
                    guard authorizing.isConnected else { return }
                    guard await authorizing.disconnectState() == .settled else { throw NativeChatGPTConnectionError.cleanupIncomplete }
                }
            } else {
                let created = try await owner.backend.create()
                host = created.creation.hostID; id = created.creation.id
                owner.hostID = host; owner.registrationID = id; owner.authorizationPermit = created.permit
                try owner.checkWork()
                let store = owner.installStore(hostID: host, id: id, permit: created.permit)
                store.connect()
                try await store.waitForConnectionAttempt()
                guard store.isConnected else { return }
                guard await store.disconnectState() == .settled else { throw NativeChatGPTConnectionError.cleanupIncomplete }
            }
            try owner.checkWork()
            try await owner.admitMerged(hostID: host, id: id)
        }
    }

    private func admitMerged(hostID: String, id: UUID) async throws {
        try checkWork()
        guard self.hostID == hostID, registrationID == id else { throw NativeChatGPTConnectionError.changedRegistration }
        legacyMigrationRegistrationID = try await backend.acknowledgeMerged(hostID, id)
        try checkWork()
        admittedID = id; requiresExplicitConnect = false; authorizationPermit = nil
        let store = installStore(hostID: hostID, id: id, permit: nil)
        store.reconnectSavedAccount()
        try await store.waitForConnectionAttempt()
        try checkWork()
    }

    func disconnectMerged() async {
        guard canDisconnectMerged else { return }
        admittedID = nil; requiresExplicitConnect = true
        await signOut()
        if registrationID == nil { requiresExplicitConnect = false }
    }

    func restoreOnce() {
        guard !restored, work == nil, quitID == nil else { return }
        restored = true
        start(phase: .registration) { owner in
            guard let saved = try await owner.backend.snapshot() else { return }
            try owner.checkWork()
            guard saved.entry.status != .retired else { return }
            owner.hostID = saved.hostID; owner.registrationID = saved.entry.id
            owner.legacyMigrationRegistrationID = saved.legacyMigrationRegistrationID ?? saved.entry.id
            if saved.entry.status == .active {
                owner.installStore(hostID: saved.hostID, id: saved.entry.id, permit: nil).reconnectSavedAccount()
            } else {
                owner.message = "A previous ChatGPT sign-in did not finish. Saved state is retained; recovery may be required before another sign-in."
            }
        }
    }
    func signIn() {
        guard canSignIn else { return }
        restored = true
        start(phase: .createRegistration) { owner in
            let created = try await owner.backend.create()
            owner.hostID = created.creation.hostID; owner.registrationID = created.creation.id
            owner.authorizationPermit = created.permit
            try owner.checkWork()
            owner.installStore(hostID: created.creation.hostID, id: created.creation.id, permit: created.permit).connect()
        }
    }
    func reconnectSavedAccount() {
        guard canReconnectSavedAccount, let subscription else { return }
        message = nil; operationDiagnostic = nil; revision = UUID()
        // Reuse the original registration and no-browser account path.
        subscription.reconnectSavedAccount()
    }
    func retrySignIn() {
        guard canRetrySignIn, let original = subscription, let permit = authorizationPermit,
              let hostID, let registrationID else { return }
        start(phase: .signIn) { owner in
            guard await original.disconnectState() == .settled else {
                owner.cleanupIncomplete = true
                throw NativeChatGPTConnectionError.cleanupIncomplete
            }
            try owner.checkWork()
            guard owner.subscription === original, original.loginTimedOut,
                  owner.authorizationPermit === permit, owner.hostID == hostID,
                  owner.registrationID == registrationID else { throw NativeChatGPTConnectionError.changedRegistration }
            let successor = try owner.backend.retryPermit(hostID, registrationID, permit)
            owner.authorizationPermit = successor
            owner.installStore(hostID: hostID, id: registrationID, permit: successor).connect()
        }
    }
    func cancelSignIn() async {
        authorizationPermit?.invalidateRetry()
        let active = work, original = subscription
        active?.task?.cancel()
        if let original {
            let result = await original.disconnectState()
            if result != .settled {
                cleanupIncomplete = true
                operationDiagnostic = .init(phase: .cleanup, category: .cleanupIncomplete)
            }
        }
        await active?.task?.value; await active?.observer?.value
    }
    func signOut() async {
        guard quitID == nil, work == nil, let hostID, let registrationID else { return }
        authorizationPermit?.invalidateRetry()
        let active = start(phase: .signOut) { owner in
            if let store = owner.subscription {
                guard await store.disconnectState() == .settled else {
                    owner.cleanupIncomplete = true
                    throw NativeChatGPTConnectionError.cleanupIncomplete
                }
            }
            try owner.checkWork()
            try await owner.backend.signOut(hostID, registrationID)
            guard owner.registrationID == registrationID, owner.hostID == hostID else { throw NativeChatGPTConnectionError.changedRegistration }
            owner.subscription = nil; owner.registrationID = nil; owner.hostID = nil; owner.authorizationPermit = nil
        }
        await active?.task?.value; await active?.observer?.value
    }
    private func installStore(hostID: String, id: UUID, permit: NativeChatGPTNewRegistrationPermit?) -> NativeCodexSubscriptionStore {
        let factory = backend.account
        let store = NativeCodexSubscriptionStore(factory: { try await factory(hostID, id, permit) }, openBrowser: openBrowser,
                                                loginTimeout: loginTimeout, usesChatGPTAccount: true, projectCatalogLoader: projectCatalogLoader)
        subscription = store
        return store
    }
    private func checkWork() throws {
        try Task.checkCancellation()
        guard quitID == nil, !cleanupIncomplete else { throw NativeChatGPTConnectionError.unavailable }
    }
    @discardableResult private func start(phase: NativeChatGPTConnectionDiagnostic.Phase,
                                         _ body: @escaping @MainActor (NativeChatGPTConnectionStore) async throws -> Void) -> Work? {
        guard quitID == nil, work == nil, !cleanupIncomplete else { return nil }
        message = nil; operationDiagnostic = nil; failurePhase = nil; revision = UUID()
        let active = Work(); work = active
        active.task = Task { [self] in
            do { try await body(self) }
            catch {
                if error as? NativeChatGPTConnectionError == .cleanupIncomplete || error as? NativeChatGPTNamespaceError == .cleanupIncomplete { cleanupIncomplete = true }
                if !(error is CancellationError) {
                    message = "ChatGPT account state could not be verified. It was retained without starting another sign-in."
                    if work === active { operationDiagnostic = .init(phase: failurePhase ?? phase, error: error) }
                }
            }
        }
        active.observer = Task { [self] in
            await active.task?.value
            if work === active { work = nil }
        }
        return active
    }
    var nativeQuitRefusalReason: String? {
        if quitID != nil {
            return "The ChatGPT connection is already preparing to close. Wait for that Quit attempt to finish or cancel it, then try again."
        }
        if subscription?.nativeQuitRefusalReason != nil {
            return "The ChatGPT account connection is already preparing to close. Wait for that Quit attempt to finish or cancel it, then try again."
        }
        return nil
    }

    func prepareForNativeQuit() -> NativeQuitPreparation? {
        guard quitID == nil else { return nil }
        let id = UUID(), token = revision, active = work, store = subscription
        let inner = store?.prepareForNativeQuit()
        guard store == nil || inner != nil else { return nil }
        return NativeQuitPreparation(hasUnsavedChanges: false,
            isCurrent: { [weak self] in
                guard let self else { return false }
                return self.quitID == id || (self.quitID == nil && self.revision == token && self.work === active && self.subscription === store && (inner?.isCurrent() ?? true))
            }, freeze: { [weak self] in
                guard let self, self.quitID == nil, self.revision == token, self.work === active, self.subscription === store, inner?.freeze() ?? true else { return false }
                self.authorizationPermit?.invalidateRetry()
                self.quitID = id; return true
            }, cancel: { [weak self] in
                guard let self, self.quitID == id else { return }
                inner?.cancel(); self.quitID = nil
            }, drain: { [weak self] in
                guard let self, self.quitID == id else { return false }
                active?.task?.cancel()
                let settled = await inner?.drain() ?? true
                await active?.task?.value; await active?.observer?.value
                return self.quitID == id && settled && !self.cleanupIncomplete
            })
    }
}

private struct NativeChatGPTConnectionsKey: EnvironmentKey {
    static let defaultValue: NativeChatGPTConnectionStore? = nil
}
extension EnvironmentValues {
    var chatGPTConnections: NativeChatGPTConnectionStore? {
        get { self[NativeChatGPTConnectionsKey.self] }
        set { self[NativeChatGPTConnectionsKey.self] = newValue }
    }
}
