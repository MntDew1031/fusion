import Foundation
import FusionCore
import Observation

/// One account-selection coordinator for the application. Workspace drafts stay local.
/// Mutating operations remain serialized through cancellation/cleanup, including
/// Keychain writes, so an old attempt cannot erase a later attempt's credential.
@MainActor @Observable
final class NativeConnectionStore {
    enum Phase: Equatable {
        case idle, loading, signingIn, finalizing, reconnecting, refreshing, cancelling, signingOut
        var label: String {
            switch self {
            case .idle: return "Not connected"
            case .loading: return "Loading saved accounts…"
            case .signingIn: return "Waiting for secure sign-in…"
            case .finalizing: return "Finishing account connection…"
            case .reconnecting: return "Checking saved session…"
            case .refreshing: return "Refreshing account session…"
            case .cancelling: return "Cancelling sign-in…"
            case .signingOut: return "Signing out…"
            }
        }
    }

    private struct ServerSelection: Codable {
        let issuer: NativeIssuer
        var needsChatSyncOptIn: Bool
        var verifiedAccount: NativeAccountKey?
        var renewalStoppedSessionId: UUID? = nil
    }

    struct ServerSwitch: Identifiable {
        fileprivate enum Action { case signIn, reconnect(NativeStoredAccount) }
        let id = UUID()
        let from: NativeIssuer
        let to: NativeIssuer
        fileprivate let credential: NativeCredentialKey
        fileprivate let action: Action

        var title: String { "Switch to \(to.authority)?" }
        var message: String { "You'll be signed out of \(from.authority). Chats on this Mac stay here." }
    }

    private static let serverSelectionKey = "fusion.native.serverSelection"
    private static let renewalSignInMessage = "Fusion couldn’t renew this session. Sign in again to reconnect."
    private static let renewalRetryPauses: [TimeInterval] = [10, 30, 90, 180, 300]
    private var serverSelection: ServerSelection?
    private(set) var pendingServerSwitch: ServerSwitch?
    var serverAddress: String { (connected?.issuer ?? serverSelection?.issuer)?.rawValue ?? "" }
    var canRestoreLegacySyncServer: Bool { loaded && phase == .idle && connected == nil && serverSelection == nil }

    func requiresNewSignIn(for account: NativeStoredAccount) -> Bool {
        serverSelection?.verifiedAccount == account.key &&
            serverSelection?.renewalStoppedSessionId == account.session.sessionId
    }

    func restoreLegacySyncServer(_ issuer: NativeIssuer) {
        guard canRestoreLegacySyncServer else { return }
        rememberServer(issuer)
        let restorable = accounts.filter { $0.session.issuer == issuer }
        if restorable.count == 1 { reconnect(restorable[0]) }
    }

    func needsFreshChatSyncOptIn(for issuer: NativeIssuer) -> Bool {
        serverSelection?.issuer == issuer && serverSelection?.needsChatSyncOptIn == true
    }

    func confirmChatSyncOptIn(for account: NativeAccountKey) {
        guard connected?.key == account, needsFreshChatSyncOptIn(for: account.issuer) else { return }
        saveServerSelection(.init(issuer: account.issuer, needsChatSyncOptIn: false, verifiedAccount: account))
    }

    private func rememberServer(_ issuer: NativeIssuer, switched: Bool = false) {
        guard serverSelection?.issuer != issuer || switched else { return }
        saveServerSelection(.init(issuer: issuer, needsChatSyncOptIn: switched || serverSelection != nil))
    }

    private func saveServerSelection(_ choice: ServerSelection) {
        if let serverDefaults, let encoded = try? JSONEncoder().encode(choice) {
            serverDefaults.set(encoded, forKey: Self.serverSelectionKey)
        }
        serverSelection = choice
    }

    private(set) var phase = Phase.idle
    private(set) var accounts: [NativeStoredAccount] = []
    private(set) var connected: NativeSession?
    private(set) var hostedSession: NativeHostedSession?
    private(set) var sessionEndsAt: Date?
    private(set) var renewsAutomatically = false
    private(set) var notice: String?
    private(set) var serverEndedAccount: NativeAccountKey?
    private(set) var hasError = false
    private(set) var diagnostics: [NativeAuthDiagnostic] = []
    let ravenIdentity: NativeAccountRavenIdentityStore
    var isBusy: Bool { operationID != nil }
    var canReloadSavedAccounts: Bool { accountLoadFailed && !loaded && !isBusy }
    private var accountLoadFailed = false

    @ObservationIgnored private let diagnosticLog: (NativeAuthDiagnostic) -> Void
    @ObservationIgnored private let client: any NativeAuthClient
    @ObservationIgnored private let handshakeClient: any NativeHostedHandshaking
    @ObservationIgnored private let vault: any NativeCredentialVault
    @ObservationIgnored private let metadata: any NativeAccountMetadataStorage
    @ObservationIgnored private let browser: any NativeBrowserAuthenticating
    @ObservationIgnored private let installationID: any NativeInstallationIDProviding
    @ObservationIgnored var rememberedConsent: @MainActor (NativeAccountKey) async -> Set<NativeHostedConsentScope> = { _ in [] }
    @ObservationIgnored private let serverDefaults: UserDefaults?
    @ObservationIgnored private var operationID: UUID?
    @ObservationIgnored private var operationTask: Task<Void, Never>?
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var activeToken: NativeAccessToken?
    @ObservationIgnored private var renewalRetry: RenewalRetry?
    @ObservationIgnored private var refreshRefusals: RefreshRefusals?
    @ObservationIgnored private var pendingRotation: PendingRotation?

    private struct RenewalRetry: Equatable {
        let account: NativeStoredAccount
        let step: Int
        let deadline: ContinuousClock.Instant
    }

    private struct RefreshRefusals {
        let key: NativeCredentialKey
        let credentials: NativeSessionCredentials
        let firstAt: ContinuousClock.Instant
        var count: Int
    }

    private struct PendingRotation {
        let original: NativeSessionCredentials
        let grant: NativeSessionGrant
    }
    private var loaded = false
    @ObservationIgnored private var renewalLifecycle: NativeSessionRenewalLifecycle?
    @ObservationIgnored private var timedOutOperationID: UUID?
    @ObservationIgnored private var switchRevocationUnconfirmed = false
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let renewalNow: @Sendable () -> ContinuousClock.Instant
    @ObservationIgnored private let sleep: @Sendable (TimeInterval) async throws -> Void

