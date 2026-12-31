import Foundation
import FusionCore
import Observation

/// Negotiation belongs to one verified native session, never to the server or account globally.
@MainActor @Observable
final class NativeHostedSession {
    let credentialKey: NativeCredentialKey
    private(set) var handshake: NativeHostedHandshake?
    private(set) var isBlocked = false
    private(set) var isRunning = false
    private(set) var notice: String?
    private(set) var hasError = false
    private(set) var receivedReady = false
    private(set) var receivedFinish = false
    private(set) var vaultGrantID = UUID()
    private(set) var vaultServiceDisabled = false
    private(set) var chatSyncGrantID = UUID()
    private(set) var deviceLinkGrantID = UUID()
    private(set) var accountRavenGrantID = UUID()
    @ObservationIgnored private var accountRavenLease = NativeMemoryVault.Lease()
    @ObservationIgnored private var deviceLinkLease = NativeMemoryVault.Lease()
    @ObservationIgnored private var chatSyncLease = NativeMemoryVault.Lease()
    private(set) var shareGrantID = UUID()
    private(set) var shareServiceDisabled = false
    @ObservationIgnored private var shareLease = NativeMemoryVault.Lease()
    @ObservationIgnored private var shareGrant: NativeSessionGrant?
    @ObservationIgnored private var vaultLease = NativeMemoryVault.Lease()
    @ObservationIgnored private var grant: NativeSessionGrant?
    @ObservationIgnored private let client: any NativeHostedHandshaking
    @ObservationIgnored private let stream: any NativeHostedEventStreaming
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var operationID: UUID?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let checkRejectedSession: @MainActor @Sendable (NativeCredentialKey, NativeAccessToken) -> Void

    init(grant: NativeSessionGrant,
         client: any NativeHostedHandshaking = URLSessionNativeHostedHandshakeClient(),
         stream: any NativeHostedEventStreaming = URLSessionNativeHostedEventClient(),
         now: @escaping @Sendable () -> Date = { Date() },
         checkRejectedSession: @escaping @MainActor @Sendable (NativeCredentialKey, NativeAccessToken) -> Void = { _, _ in }) {
        self.grant = grant
        credentialKey = grant.session.credentialKey
        self.client = client; self.stream = stream; self.now = now
        self.checkRejectedSession = checkRejectedSession
    }

    func update(_ grant: NativeSessionGrant) {
        guard self.grant != nil, grant.session.credentialKey == credentialKey else { invalidate(); return }
        cancel()
        revokeVaultAccess()
        revokeChatSyncAccess()
        revokeDeviceLinkAccess()
        revokeAccountRavenAccess()
        self.grant = grant
    }

    func invalidate() {
        cancel()
        revokeVaultAccess()
        revokeChatSyncAccess()
        revokeDeviceLinkAccess()
        revokeAccountRavenAccess()
        revokeShareAccess()
        grant = nil
    }

    var advertisesVaultSync: Bool {
        !isBlocked && !vaultServiceDisabled && handshake?.isCompatible == true &&
            handshake?.capabilities.contains(NativeSession.vaultSyncCapability) == true
    }

    var advertisesChatSync: Bool {
        !isBlocked && handshake?.isCompatible == true &&
            handshake?.capabilities.contains(NativeSession.chatSyncCapability) == true
    }

    var hasCurrentChatSyncConsent: Bool {
        _ = chatSyncGrantID
        return grant?.session.hasChatSyncConsent == true && (grant?.session.expiresAt ?? .distantPast) > now()
    }

    var canRequestChatSyncConsent: Bool {
        advertisesChatSync && !hasCurrentChatSyncConsent && (grant?.session.expiresAt ?? .distantPast) > now()
    }

    func chatSyncClient(transport: any NativeHTTPTransport = CookieFreeNativeHTTPTransport()) -> NativeChatSyncClient? {
        guard advertisesChatSync, hasCurrentChatSyncConsent, let grant else { return nil }
        let publication = NativeMemoryVault.ImportPublication(lease: chatSyncLease, deadline: grant.session.expiresAt, now: now)
#if FUSION_QA_PROFILE
        let transport = NativeChatSyncLoopbackQA.transport ?? transport
#endif
        return .init(grant: grant, transport: transport, authorize: { try publication.active {} },
                     now: now, publication: publication)
    }

    private func revokeChatSyncAccess() {
        chatSyncLease.revoke()
        chatSyncLease = NativeMemoryVault.Lease()
        chatSyncGrantID = UUID()
    }

