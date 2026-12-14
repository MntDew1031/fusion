import AppKit
import Foundation
import Observation

enum NativeCodexStoreTaskRole: Hashable, Sendable {
    case connect, models, listener, timeout, chat, retirement
}

@MainActor @Observable
final class NativeCodexSubscriptionStore {
    enum State: Equatable {
        case disconnected, connecting, awaitingBrowser, verifyingAccount, connected(plan: String?), disconnecting, failed(String)
    }
    private(set) var state: State = .disconnected
    /// Safe presentation evidence only; published with the original failure's cleanup owner.
    private(set) var connectionDiagnostic: NativeChatGPTConnectionDiagnostic?
    private(set) var loginTimedOut = false
    private(set) var models: [NativeCodexModel] = []
    private(set) var projectModels: [NativeCodexModel]?
    private(set) var projectModelStatus: String?
    var loadingProjectModels: Bool { projectCatalogLoader != nil && loadingModels }
    private let projectCatalogLoader: (@Sendable () async throws -> [NativeCodexModel])?
    func projectModelProblem(for id: String) -> String? {
        guard projectCatalogLoader != nil else { return nil }
        guard let projectModels else {
            return loadingProjectModels ? NativeCodexProjectCatalog.loadingMessage : NativeCodexProjectCatalog.unavailableMessage
        }
        guard let selected = models.first(where: { $0.id.utf8.elementsEqual(id.utf8) }),
              projectModels.contains(where: {
                  $0.id.utf8.elementsEqual(id.utf8) && $0.model.utf8.elementsEqual(selected.model.utf8)
              }) else {
            return "That model is not listed by Codex for project chats. Choose a listed model before sending."
        }
        return nil
    }

    var modelNames: [String] { models.map(\.displayName) }
    private(set) var activeChatRequestID: String?
    @ObservationIgnored private var activeWorkspaceFence: NativeWorkspacePublicationFence?
    private final class Publication: @unchecked Sendable {
        weak var fence: NativeWorkspacePublicationFence?
        init(_ fence: NativeWorkspacePublicationFence) { self.fence = fence }
    }
    // Buffered successful delivery can outlive its producer. Weak entries retain
    // revocation authority without retaining completed native handlers or chats.
    @ObservationIgnored private var publications: [Publication] = []
    private func revokePublications() {
        activeWorkspaceFence?.revoke()
        for publication in publications { publication.fence?.revoke() }
        publications.removeAll()
    }
    private(set) var loadingModels = false
    private(set) var hasLoadedModels = false
    var hasUsableModelCatalog: Bool { isConnected && hasLoadedModels }
    private var lastCatalogAttempt: Date?
    private(set) var modelStatus: String?
    private(set) var cleanupIncomplete = false
    private var quitID: UUID?
    private var deferredReconnect: UUID?
    /// At most one original root per role can be admitted in a connection.
    /// Scheduling completion is distinct from the outside join which removes it.
    private final class Root {
        let id = UUID()
        var task: Task<Void, Never>?
        var observer: Task<Void, Never>?
        var joined: (() -> Void)?
        var observed = false
        var catalogWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    }
    private final class OrphanRetirement: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<Void, Never>?
        func retain(_ task: Task<Void, Never>) { lock.withLock { self.task = task } }
    }
    private final class Connection {
        let orphanRetirement = OrphanRetirement()
        // An orphan with incomplete physical cleanup must keep its exact lease.
        var orphanPending: Connection?
        var client: (any NativeCodexAccountConnecting)?
        var roots: [NativeCodexStoreTaskRole: Root] = [:]
        var sealed = false
        var cleanupState: NativeRuntimeCleanupState = .pending
        var pendingLogin: String?
        var loginTimedOut = false
        var downstream: Task<NativeRuntimeCleanupState, Never>?
        // The pure retirement task owns joins; its outside observer owns only
        // post-return receipt application and admission bookkeeping.
        var drain: Task<NativeRuntimeCleanupState, Never>?
        var drainID: UUID?
        var drainObserver: Task<NativeRuntimeCleanupState, Never>?
        var chatFinished: (() -> Void)?
        var ready: (() -> Void)?
        var listenerEnded = false
        var discoverModels = true
        var legacyRun: NativeCodexLegacyRunOwnership?
    }
    @ObservationIgnored private var connection: Connection?
    @ObservationIgnored nonisolated let preparedRuns = NativeCodexPreparedRunRegistry()
    @ObservationIgnored nonisolated let preparedRunQueue = NativeCodexPreparedRunQueue()
    var cleanupState: NativeRuntimeCleanupState { connection?.cleanupState ?? .settled }
    private var client: (any NativeCodexAccountConnecting)? { connection?.client }
    @ObservationIgnored private let taskDidReturnBody: @Sendable (NativeCodexStoreTaskRole) async -> Void
    private let usesChatGPTAccount: Bool
    private let loginTimeout: Duration
    private var generation = UUID()
    private var admissionGeneration = UUID()
    private var loginID: String?
    private var earlyCompletions: [NativeCodexAccountEvent] = []
    private let factory: @Sendable () async throws -> any NativeCodexAccountConnecting
    private let savedAccountDirectory: URL?
    private let openBrowser: @MainActor (URL) -> Bool
    var canConnect: Bool { guard quitID == nil, !cleanupIncomplete else { return false }; if case .failed = state { return true }; return state == .disconnected }
    var isConnecting: Bool { state == .connecting || state == .awaitingBrowser || state == .verifyingAccount }
    var readinessGeneration: UUID { admissionGeneration }
    var chatAdmissionID: String? { isConnected && quitID == nil ? admissionGeneration.uuidString : nil }
    var isConnected: Bool { if case .connected = state { return true }; return false }
    var workspaceReadsAvailable: Bool { isConnected && quitID == nil && !cleanupIncomplete && client?.supportsWorkspaceReads == true }
    var workspaceMutationsAvailable: Bool { workspaceReadsAvailable && client?.supportsWorkspaceMutations == true }
    var workspaceCommandsAvailable: Bool {
        workspaceMutationsAvailable && client?.supportsWorkspaceCommands == true
    }

    init(factory: @escaping @Sendable () async throws -> any NativeCodexAccountConnecting,
         openBrowser: @escaping @MainActor (URL) -> Bool,
         loginTimeout: Duration = .seconds(180), usesChatGPTAccount: Bool = false,
         projectCatalogLoader: (@Sendable () async throws -> [NativeCodexModel])? = nil,
         savedAccountDirectory: URL? = nil,
         taskDidReturnBody: @escaping @Sendable (NativeCodexStoreTaskRole) async -> Void = { _ in }) {
        self.usesChatGPTAccount = usesChatGPTAccount
        self.projectCatalogLoader = projectCatalogLoader
        self.factory = factory; self.openBrowser = openBrowser
        self.loginTimeout = loginTimeout; self.taskDidReturnBody = taskDidReturnBody
        self.savedAccountDirectory = savedAccountDirectory
    }
    convenience init() {
        let root = NativeSubscriptionStartupRestorer.accountDirectory("Codex")
        self.init(factory: {
            let launch = try await Task.detached { try NativeCodexAccountLaunch.prepare(stateRoot: root) }.value
            return NativeCodexAccountClient(launch: launch, workspaceCapability: .reviewedCommands)
        }, openBrowser: { NSWorkspace.shared.open($0) },
            projectCatalogLoader: { try await NativeCodexProjectCatalog.load() },
            savedAccountDirectory: root)
    }