    init(
        client: any NativeAuthClient = URLSessionNativeAuthClient(),
        handshakeClient: any NativeHostedHandshaking = URLSessionNativeHostedHandshakeClient(),
        vault: any NativeCredentialVault = KeychainNativeCredentialVault(),
        metadata: any NativeAccountMetadataStorage = NativeAccountMetadataStore(),
        browser: (any NativeBrowserAuthenticating)? = nil,
        installationID: any NativeInstallationIDProviding = KeychainNativeInstallationIDStore(),
        serverDefaults: UserDefaults? = nil,
        diagnosticLog: @escaping (NativeAuthDiagnostic) -> Void = { $0.log() },
        now: @escaping @Sendable () -> Date = { Date() },
        renewalNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds(max(0, $0))) }
    ) {
        self.diagnosticLog = diagnosticLog
        self.client = client
        self.handshakeClient = handshakeClient
        self.vault = vault
        self.metadata = metadata
        ravenIdentity = NativeAccountRavenIdentityStore(cache: metadata as? any NativeRavenIdentityCaching)
        self.browser = browser ?? NativeBrowserAuthentication()
        self.installationID = installationID
        self.serverDefaults = serverDefaults
        self.now = now; self.renewalNow = renewalNow; self.sleep = sleep
        if let data = serverDefaults?.data(forKey: Self.serverSelectionKey) {
            serverSelection = try? JSONDecoder().decode(ServerSelection.self, from: data)
            if serverSelection?.renewalStoppedSessionId != nil {
                serverEndedAccount = serverSelection?.verifiedAccount
                notice = Self.renewalSignInMessage
            }
        }
    }

#if FUSION_QA_DEVICE_LINK
    @ObservationIgnored private var deviceLinkQASignInStarted = false

    func startDeviceLinkQASignIn() {
        guard !isBusy, connected == nil else { return }
        requestDeviceLinkQASession(replacing: nil)
    }

    private func requestDeviceLinkQASession(replacing previous: NativeSessionGrant?) {
        let id = begin(previous == nil ? .signingIn : .refreshing, clearConnection: previous == nil)
        operationTask = Task {
            do {
                let grant = try await NativeDeviceLinkQA.signIn()
                try check(id)
                if let previous {
                    guard grant.session.credentialKey == previous.session.credentialKey,
                          grant.session.expiresAt > previous.session.expiresAt else {
                        throw ConnectionError.invalidSession
                    }
                }
                install(grant)
                finish(id)
            } catch {
                if let previous, previous.session.expiresAt > now() {
                    schedule(previous, retryAfter: 10)
                    finish(id, notice: "Waiting for the loopback device-link fixture to renew the session.")
                } else {
                    clearConnection()
                    finish(id, error: "The loopback device-link fixture could not sign in.")
                }
            }
        }
    }
#endif

    func startSessionRenewal() {
#if FUSION_QA_DEVICE_LINK
        guard !deviceLinkQASignInStarted else { return }
        deviceLinkQASignInStarted = true
        startDeviceLinkQASignIn()
#else
        guard renewalLifecycle == nil else { return }
        renewalLifecycle = NativeSessionRenewalLifecycle(connection: self)
        loadAccounts()
        refreshIfNeeded()
#endif
    }

    func loadAccounts() {
        guard !loaded, !isBusy else { return }
        let id = begin(.loading, clearConnection: false)
        operationTask = Task {
            do {
                let saved = try await metadata.load()
                try check(id)
                accounts = saved
                loaded = true
                accountLoadFailed = false
                let restorable = serverSelection.map { selection in
                    saved.filter { $0.session.issuer == selection.issuer }
                } ?? saved
                if connected == nil, serverSelection == nil, restorable.count == 1 {
                    rememberServer(restorable[0].session.issuer)
                }
                finish(id)
                // Keep the last server and account selected, including a paused sign-in.
                if connected == nil, serverSelection?.renewalStoppedSessionId == nil, restorable.count == 1 {
                    reconnect(restorable[0])
                }
            } catch {
                accountLoadFailed = true
                finish(id, error: "Saved accounts could not be read. Existing data has not been reset.")
            }
        }
    }

    func canChooseDifferentAccount(at address: String) -> Bool {
        guard let issuer = try? NativeIssuer(address) else { return false }
        return returningAccount(for: issuer) != nil
    }

    private func returningAccount(for issuer: NativeIssuer) -> NativeAccountKey? {
        if let connected { return connected.issuer == issuer ? connected.key : nil }
        guard serverSelection?.issuer == issuer else { return nil }
        if let verified = serverSelection?.verifiedAccount, verified.issuer == issuer { return verified }
        let saved = accounts.filter { $0.session.issuer == issuer }
        return saved.count == 1 ? saved[0].key : nil
    }

    func connect(to address: String, choosingDifferentAccount: Bool = false) {
        guard !isBusy else { return }
        pendingServerSwitch = nil
        guard let issuer = try? NativeIssuer(address) else {
            hasError = true
            notice = "Enter an HTTPS Fusion server origin without a path, query, or sign-in details. HTTP is allowed only on loopback."
            return
        }
        if requestSwitch(to: issuer, action: .signIn) { return }
        let returning = choosingDifferentAccount ? nil : returningAccount(for: issuer)
        connect(to: issuer, consentScopes: [], for: nil, returning: returning)
    }

    private func requestSwitch(to issuer: NativeIssuer, action: ServerSwitch.Action) -> Bool {
        guard let session = connected, session.issuer != issuer else { return false }
        pendingServerSwitch = .init(from: session.issuer, to: issuer, credential: session.credentialKey, action: action)
        return true
    }

    func cancelServerSwitch(_ request: ServerSwitch) {
        if pendingServerSwitch?.id == request.id { pendingServerSwitch = nil }
    }

    func confirmServerSwitch(_ request: ServerSwitch) {
        guard !isBusy, pendingServerSwitch?.id == request.id, connected?.credentialKey == request.credential else { return }
        switch request.action {
        case .signIn: connect(to: request.to, consentScopes: [], for: nil, switchFrom: request.credential)
        case .reconnect(let account): reconnect(account, switchFrom: request.credential)
        }
    }

    func authorizeVaultSync() { authorize(.vaultSync) }
    func authorizeSharing() { authorize(.share) }
    enum ChatSyncReadiness: Equatable {
        case ready, busy, disconnected, sessionChanged, expired(NativeIssuer), needsHostedCheck, unavailable
    }

    enum ChatSyncApproval {
        case approved
        case refused(String)
    }

    var chatSyncReadiness: ChatSyncReadiness {
        let readiness = Self.chatSyncReadiness(session: connected, hosted: hostedSession, busy: isBusy, now: now())
        if (renewsAutomatically || renewalRetry != nil), case .expired = readiness { return .needsHostedCheck }
        return readiness
    }

    static func chatSyncReadiness(session: NativeSession?, hosted: NativeHostedSession?,
                                  busy: Bool, now: Date) -> ChatSyncReadiness {
        if busy { return .busy }
        guard let session else { return .disconnected }
        guard session.expiresAt > now else { return .expired(session.issuer) }
        guard let hosted, hosted.credentialKey == session.credentialKey else { return .sessionChanged }
        guard hosted.handshake != nil else { return .needsHostedCheck }
        return hosted.advertisesChatSync ? .ready : .unavailable
    }

    func authorizeChatSync(completion: @escaping (ChatSyncApproval) -> Void) {
        authorize(.chatSync, chatSyncCompletion: completion)
    }