    var advertisesAccountRaven: Bool {
        _ = accountRavenGrantID
        return !isBlocked && handshake?.isCompatible == true &&
            handshake?.capabilities.contains("account-raven-v1") == true &&
            (grant?.session.expiresAt ?? .distantPast) > now()
    }

    var advertisesAccountRavenPrivacy: Bool {
        advertisesAccountRaven && handshake?.capabilities.contains("account-raven-privacy-v1") == true
    }

    /// Nil means discovery has not answered, so an offline cache can still be shown.
    var accountRavenIdentityCapability: Bool? {
        guard let handshake else { return nil }
        return !isBlocked && handshake.isCompatible && handshake.capabilities.contains("account-raven-v1") &&
            handshake.capabilities.contains(NativeAccountRavenIdentity.capability)
    }

    func accountRavenClient(onIdentityVersion: @escaping @Sendable (String) -> Void = { _ in }) -> NativeAccountRavenClient? {
        guard advertisesAccountRaven, let grant else { return nil }
        let publication = NativeMemoryVault.ImportPublication(
            lease: accountRavenLease, deadline: grant.session.expiresAt, now: now)
        let check = checkRejectedSession
        return NativeAccountRavenClient(grant: grant, publication: publication,
                                        supportsPrivacy: advertisesAccountRavenPrivacy,
                                        supportsIdentity: accountRavenIdentityCapability == true,
                                        onIdentityVersion: onIdentityVersion, onIdentityAuthorizationDenied: {
            Task { @MainActor in check(grant.session.credentialKey, grant.accessToken) }
        }, now: now)
    }

    /// Brief requests share the existing owner session and revocation boundary.
    /// Construction performs no discovery, chat work or Brief request.
    func homeBriefClient(transport: any NativeHTTPTransport = CookieFreeNativeHTTPTransport(reportsHTTPStatus: true)) -> NativeHomeBriefClient? {
        guard advertisesAccountRaven, let grant else { return nil }
        let publication = NativeMemoryVault.ImportPublication(
            lease: accountRavenLease, deadline: grant.session.expiresAt, now: now)
        let check = checkRejectedSession
        return NativeHomeBriefClient(grant: grant, transport: transport, publication: publication, now: now,
            onAuthorizationDenied: {
                Task { @MainActor in check(grant.session.credentialKey, grant.accessToken) }
            })
    }

    private func revokeAccountRavenAccess() {
        accountRavenLease.revoke()
        accountRavenLease = NativeMemoryVault.Lease()
        accountRavenGrantID = UUID()
    }

    var hasCurrentDeviceLinkConsent: Bool {
        _ = deviceLinkGrantID
        return grant?.session.hasDeviceLinkConsent == true && (grant?.session.expiresAt ?? .distantPast) > now()
    }

    var advertisesDeviceLink: Bool {
#if FUSION_QA_DEVICE_LINK
        _ = deviceLinkGrantID
        return !isBlocked && grant?.session.issuer == NativeDeviceLinkQA.issuer &&
            grant?.session.consentScopes == [.deviceLink]
#else
        !isBlocked && handshake?.isCompatible == true &&
            handshake?.capabilities.contains(NativeSession.deviceLinkCapability) == true
#endif
    }

    var advertisesDeviceLinkRaven: Bool {
#if FUSION_QA_DEVICE_LINK
        _ = deviceLinkGrantID
        return !isBlocked && grant?.session.issuer == NativeDeviceLinkQA.issuer &&
            grant?.session.consentScopes == [.deviceLink]
#else
        !isBlocked && handshake?.isCompatible == true &&
            handshake?.capabilities.contains(NativeSession.deviceLinkRavenCapability) == true
#endif
    }

    var canUseDeviceLinkRelay: Bool { advertisesDeviceLink && hasCurrentDeviceLinkConsent }