#if FUSION_CHATSTORE_69E_QA_PROFILE
    convenience init(chatstoreFixture: Void) {
        self.init(factory: { throw NativeQAProfile.Disabled() }, openBrowser: { _ in false })
        let catalog = Data("""
            {"data":[{"id":"\(NativeChatStore69EQA.modelID)","model":"\(NativeChatStore69EQA.modelID)",
            "displayName":"QA fixture subscription model","inputModalities":["text"]}]}
            """.utf8)
        guard let models = try? NativeCodexModel.parse(catalog), models.count == 1 else {
            preconditionFailure("The QA subscription fixture catalog is invalid.")
        }
        self.models = models
        hasLoadedModels = true
        state = .connected(plan: "QA fixture")
    }
#endif
    deinit {
        activeWorkspaceFence?.revoke()
        for publication in publications { publication.fence?.revoke() }
        if let owner = connection {
            // Retain the outside observer before deinit returns. All mutable
            // connection state, including late factory handoff, stays on MainActor.
            owner.orphanRetirement.retain(Task { @MainActor in
                owner.sealed = true; owner.ready = nil
                let stopped: NativeRuntimeCleanupState
                if let drain = owner.drain {
                    stopped = await drain.value
                } else {
                    let roots = Array(owner.roots)
                    for (_, root) in roots { root.task?.cancel() }
                    Self.startDownstream(owner)
                    let drain = Task { @MainActor in
                        for (role, root) in roots {
                            await root.task?.value
                            Self.observe(root, role: role, owner: owner)
                        }
                        return await owner.downstream?.value ?? (owner.client == nil ? .settled : .ownershipUnknown)
                    }
                    owner.drain = drain
                    stopped = await drain.value
                }
                if stopped != .settled { owner.orphanPending = owner }
                let finished = owner.chatFinished; owner.chatFinished = nil
                finished?()
            })
        }
    }
    @discardableResult
    private func startRoot(_ role: NativeCodexStoreTaskRole, in owner: Connection,
                           body: @escaping @MainActor (Root) async -> Void) -> Root? {
        guard !owner.sealed, owner.roots[role] == nil else { return nil }
        let root = Root(), hook = taskDidReturnBody
        let task = Task {
            await body(root)
            await hook(role)
        }
        root.task = task
        owner.roots[role] = root
        root.observer = Task {
            await task.value
            Self.observe(root, role: role, owner: owner)
        }
        return root
    }
    private static func observe(_ root: Root, role: NativeCodexStoreTaskRole, owner: Connection) {
        guard !root.observed else { return }
        root.observed = true
        if owner.roots[role]?.id == root.id { owner.roots[role] = nil }
        let joined = root.joined; root.joined = nil
        joined?()
        let waiters = root.catalogWaiters; root.catalogWaiters.removeAll()
        for waiter in waiters.values { waiter.finish() }
        publishReady(owner)
    }
    private static func publishReady(_ owner: Connection) {
        guard !owner.sealed, owner.roots[.connect] == nil, owner.roots[.timeout] == nil else { return }
        let ready = owner.ready; owner.ready = nil
        ready?()
    }
    private func offerAccount(_ account: NativeCodexAccountSummary, token: UUID, owner: Connection) {
        owner.ready = { [weak self] in
            guard let self, self.connection === owner, self.generation == token, !owner.sealed else { return }
            self.state = .connected(plan: account.plan)
            if owner.discoverModels { self.loadModels() }
        }
        Self.publishReady(owner)
    }
    /// Starts physical cleanup before waiting for roots that may need it to return.
    /// Installation and late-factory handoff use the same original owner.
    private static func startDownstream(_ owner: Connection) {
        guard owner.downstream == nil, let client = owner.client else { return }
        let pendingLogin = owner.pendingLogin
        owner.downstream = Task {
            if owner.loginTimedOut, let pendingLogin {
                await client.markLoginTimedOut(id: pendingLogin)
            }
            async let stopped = client.disconnectState()
            if let pendingLogin { await client.cancelLogin(id: pendingLogin) }
            return await stopped
        }
    }
    func connect() { connect(allowBrowserLogin: true) }
    /// Startup restoration never opens a browser or creates a new login attempt.
    func reconnectSavedAccount() { connect(allowBrowserLogin: false) }
    /// Migration reads status only and keeps the original owner until the caller drains it.
    func restoreAccountForMigration() async throws -> Bool {
        connect(allowBrowserLogin: false, discoverModels: false)
        try await waitForConnectionAttempt()
        return isConnected
    }

    func waitForConnectionAttempt() async throws {
        let owner = connection
        // Ready publishes after the connect root joins; cancellation must remain able to start its drain.
        while isConnecting {
            try await Task.sleep(for: .milliseconds(10))
        }
        try Task.checkCancellation()
        if let observer = owner?.drainObserver { _ = await observer.value }
    }

    private func connect(allowBrowserLogin: Bool, discoverModels: Bool = true) {
        guard canConnect else { return }
        guard allowBrowserLogin || NativeSubscriptionStartupRestorer.mayHaveSavedAccount(in: savedAccountDirectory)
        else { return }
        deferredReconnect = nil
        generation = UUID(); admissionGeneration = UUID(); let token = generation
        let owner = Connection(); owner.discoverModels = discoverModels; connection = owner
        lastCatalogAttempt = nil
        loginTimedOut = false
        state = .connecting; models = []; projectModels = nil; projectModelStatus = nil; hasLoadedModels = false; earlyCompletions = []; loginID = nil
        connectionDiagnostic = nil
        startRoot(.connect, in: owner) { [weak self, factory] _ in
            var phase = NativeChatGPTConnectionDiagnostic.Phase.accountSetup
            do {
                guard self != nil, !owner.sealed, !Task.isCancelled else { return }
                let client = try await factory()
                // Retain even a cancellation-insensitive factory's late result.
                owner.client = client
                guard let self, self.connection === owner, !owner.sealed,
                      self.generation == token, !Task.isCancelled else {
                    owner.sealed = true; Self.startDownstream(owner); return
                }
                // Both concrete connectors require exclusive admission: managed
                // Codex hands off one state lease; SIWC refreshes its account
                // session before each isolated child. Queue before preflight.
                self.preparedRuns.setQueueingEnabled(client is NativeCodexAccountClient || client is NativeChatGPTCodexAccount)
                let events = await client.events()
                guard !owner.sealed, self.generation == token, !Task.isCancelled else { return }
                self.startRoot(.listener, in: owner) { [weak self] _ in
                    for await event in events {
                        guard !Task.isCancelled, !owner.sealed else { break }
                        await self?.received(event, token: token)
                    }
                    guard !Task.isCancelled, !owner.sealed else { return }
                    if self?.activeChatRequestID != nil { owner.listenerEnded = true }
                    else { self?.fail(token: token, message: "The Codex connection ended. Connect again to continue.",
                                    diagnostic: .init(phase: .listener, category: .connectionEnded)) }
                }
                phase = .preparation
                try await client.prepare()
                guard !owner.sealed, !Task.isCancelled else { return }
                phase = .accountCheck
                let account = try await client.readAccount()
                guard self.generation == token, !owner.sealed, !Task.isCancelled else { return }
                if let account {
                    self.offerAccount(account, token: token, owner: owner)
                    return
                }
                guard allowBrowserLogin else { self.beginDisconnect(); return }
                phase = .signIn
                let challenge = try await client.login()
                // Preserve a late challenge for the exact client's retry drain.
                owner.pendingLogin = challenge.id
                guard self.generation == token, !owner.sealed, !Task.isCancelled else {
                    await client.cancelLogin(id: challenge.id); return
                }
                self.loginID = challenge.id
                if let event = self.earlyCompletions.first(where: { if case .loginCompleted(let id, _, _) = $0 { return id == challenge.id }; return false }) {
                    self.earlyCompletions = []; await self.received(event, token: token); return
                }
                self.state = .awaitingBrowser
                guard self.openBrowser(challenge.url) else { throw NativeCodexTransportError.invalidRequest }
                let duration = self.loginTimeout
                self.startRoot(.timeout, in: owner) { [weak self] _ in
                    do { try await Task.sleep(for: duration) } catch { return }
                    guard let self, self.generation == token, !owner.sealed,
                          self.state == .awaitingBrowser else { return }
                    owner.loginTimedOut = true
                    self.fail(token: token, message: "Sign-in timed out. Connect again to retry.",
                              diagnostic: .init(phase: .signIn, category: .timedOut))
                }
            } catch {
                self?.fail(token: token, message: Self.connectionFailureMessage(error),
                           diagnostic: .init(phase: phase, error: error))
            }
        }
    }
    static func connectionFailureMessage(_ error: Error) -> String {
        if let rejection = error as? NativeVendorPrograms.CandidateRejection {
            return rejection.errorDescription ?? "The installed Codex package could not be verified."
        }
        if let failure = error as? NativeCodexAccountLaunchError {
            switch failure {
            case .missingCLI:
                return "The declared Homebrew Codex is missing. " + NativeVendorPackage.codex.missingMessage
            case .privateStatePermissions:
                return "Fusion’s private Codex state has unsupported file permissions. Your sign-in data was left unchanged. Repair its permissions before trying Connect again."
            case .privateStateUnsupported:
                return "Fusion’s private Codex state contains unsupported configuration or file links. Your sign-in data was left unchanged. Remove the added configuration or contact support before retrying."
            case .privateStateLimit:
                return "Fusion’s private Codex state exceeds its supported size. Your sign-in data was left unchanged. Contact support before retrying."
            case .privateStateUnavailable:
                return "Fusion could not inspect its private Codex state. Check that its files are accessible, then try Connect again."
            }
        }
        if error as? NativeCodexTransportError == .unsupportedVersion {
            return "This Homebrew Codex package is not supported by Fusion. " + NativeVendorPackage.codex.missingMessage
        }
        if error as? NativeCodexTransportError == .busy {
            return "Fusion’s Codex connection is already in use. Disconnect the other Fusion instance, then try again."
        }
        return "Codex could not connect. Check your network and the supported CLI, then try again."
    }
    private func received(_ event: NativeCodexAccountEvent, token: UUID) async {
        guard generation == token, let client else { return }
        switch event {
        case .accountChanged:
            // An account update invalidates displayed authority immediately. During
            // sign-in, exact login completion/readback remains the only success path.
            guard isConnected else { return }
            revokePublications()
            // Even a same-plan account update revokes previously captured Send tickets.
            lastCatalogAttempt = nil
            admissionGeneration = UUID(); state = .verifyingAccount; models = []; projectModels = nil; projectModelStatus = nil; hasLoadedModels = false; modelStatus = nil
            if activeChatRequestID != nil {
                beginDisconnect(reconnect: true); return
            }
            if let owner = connection, let prior = owner.roots[.models] {
                await prior.task?.value
                Self.observe(prior, role: .models, owner: owner)
            }
            guard generation == token else { return }
            loadingModels = false
            await verifyAccount(client, token: token)
        case .loginCompleted(let id, let success, let failure):
            guard let expected = loginID else {
                if state == .connecting, earlyCompletions.count < 4 { earlyCompletions.append(event) }
                return
            }
            guard id == expected, state == .connecting || state == .awaitingBrowser else { return }
            // Consume before awaiting: the buffered early-completion path and the
            // event listener may otherwise enter account/read concurrently.
            loginID = nil; connection?.pendingLogin = nil
            earlyCompletions = []; state = .verifyingAccount
            guard success else {
                fail(token: token, message: failure?.message ?? "Sign-in was not completed. Connect again to retry.",
                     diagnostic: .init(phase: .signIn, category: .signInFailed)); return
            }
            connection?.roots[.timeout]?.task?.cancel()
            await verifyAccount(client, token: token)
        }
    }
    private func verifyAccount(_ client: any NativeCodexAccountConnecting, token: UUID) async {
        do {
            guard let account = try await client.readAccount() else {
                fail(token: token, message: "Codex is signed out. Connect again to sign in.",
                     diagnostic: .init(phase: .accountCheck, category: .unavailable)); return
            }
            guard generation == token, let owner = connection, !owner.sealed else { return }
            offerAccount(account, token: token, owner: owner)
        } catch {
            fail(token: token, message: "Codex did not confirm a ChatGPT subscription connection.",
                 diagnostic: .init(phase: .accountCheck, error: error))
        }
    }
    private static func admittedModels(_ account: [NativeCodexModel], project: [NativeCodexModel]?) -> [NativeCodexModel] {
        let visible = account.filter { !$0.isHidden }
        guard let project else { return visible }
        let defaults = project.filter { !$0.isHidden && $0.isDefault }
        return visible.map { model in
            let isDefault = defaults.count == 1 && defaults.contains {
                $0.id.utf8.elementsEqual(model.id.utf8) && $0.model.utf8.elementsEqual(model.model.utf8)
            }
            return .init(id: model.id, displayName: model.displayName, model: model.model,
                reasoningEfforts: model.reasoningEfforts, defaultReasoningEffort: model.defaultReasoningEffort,
                isHidden: model.isHidden, isDefault: isDefault, supportsImageInput: model.supportsImageInput)
        }
    }

    /// Await only discovery already owned by this connection. Each run has an
    /// independent cancellation-aware waiter; stopping it never cancels discovery.
    func waitForCatalogRefresh(connectionID: String?) async {
        guard let connectionID, connectionID == chatAdmissionID, let owner = connection, let root = owner.roots[.models], !root.observed else { return }
        let id = UUID(), pair = AsyncStream<Void>.makeStream()
        root.catalogWaiters[id] = pair.continuation
        defer { root.catalogWaiters.removeValue(forKey: id) }
        var iterator = pair.stream.makeAsyncIterator()
        _ = await iterator.next()
    }

    func refreshModelsIfStale(now: Date = Date()) {
        guard lastCatalogAttempt.map({ now.timeIntervalSince($0) >= 300 }) ?? true else { return }
        loadModels(now: now)
    }
    func loadModels(now: Date = Date()) {
        guard quitID == nil, isConnected, !loadingModels, activeChatRequestID == nil,
              !preparedRuns.queuesPreparedRuns || preparedRuns.activeCount == 0,
              let owner = connection, !owner.sealed, owner.roots[.models] == nil, let client = owner.client else { return }
        lastCatalogAttempt = now
        let token = generation, catalogGeneration = admissionGeneration
        loadingModels = true; modelStatus = nil; projectModelStatus = nil
        let loadProjectModels = projectCatalogLoader
        startRoot(.models, in: owner) { [weak self] root in
            do {
                try Task.checkCancellation()
                let names = try await client.models()
                let project = try? await loadProjectModels?()
                root.joined = { [weak self] in
                    guard let self, self.generation == token, self.admissionGeneration == catalogGeneration, !owner.sealed else { return }
                    if self.isConnected {
                        self.projectModels = project ?? self.projectModels
                        self.models = Self.admittedModels(names, project: self.projectModels); self.hasLoadedModels = true
                        if loadProjectModels != nil && project == nil {
                            self.projectModelStatus = NativeCodexProjectCatalog.unavailableMessage
                        }
                    }
                    self.loadingModels = false; self.modelStatus = nil
                }
            } catch {
                guard let self, self.generation == token, self.admissionGeneration == catalogGeneration else { return }
                if error is NativeChatGPTAccountUnavailableError {
                    self.fail(token: token, message: NativeChatGPTAccountUnavailableError.message,
                              diagnostic: .init(phase: .catalog, error: error))
                } else if error as? NativeCodexTransportError == .sessionExhausted {
                    self.fail(token: token, message: "This Codex connection reached its session limit. Reconnect to continue.",
                              diagnostic: .init(phase: .catalog, error: error))
                } else {
                    root.joined = { [weak self] in
                        guard let self, self.generation == token, self.admissionGeneration == catalogGeneration, !owner.sealed else { return }
                        self.loadingModels = false
                        if self.isConnected {
                            if let failure = error as? NativeChatGPTCatalogFailure {
                                self.modelStatus = failure.message
                            } else {
                                self.modelStatus = error is NativeCodexModelCatalogError
                                    ? "Codex reported a catalog beyond the supported discovery limit. No partial catalog was accepted. Try again later."
                                    : "Models could not be loaded. Try again."
                            }
                        }
                    }
                }
            }
        }
    }
    func disconnect() async { _ = await disconnectState() }
    func disconnectState() async -> NativeRuntimeCleanupState { await beginDisconnect().value }
    func observeDisconnectCleanup() -> NativeRuntimeCleanupState {
        _ = beginDisconnect()
        return cleanupState
    }
    /// Included roots initiate this operation and return. Only outside callers
    /// await the receipt; the receipt joins every frozen original root.
    @discardableResult
    private func beginDisconnect(cleanupGeneration: UUID = UUID(), failure: String? = nil,
                                 diagnostic: NativeChatGPTConnectionDiagnostic? = nil,
                                 reconnect: Bool = false) -> Task<NativeRuntimeCleanupState, Never> {
        lastCatalogAttempt = nil
        revokePublications()
        guard let owner = connection else {
            generation = cleanupGeneration
            connectionDiagnostic = nil
            state = .disconnected; return Task { .settled }
        }
        // Coalesced observers preserve the original attempt's reconnect intent.
        if let observer = owner.drainObserver { return observer }
        deferredReconnect = nil
        generation = cleanupGeneration
        owner.sealed = true; owner.ready = nil
        state = .disconnecting
        let roots = Array(owner.roots)
        for (_, root) in roots { root.task?.cancel() }
        Self.startDownstream(owner)
        loginID = nil; models = []; projectModels = nil; projectModelStatus = nil; hasLoadedModels = false; earlyCompletions = []; modelStatus = nil
        let id = UUID(), hook = taskDidReturnBody
        let drain = Task { @MainActor in
            for (role, root) in roots {
                await root.task?.value
                Self.observe(root, role: role, owner: owner)
            }
            // A late factory belongs to this sealed original owner. No new
            // source root can enroll after the snapshot above.
            let observed = await owner.downstream?.value ?? (owner.client == nil ? .settled : .ownershipUnknown)
            await hook(.retirement)
            return observed
        }
        owner.drain = drain; owner.drainID = id
        let observer = Task { [weak self] in
            let observation = await drain.value
            // This task owns no native or producer roots. The original pure
            // attempt has actually returned before retry or admission can open.
            let drained = owner.cleanupState == .ownershipUnknown ? NativeRuntimeCleanupState.ownershipUnknown : observation
            guard owner.drainID == id else { return owner.cleanupState }
            owner.cleanupState = drained
            guard let self, self.connection === owner else {
                if drained != .settled { owner.orphanPending = owner }
                return drained
            }
            self.activeChatRequestID = nil; self.activeWorkspaceFence = nil
            self.loadingModels = false; self.cleanupIncomplete = drained != .settled
            let chatFinished = owner.chatFinished; owner.chatFinished = nil
            chatFinished?()
            if drained == .settled {
                if let legacy = owner.legacyRun { self.preparedRuns.finishLegacy(legacy); owner.legacyRun = nil }
                self.connection = nil
                self.loginTimedOut = owner.loginTimedOut
                self.state = failure.map(State.failed) ?? .disconnected
                self.connectionDiagnostic = failure == nil ? nil : diagnostic
            } else {
                if drained == .pending {
                    owner.drain = nil; owner.drainID = nil
                    owner.drainObserver = nil; owner.downstream = nil
                } else { owner.orphanPending = owner }
                self.state = .failed(drained == .ownershipUnknown
                    ? "Codex cleanup could not be verified. This connection remains locked."
                    : "Codex is still stopping. Retry disconnect before connecting again.")
                self.connectionDiagnostic = .init(phase: .cleanup, category: .cleanupIncomplete)
            }
            if drained == .settled, reconnect, self.generation == cleanupGeneration {
                if self.quitID == nil { self.reconnectSavedAccount() }
                else { self.deferredReconnect = cleanupGeneration }
            }
            return drained
        }
        owner.drainObserver = observer
        return observer
    }
    private func fail(token: UUID, message: String, diagnostic: NativeChatGPTConnectionDiagnostic? = nil) {
        guard generation == token else { return }
        beginDisconnect(failure: message, diagnostic: diagnostic)
    }
    func makeChatRuntime() -> any NativeChatRuntime { NativeCodexChatRuntime(store: self) }

    func makeSideChatRuntime() -> (any NativeChatRuntime)? {
        // Only SIWC owns refresh and puts its ephemeral child under the run-directory sandbox.
        guard client is NativeChatGPTCodexAccount else { return nil }
        return NativeCodexChatRuntime(store: self, sideChat: true)
    }

    func beginChat(_ request: NativeRuntimeGenerateRequest, subscriptionBinding: NativeSubscriptionRunBinding? = nil,
                   continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation,
                   prepared: NativeCodexPreparedRunOwnership? = nil,
                   dispatchEvidence: NativeSubscriptionDispatchRecord? = nil,
                   legacy suppliedLegacy: NativeCodexLegacyRunOwnership? = nil) {
        var admitted = false
        var legacy = suppliedLegacy
        defer {
            if !admitted {
                subscriptionBinding?.workspace.publicationFence.revoke()
                if let legacy { preparedRuns.finishLegacy(legacy) }
            }
        }
        guard !request.isSubscriptionSummary || subscriptionBinding == nil else {
            continuation.finish(throwing: NativeRuntimeError.unsafeCapabilities); return
        }
        guard !Task.isCancelled, prepared?.isCancelled != true else { continuation.finish(throwing: NativeRuntimeError.cancelled); return }
        if let prepared {
            guard suppliedLegacy == nil, preparedRuns.permits(prepared) else { continuation.finish(throwing: NativeRuntimeError.busy); return }
        } else {
            if legacy == nil {
                do { legacy = try preparedRuns.reserveLegacy(request.requestID, fence: subscriptionBinding?.workspace.publicationFence) }
                catch { continuation.finish(throwing: error); return }
            }
            guard let legacy, preparedRuns.permitsLegacy(legacy), !legacy.isCancelled else {
                continuation.finish(throwing: NativeRuntimeError.cancelled); return
            }
        }
        guard quitID == nil, isConnected, let client else {
            continuation.finish(throwing: NativeRuntimeError.invalidRequest("Connect your Codex subscription in Models settings before sending.")); return
        }
        guard request.subscriptionConnectionID == chatAdmissionID, request.subscriptionConnectionID != nil else {
            continuation.finish(throwing: NativeRuntimeError.invalidRequest("The Codex connection changed. Send again using the current connection.")); return
        }
        guard activeChatRequestID == nil, !loadingModels else { continuation.finish(throwing: NativeRuntimeError.busy); return }
        if let binding = subscriptionBinding {
            guard client.supportsWorkspaceReads, binding.requestID == request.requestID,
                  binding.subscriptionConnectionID == request.subscriptionConnectionID,
                  binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId) else {
                continuation.finish(throwing: NativeRuntimeError.unsafeCapabilities); return
            }
        }
        guard prepared != nil || NativeSubscriptionAttachmentAdmission.codexInput(request) == nil else {
            continuation.finish(throwing: NativeRuntimeError.unsafeCapabilities); return
        }
        let transcript: String
        do { transcript = try NativeCodexChatRuntime.transcript(request) }
        catch { continuation.finish(throwing: error); return }
        guard let owner = connection, !owner.sealed else {
            continuation.finish(throwing: NativeRuntimeError.cancelled); return
        }
        let token = generation
        if let binding = subscriptionBinding {
            publications.removeAll { entry in
                guard let fence = entry.fence else { return true }
                return !fence.authorize(grantID: fence.grantID)
            }
            guard publications.count < 4_096 else {
                continuation.finish(throwing: NativeRuntimeError.busy); return
            }
            publications.append(Publication(binding.workspace.publicationFence))
        }
        if let legacy {
            guard legacy.admit() else { continuation.finish(throwing: NativeRuntimeError.cancelled); return }
            owner.legacyRun = legacy
        }
        activeChatRequestID = request.requestID
        activeWorkspaceFence = subscriptionBinding?.workspace.publicationFence
        admitted = true
        prepared?.attach { @MainActor [self, owner] in
            // A ticket retained after account replacement observes its original
            // connection. It never disconnects the currently selected successor.
            if self.connection === owner { return await self.beginDisconnect(reconnect: true).value }
            if let drain = owner.drain { return await drain.value }
            return owner.cleanupState
        }
        let chatRoot = startRoot(.chat, in: owner) { [weak self] root in
            var textStarted = false
            var outcome: Result<NativeRuntimeEvent, Error>
            do {
                try Task.checkCancellation(); try prepared?.check()
                let currentBinding: NativeSubscriptionRunBinding?
                if let binding = subscriptionBinding {
                    let coordinated = NativeSubscriptionRunBinding(requestID: binding.requestID,
                        subscriptionConnectionID: binding.subscriptionConnectionID, workspace: binding.workspace, browser: binding.browser,
                        isCurrent: { [weak self] in
                            guard await binding.isCurrent() else { return false }
                            return await MainActor.run {
                                guard let self else { return false }
                                return self.generation == token && self.isConnected && self.quitID == nil &&
                                    self.chatAdmissionID == binding.subscriptionConnectionID &&
                                    self.activeChatRequestID == binding.requestID &&
                                    self.activeWorkspaceFence === binding.workspace.publicationFence &&
                                    binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId)
                            }
                        })
                    currentBinding = coordinated
                    guard await coordinated.isCurrent(), !Task.isCancelled else { throw NativeRuntimeError.cancelled }
                } else { currentBinding = nil }
                // Revalidate the actual catalog for this account immediately before
                // admitting a turn. Persisted UI selection is not model authority.
                let available = try await client.models()
                try Task.checkCancellation(); try prepared?.check()
                guard let self, self.generation == token, self.isConnected,
                      self.activeChatRequestID == request.requestID else { throw NativeRuntimeError.cancelled }
                self.models = Self.admittedModels(available, project: self.projectModels); self.hasLoadedModels = true
                guard let selected = self.models.first(where: { $0.id.utf8.elementsEqual(request.provider.modelId.utf8) }) else {
                    throw NativeRuntimeError.runtimeFailure(code: "codex-text-model-unavailable", message: "")
                }
                if prepared?.nativeAdmission.input?.hasImages == true, !selected.supportsImageInput {
                    throw NativeSubscriptionAttachmentAdmission.imageModelError(provider: .codex)
                }
                if let effort = request.reasoningEffort, !selected.supports(reasoningEffort: effort) {
                    throw NativeRuntimeError.invalidRequest("This Codex model no longer reports the selected reasoning effort. Choose an available effort or the provider default.")
                }
                if let binding = currentBinding {
                    guard await binding.isCurrent(), !Task.isCancelled else { throw NativeRuntimeError.cancelled }
                    if let problem = self.projectModelProblem(for: selected.id) {
                        throw NativeRuntimeError.invalidRequest(problem)
                    }
                }
                textStarted = true
                let stream: AsyncThrowingStream<NativeCodexTextEvent, Error>
                if let prepared {
                    let original: NativeCodexPreparedAccountRun
                    if let binding = currentBinding {
                        original = try await client.preparedWorkspaceEvents(model: selected.model, reasoningEffort: request.reasoningEffort, transcript: transcript,
                            binding: binding, timeout: request.timeout, admission: prepared.nativeAdmission, dispatchEvidence: dispatchEvidence)
                    } else {
                        original = try await client.preparedTextEvents(model: selected.model, reasoningEffort: request.reasoningEffort, transcript: transcript,
                            timeout: request.timeout, admission: prepared.nativeAdmission, dispatchEvidence: dispatchEvidence)
                    }
                    prepared.installNative(original)
                    stream = original.events
                } else if let binding = currentBinding {
                    stream = try await client.workspaceReadEvents(model: selected.model, reasoningEffort: request.reasoningEffort, transcript: transcript,
                        binding: binding, timeout: request.timeout)
                } else {
                    stream = try await client.textEvents(model: selected.model, reasoningEffort: request.reasoningEffort, transcript: transcript, timeout: request.timeout)
                }
                var terminalOutput: NativeRuntimeEvent?
                for try await event in stream {
                    try Task.checkCancellation(); try prepared?.check()
                    guard self.generation == token, self.isConnected, self.activeChatRequestID == request.requestID else { throw NativeRuntimeError.cancelled }
                    if let binding = currentBinding {
                        guard await binding.isCurrent(), !Task.isCancelled else { throw NativeRuntimeError.cancelled }
                    }
                    guard terminalOutput == nil else { throw NativeRuntimeError.malformedResponse }
                    let output: NativeRuntimeEvent
                    switch event {
                    case .accepted: output = .accepted
                    case .delta(let text): output = .delta(text)
                    case .completed(let text):
                        // A pane may leave its running state as soon as terminal
                        // output is consumed. Finish all ownership checks first.
                        terminalOutput = .completed(text: text, finishReason: "stop", usage: nil)
                        continue
                    }
                    if let prepared { try prepared.publish(output, to: continuation) }
                    else if case .dropped = continuation.yield(output) { throw NativeRuntimeError.outputTooLarge }
                }
                try Task.checkCancellation(); try prepared?.check()
                if let binding = currentBinding {
                    guard await binding.isCurrent(), !Task.isCancelled else { throw NativeRuntimeError.cancelled }
                }
                guard let terminalOutput else { throw NativeRuntimeError.malformedResponse }
                outcome = .success(terminalOutput)
            } catch {
                let cancelledBeforeFailure = prepared?.isCancelled == true || legacy?.isCancelled == true
                outcome = .failure(error is NativeChatGPTAccountUnavailableError
                    ? NativeRuntimeError.invalidRequest(NativeChatGPTAccountUnavailableError.message)
                    : NativeCodexChatRuntime.failure(error))
                subscriptionBinding?.workspace.publicationFence.revoke()
                let runSettled: Bool
                if self?.usesChatGPTAccount == true, let prepared, !cancelledBeforeFailure {
                    runSettled = await prepared.settleFailedChatGPTRequest()
                } else { runSettled = false }
                if textStarted && !runSettled { prepared?.requestCancellation() }
                if !textStarted { prepared?.finishedWithoutNativeWork() }
                if error is NativeChatGPTAccountUnavailableError, let self, self.generation == token {
                    self.fail(token: token, message: NativeChatGPTAccountUnavailableError.message,
                              diagnostic: .init(phase: .reply, error: error))
                } else if (cancelledBeforeFailure || subscriptionBinding?.workspace.cancellationIntent.isCancelled == true),
                   let self, self.generation == token, self.activeChatRequestID == request.requestID {
                    self.beginDisconnect(reconnect: true)
                } else if case .runtimeFailure(NativeCodexChatRuntime.signedOutCode, _, _)? = NativeCodexChatRuntime.failure(error) as? NativeRuntimeError,
                          let self, self.generation == token {
                    // Settings shows this message and the picker shows Not connected.
                    // Nothing is retried; only example can sign in again.
                    self.fail(token: token, message: "Codex reported that you are signed out. Sign in again to use this subscription.",
                              diagnostic: .init(phase: .reply, category: .authorizationRejected))
                } else if !runSettled, textStarted || error as? NativeCodexTransportError == .sessionExhausted,
                          let self, self.generation == token {
                    let message = error as? NativeCodexTransportError == .sessionExhausted
                        ? "This Codex connection reached its session limit. Reconnect to continue."
                        : "The Codex reply stopped. Reconnect before sending another message."
                    self.fail(token: token, message: message, diagnostic: .init(phase: .reply, error: error))
                }
            }
            let candidate = outcome
            root.joined = { [weak self] in
                guard let self else {
                    prepared?.requestCancellation()
                    subscriptionBinding?.workspace.publicationFence.revoke()
                    owner.chatFinished = { continuation.finish(throwing: NativeRuntimeError.cancelled) }
                    return
                }
                if owner.sealed {
                    prepared?.requestCancellation()
                    // Drain invokes this only after roots and physical cleanup.
                    owner.chatFinished = {
                        switch candidate {
                        case .failure(let error): continuation.finish(throwing: error)
                        case .success: continuation.finish(throwing: NativeRuntimeError.cancelled)
                        }
                    }
                    return
                }
                guard self.connection === owner, self.generation == token,
                      self.isConnected, self.quitID == nil,
                      self.activeChatRequestID == request.requestID else {
                    prepared?.requestCancellation()
                    legacy?.cancel()
                    subscriptionBinding?.workspace.publicationFence.revoke()
                    continuation.finish(throwing: NativeRuntimeError.cancelled); return
                }
                switch candidate {
                case .success(let terminal):
                    let failure: NativeRuntimeError?
                    if let binding = subscriptionBinding,
                       !binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId) {
                        failure = .cancelled
                    } else if let prepared {
                        do { try prepared.publish(terminal, to: continuation); failure = nil }
                        catch { failure = error as? NativeRuntimeError ?? .cancelled }
                    } else {
                        switch continuation.yield(terminal) {
                        case .enqueued: failure = nil
                        case .dropped: failure = .outputTooLarge
                        case .terminated: failure = .cancelled
                        @unknown default: failure = .cancelled
                        }
                    }
                    if let failure {
                        let stopped = prepared?.isCancelled == true || legacy?.isCancelled == true
                        prepared?.requestCancellation()
                        subscriptionBinding?.workspace.publicationFence.revoke()
                        self.beginDisconnect(failure: stopped ? nil : "The Codex reply stopped. Reconnect before sending another message.",
                            reconnect: stopped)
                        owner.chatFinished = { continuation.finish(throwing: failure) }
                        return
                    }
                    // Natural completion preserves the exact publication fence.
                    continuation.finish()
                case .failure(let error): continuation.finish(throwing: error)
                }
                self.activeChatRequestID = nil; self.activeWorkspaceFence = nil
                if owner.listenerEnded && !owner.sealed {
                    self.fail(token: token, message: "The Codex connection ended. Connect again to continue.",
                              diagnostic: .init(phase: .listener, category: .connectionEnded))
                }
            }
        }
        if let task = chatRoot?.task { legacy?.installRoot(task) }
        if let observer = chatRoot?.observer { prepared?.installStoreObserver(observer) }
        else {
            prepared?.finishedWithoutNativeWork()
            prepared?.installStoreObserver(Task {})
            prepared?.requestCancellation()
            continuation.finish(throwing: NativeRuntimeError.busy)
        }
        if let legacy, let observer = chatRoot?.observer {
            Task { @MainActor [self, owner, legacy] in
                await observer.value
                if legacy.isCancelled, self.connection === owner, !owner.sealed {
                    _ = await self.beginDisconnect(reconnect: true).value
                }
                if let drain = owner.drainObserver { _ = await drain.value }
                if !owner.sealed || owner.cleanupState == .settled {
                    self.preparedRuns.finishLegacy(legacy)
                    if owner.legacyRun === legacy { owner.legacyRun = nil }
                }
            }
        } else if let legacy {
            legacy.cancel()
            Task { await self.cancelLegacyChat(legacy) }
        }
    }
    func cancelChat(requestID: String) async {
        guard let legacy = preparedRuns.legacyRun(requestID: requestID) else { return }
        await cancelLegacyChat(legacy)
    }
    func cancelLegacyChat(_ legacy: NativeCodexLegacyRunOwnership) async {
        legacy.cancel()
        guard preparedRuns.permitsLegacy(legacy), connection?.legacyRun === legacy,
              activeChatRequestID == legacy.requestID else { return }
        activeWorkspaceFence?.revoke()
        // Stop closes and drains the exact vendor process, then restores saved
        // account status without a browser. No abandoned vendor turn can continue.
        let cleanupGeneration = UUID()
        _ = await beginDisconnect(cleanupGeneration: cleanupGeneration).value
        if generation == cleanupGeneration, !cleanupIncomplete, state == .disconnected, quitID == nil {
            reconnectSavedAccount()
        }
    }

    var nativeQuitRefusalReason: String? {
        quitID == nil ? nil : "The Codex connection is already preparing to close. Wait for that Quit attempt to finish or cancel it, then try again."
    }

    func prepareForNativeQuit() -> NativeQuitPreparation? {
        guard quitID == nil else { return nil }
        let id = UUID(), token = generation
        return NativeQuitPreparation(hasUnsavedChanges: false,
            isCurrent: { [weak self] in
                guard let self else { return false }
                return self.quitID == id || (self.quitID == nil && self.generation == token)
            },
            freeze: { [weak self] in
                guard let self, self.quitID == nil, self.generation == token else { return false }
                self.revokePublications()
                self.quitID = id; return true
            },
            cancel: { [weak self] in
                guard let self, self.quitID == id else { return }
                self.quitID = nil
                if self.deferredReconnect == self.generation, !self.cleanupIncomplete {
                    self.deferredReconnect = nil
                    self.reconnectSavedAccount()
                }
            },
            drain: { [weak self] in
                guard let self, self.quitID == id else { return false }
                await self.disconnect(); return self.quitID == id && !self.cleanupIncomplete
            })
    }

}