#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    private(set) var linkedMacPermissionOfferRevision = UUID()

    private func linkedMacPermissionOfferKey(_ account: NativeAccountKey) -> String {
        "linkedMacDeviceLinkPermissionOffered." + NativeDeviceLinkRelay.accountBinding(for: account)
    }

    var canOfferLinkedMacDeviceLinkPermission: Bool {
        _ = linkedMacPermissionOfferRevision
        guard !isBusy, let account = connected?.key, let hostedSession,
              hostedSession.advertisesDeviceLink, hostedSession.advertisesLinkedMacWeb,
              !hostedSession.hasCurrentDeviceLinkConsent else { return false }
        return serverDefaults?.bool(forKey: linkedMacPermissionOfferKey(account)) == false
    }

    func offerLinkedMacDeviceLinkPermission() {
        guard canOfferLinkedMacDeviceLinkPermission, let account = connected?.key else { return }
        serverDefaults?.set(true, forKey: linkedMacPermissionOfferKey(account))
        linkedMacPermissionOfferRevision = UUID()
        authorizeDeviceLink { _ in }
    }

    func linkedMacAccountAccess() async -> NativeMacPeerFirstPair.AccountAccess? {
        guard let session = connected else { return nil }
        guard let hostedSession, hostedSession.credentialKey == session.credentialKey else { return nil }
        guard hostedSession.advertisesLinkedMacWeb else { return nil }
        guard hostedSession.hasCurrentDeviceLinkConsent else {
            return .init(account: session.key, hasDeviceLinkPermission: false, web: nil)
        }
        let grant = hostedSession.deviceLinkGrantID
        let installation = await installationID.identifier()
        guard !Task.isCancelled, connected?.credentialKey == session.credentialKey,
              self.hostedSession === hostedSession, hostedSession.deviceLinkGrantID == grant else { return nil }
        return .init(account: session.key, hasDeviceLinkPermission: true,
            web: installation.flatMap { hostedSession.linkedMacWebRelay(installationID: $0) })
    }