    func deviceLinkRelay() -> NativeDeviceLinkRelay? {
        guard canUseDeviceLinkRelay, let grant else { return nil }
        let publication = NativeMemoryVault.ImportPublication(
            lease: deviceLinkLease, deadline: grant.session.expiresAt, now: now)
#if FUSION_QA_DEVICE_LINK
        let transport = CookieFreeNativeHTTPTransport(configuration: NativeDeviceLinkQA.sessionConfiguration())
        return NativeDeviceLinkRelay(grant: grant, transport: transport,
                                     authorize: { try publication.active {} }, now: now)
#else
        let verify = checkRejectedSession
        let key = credentialKey
        let token = grant.accessToken
        let supportsPresence = handshake?.capabilities.contains("device-link-presence-v1") == true
#if DEBUG && !FUSION_RELEASE_BUILD
        let supportsMacPeers = handshake?.capabilities.contains("device-link-mac-v1") == true
#else
        let supportsMacPeers = false
#endif
        return NativeDeviceLinkRelay(grant: grant, authorize: { try publication.active {} }, now: now,
                                     supportsPresence: supportsPresence,
                                     supportsMacPeers: supportsMacPeers,
                                     sessionRejected: { await verify(key, token) })
#endif
    }

#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    var advertisesLinkedMacWeb: Bool {
        guard let capabilities = handshake?.capabilities else { return false }
        return capabilities.contains(NativeMacPeerWebFallbackClient.capability) &&
            capabilities.contains(NativeMacPeerWebFallbackClient.pauseCapability)
    }

    func linkedMacWebRelay(installationID: UUID) -> NativeMacPeerWebFallbackClient? {
        guard canUseDeviceLinkRelay, let grant, advertisesLinkedMacWeb else { return nil }
        let publication = NativeMemoryVault.ImportPublication(
            lease: deviceLinkLease, deadline: grant.session.expiresAt, now: now)
        let check = checkRejectedSession
        let token = grant.accessToken
        let credential = credentialKey
        return .init(grant: grant, installationID: installationID, advertised: true,
            pauseAdvertised: true,
            authorize: { try publication.active {} }, now: now,
            sessionRejected: { await check(credential, token) })
    }
