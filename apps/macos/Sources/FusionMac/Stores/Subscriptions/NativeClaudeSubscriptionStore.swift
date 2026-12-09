import AppKit
import Foundation
import Observation

enum NativeClaudeStoreTaskRole: Hashable, Sendable { case connect, submission, models, retirement }

@MainActor @Observable
final class NativeClaudeSubscriptionStore {
    private(set) var models: [NativeClaudeModel] = []
    private(set) var loadingModels = false
    private(set) var hasLoadedModels = false
    var hasUsableModelCatalog: Bool { isConnected && hasLoadedModels }
    private var lastCatalogAttempt: Date?
    private var checkedConnectionGeneration: UUID?
    private var pendingAccountCheck = false
    private(set) var modelStatus: String?
    private(set) var modelWarning: String?
    var chatAdmissionID: String? { isConnected && quitID == nil && !cleanupIncomplete ? generation.uuidString : nil }
    var workspaceReadsAvailable: Bool { chatAdmissionID != nil && client?.supportsWorkspaceReads == true }
    var workspaceMutationsAvailable: Bool { workspaceReadsAvailable && client?.supportsWorkspaceMutations == true }
    var workspaceCommandsAvailable: Bool { workspaceMutationsAvailable && client?.supportsWorkspaceCommands == true }
    private final class WorkspaceRegistration {
        let binding: NativeSubscriptionRunBinding
        var finished = false
        var cancellation: (@Sendable () async -> NativeRuntimeCleanupState)?
        var cleanup: Task<NativeRuntimeCleanupState, Never>?
        var installationWaiters: [CheckedContinuation<Void, Never>] = []
        var waiters: [CheckedContinuation<Void, Never>] = []
        init(_ binding: NativeSubscriptionRunBinding) { self.binding = binding }
        func install(_ action: @escaping @Sendable () async -> NativeRuntimeCleanupState) {
            guard cancellation == nil else { return }
            cancellation = action
            let pending = installationWaiters; installationWaiters = []
            for waiter in pending { waiter.resume() }
        }
        func startCleanup() {
            guard cleanup == nil else { return }
            cleanup = Task { @MainActor in
                if cancellation == nil && !finished {
                    await withCheckedContinuation { installationWaiters.append($0) }
                }
                if finished { return .settled }
                guard let cancellation else { return .ownershipUnknown }
                return await cancellation()
            }
        }
        func observeCleanup() async -> NativeRuntimeCleanupState {
            startCleanup()
            let state = await cleanup!.value
            // This exact child has returned before retry can discard its handle.
            if state == .pending { cleanup = nil }
            if state == .settled { await wait() }
            return state
        }
        func wait() async {
            if finished { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func finish() {
            guard !finished else { return }
            finished = true
            let installing = installationWaiters; installationWaiters = []
            for waiter in installing { waiter.resume() }
            let pending = waiters; waiters = []
            for waiter in pending { waiter.resume() }
        }
    }
    // Delivery can outlive provider settlement. Weak references preserve account
    // revocation without keeping completed chats or their native handlers alive.
    private final class Publication: @unchecked Sendable {
        weak var fence: NativeWorkspacePublicationFence?
        init(_ fence: NativeWorkspacePublicationFence) { self.fence = fence }
    }
    @ObservationIgnored private var publications: [Publication] = []
    private func revokePublications() {
        for publication in publications { publication.fence?.revoke() }
        publications.removeAll()
    }
    // Every pane/runtime copy shares one exact admission. Native settlement can
    // release an account operation before the outer library acknowledges delivery.
    @ObservationIgnored private let runtimeAdmissions = ClaudeTextCancellationRegistry()
    private var sideChatFailure: (admission: String, code: NativeClaudePlainFailure.Code)?
    var sideChatFailureNotice: String? {
        guard let failure = sideChatFailure, failure.admission == chatAdmissionID else { return nil }
        let category = failure.code.label
            .replacingOccurrences(of: "assistant-error-reported-", with: "")
            .replacingOccurrences(of: "-", with: " ")
        return "Claude side chat failed: \(category). Reconnect Claude or try again."
    }
    func makeSideChatRuntime() -> (any NativeChatRuntime)? {
        guard let admission = chatAdmissionID, sideChatFailure?.admission != admission, let client,
              supportsSideChat(client) else { return nil }
        return makeChatRuntime(sideChat: true)
    }

    private func supportsSideChat(_ client: any NativeClaudeAccountConnecting) -> Bool {
        guard let status = vendorPrograms?.claudeStatus else { return client.supportsSideChat }
        guard status.state == .supported || status.state == .newerThanTested, let version = status.installedVersion,
              let profile = try? NativeClaudeProtocolProfile.verified(version: version) else { return false }
        return profile.supportsSideChat
    }

    func makeChatRuntime() -> any NativeChatRuntime { makeChatRuntime(sideChat: false) }
    private func makeChatRuntime(sideChat: Bool) -> any NativeChatRuntime {
        NativeClaudeTextRuntime(sideChat: sideChat, cancellations: runtimeAdmissions) { [weak self] ticket in
            guard let self, let ticket, ticket == self.chatAdmissionID, let owner = self.connection, let client = owner.client else {
                throw NativeRuntimeError.invalidRequest("Claude sign-in changed or is unavailable. Select the connected account and send again.")
            }
            guard !sideChat || (self.supportsSideChat(client) && self.sideChatFailure?.admission != ticket) else { throw NativeRuntimeError.unsafeCapabilities }
            return .init(client: client, isCurrent: { [weak self] in self?.chatAdmissionID == ticket }, waitForCatalogRefresh: {
                guard let root = owner.roots[.models], !root.observed else { return }
                let id = UUID(), pair = AsyncStream<Void>.makeStream()
                root.catalogWaiters[id] = pair.continuation
                defer { root.catalogWaiters.removeValue(forKey: id) }
                var iterator = pair.stream.makeAsyncIterator()
                _ = await iterator.next()
            }, failed: { [weak self] error in
                guard let self, self.chatAdmissionID == ticket else { return }
                if error as? NativeClaudeAccountError == .cleanupIncomplete {
                    self.beginDisconnect(failure: "Claude Code is still stopping. Retry disconnect before sending another message.")
                } else if sideChat {
                    if error is NativeClaudeReportedAPIError, !NativeClaudeTextDiagnostic.isReportedAuthenticationFailure(error) { return }
                    if !(error is CancellationError), error as? NativeRuntimeError != .cancelled,
                       error as? NativeRuntimeError != .busy, error as? NativeClaudeAccountError != .busy {
                        let failure = NativeClaudePlainFailure(.streamParse, error)
                        self.sideChatFailure = (ticket, failure.code)
                    }
                } else if NativeClaudeTextDiagnostic.isReportedAuthenticationFailure(error) {
                    self.beginDisconnect(failure: "Signed out — sign in again")
                }
            }, completed: { [weak self] in
                guard !sideChat, let self, self.connection === owner, self.chatAdmissionID == ticket else { return }
                self.verifiedTurnGeneration = self.generation
            }, admitWorkspace: { [weak self] binding in
                guard let self, self.connection === owner, !owner.sealed, self.chatAdmissionID == ticket, self.workspaceReadsAvailable else {
                    binding.workspace.publicationFence.revoke()
                    throw NativeRuntimeError.unsafeCapabilities
                }
                guard owner.workspace == nil else { throw NativeRuntimeError.busy }
                guard binding.subscriptionConnectionID == ticket,
                      binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId) else {
                    throw NativeRuntimeError.cancelled
                }
                self.publications.removeAll { entry in
                    guard let fence = entry.fence else { return true }
                    return !fence.authorize(grantID: fence.grantID)
                }
                self.publications.append(Publication(binding.workspace.publicationFence))
                owner.workspace = WorkspaceRegistration(binding)
            }, installWorkspaceCancellation: { binding, action in
                guard let original = owner.workspace,
                      original.binding.requestID == binding.requestID,
                      original.binding.subscriptionConnectionID == binding.subscriptionConnectionID,
                      original.binding.workspace.publicationFence === binding.workspace.publicationFence else { return }
                original.install(action)
                if owner.sealed { original.startCleanup() }
            }, finishWorkspace: { binding in
                guard let original = owner.workspace,
                      original.binding.requestID == binding.requestID,
                      original.binding.subscriptionConnectionID == binding.subscriptionConnectionID,
                      original.binding.workspace.publicationFence === binding.workspace.publicationFence else { return }
                // The exact registration survives store destruction and account
                // retirement. Completion never resolves through a successor.
                original.finish()
                owner.workspace = nil
            })
        }
    }
    enum AuthenticationChoice: String, CaseIterable { case subscription, console }
    enum State: Equatable {
        case disconnected, connecting, awaitingBrowser, connected(NativeClaudeAccountSummary), failed(String), stopping
    }
    private(set) var state: State = .disconnected
    private(set) var cleanupIncomplete = false
    private(set) var activeLoginID: UUID?
    private(set) var authorizationCodeStatus: String?
    private(set) var authorizationCodeSubmitted = false
    private var restoringSavedAccount = false
    private(set) var savedSignInUnavailable = false
    private var savedAccountRetryPending = false
    private var savedAccountRetryUsed = false
    private var requestedSignInChoice: AuthenticationChoice?
    private var generation = UUID()
    private var verifiedTurnGeneration: UUID?
    private var quitID: UUID?
    private final class Root {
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
        var retained: Connection?
        var client: (any NativeClaudeAccountConnecting)?
        var roots: [NativeClaudeStoreTaskRole: Root] = [:]
        var workspace: WorkspaceRegistration?
        var sealed = false
        var frozen = false
        var resumeWaiters: [CheckedContinuation<Void, Never>] = []
        func waitForResume() async {
            if !frozen || sealed { return }
            await withCheckedContinuation { resumeWaiters.append($0) }
        }
        func resume() {
            frozen = false
            let waiters = resumeWaiters; resumeWaiters = []
            for waiter in waiters { waiter.resume() }
        }
        var ready: (() -> Void)?
        var deferredChallenge: NativeClaudeLoginChallenge?
        var cleanupState: NativeRuntimeCleanupState = .pending
        var downstream: Task<NativeRuntimeCleanupState, Never>?
        var drain: Task<NativeRuntimeCleanupState, Never>?
        var drainID: UUID?
        var observer: Task<NativeRuntimeCleanupState, Never>?
    }
    @ObservationIgnored private var connection: Connection?
    private var client: (any NativeClaudeAccountConnecting)? { connection?.client }
    var cleanupState: NativeRuntimeCleanupState { connection?.cleanupState ?? .settled }
    @ObservationIgnored private let taskDidReturnBody: @Sendable (NativeClaudeStoreTaskRole) async -> Void
    @ObservationIgnored private var loginURL: URL?
    private let factory: @Sendable () async throws -> any NativeClaudeAccountConnecting
    private let savedAccountDirectory: URL?
    private let openBrowser: @MainActor (URL) -> Bool
    private let vendorPrograms: NativeVendorProgramSettings?