#endif

    func authorizeDeviceLink(completion: @escaping (Result<Void, NativeDeviceLinkAuthorizationError>) -> Void) {
        guard !isBusy, let session = connected, session.expiresAt > now(),
              let hostedSession, hostedSession.credentialKey == session.credentialKey,
              !hostedSession.isBlocked else {
            completion(.failure(.sessionUnavailable))
            return
        }
        guard hostedSession.advertisesDeviceLink else {
            completion(.failure(.unavailable))
            return
        }
        if hostedSession.hasCurrentDeviceLinkConsent {
            guard hostedSession.deviceLinkRelay() != nil else {
                completion(.failure(.unavailable))
                return
            }
            completion(.success(()))
            return
        }
        connect(to: session.issuer, consentScopes: session.consentScopes.union([.deviceLink]),
                for: session.credentialKey, deviceLinkCompletion: completion)
    }

    private func authorize(_ scope: NativeHostedConsentScope,
                           chatSyncCompletion: ((ChatSyncApproval) -> Void)? = nil) {
        guard !isBusy, let session = connected, let hostedSession,
              hostedSession.credentialKey == session.credentialKey else {
            chatSyncCompletion?(.refused("The account connection changed. Check the connection and try again."))
            return
        }
        let offered: Bool
        switch scope {
        case .share: offered = hostedSession.canRequestShareConsent
        case .vaultSync: offered = hostedSession.canRequestVaultSyncConsent
        case .chatSync: offered = hostedSession.canRequestChatSyncConsent
        case .deviceLink: offered = false  // Uses the versioned capability and current-session checks above.
        }
        guard offered else {
            chatSyncCompletion?(.refused("The current session cannot request chat sync permission. Check the connection and try again."))
            return
        }
        let scopes: Set<NativeHostedConsentScope> = scope == .share ? [.share] : session.consentScopes.union([scope])
        connect(to: session.issuer, consentScopes: scopes, for: session.credentialKey,
                chatSyncCompletion: chatSyncCompletion)
    }

    private func connect(to issuer: NativeIssuer, consentScopes: Set<NativeHostedConsentScope>, for account: NativeCredentialKey?,
                         switchFrom: NativeCredentialKey? = nil,
                         returning: NativeAccountKey? = nil,
                         chatSyncCompletion: ((ChatSyncApproval) -> Void)? = nil,
                         deviceLinkCompletion: ((Result<Void, NativeDeviceLinkAuthorizationError>) -> Void)? = nil) {
        guard !isBusy else {
            chatSyncCompletion?(.refused("An account operation is in progress. Try again when it finishes."))
            deviceLinkCompletion?(.failure(.sessionUnavailable))
            return
        }
        let id = begin(.signingIn, clearConnection: false)
        operationTask = Task {
            var start: NativeAuthStart?
            var attempt: NativeAuthAttempt?
            var provisional: NativeSessionGrant?
            var failureStage: NativeAuthDiagnostic.Stage?
            var credentialWriteAttempted = false
            var metadataWriteAttempted = false
            var priorAccount: NativeStoredAccount?
            var browserDeadline: Task<Void, Never>?
            defer { browserDeadline?.cancel() }
            do {
                let capabilities = try await validatedServer(issuer)
                try check(id)
                if deviceLinkCompletion != nil && !capabilities.advertisesDeviceLink {
                    throw NativeDeviceLinkAuthorizationError.unavailable
                }
                var requestedScopes = consentScopes
                if let returning {
                    var restorable: Set<NativeHostedConsentScope> = [.chatSync]
                    if capabilities.advertisesDeviceLink { restorable.insert(.deviceLink) }
                    requestedScopes = await rememberedConsent(returning).intersection(restorable)
                    try check(id)
                }
                if let switchFrom {
                    try await signOutForSwitch(from: switchFrom, to: issuer)
                    phase = .signingIn
                } else if account == nil {
                    rememberServer(issuer)
                }
                // Sharing uses a separate temporary grant, never the installation session.
                let identifier = capabilities.advertisesInstallationID && requestedScopes != [.share]
                    ? await installationID.identifier() : nil
                try check(id)
                let challenge = try NativePKCE.makeAttempt(issuer: issuer, consentScopes: requestedScopes,
                                                           installationID: identifier)
                attempt = challenge
                let transaction = try await client.start(challenge)
                start = transaction
                try check(id)
                browserDeadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(max(0, transaction.expiresAt.timeIntervalSinceNow))) }
                    catch { return }
                    guard let self, self.operationID == id, self.phase == .signingIn else { return }
                    self.timedOutOperationID = id
                    self.cancelSignIn()
                }
                let url = try await browser.authenticate(
                    at: transaction.authorizationURL,
                    callbackScheme: "com.obsidian-raven.fusion.mac.dev"
                )
                browserDeadline?.cancel()
                browserDeadline = nil
                try check(id)
                let callback = try NativeAuthCallback.parse(url, start: transaction, attempt: challenge, now: Date())
                failureStage = .exchange
                let grant = try await client.exchange(start: transaction, code: callback.code, attempt: challenge)
                failureStage = nil
                provisional = grant
                try check(id)
                if chatSyncCompletion != nil, grant.session.key == account?.account, !grant.session.hasChatSyncConsent {
                    throw ConnectionError.missingChatSyncConsent
                }
                if deviceLinkCompletion != nil, !grant.session.consentScopes.contains(.deviceLink) {
                    throw NativeDeviceLinkAuthorizationError.consentNotGranted
                }
                if let returning,
                   !grant.session.account.ownerId.utf8.elementsEqual(returning.ownerId.utf8) {
                    throw ConnectionError.differentReturningAccount
                }
                let scopesMatch = returning == nil
                    ? grant.session.consentScopes == requestedScopes
                    : grant.session.consentScopes.isSubset(of: requestedScopes)
                guard grant.session.issuer == issuer, grant.session.expiresAt > now(),
                      scopesMatch,
                      account.map({ expected in
                          connected?.credentialKey == expected &&
                              grant.session.account.ownerId.utf8.elementsEqual(expected.account.ownerId.utf8) &&
                              grant.session.sessionId != expected.sessionId
                      }) ?? true,
                      requestedScopes == [.share] || !capabilities.refreshSupported || grant.refreshCredential != nil else {
                    throw ConnectionError.invalidSession
                }
                if requestedScopes == [.share] {
                    guard let hostedSession, hostedSession.installShareConsent(grant) else {
                        throw ConnectionError.invalidSession
                    }
                    finish(id, notice: "Sharing allowed for this session.")
                    return
                }
                priorAccount = try await metadata.load().first(where: { $0.key == grant.session.key })
                try check(id)
                credentialWriteAttempted = true
                failureStage = .keychainWrite
                try await vault.saveCredentials(grant.credentials, for: grant.session.credentialKey)
                failureStage = nil
                try check(id)
                metadataWriteAttempted = true
                guard try await metadata.replace(NativeStoredAccount(session: grant.session), expecting: priorAccount) else {
                    metadataWriteAttempted = false
                    throw ConnectionError.invalidSession
                }
                try check(id)
                accounts = try await metadata.load()
                try check(id)
                guard accounts.contains(NativeStoredAccount(session: grant.session)) else {
                    throw ConnectionError.invalidSession
                }
                // The replacement is now durably committed. Cancellation no
                // longer rolls it back after retirement of the previous token.
                phase = .finalizing
                let priorRetired = await retirePreviousSession(priorAccount, replacing: grant.session)
                install(grant)
                loaded = true
                if priorRetired {
                    finish(id, notice: "Account connected.")
                } else {
                    finish(id, error: "Account connected, but cleanup of its previous session was not fully confirmed. Remote access may remain until that sign-in ends on the server; a saved old credential may remain in Keychain.")
                }
                chatSyncCompletion?(.approved)
                if let deviceLinkCompletion {
                    let linkedSession = hostedSession
#if !FUSION_QA_DEVICE_LINK
                    linkedSession?.checkConnection(checkEvents: false)
                    await linkedSession?.waitForCurrentOperation()
#endif
                    if linkedSession === hostedSession, linkedSession?.canUseDeviceLinkRelay == true {
                        deviceLinkCompletion(.success(()))
                    } else {
                        deviceLinkCompletion(.failure(.unavailable))
                    }
                }
            } catch {
                let wasCancelled = Task.isCancelled || error is CancellationError
                if let failureStage, !(error is CancellationError) { record(failureStage, error: error) }
                let didTimeOut = timedOutOperationID == id
                browserDeadline?.cancel()
                // Cleanup runs in a fresh task: the cancelled login task must not
                // automatically cancel its own remote revocation request.
                let client = self.client, vault = self.vault, metadata = self.metadata
                let cleanup = await Task {
                    var success = true
                    if let start, let attempt {
                        do { try await client.cancel(start: start, attempt: attempt) }
                        catch { self.record(.transactionCancel, error: error); success = false }
                    }
                    if let provisional, provisional.session.issuer == issuer,
                       provisional.session.sessionId != account?.sessionId {
                        do { try await client.revoke(issuer: issuer, accessToken: provisional.accessToken) }
                        catch { self.record(.sessionRevoke, error: error); success = false }
                        if credentialWriteAttempted {
                            do { try await vault.remove(for: provisional.session.credentialKey) }
                            catch { self.record(.keychainRemove, error: error); success = false }
                        }
                        if metadataWriteAttempted {
                            do { try await metadata.restore(priorAccount, replacing: NativeStoredAccount(session: provisional.session)) }
                            catch { success = false }
                        }
                    }
                    if consentScopes == [.share] { return (succeeded: success, accounts: nil as [NativeStoredAccount]?) }
                    let saved = try? await metadata.load()
                    return (succeeded: success && saved != nil, accounts: saved)
                }.value
                if let saved = cleanup.accounts {
                    accounts = saved
                    loaded = true
                    accountLoadFailed = false
                }
                let cleanupSucceeded = cleanup.succeeded
                if didTimeOut {
                    finish(id, error: cleanupSucceeded ? "Sign-in timed out. Start again to get a fresh authorization request." : "Sign-in timed out. Remote cancellation was not confirmed; remote access may remain until that sign-in ends on the server.")
                } else if wasCancelled {
                    finish(id, notice: cleanupSucceeded ? "Sign-in cancelled." : "Sign-in cancelled locally. Remote cancellation could not be confirmed; remote access may remain until that sign-in ends on the server.")
                } else if let serverError = (error as? ConnectionError)?.serverSelectionMessage {
                    finish(id, error: serverError)
                } else if cleanupSucceeded, let rateLimitMessage = Self.rateLimitMessage(for: error) {
                    finish(id, error: rateLimitMessage)
                } else if cleanupSucceeded, let identityError = error as? NativeIdentityError {
                    finish(id, error: identityError.localizedDescription)
                } else if cleanupSucceeded, let presentationError = error as? NativeBrowserAuthentication.PresentationError {
                    finish(id, error: presentationError.localizedDescription)
                } else {
                    finish(id, error: cleanupSucceeded
                        ? "Could not connect securely. Check that this server supports Fusion native sign-in, then try again."
                        : "Connection failed. Credential cleanup could not be confirmed; do not use this saved session. Remote access may remain until that sign-in ends on the server.")
                }
                if let chatSyncCompletion {
                    let message: String
                    if !cleanupSucceeded {
                        message = "Chat sync approval did not finish and account cleanup could not be confirmed. See Connection status."
                    } else if didTimeOut {
                        message = "Chat sync approval timed out. Turn on the switch to try again."
                    } else if wasCancelled {
                        message = "Chat sync approval was cancelled."
                    } else if error as? ConnectionError == .missingChatSyncConsent {
                        message = "The server did not grant chat sync permission. Turn on the switch to try again."
                    } else if error as? ConnectionError == .invalidSession {
                        message = "The server returned a different or invalid session. Check your account and try again."
                    } else {
                        message = notice ?? "Chat sync approval could not finish. Try again."
                    }
                    chatSyncCompletion(.refused(message))
                }
                if let deviceLinkCompletion {
                    let reason: NativeDeviceLinkAuthorizationError
                    if !cleanupSucceeded { reason = .sessionUnavailable }
                    else if wasCancelled { reason = .cancelled }
                    else { reason = error as? NativeDeviceLinkAuthorizationError ?? .consentNotGranted }
                    deviceLinkCompletion(.failure(reason))
                }
            }
        }
    }

    func cancelSignIn() {
        guard phase == .signingIn || phase == .reconnecting || phase == .refreshing else { return }
        phase = .cancelling
        operationTask?.cancel()
        browser.cancel()
    }

    func reconnect(_ account: NativeStoredAccount) {
        guard !isBusy, !requiresNewSignIn(for: account) else { return }
        pendingServerSwitch = nil
        if requestSwitch(to: account.session.issuer, action: .reconnect(account)) { return }
        reconnect(account, switchFrom: nil)
    }

    private func reconnect(_ account: NativeStoredAccount, switchFrom: NativeCredentialKey?) {
        let id = begin(.reconnecting, clearConnection: switchFrom == nil && connected?.credentialKey != account.session.credentialKey)
        operationTask = Task {
            do {
                let issuer = account.session.issuer
                if switchFrom != nil || serverSelection?.issuer != issuer {
                    _ = try await validatedServer(issuer)
                    try check(id)
                    if let switchFrom {
                        try await signOutForSwitch(from: switchFrom, to: issuer)
                        phase = .reconnecting
                    } else {
                        rememberServer(issuer)
                    }
                }
                try check(id)
                await verifySavedAccount(account, id: id)
            } catch {
                if Task.isCancelled || error is CancellationError {
                    finish(id, notice: "Reconnect cancelled.")
                } else {
                    finish(id, error: (error as? ConnectionError)?.serverSelectionMessage
                           ?? "Saved session could not be verified. Check your connection, then reconnect.")
                }
            }
        }
    }

    func signOut() {
        guard !isBusy, let session = connected else { return }
        let token = pendingRotation?.grant.accessToken ?? activeToken
        let id = begin(.signingOut)
        operationTask = Task {
            let (localCleared, metadataCleared, remoteRevoked, identityCleared) = await retireForSignOut(session, token: token)
            if !localCleared {
                finish(id, error: "Disconnected, but the saved Keychain credential could not be removed. Retry removal when Keychain is available.")
            } else if !metadataCleared {
                finish(id, error: "Credential removed locally, but the saved account list could not be updated. Remote revocation " + (remoteRevoked ? "was confirmed." : "was not confirmed; remote access may remain until that sign-in ends on the server."))
            } else if !identityCleared {
                finish(id, error: "Signed out on this Mac, but Raven’s saved identity could not be removed.")
            } else if !remoteRevoked {
                finish(id, notice: "Signed out locally. Remote revocation was not confirmed; remote access may remain until that sign-in ends on the server.")
            } else {
                finish(id, notice: "Signed out of Fusion Mac. Your browser sign-in is unchanged.")
            }
        }
    }

    private func validatedServer(_ issuer: NativeIssuer) async throws -> NativeCapabilityDescriptor {
        do {
            let capabilities = try await client.capabilities(issuer: issuer)
            guard capabilities.issuer == issuer,
                  Set(capabilities.capabilities).count == capabilities.capabilities.count,
                  Set(NativeCapability.allCases).isSubset(of: capabilities.capabilities) else { throw ConnectionError.notFusionServer }
            return capabilities
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw ConnectionError.notFusionServer
        }
    }

    private func signOutForSwitch(from credential: NativeCredentialKey, to issuer: NativeIssuer) async throws {
        guard let session = connected, session.credentialKey == credential else {
            throw ConnectionError.invalidSession
        }
        let token = pendingRotation?.grant.accessToken ?? activeToken
        phase = .signingOut
        clearConnection()
        let (localCleared, metadataCleared, remoteRevoked, _) = await retireForSignOut(session, token: token)
        guard localCleared && metadataCleared else { throw ConnectionError.switchCleanupFailed }
        switchRevocationUnconfirmed = !remoteRevoked
        rememberServer(issuer, switched: true)
    }

    private func retireForSignOut(_ session: NativeSession, token: NativeAccessToken?) async
        -> (localCleared: Bool, metadataCleared: Bool, remoteRevoked: Bool, identityCleared: Bool) {
        var localCleared = false
        var metadataCleared = false
        var remoteRevoked = false
        let revokeToken: NativeAccessToken?
        if let token {
            revokeToken = token
        } else {
            revokeToken = try? await vault.load(for: session.credentialKey)
        }
        let identityCleared = await ravenIdentity.forget(session.credentialKey)
        do {
            try await vault.remove(for: session.credentialKey)
            localCleared = true
            try await metadata.remove(key: session.key, matchingSessionId: session.sessionId)
            metadataCleared = true
            accounts = try await metadata.load()
        } catch {
            if !localCleared { record(.keychainRemove, error: error) }
        }
        if let revokeToken {
            do { try await client.revoke(issuer: session.issuer, accessToken: revokeToken); remoteRevoked = true }
            catch { record(.sessionRevoke, error: error) }
        }
        return (localCleared, metadataCleared, remoteRevoked, identityCleared)
    }

    /// Forgetting a saved record grants no remote authority and never uploads files.
    func removeSavedAccount(_ account: NativeStoredAccount) {
        guard !isBusy, connected?.key != account.key else { return }
        let id = begin(.signingOut, clearConnection: false)
        operationTask = Task {
            var credentialRemoved = false
            do {
                try await vault.remove(for: account.session.credentialKey)
                credentialRemoved = true
                await ravenIdentity.forget(account.session.credentialKey)
                try await metadata.remove(key: account.key, matchingSessionId: account.session.sessionId)
                accounts = try await metadata.load()
                finish(id, notice: "Saved account removed from this Mac. Remote access may remain until that sign-in ends on the server.")
            } catch {
                if !credentialRemoved { record(.keychainRemove, error: error) }
                finish(id, error: "Saved account could not be removed. No credential cleanup has been assumed.")
            }
        }
    }

    func waitForCurrentOperation() async {
        while let task = operationTask { await task.value }
    }

    private enum ConnectionError: Error, Equatable {
        case invalidSession, missingCredential, supersededAccount, missingChatSyncConsent, notFusionServer, switchCleanupFailed, differentReturningAccount

        var serverSelectionMessage: String? {
            switch self {
            case .notFusionServer: "That address isn't a Fusion server."
            case .switchCleanupFailed: "Could not remove the saved session for the previous server. The server was not switched."
            case .differentReturningAccount: "The browser used a different account. Sign in with the saved account or choose Sign in to a different account."
            default: nil
            }
        }
    }

    private func begin(_ phase: Phase, clearConnection: Bool = true) -> UUID {
        let id = UUID()
        operationID = id
        self.phase = phase
        pendingServerSwitch = nil
        timedOutOperationID = nil
        switchRevocationUnconfirmed = false
        notice = nil
        hasError = false
        diagnostics = []
        if clearConnection { self.clearConnection() }
        return id
    }

    private func check(_ id: UUID) throws {
        try Task.checkCancellation()
        guard operationID == id else { throw CancellationError() }
    }

    private func retirePreviousSession(_ prior: NativeStoredAccount?, replacing session: NativeSession) async -> Bool {
        guard let prior, prior.key == session.key, prior.session.sessionId != session.sessionId else { return true }
        var succeeded = true
        var previousToken: NativeAccessToken?
        do { previousToken = try await vault.load(for: prior.session.credentialKey) }
        catch { succeeded = false }
        // Exact session key only: never erase the replacement or another account.
        await ravenIdentity.forget(prior.session.credentialKey)
        do { try await vault.remove(for: prior.session.credentialKey) }
        catch { record(.keychainRemove, error: error); succeeded = false }
        if let previousToken {
            do { try await client.revoke(issuer: prior.session.issuer, accessToken: previousToken) }
            catch { record(.sessionRevoke, error: error); succeeded = false }
        }
        return succeeded
    }

    private func clearConnection() {
        hostedSession?.invalidate()
        ravenIdentity.bind(scope: nil, grantID: nil, support: nil, client: nil)
        hostedSession = nil
        connected = nil
        activeToken = nil
        renewalRetry = nil
        refreshRefusals = nil
        pendingRotation = nil
        sessionEndsAt = nil
        renewsAutomatically = false
        expiryTask?.cancel()
    }

    private func retainAccount(_ grant: NativeSessionGrant) {
        connected = grant.session
        activeToken = grant.accessToken
        sessionEndsAt = grant.refreshCredential?.expiresAt ?? grant.session.expiresAt
        renewsAutomatically = grant.refreshCredential != nil
    }

    private func install(_ grant: NativeSessionGrant) {
        renewalRetry = nil
        refreshRefusals = nil
        pendingRotation = nil
        retainAccount(grant)
        serverEndedAccount = nil
        let account = grant.session.key
        if serverSelection?.verifiedAccount != account || serverSelection?.renewalStoppedSessionId != nil {
            saveServerSelection(.init(issuer: account.issuer,
                                      needsChatSyncOptIn: needsFreshChatSyncOptIn(for: account.issuer),
                                      verifiedAccount: account))
        }
        if let hostedSession, hostedSession.credentialKey == grant.session.credentialKey {
            hostedSession.update(grant)
        } else {
            hostedSession?.invalidate()
            hostedSession = NativeHostedSession(grant: grant, client: handshakeClient, now: now,
                                                checkRejectedSession: { [weak self] key, token in
                self?.checkRejectedSession(key: key, token: token)
            })
        }
        schedule(grant)
    }

    private func checkRejectedSession(key: NativeCredentialKey, token: NativeAccessToken) {
        guard !isBusy, renewalRetry == nil, let session = connected,
              session.credentialKey == key, activeToken == token else { return }
        let id = begin(.refreshing, clearConnection: false)
        let account = NativeStoredAccount(session: session)
        operationTask = Task { await verifySavedAccount(account, id: id, checkAccessFirst: true) }
    }

    private func schedule(_ grant: NativeSessionGrant, retryAfter: TimeInterval? = nil) {
        expiryTask?.cancel()
#if FUSION_QA_DEVICE_LINK
        let delay = retryAfter ?? max(0, grant.session.expiresAt.timeIntervalSince(now()) - 25)
#else
        let canExtend = grant.refreshCredential.map { $0.expiresAt > grant.session.expiresAt } ?? false
        let delay = retryAfter ?? max(0, grant.session.expiresAt.timeIntervalSince(now()) - (canExtend ? 60 : 0))
#endif
        let sleep = self.sleep
        expiryTask = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            guard !Task.isCancelled, let self, self.connected?.credentialKey == grant.session.credentialKey,
                  self.activeToken == grant.accessToken else { return }
            if self.isBusy {
                self.schedule(grant, retryAfter: 10)
            } else {
                self.refreshIfNeeded()
                // A clock adjustment can make this wake early; keep the Date deadline armed.
                if !self.isBusy, self.connected?.credentialKey == grant.session.credentialKey,
                   self.activeToken == grant.accessToken { self.schedule(grant) }
            }
        }
    }

    /// Every trigger rechecks wall time; an expired access token is never sent for account access.
    func refreshIfNeeded() {
        guard !isBusy else { return }
#if FUSION_QA_DEVICE_LINK
        guard let session = connected, let token = activeToken,
              session.expiresAt.timeIntervalSince(now()) <= 25 else { return }
        requestDeviceLinkQASession(replacing: NativeSessionGrant(session: session, accessToken: token))
#else
        if let renewalRetry {
            if renewalRetry.deadline <= renewalNow() { startRenewal(renewalRetry.account) }
            return
        }
        guard let session = connected else { return }
        let canExtend = renewsAutomatically && (sessionEndsAt ?? session.expiresAt) > session.expiresAt
        guard session.expiresAt.timeIntervalSince(now()) <= (canExtend ? 60 : 0) else { return }
        startRenewal(NativeStoredAccount(session: session))
#endif
    }

    private func startRenewal(_ account: NativeStoredAccount) {
        let id = begin(.refreshing, clearConnection: false)
        operationTask = Task { await verifySavedAccount(account, id: id) }
    }

    private func scheduleRenewalRetry(_ account: NativeStoredAccount, minimumDelay: TimeInterval) {
        let lastStep = renewalRetry?.account.session.credentialKey == account.session.credentialKey ? renewalRetry?.step : nil
        let step = min((lastStep ?? -1) + 1, Self.renewalRetryPauses.count - 1)
        let delay = max(minimumDelay, Self.renewalRetryPauses[step])
        let deadline = renewalNow().advanced(by: .seconds(delay))
        let retry = RenewalRetry(account: account, step: step, deadline: deadline)
        renewalRetry = retry
        if connected == nil { connected = account.session }
        armRenewalRetry(retry)
    }

    private func armRenewalRetry(_ retry: RenewalRetry, minimumDelay: TimeInterval = 0) {
        expiryTask?.cancel()
        let remaining = renewalNow().duration(to: retry.deadline).components
        let delay = max(minimumDelay, Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18)
        let sleep = self.sleep
        expiryTask = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            guard !Task.isCancelled, let self, self.renewalRetry == retry else { return }
            if self.isBusy {
                self.armRenewalRetry(retry, minimumDelay: 10)
            } else if retry.deadline > self.renewalNow() {
                self.armRenewalRetry(retry)
            } else {
                self.startRenewal(retry.account)
            }
        }
    }

    private func recordRefreshRefusal(_ credentials: NativeSessionCredentials, key: NativeCredentialKey) -> Bool {
        let receivedAt = renewalNow()
        if let previous = refreshRefusals, previous.key == key, previous.credentials == credentials {
            let count = min(previous.count + 1, 3)
            refreshRefusals?.count = count
            return count == 3 && previous.firstAt.duration(to: receivedAt) >= .seconds(120)
        }
        refreshRefusals = RefreshRefusals(key: key, credentials: credentials, firstAt: receivedAt, count: 1)
        return false
    }

    private func verifySavedAccount(_ requested: NativeStoredAccount, id: UUID, checkAccessFirst: Bool = false) async {
        var account = requested
        var credentials: NativeSessionCredentials?
        do {
            credentials = try await vault.loadCredentials(for: account.session.credentialKey)
            try check(id)
            guard let credentials else { throw ConnectionError.missingCredential }

            if let activeToken, credentials.accessToken != activeToken {
                // A different process may have saved the next pair and its metadata.
                accounts = try await metadata.load()
                try check(id)
                if let current = currentSnapshot(of: account) {
                    account = current
                } else if accounts.contains(where: { $0.key == account.key }) {
                    throw ConnectionError.supersededAccount
                } else {
                    throw ConnectionError.invalidSession
                }
            }
            if credentials.refreshCredential != nil {
                if connected == nil || activeToken == nil {
                    retainAccount(NativeSessionGrant(session: account.session, accessToken: credentials.accessToken,
                                                     refreshCredential: credentials.refreshCredential))
                }
                phase = .refreshing
            }

            if checkAccessFirst, pendingRotation == nil, renewalRetry == nil, activeToken == credentials.accessToken,
               account.session.expiresAt > now() {
                do {
                    let session = try await client.session(issuer: account.session.issuer, accessToken: credentials.accessToken)
                    try check(id)
                    guard session.credentialKey == account.session.credentialKey,
                          session.account.organizationId == account.session.account.organizationId
                    else { throw NativeSessionIdentityMismatch() }
                    finish(id)
                    return
                } catch let error as NativeIdentityError where error == .signedOut && credentials.refreshCredential != nil {
                    // A stale access token cannot establish that a renewable session ended.
                    try check(id)
                }
            }
            let grant = try await verify(account, credentials: credentials, id: id)
            install(grant)
            finish(id)
        } catch {
            if error is NativeSessionIdentityMismatch {
                guard operationID == id, !Task.isCancelled else {
                    finish(id, quietly: true)
                    return
                }
                clearConnection()
                finish(id, error: "The server returned a different session. Reconnect to the saved account.")
                return
            }
            if error as? ConnectionError == .supersededAccount {
                clearConnection()
                finish(id)
                return
            }
            if error as? NativeIdentityError == .signedOut, let credentials, !Task.isCancelled,
               await forgetDenied(account, credentials: credentials) {
                finish(id, error: "Signed out on this Mac. Sign in again")
                return
            }
            var minimumDelay: TimeInterval = (Self.rateLimitMessage(for: error) != nil || error as? NativeIdentityError == .expired) ? 60 : 0
            if error is NativeRefreshGrantRefused, !Task.isCancelled, let credentials {
                if recordRefreshRefusal(credentials, key: account.session.credentialKey),
                   await forgetDenied(account, credentials: credentials, renewalRefused: true) {
                    finish(id, error: Self.renewalSignInMessage)
                    return
                }
                minimumDelay = refreshRefusals?.count == 1 ? 30 : 90
            }
            scheduleRenewalRetry(currentSnapshot(of: account) ?? account, minimumDelay: minimumDelay)
            finish(id, quietly: true)
        }
    }

    private func currentSnapshot(of account: NativeStoredAccount) -> NativeStoredAccount? {
        accounts.first {
            $0.session.credentialKey == account.session.credentialKey &&
                $0.session.account.organizationId == account.session.account.organizationId
        }
    }

    private func verify(_ account: NativeStoredAccount, credentials: NativeSessionCredentials, id: UUID) async throws -> NativeSessionGrant {
        let key = account.session.credentialKey
        let grant: NativeSessionGrant
        if let pending = pendingRotation, pending.grant.session.credentialKey == key,
           pending.grant.session.account.organizationId == account.session.account.organizationId,
           pending.original == credentials || pending.grant.credentials == credentials {
            grant = pending.grant
        } else {
            pendingRotation = nil
            if let refresh = credentials.refreshCredential {
                guard refresh.expiresAt > now() else { throw NativeIdentityError.expired }
                grant = try await client.refresh(session: account.session, credential: refresh)
            } else {
                guard account.session.expiresAt > now() else { throw NativeIdentityError.expired }
                grant = NativeSessionGrant(session: try await client.session(issuer: account.session.issuer, accessToken: credentials.accessToken),
                                           accessToken: credentials.accessToken)
            }
            guard credentials.refreshCredential == nil || grant.refreshCredential != nil
            else { throw ConnectionError.invalidSession }
            guard grant.session.credentialKey == key,
                  grant.session.account.organizationId == account.session.account.organizationId
            else { throw NativeSessionIdentityMismatch() }
            guard !grant.session.hasShareConsent, grant.session.expiresAt > now()
            else { throw ConnectionError.invalidSession }
            if grant.refreshCredential != nil {
                // Once the server rotates, the old pair may already be spent.
                pendingRotation = PendingRotation(original: credentials, grant: grant)
            }
        }

        try check(id)
        if grant.refreshCredential != nil, credentials != grant.credentials {
            let current = try await vault.loadCredentials(for: key)
            try check(id)
            guard current == credentials || current == grant.credentials else { throw ConnectionError.invalidSession }
            if current != grant.credentials {
                do { try await vault.saveCredentials(grant.credentials, for: key) }
                catch { record(.keychainWrite, error: error); throw error }
                try check(id)
            }
        }
        let updated = NativeStoredAccount(session: grant.session)
        _ = try await metadata.replace(updated, expecting: account)
        try check(id)
        accounts = try await metadata.load()
        try check(id)
        guard accounts.contains(updated) else {
            if currentSnapshot(of: account) == nil && accounts.contains(where: { $0.key == account.key }) {
                throw ConnectionError.supersededAccount
            }
            throw ConnectionError.invalidSession
        }
        return grant
    }

    private func forgetDenied(_ account: NativeStoredAccount, credentials: NativeSessionCredentials,
                              renewalRefused: Bool = false) async -> Bool {
        hostedSession?.invalidate()
        hostedSession = nil
        do {
            guard try await vault.removeCredentials(credentials, for: account.session.credentialKey) else { return false }
        } catch {
            record(.keychainRemove, error: error)
        }
        serverEndedAccount = account.key
        if renewalRefused || (serverSelection?.issuer == account.key.issuer && serverSelection?.verifiedAccount == nil) {
            saveServerSelection(.init(issuer: account.key.issuer,
                                      needsChatSyncOptIn: needsFreshChatSyncOptIn(for: account.key.issuer),
                                      verifiedAccount: account.key,
                                      renewalStoppedSessionId: renewalRefused ? account.session.sessionId : nil))
        }
        clearConnection()
        await ravenIdentity.forget(account.session.credentialKey)
        try? await metadata.restore(nil, replacing: account)
        if let saved = try? await metadata.load() { accounts = saved }
        return true
    }

    private static func rateLimitMessage(for error: Error) -> String? {
        if let rateLimit = error as? NativeAuthRateLimitError { return rateLimit.errorDescription }
        if error as? NativeAuthStatus == .http(429) { return NativeAuthRateLimitError.fallbackMessage }
        return nil
    }

    private func record(_ stage: NativeAuthDiagnostic.Stage, error: Error) {
        let status: NativeAuthStatus? = switch error {
        case let authStatus as NativeAuthStatus: authStatus
        case is NativeAuthRateLimitError: .http(429)
        default: nil
        }
        let diagnostic = NativeAuthDiagnostic(stage: stage, status: status)
        // Bound the Account summary to one entry for each fixed failure stage.
        if let index = diagnostics.firstIndex(where: { $0.stage == stage }) {
            if diagnostics[index].status == nil { diagnostics[index] = diagnostic }
        } else { diagnostics.append(diagnostic) }
        diagnosticLog(diagnostic)
    }

    private func finish(_ id: UUID, notice: String? = nil, error: String? = nil, quietly: Bool = false) {
        guard operationID == id else { return }
        operationID = nil
        operationTask = nil
        phase = .idle
        var message = error ?? notice
        if message == nil, serverSelection?.renewalStoppedSessionId != nil {
            message = Self.renewalSignInMessage
        }
        if switchRevocationUnconfirmed {
            let warning = "Signed out of the previous server locally. Remote revocation was not confirmed."
            message = message.map { $0 + " " + warning } ?? warning
        }
        if quietly {
            self.notice = message
            hasError = false
            return
        }
        self.notice = diagnostics.isEmpty ? message : (message ?? "Account operation failed.") + " " + diagnostics.map(\.message).joined(separator: " ")
        hasError = error != nil || !diagnostics.isEmpty
    }
}