#endif

    private func revokeDeviceLinkAccess() {
        deviceLinkLease.revoke()
        deviceLinkLease = NativeMemoryVault.Lease()
        deviceLinkGrantID = UUID()
    }

    var hasCurrentVaultConsent: Bool {
        _ = vaultGrantID
        return grant?.session.hasVaultSyncConsent == true && (grant?.session.expiresAt ?? .distantPast) > now()
    }

    var canRequestVaultSyncConsent: Bool {
        advertisesVaultSync && !hasCurrentVaultConsent && (grant?.session.expiresAt ?? .distantPast) > now()
    }

    func vaultAccess(transport: any NativeHTTPTransport = CookieFreeNativeHTTPTransport(),
                     verifySelection: @escaping @MainActor @Sendable () throws -> Void = {},
                     selectionLease: NativeMemoryVault.Lease? = nil) -> VaultAccess? {
        guard advertisesVaultSync, hasCurrentVaultConsent, let grant, let handshake else { return nil }
        let publication = NativeMemoryVault.ImportPublication(lease: vaultLease, deadline: grant.session.expiresAt, now: now)
        return VaultAccess(key: credentialKey.account, generation: vaultGrantID, publication: publication,
            client: NativeVaultSyncClient(grant: grant, handshake: handshake, handshakeIssuer: credentialKey.account.issuer,
                transport: transport, now: now, verifySelection: verifySelection, authorize: {
                    if let selectionLease { try selectionLease.active { try publication.active {} } }
                    else { try publication.active {} }
                }))
    }

    func disableVaultSync(_ accessID: UUID) {
        guard accessID == vaultGrantID else { return }
        vaultServiceDisabled = true
        revokeVaultAccess()
    }

    private func revokeVaultAccess() {
        vaultLease.revoke()
        vaultLease = NativeMemoryVault.Lease()
        vaultGrantID = UUID()
    }

    var advertisesSharing: Bool {
        !isBlocked && !shareServiceDisabled && handshake?.isCompatible == true &&
            handshake?.capabilities.contains(NativeSession.shareCapability) == true
    }

    var hasCurrentShareConsent: Bool {
        _ = shareGrantID
        guard let shareGrant, let grant else { return false }
        return min(shareGrant.session.expiresAt, grant.session.expiresAt) > now()
    }

    var canRequestShareConsent: Bool {
        advertisesSharing && !hasCurrentShareConsent && (grant?.session.expiresAt ?? .distantPast) > now()
    }

    func installShareConsent(_ candidate: NativeSessionGrant) -> Bool {
        guard canRequestShareConsent, candidate.session.hasShareConsent, candidate.session.expiresAt > now(),
              candidate.session.issuer == credentialKey.account.issuer,
              candidate.session.account.ownerId.utf8.elementsEqual(credentialKey.account.ownerId.utf8),
              candidate.session.sessionId != credentialKey.sessionId else { return false }
        revokeShareAccess()
        shareGrant = candidate
        return true
    }

    func shareAccess(transport: any NativeHTTPTransport = CookieFreeNativeHTTPTransport()) -> ShareAccess? {
        guard advertisesSharing, hasCurrentShareConsent, let shareGrant, let grant, let handshake else { return nil }
        let publication = NativeMemoryVault.ImportPublication(lease: shareLease,
            deadline: min(shareGrant.session.expiresAt, grant.session.expiresAt), now: now)
        return ShareAccess(generation: shareGrantID,
            client: NativeShareClient(grant: shareGrant, handshake: handshake, handshakeIssuer: credentialKey.account.issuer,
                transport: transport, now: now, authorize: { try publication.active {} }))
    }

    func disableSharing(_ accessID: UUID) {
        guard accessID == shareGrantID else { return }
        shareServiceDisabled = true
        revokeShareAccess()
    }

    func expireSharing(_ accessID: UUID) {
        guard accessID == shareGrantID else { return }
        revokeShareAccess()
    }

    func presentShareError(_ error: Error, generation: UUID) -> String? {
        guard !(error is CancellationError), generation == shareGrantID else { return nil }
        let rejection = error as? NativeShareError ?? .unavailable
        switch rejection {
        case .serviceDisabled: disableSharing(generation)
        case .consentRequired, .unauthorized, .forbidden: expireSharing(generation)
        default: break
        }
        return rejection.localizedDescription
    }

    private func revokeShareAccess() {
        shareLease.revoke()
        shareLease = NativeMemoryVault.Lease()
        shareGrantID = UUID()
        shareGrant = nil
    }

    struct ShareAccess: Sendable {
        let generation: UUID
        let client: NativeShareClient
    }

    struct VaultAccess: Sendable {
        let key: NativeAccountKey
        let generation: UUID
        let publication: NativeMemoryVault.ImportPublication
        let client: NativeVaultSyncClient
    }

    func cancel() {
        if isRunning { notice = "Hosted check cancelled." }
        operationID = nil
        task?.cancel()
        task = nil
        isRunning = false
    }

    /// The native bearer authorizes this event check only; it grants no hosted chat authority.
    func checkConnection(checkEvents: Bool = true) {
        guard !isRunning, !isBlocked else { return }
        guard let grant, grant.session.expiresAt > now() else {
            notice = NativeHostedError.sessionUnavailable.localizedDescription; hasError = true
            return
        }
        let id = UUID()
        operationID = id; isRunning = true
        receivedReady = false; receivedFinish = false; hasError = false
        notice = handshake == nil ? "Negotiating hosted protocol…" : "Checking hosted event stream…"
        task = Task {
            do {
                if handshake == nil {
                    let value = try await client.handshake(issuer: grant.session.issuer, accessToken: grant.accessToken)
                    try check(id)
                    handshake = value
                    if !value.isCompatible || !value.capabilities.contains("account-raven-v1") {
                        revokeAccountRavenAccess()
                    }
                    if !value.isCompatible || !value.capabilities.contains(NativeSession.deviceLinkCapability) {
                        revokeDeviceLinkAccess()
                    }
                    if let error = value.incompatibility { throw error }
                }
                guard let handshake, handshake.isCompatible else { throw NativeHostedError.updateRequired }
                if checkEvents {
                    guard handshake.capabilities.contains("hosted-events") else { throw NativeHostedError.invalidResponse }
                    try check(id)
                    notice = "Checking hosted event stream…"
                    try await stream.events(issuer: grant.session.issuer, accessToken: grant.accessToken) { [weak self] event in
                        try await self?.receive(event, operationID: id)
                    }
                    try check(id)
                    guard receivedReady, receivedFinish else { throw NativeHostedError.invalidResponse }
                }
                notice = "Hosted protocol verified. Account access only."
            } catch {
                guard operationID == id else { return }
                if error as? NativeHostedError == .unauthorized {
                    checkRejectedSession(credentialKey, grant.accessToken)
                }
                if (error as? NativeHostedError)?.requiresUpdate == true {
                    isBlocked = true
                    revokeAccountRavenAccess()
                    revokeDeviceLinkAccess()
                }
                hasError = !(error is CancellationError)
                notice = error is CancellationError ? "Hosted check cancelled." :
                    (error as? NativeHostedStreamError)?.localizedDescription ??
                    ((error as? NativeHostedError) ?? .unavailable).localizedDescription
            }
            guard operationID == id else { return }
            operationID = nil; task = nil; isRunning = false
        }
    }

    func waitForCurrentOperation() async { await task?.value }

    private func check(_ id: UUID) throws {
        try Task.checkCancellation()
        guard operationID == id, let grant else { throw CancellationError() }
        guard grant.session.expiresAt > now() else { throw NativeHostedError.sessionUnavailable }
    }

    private func receive(_ event: NativeHostedEvent, operationID id: UUID) throws {
        try check(id)
        switch event {
        case .ready: receivedReady = true
        case .finish: receivedFinish = true
        }
    }
}