    var canConnect: Bool {
        guard quitID == nil, !cleanupIncomplete else { return false }
        if restoringSavedAccount, connection?.sealed == false { return true }
        if case .failed = state { return true }
        return state == .disconnected
    }
    var canSubmitAuthorizationCode: Bool { quitID == nil && state == .awaitingBrowser && activeLoginID != nil && !authorizationCodeSubmitted }
    var isConnecting: Bool { state == .connecting || state == .awaitingBrowser }
    var readinessGeneration: UUID { generation }
    var isConnected: Bool { if case .connected = state { return true }; return false }
    var hasVerifiedTurn: Bool { isConnected && verifiedTurnGeneration == generation }
    var hasCheckedConnection: Bool { isConnected && (hasVerifiedTurn || checkedConnectionGeneration == generation) }
    var connectionStatusText: String {
        switch state {
        case .disconnected: savedSignInUnavailable
            ? "No saved Claude sign-in is available. Sign in to continue." : "Not connected"
        case .connecting: "Preparing a private Claude Code connection…"
        case .awaitingBrowser: "Complete sign-in in your browser. Keep this window open while you sign in."
        case .connected(let account):
            hasCheckedConnection ? "Connected · \(account.displayLabel)" : "Signed in (not checked yet)"
        case .stopping: "Disconnecting…"
        case .failed(let message): message
        }
    }
    init(factory: @escaping @Sendable () async throws -> any NativeClaudeAccountConnecting,
         openBrowser: @escaping @MainActor (URL) -> Bool,
         savedAccountDirectory: URL? = nil,
         vendorPrograms: NativeVendorProgramSettings? = nil,
         taskDidReturnBody: @escaping @Sendable (NativeClaudeStoreTaskRole) async -> Void = { _ in }) {
        self.factory = factory; self.openBrowser = openBrowser; self.taskDidReturnBody = taskDidReturnBody
        self.savedAccountDirectory = savedAccountDirectory
        self.vendorPrograms = vendorPrograms
    }
    convenience init() {
        let root = NativeSubscriptionStartupRestorer.accountDirectory("Claude")
        self.init(factory: {
            let launch = try await Task.detached { try NativeClaudeAccountLaunch.prepare(stateRoot: root) }.value
            return NativeClaudeAccountClient(launch: launch, workspaceCapability: .reviewedCommands)
        }, openBrowser: { NSWorkspace.shared.open($0) }, savedAccountDirectory: root, vendorPrograms: .shared)
    }
    deinit {
        for publication in publications { publication.fence?.revoke() }
        if let owner = connection {
            owner.orphanRetirement.retain(Task { @MainActor in
                owner.sealed = true; owner.ready = nil; owner.resume()
                owner.workspace?.binding.workspace.publicationFence.revoke()
                let result: NativeRuntimeCleanupState
                if let drain = owner.drain { result = await drain.value }
                else {
                    let roots = Array(owner.roots)
                    for (_, root) in roots { root.task?.cancel() }
                    Self.startDownstream(owner)
                    let drain = Task { @MainActor in
                        for (role, root) in roots {
                            await root.task?.value
                            Self.observe(root, role: role, owner: owner)
                        }
                        let state = await owner.downstream?.value ?? (owner.client == nil ? .settled : .ownershipUnknown)
                        return await Self.composeWorkspaceCleanup(state, owner: owner)
                    }
                    owner.drain = drain; result = await drain.value
                }
                if result != .settled { owner.retained = owner }
            })
        }
    }
    @discardableResult
    private func startRoot(_ role: NativeClaudeStoreTaskRole, owner: Connection,
                           body: @escaping @MainActor (Root) async -> Void) -> Root? {
        guard !owner.sealed, owner.roots[role] == nil else { return nil }
        let root = Root(), hook = taskDidReturnBody
        let task = Task { await owner.waitForResume(); await body(root); await hook(role) }
        root.task = task; owner.roots[role] = root
        root.observer = Task {
            await task.value
            Self.observe(root, role: role, owner: owner)
        }
        return root
    }
    private static func observe(_ root: Root, role: NativeClaudeStoreTaskRole, owner: Connection) {
        guard !root.observed else { return }
        root.observed = true
        if owner.roots[role] === root { owner.roots[role] = nil }
        let joined = root.joined; root.joined = nil; joined?()
        let waiters = root.catalogWaiters; root.catalogWaiters.removeAll()
        for waiter in waiters.values { waiter.finish() }
        publishReady(owner)
    }
    private static func publishReady(_ owner: Connection) {
        guard !owner.sealed, owner.roots[.connect] == nil, owner.roots[.submission] == nil else { return }
        let ready = owner.ready; owner.ready = nil; ready?()
    }
    private func offerAccount(_ account: NativeClaudeAccountSummary, token: UUID, owner: Connection) {
        owner.ready = { [weak self] in
            guard let self, self.connection === owner, self.generation == token, !owner.sealed else { return }
            self.restoringSavedAccount = false; self.state = .connected(account)
            self.checkedConnectionGeneration = token
            self.loadModels(checkAccount: false)
        }
        Self.publishReady(owner)
    }
    func refreshModelsIfStale(now: Date = Date()) {
        guard lastCatalogAttempt.map({ now.timeIntervalSince($0) >= 300 }) ?? true else { return }
        loadModels(now: now)
    }
    func loadModels(now: Date = Date(), checkAccount: Bool = true) {
        if checkAccount && loadingModels && isConnected {
            pendingAccountCheck = true
            return
        }
        guard quitID == nil, isConnected, !loadingModels, !runtimeAdmissions.isBusy,
              let owner = connection, !owner.sealed, owner.workspace == nil, owner.roots[.models] == nil, let client = owner.client else { return }
        let token = generation
        lastCatalogAttempt = now
        if checkAccount { checkedConnectionGeneration = nil }
        loadingModels = true; modelStatus = nil; modelWarning = nil
        startRoot(.models, owner: owner) { [weak self] root in
            do {
                if checkAccount {
                    guard let state = self?.state, case .connected(let expected) = state else {
                        throw NativeClaudeAccountError.loginFailed
                    }
                    let current = try await client.readAccount()
                    guard self?.connection === owner, self?.generation == token, !owner.sealed else { return }
                    guard let current, current == expected else {
                        self?.beginDisconnect(failure: "Claude sign-in changed. Connect again before sending.")
                        return
                    }
                    try Task.checkCancellation()
                    // Account status and catalog availability are independent evidence.
                    self?.checkedConnectionGeneration = token
                }
                let reported = try await client.models()
                try Task.checkCancellation()
                root.joined = { [weak self] in
                    guard let self, self.connection === owner, self.generation == token, !owner.sealed else { return }
                    self.models = reported.filter(\.isSupported)
                    self.hasLoadedModels = true
                    self.loadingModels = false
                    self.modelWarning = reported.contains(where: { !$0.isSupported })
                        ? "Some reported models require unsupported capabilities or separate usage-credit approval. Those choices are unavailable in Fusion." : nil
                    self.runPendingAccountCheck()
                }
            } catch {
                guard let self, self.connection === owner, self.generation == token, !owner.sealed else { return }
                if error as? NativeClaudeAccountError == .cleanupIncomplete {
                    self.beginDisconnect(failure: "Claude model discovery could not finish cleanup. Retry disconnect before continuing.")
                } else {
                    root.joined = { [weak self] in
                        guard let self, self.connection === owner, self.generation == token, !owner.sealed else { return }
                        self.loadingModels = false
                        self.modelStatus = error as? NativeClaudeAccountError == .busy
                            ? "Claude is busy. Refresh models after the current response finishes."
                            : checkAccount && error as? NativeClaudeAccountError == .loginFailed
                                ? "Claude sign-in could not be checked. Connect again and retry."
                                : "Claude model choices could not be refreshed. Check the connection and retry."
                        self.runPendingAccountCheck()
                    }
                }
            }
        }
    }
    private func runPendingAccountCheck() {
        guard pendingAccountCheck else { return }
        pendingAccountCheck = false
        loadModels(checkAccount: true)
    }
    private static func startDownstream(_ owner: Connection) {
        owner.workspace?.startCleanup()
        guard owner.downstream == nil, let client = owner.client else { return }
        owner.downstream = Task { await client.disconnectState() }
    }
    private static func composeWorkspaceCleanup(_ account: NativeRuntimeCleanupState,
                                                owner: Connection) async -> NativeRuntimeCleanupState {
        if account == .ownershipUnknown { return .ownershipUnknown }
        let workspace = await owner.workspace?.observeCleanup() ?? .settled
        if workspace == .ownershipUnknown { return .ownershipUnknown }
        return account == .settled && workspace == .settled ? .settled : .pending
    }
    func connect(choice: AuthenticationChoice = .subscription) {
        savedAccountRetryPending = false
        if restoringSavedAccount, quitID == nil, connection?.sealed == false {
            requestedSignInChoice = choice
            return
        }
        beginConnection(choice: choice)
    }
    /// Restores only vendor-reported saved status. It never initiates browser login.
    func reconnectSavedAccount() {
        guard canConnect, !restoringSavedAccount,
              NativeSubscriptionStartupRestorer.mayHaveSavedAccount(in: savedAccountDirectory) else { return }
        beginConnection(choice: nil)
    }
    /// One read-only retry for a transient startup failure. Explicit signed-out
    /// status, verification failures and intentional disconnects never enroll.
    func refreshSavedAccountIfNeeded() {
        guard savedAccountRetryPending, !savedAccountRetryUsed, canConnect,
              state != .connecting, cleanupState == .settled else { return }
        savedAccountRetryPending = false
        savedAccountRetryUsed = true
        reconnectSavedAccount()
    }
    private func beginConnection(choice: AuthenticationChoice?) {
        guard canConnect else { return }
        lastCatalogAttempt = nil
        checkedConnectionGeneration = nil; pendingAccountCheck = false
        savedSignInUnavailable = false; savedAccountRetryPending = false
        restoringSavedAccount = choice == nil; requestedSignInChoice = choice
        revokePublications()
        generation = UUID(); let token = generation
        state = .connecting; loginURL = nil; activeLoginID = nil; authorizationCodeStatus = nil; authorizationCodeSubmitted = false
        let owner = Connection(); connection = owner
        startRoot(.connect, owner: owner) { [weak self, factory] _ in
            do {
                guard self != nil, !owner.sealed, !Task.isCancelled else { return }
                let client = try await factory()
                owner.client = client
                guard self?.generation == token, !owner.sealed, !Task.isCancelled else {
                    owner.sealed = true; Self.startDownstream(owner); return
                }
                let saved = try await client.readAccount()
                guard self?.generation == token, !owner.sealed, !Task.isCancelled else { return }
                if let saved { self?.offerAccount(saved, token: token, owner: owner); return }
                guard let choice = self?.requestedSignInChoice else {
                    self?.savedSignInUnavailable = true
                    self?.beginDisconnect(); return
                }
                await owner.waitForResume()
                guard self?.generation == token, !owner.sealed, !Task.isCancelled else { return }
                self?.restoringSavedAccount = false
                try await client.login(subscription: choice == .subscription) { [weak self] challenge in
                    await self?.received(challenge, token: token)
                }
                guard self?.generation == token, !owner.sealed, !Task.isCancelled else { return }
                // A completed login can no longer own a browser challenge,
                // including one deferred while Quit was awaiting a decision.
                owner.deferredChallenge = nil
                self?.loginURL = nil; self?.activeLoginID = nil; self?.state = .connecting
                await owner.waitForResume()
                guard self?.generation == token, !owner.sealed, !Task.isCancelled else { return }
                guard let account = try await client.readAccount() else { throw NativeClaudeAccountError.loginFailed }
                guard self?.generation == token, !owner.sealed, !Task.isCancelled else { return }
                self?.offerAccount(account, token: token, owner: owner)
            } catch {
                guard let self, self.generation == token, self.connection === owner, !owner.sealed else { return }
                if self.restoringSavedAccount, self.requestedSignInChoice == nil, !self.savedAccountRetryUsed,
                   let failure = error as? NativeClaudeAccountError,
                   [.timedOut, .childExited, .launchFailed].contains(failure) {
                    self.savedAccountRetryPending = true
                }
                self.fail(token: token, message: Self.failureMessage(error))
            }
        }
    }
    private func received(_ challenge: NativeClaudeLoginChallenge, token: UUID) {
        guard generation == token, let owner = connection, !owner.sealed, state == .connecting,
              NativeClaudeLoginChallenge.validatedURL(challenge.url.absoluteString) != nil else { return }
        if quitID != nil { owner.deferredChallenge = challenge; return }
        owner.deferredChallenge = nil
        loginURL = challenge.url; activeLoginID = challenge.id; state = .awaitingBrowser
        if !openBrowser(challenge.url) {
            fail(token: token, message: "The browser could not open Claude sign-in. Connect again to retry.")
        }
    }
    func submitAuthorizationCode(_ value: String, loginID: UUID) async {
        guard canSubmitAuthorizationCode, activeLoginID == loginID, let owner = connection,
              !owner.sealed, let client = owner.client, let loginURL else { return }
        let token = generation
        // Validation precedes enrollment/transmission. The code remains transient.
        do { _ = try NativeClaudeManualAuthorizationCode.payload(value, challenge: .init(url: loginURL, id: loginID)) }
        catch NativeClaudeAccountError.staleLogin {
            authorizationCodeStatus = "This code does not match the current sign-in. Use the code from the most recent browser sign-in."; return
        } catch {
            authorizationCodeStatus = "Paste the complete code from Claude, including the # separator, without spaces or line breaks."; return
        }
        authorizationCodeSubmitted = true; authorizationCodeStatus = "Completing sign-in…"
        let root = startRoot(.submission, owner: owner) { [weak self] root in
            do {
                guard !owner.sealed, !Task.isCancelled else { return }
                try await client.submitAuthorizationCode(value, loginID: loginID)
                root.joined = { [weak self] in
                    guard let self, self.generation == token, !owner.sealed, self.activeLoginID == loginID else { return }
                    self.authorizationCodeStatus = "Code sent. Waiting for Claude Code to confirm sign-in…"
                }
            } catch NativeClaudeAccountError.invalidAuthorizationCode {
                root.joined = { [weak self] in
                    guard let self, self.generation == token, !owner.sealed else { return }
                    self.authorizationCodeStatus = "Paste the complete code from Claude, including the # separator, without spaces or line breaks."
                }
            } catch NativeClaudeAccountError.staleLogin {
                root.joined = { [weak self] in
                    guard let self, self.generation == token, !owner.sealed else { return }
                    self.authorizationCodeStatus = "This code does not match the current sign-in. Use the code from the most recent browser sign-in."
                }
            } catch {
                self?.fail(token: token, message: "Claude Code could not receive the sign-in code. Start a fresh sign-in and try again.")
            }
        }
        // Public callers are outside this root. Failure callbacks only initiate
        // retirement, so no root ever awaits a receipt containing itself.
        await root?.observer?.value
    }
    func reopenLogin() {
        guard quitID == nil, state == .awaitingBrowser, let loginURL else { return }
        _ = openBrowser(loginURL)
    }
    func cancel() async { await disconnect() }
    func disconnect() async { _ = await disconnectState() }
    func disconnectState() async -> NativeRuntimeCleanupState {
        savedAccountRetryPending = false; savedSignInUnavailable = false
        return await beginDisconnect().value
    }
    func observeDisconnectCleanup() -> NativeRuntimeCleanupState {
        _ = beginDisconnect(); return cleanupState
    }
    @discardableResult
    private func beginDisconnect(failure: String? = nil) -> Task<NativeRuntimeCleanupState, Never> {
        revokePublications()
        lastCatalogAttempt = nil
        checkedConnectionGeneration = nil; pendingAccountCheck = false
        models = []; loadingModels = false; hasLoadedModels = false; modelStatus = nil; modelWarning = nil
        guard let owner = connection else {
            state = failure.map(State.failed) ?? .disconnected
            cleanupIncomplete = false
            return Task { .settled }
        }
        if let observer = owner.observer { return observer }
        generation = UUID(); owner.sealed = true; owner.ready = nil; owner.deferredChallenge = nil; owner.resume()
        restoringSavedAccount = false; requestedSignInChoice = nil
        state = .stopping; loginURL = nil; activeLoginID = nil
        authorizationCodeStatus = nil; authorizationCodeSubmitted = false
        let roots = Array(owner.roots)
        for (_, root) in roots { root.task?.cancel() }
        Self.startDownstream(owner)
        let id = UUID(), hook = taskDidReturnBody
        let drain = Task { @MainActor in
            for (role, root) in roots {
                await root.task?.value
                Self.observe(root, role: role, owner: owner)
            }
            let state = await owner.downstream?.value ?? (owner.client == nil ? .settled : .ownershipUnknown)
            let result = await Self.composeWorkspaceCleanup(state, owner: owner)
            await hook(.retirement)
            return result
        }
        owner.drain = drain; owner.drainID = id
        let observer = Task { [weak self] in
            let observed = await drain.value
            guard owner.drainID == id else { return owner.cleanupState }
            let result = owner.cleanupState == .ownershipUnknown ? NativeRuntimeCleanupState.ownershipUnknown : observed
            owner.cleanupState = result
            guard let self, self.connection === owner else {
                if result != .settled { owner.retained = owner }
                return result
            }
            self.cleanupIncomplete = result != .settled
            if result == .settled {
                self.connection = nil
                self.state = failure.map(State.failed) ?? .disconnected
            } else {
                if result == .pending {
                    owner.drain = nil; owner.drainID = nil; owner.observer = nil; owner.downstream = nil
                } else { owner.retained = owner }
                self.state = .failed(result == .ownershipUnknown
                    ? "Claude cleanup could not be verified. This connection remains locked."
                    : "Claude Code is still stopping. Retry disconnect before connecting again.")
            }
            return result
        }
        owner.observer = observer
        return observer
    }
    private func fail(token: UUID, message: String) {
        guard generation == token else { return }
        beginDisconnect(failure: message)
    }
    static func failureMessage(_ error: Error) -> String {
        if let rejection = error as? NativeVendorPrograms.CandidateRejection {
            return rejection.errorDescription ?? "The installed Claude Code package could not be verified."
        }
        return switch error as? NativeClaudeAccountError {
        case .missingCLI: NativeVendorPackage.claude.missingMessage
        case .unsupportedVersion: "Fusion could not verify its declared Claude Code \(NativeVendorPackage.claude.version) package."
        case .privateState: "Fusion’s private Claude state contains unsupported permissions, links, or configuration. Your sign-in data was left unchanged."
        case .busy: "Fusion’s Claude connection is already in use. Disconnect the other Fusion instance, then try again."
        case .timedOut: "Claude Code did not respond in time. Try connecting again."
        case .malformedFrame, .outputLimit: "Claude Code returned an unsupported account response. No connection was accepted."
        case .cleanupIncomplete: "Claude Code is still stopping. Retry disconnect before connecting again."
        default: "Claude Code could not confirm sign-in. Check your connection, then try Connect again."
        }
    }
    var nativeQuitRefusalReason: String? {
        quitID == nil ? nil : "The Claude connection is already preparing to close. Wait for that Quit attempt to finish or cancel it, then try again."
    }

    func prepareForNativeQuit() -> NativeQuitPreparation? {
        guard quitID == nil else { return nil }
        let id = UUID(), token = generation
        return NativeQuitPreparation(hasUnsavedChanges: false,
            isCurrent: { [weak self] in
                guard let self else { return false }
                return self.quitID == id || (self.quitID == nil && self.generation == token)
            }, freeze: { [weak self] in
                guard let self, self.quitID == nil, self.generation == token else { return false }
                self.revokePublications()
                self.quitID = id; self.connection?.frozen = true; return true
            }, cancel: { [weak self] in
                guard let self, self.quitID == id else { return }
                self.quitID = nil; self.connection?.resume()
                if let challenge = self.connection?.deferredChallenge {
                    self.received(challenge, token: self.generation)
                }
            },
            drain: { [weak self] in
                guard let self, self.quitID == id else { return false }
                await self.disconnect(); return self.quitID == id && !self.cleanupIncomplete
            })
    }
}
