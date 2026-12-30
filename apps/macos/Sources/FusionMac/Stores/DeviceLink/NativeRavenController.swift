import CryptoKit
import Foundation
import FusionCore
import Observation

/// Controller-role device-link store for pairing and chatting with Raven from
/// the Mac app. Uses its own Keychain account (`raven-controller`) and shares
/// the hosted session's single SSE stream via `NativeDeviceLinkStreamMultiplexer`
/// so `NativeDeviceLinkHost` continues acting as the computer role for phones.
@MainActor
@Observable
final class NativeRavenController {
    static let keychainAccount = "raven-controller"
    static let showRavenDefaultsKey = "fusion.native.raven.showInSidebar"
    static let pairingWaitTimeout: Duration = .seconds(30)
    static let startAdmissionTimeout: Duration = .seconds(30)
    static let projectProbeTimeout: Duration = .seconds(12)
    static let projectProbeInterval: Duration = .seconds(15)

    enum PresenceStatus: Equatable, Sendable {
        case online
        case offline
        case paused

        var accessibilityLabel: String {
            switch self {
            case .online: "Online"
            case .offline: "Offline"
            case .paused: "Paused or waiting for approval"
            }
        }
    }

    enum PairingFailure: Equatable, Sendable {
        case invalidQR
        case invalidCode
        case noOffer
        case expired
        case wordsMismatch
        case verification
        case ravenDidNotFinish
        case unreachable
        case unauthorized
        case limit
        case storageUnavailable

        var message: String {
            switch self {
            case .invalidQR:
                "That doesn't look like a Raven pairing code for this account. Check the text and try again."
            case .invalidCode:
                "Enter the 6-character code shown in Raven."
            case .noOffer:
                "No active pairing offer was found from Raven. Start pairing in Raven first, then try again."
            case .expired:
                "That pairing offer expired. Start again."
            case .wordsMismatch:
                "The words didn't match. Start a new offer in Raven."
            case .verification:
                "Couldn't verify Raven. Start a new offer in Raven and try again."
            case .ravenDidNotFinish:
                "Raven didn't finish linking. Start again."
            case .unreachable:
                "Couldn't reach Fusion. Check your connection and try again."
            case .unauthorized:
                "Reconnect your Fusion account to link Raven."
            case .limit:
                "Too many linked agents or offers are active. Remove an old link and try again."
            case .storageUnavailable:
                "Unlock secure storage to save the Raven link."
            }
        }
    }

    /// Distinct states following 78T's pairing rules: never a spinner alongside an error.
    enum PairingState: Equatable, Sendable {
        case idle
        case entering(offers: [NativeDeviceLinkOffer], isLoadingOffers: Bool)
        case claiming
        case waitingForWords
        case comparing(words: [String], offerID: String, expiresAt: Date)
        case waitingForRaven(offerID: String, expiresAt: Date)
        case linked
        case failed(PairingFailure)

        var isWorking: Bool {
            switch self {
            case .claiming, .waitingForWords, .waitingForRaven: true
            default: false
            }
        }

        var hasError: Bool {
            if case .failed = self { return true }
            return false
        }
    }

    struct LinkedAgent: Equatable, Sendable {
        let linkID: String
        let linkedAt: Date
        let confirmed: Bool
    }

    struct Message: Identifiable, Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case user
            case reply(isStreaming: Bool)
            case approval(id: String, deadline: Date, result: Bool?)
            case status
        }

        let id: String
        var text: String
        var kind: Kind
    }

    struct ActiveRun: Equatable, Sendable {
        let id: String
        let chatID: String
        let projectID: String
        let modelID: String?
        let prompt: String
        var admitted: Bool
        var stopping: Bool
        var decisionsSent: Set<String>
    }

    private struct SavedLink: Codable, Equatable {
        let material: NativeDeviceLinkMaterial
        let linkedAt: Date
        var confirmed: Bool
        var attachedSessionID: UUID
        var sendCounter: UInt64 = 1
        var receiveCounter: UInt64 = 1
        var selectedProjectID: String?
        var selectedModelID: String?
        var approvalMode: NativeDeviceLinkMode = .askForApproval
        var receivedDigests: [Data] = []
        var receiveIssue: NativeDeviceLinkReceiveIssue?
        var receiveRecovery: NativeDeviceLinkReceiveRecovery?
        var outbox: [String] = []
    }

    private struct PersistedState: Codable, Equatable {
        var identity: Data
        var signingIdentity: Data
        var link: SavedLink?
    }

    private enum ActiveCeremony {
        case qr(NativeRavenQRController)
        case typed(NativeRavenTypedController, revealed: Bool)

        func cancel() {
            switch self {
            case .qr(let controller): controller.cancel()
            case .typed(let controller, _): controller.cancel()
            }
        }
    }

    private struct PendingPairing {
        let generation: UUID
        let offerID: String
        var ceremony: ActiveCeremony?
        var receipts: [Data] = []
    }

    // MARK: - Observed presentation state

    private(set) var pairingState: PairingState = .idle
    private(set) var linkedAgent: LinkedAgent?
    private(set) var isConnected = false
    private(set) var isPeerOnline = false
    private(set) var isPaused = false
    private(set) var isAuthorizing = false
    private(set) var needsLinkConsent = false
    private(set) var statusMessage: String?

    private(set) var projects: [NativeDeviceLinkBody.Project] = []
    private(set) var projectsLoaded = false
    var selectedProjectID: String?
    private(set) var supportsModels = false
    private(set) var models: [NativeDeviceLinkBody.Model] = []
    private(set) var modelsLoaded = false
    private(set) var defaultModelID: String?
    var selectedModelID: String?
    var approvalMode: NativeDeviceLinkMode = .askForApproval

    private(set) var messages: [Message] = []
    private(set) var activeRun: ActiveRun?
    var draft: String = ""
    private(set) var chatError: String?
    private(set) var lastStartExpiredPrompt: String?
    private(set) var lastModelUnavailableCount = 0

    /// Explicit override persisted in UserDefaults. `nil` means the user has not chosen.
    private var showRavenOverride: Bool?

    var isLinked: Bool { linkedAgent?.confirmed == true }
    private(set) var needsPairing = false

    var ravenVisibilityEnabled: Bool {
        get { showRavenOverride ?? false }
        set {
            let wasEnabled = ravenVisibilityEnabled
            guard showRavenOverride != newValue else { return }
            showRavenOverride = newValue
            defaults?.set(newValue, forKey: Self.showRavenDefaultsKey)
            guard !isPreviewMode, wasEnabled != newValue else { return }
            if newValue {
                if connection != nil { refreshAuthorization() }
                else if let relay { connect(relay, refresh: false) }
            } else {
                cancelPresenceProbes()
                stopReceivingWhenHiddenAndIdle()
            }
        }
    }

    var showRaven: Bool {
        get { ravenVisibilityEnabled }
        set { ravenVisibilityEnabled = newValue }
    }

    func shouldShowInSidebar(advertisesRavenCapability: Bool) -> Bool {
#if !FUSION_RELEASE_BUILD && (FUSION_VISUAL_QA_PROFILE || DEBUG)
        if forceShowInSidebarPreview { return showRaven }
#endif
        return advertisesRavenCapability && isLinked && ravenVisibilityEnabled
    }

    var hasPendingApproval: Bool {
        let current = now()
        return messages.contains { message in
            if case .approval(_, let deadline, let result) = message.kind {
                return result == nil && deadline > current
            }
            return false
        }
    }

    var presenceStatus: PresenceStatus {
        guard isLinked, !needsPairing else { return .offline }
        if isPaused || hasPendingApproval { return .paused }
        if isConnected && isPeerOnline { return .online }
        return .offline
    }

    var isSending: Bool { activeRun?.admitted == false }
    var isWorking: Bool { activeRun?.admitted == true }

    var isThinking: Bool {
        guard let run = activeRun, !hasPendingApproval else { return false }
        let replyID = "reply:" + run.id
        guard let reply = messages.first(where: { $0.id == replyID }) else { return true }
        return reply.text.isEmpty
    }

    var canSend: Bool {
        ravenVisibilityEnabled && isLinked && !needsPairing && isConnected && isPeerOnline &&
            activeRun == nil && selectedProjectID != nil
    }

    var selectedModel: NativeDeviceLinkBody.Model? {
        if let id = selectedModelID, let match = models.first(where: { $0.id == id }) { return match }
        if let id = defaultModelID, let match = models.first(where: { $0.id == id }) { return match }
        return models.first
    }

    // MARK: - Internal dependencies & state

    @ObservationIgnored private let storage: any NativeDeviceLinkSecretStorage
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored var relayFactory: (@MainActor (NativeHostedSession) -> (any NativeDeviceLinkRelaying)?)?

    @ObservationIgnored private weak var connection: NativeConnectionStore?
    @ObservationIgnored private var relay: (any NativeDeviceLinkRelaying)?
    @ObservationIgnored private var grantID: UUID?
    @ObservationIgnored private var persisted: PersistedState?
    @ObservationIgnored private var receiveFailures = NativeDeviceLinkReceiveFailures()
    @ObservationIgnored private var receiveFailureLinkID: String?
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var listenerID = UUID()
    @ObservationIgnored private var streamID = UUID()
    @ObservationIgnored private var pendingPairing: PendingPairing?
    @ObservationIgnored private var pairingTimer: Task<Void, Never>?
    @ObservationIgnored private var pairingTask: Task<Void, Never>?
    @ObservationIgnored private var confirmingLinks: Set<String> = []
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private var requestedProjectsID: String?
    @ObservationIgnored private var requestedProjectsRefreshModels = true
    @ObservationIgnored private var requestedModelsID: String?
    @ObservationIgnored private var projectDeadlineTask: Task<Void, Never>?
    @ObservationIgnored private var peerProbeTask: Task<Void, Never>?
    @ObservationIgnored private var startTimerTask: Task<Void, Never>?
    @ObservationIgnored private var authorizeRequest = UUID()
    @ObservationIgnored private var chatID: String = UUID().uuidString.lowercased()
    @ObservationIgnored private var signedInOriginOverride: String?
    @ObservationIgnored private var isPreviewMode = false
#if !FUSION_RELEASE_BUILD && (FUSION_VISUAL_QA_PROFILE || DEBUG)
    var forceShowInSidebarPreview = false
#endif

    init(
        storage: any NativeDeviceLinkSecretStorage = KeychainNativeDeviceLinkSecretStorage(accountName: keychainAccount),
        defaults: UserDefaults? = .standard,
        now: @escaping @Sendable () -> Date = Date.init,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.storage = storage
        self.defaults = defaults
        self.now = now
        self.sleep = sleep
        if let defaults, defaults.object(forKey: Self.showRavenDefaultsKey) != nil {
            self.showRavenOverride = defaults.bool(forKey: Self.showRavenDefaultsKey)
        }
        loadPersistedStateIfAvailable()
        if isLinked, showRavenOverride == nil {
            ravenVisibilityEnabled = true
        }
    }

    // MARK: - Binding & connection lifecycle

    func bind(connection: NativeConnectionStore) {
        guard !isPreviewMode else { return }
        self.connection = connection
        refreshAuthorization()
    }

    func refreshAuthorization() {
        guard !isPreviewMode else { return }
        guard let hosted = connection?.hostedSession else {
            needsLinkConsent = false
            suspendConnection()
            return
        }
        guard hosted.advertisesDeviceLinkRaven else {
            needsLinkConsent = false
            suspendConnection()
            return
        }
        if !hosted.hasCurrentDeviceLinkConsent {
            needsLinkConsent = true
            suspendConnection()
            return
        }
        needsLinkConsent = false
        guard let next = relayFactory?(hosted) ?? hosted.deviceLinkRelay() else {
            suspendConnection()
            return
        }
        let refresh = grantID != hosted.deviceLinkGrantID
        grantID = hosted.deviceLinkGrantID
        connect(next, refresh: refresh)
    }

    /// Directly connects a relay (used in unit tests and loopback harnesses).
    func attachRelayForTesting(_ relay: any NativeDeviceLinkRelaying, origin: String? = nil) {
        self.signedInOriginOverride = origin ?? relay.binding.issuer.rawValue
        self.needsLinkConsent = false
        connect(relay, refresh: true)
    }

    func requestLinkConsentAndBeginPairing() {
        guard ravenVisibilityEnabled else { return }
        guard let connection else {
            pairingState = .failed(.unauthorized)
            return
        }
        if connection.hostedSession?.hasCurrentDeviceLinkConsent == true {
            refreshAuthorization()
            beginPairing()
            return
        }
        let request = UUID()
        authorizeRequest = request
        isAuthorizing = true
        statusMessage = nil
        connection.authorizeDeviceLink { [weak self, weak connection] result in
            guard let self, self.authorizeRequest == request else { return }
            self.isAuthorizing = false
            guard case .success = result, connection?.hostedSession?.hasCurrentDeviceLinkConsent == true else {
                self.needsLinkConsent = true
                self.statusMessage = "Linking Raven needs account approval."
                return
            }
            self.needsLinkConsent = false
            self.refreshAuthorization()
            self.beginPairing()
        }
    }

    private func connect(_ next: any NativeDeviceLinkRelaying, refresh: Bool) {
        if let current = relay, current.binding == next.binding, listener != nil, !refresh { return }
        if let current = relay, current.binding != next.binding { suspendConnection() }
        resetStream()
        relay = next
        if signedInOriginOverride == nil {
            signedInOriginOverride = next.binding.issuer.rawValue
        }

        guard ravenVisibilityEnabled || activeRun != nil else { return }
        let id = UUID()
        listenerID = id
        listener?.cancel()
        listener = Task { [weak self] in
            var backoff = 1
            while !Task.isCancelled, let self, self.listenerID == id {
                let currentStream = self.streamID
                do {
                    try await next.receive { [weak self] event in
                        guard let self else { return }
                        try await self.receive(event, from: next, listenerID: id, streamID: currentStream)
                    }
                    backoff = 1
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled, self.listenerID == id, self.streamID == currentStream else { return }
                    if let relayError = error as? NativeDeviceLinkRelayError,
                       case .http(let status, _) = relayError, status == 401 || status == 403 || status == 404 {
                        self.suspendConnection()
                        self.statusMessage = "Reconnect your Fusion account to use Raven."
                        return
                    }
                }
                guard !Task.isCancelled, self.listenerID == id, self.streamID == currentStream else { return }
                self.resetStream()
                if !self.ravenVisibilityEnabled && self.activeRun == nil {
                    self.stopReceivingWhenHiddenAndIdle()
                    return
                }
                do { try await self.sleep(.seconds(backoff)) } catch { return }
                backoff = min(backoff * 2, 16)
            }
        }
    }

    private func resetStream() {
        streamID = UUID()
        isConnected = false
        isPeerOnline = false
        cancelPresenceProbes()
        flushTask?.cancel()
        flushTask = nil
    }

    private func cancelPresenceProbes() {
        requestedProjectsID = nil
        requestedModelsID = nil
        projectDeadlineTask?.cancel()
        projectDeadlineTask = nil
        peerProbeTask?.cancel()
        peerProbeTask = nil
    }

    private func stopReceiving() {
        listener?.cancel()
        listener = nil
        listenerID = UUID()
        receiveFailures = NativeDeviceLinkReceiveFailures()
        receiveFailureLinkID = nil
        resetStream()
    }

    private func stopReceivingWhenHiddenAndIdle() {
        guard !ravenVisibilityEnabled, activeRun == nil else { return }
        stopReceiving()
    }

    func suspendConnection() {
        stopReceiving()
        relay = nil
        grantID = nil
        confirmingLinks.removeAll()
        switch pairingState {
        case .claiming, .waitingForWords, .comparing, .waitingForRaven:
            failPairing(.unreachable)
        default:
            break
        }
    }

    private func ownsTransport(_ candidate: any NativeDeviceLinkRelaying, listener: UUID, stream: UUID) -> Bool {
        !Task.isCancelled && listenerID == listener && streamID == stream && relay?.binding == candidate.binding
    }

    // MARK: - Persistence

    private func loadPersistedStateIfAvailable() {
        do {
            guard let data = try storage.load() else { return }
            let decoded = try JSONDecoder().decode(PersistedState.self, from: data)
            persisted = decoded
            syncLinkedPresentation()
        } catch {
            statusMessage = "Unlock secure storage to restore your Raven link."
        }
    }

    private func ensurePersistedState() throws -> PersistedState {
        if let persisted { return persisted }
        if let data = try storage.load() {
            let decoded = try JSONDecoder().decode(PersistedState.self, from: data)
            persisted = decoded
            return decoded
        }
        let created = PersistedState(
            identity: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
            signingIdentity: Curve25519.Signing.PrivateKey().rawRepresentation,
            link: nil
        )
        try savePersistedState(created)
        return created
    }

    private func savePersistedState(_ next: PersistedState) throws {
        let data = try JSONEncoder().encode(next)
        try storage.save(data)
        persisted = next
        syncLinkedPresentation()
    }

    private func mutatePersisted(_ body: (inout PersistedState) throws -> Void) throws {
        var state = try ensurePersistedState()
        try body(&state)
        try savePersistedState(state)
    }

    private func syncLinkedPresentation() {
        needsPairing = persisted?.link?.receiveRecovery?.needsPairing == true
        guard let link = persisted?.link else {
            linkedAgent = nil
            receiveFailures = NativeDeviceLinkReceiveFailures()
            receiveFailureLinkID = nil
            return
        }
        if receiveFailureLinkID != link.material.linkId {
            receiveFailures = NativeDeviceLinkReceiveFailures()
            receiveFailureLinkID = link.material.linkId
        }
        linkedAgent = LinkedAgent(linkID: link.material.linkId, linkedAt: link.linkedAt, confirmed: link.confirmed)
        if selectedProjectID == nil { selectedProjectID = link.selectedProjectID }
        if selectedModelID == nil { selectedModelID = link.selectedModelID }
        approvalMode = link.approvalMode
    }

    // MARK: - Pairing flow (Step 3, 78T rules)

    func beginPairing() {
        guard ravenVisibilityEnabled else { return }
        cancelPairingInternal(nextState: .entering(offers: [], isLoadingOffers: true))
        guard let relay else {
            pairingState = .failed(needsLinkConsent ? .unauthorized : .unreachable)
            return
        }
        let generation = UUID()
        pendingPairing = PendingPairing(generation: generation, offerID: "", ceremony: nil)
        pairingTask = Task { [weak self] in
            do {
                let offers = try await relay.offers()
                guard let self, self.pendingPairing?.generation == generation else { return }
                self.pairingState = .entering(offers: offers, isLoadingOffers: false)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.pendingPairing?.generation == generation else { return }
                if let relayError = error as? NativeDeviceLinkRelayError {
                    switch relayError {
                    case .http(401, _), .http(403, _), .sessionUnavailable:
                        self.failPairing(.unauthorized)
                        return
                    case .http(429, _):
                        self.failPairing(.limit)
                        return
                    default:
                        break
                    }
                }
                // Even if offer listing fails temporarily, allow pasting a QR payload.
                self.pairingState = .entering(offers: [], isLoadingOffers: false)
            }
        }
    }

    func startAgain() {
        beginPairing()
    }

    func cancelPairing() {
        if let pending = pendingPairing, !pending.offerID.isEmpty,
           persisted?.link?.material.linkId == pending.offerID,
           persisted?.link?.confirmed == false {
            try? mutatePersisted { $0.link = nil }
        }
        cancelPairingInternal(nextState: .idle)
    }

    private func cancelPairingInternal(nextState: PairingState) {
        pairingTask?.cancel()
        pairingTask = nil
        pairingTimer?.cancel()
        pairingTimer = nil
        pendingPairing?.ceremony?.cancel()
        pendingPairing = nil
        pairingState = nextState
    }

    private func failPairing(_ failure: PairingFailure) {
        if let pending = pendingPairing, !pending.offerID.isEmpty,
           persisted?.link?.material.linkId == pending.offerID,
           persisted?.link?.confirmed == false {
            try? mutatePersisted { $0.link = nil }
        }
        cancelPairingInternal(nextState: .failed(failure))
    }

    func submitQRText(_ raw: String) {
        guard let relay else {
            failPairing(.unreachable)
            return
        }
        let origin = signedInOriginOverride ?? relay.binding.issuer.rawValue
        let qr: NativeRavenQRPayload
        do {
            qr = try NativeRavenControllerCrypto.parseQR(raw, signedInOrigin: origin)
        } catch {
            failPairing(.invalidQR)
            return
        }
        let identity: Curve25519.KeyAgreement.PrivateKey
        do {
            let state = try ensurePersistedState()
            identity = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: state.identity)
        } catch {
            failPairing(.storageUnavailable)
            return
        }

        let generation = UUID()
        cancelPairingInternal(nextState: .claiming)
        pendingPairing = PendingPairing(generation: generation, offerID: qr.offerID, ceremony: nil)
        armPairingDeadline(generation: generation, duration: Self.pairingWaitTimeout, failure: .expired)

        pairingTask = Task { [weak self] in
            do {
                let claimed = try await relay.claim(linkID: qr.offerID)
                guard let self, self.pendingPairing?.generation == generation else { return }
                let controller = try NativeRavenQRController(
                    qr: qr, accountBinding: claimed.accountBinding,
                    identity: identity, expiresAt: claimed.expiresAt, now: self.now
                )
                let frame = try controller.start()
                self.pendingPairing?.ceremony = .qr(controller)
                self.pairingState = .waitingForRaven(offerID: qr.offerID, expiresAt: controller.deadline)
                self.armPairingDeadline(generation: generation, until: controller.deadline, failure: .expired)
                try await relay.send(linkID: qr.offerID, frame: frame)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.pendingPairing?.generation == generation else { return }
                self.failPairing(Self.mapPairingError(error))
            }
        }
    }

    func submitCode(_ rawCode: String, offerID: String? = nil) {
        guard let code = NativeRavenControllerCrypto.normalizedCode(rawCode) else {
            failPairing(.invalidCode)
            return
        }
        guard let relay else {
            failPairing(.unreachable)
            return
        }
        let origin = signedInOriginOverride ?? relay.binding.issuer.rawValue
        let identity: Curve25519.KeyAgreement.PrivateKey
        do {
            let state = try ensurePersistedState()
            identity = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: state.identity)
        } catch {
            failPairing(.storageUnavailable)
            return
        }

        let generation = UUID()
        cancelPairingInternal(nextState: .claiming)
        pendingPairing = PendingPairing(generation: generation, offerID: offerID ?? "", ceremony: nil)
        armPairingDeadline(generation: generation, duration: Self.pairingWaitTimeout, failure: .expired)

        pairingTask = Task { [weak self] in
            do {
                let targetOfferID: String
                if let offerID, !offerID.isEmpty {
                    targetOfferID = offerID
                } else {
                    let offers = try await relay.offers()
                    guard let first = offers.first else {
                        guard let self, self.pendingPairing?.generation == generation else { return }
                        self.failPairing(.noOffer)
                        return
                    }
                    targetOfferID = first.linkID
                }
                guard let self, self.pendingPairing?.generation == generation else { return }
                self.pendingPairing = PendingPairing(generation: generation, offerID: targetOfferID, ceremony: nil)
                let claimed = try await relay.claim(linkID: targetOfferID)
                guard self.pendingPairing?.generation == generation else { return }
                let controller = try NativeRavenTypedController(
                    offerID: targetOfferID, code: code, origin: origin,
                    accountBinding: claimed.accountBinding, identity: identity,
                    expiresAt: claimed.expiresAt, now: self.now
                )
                let commitFrame = try controller.commit()
                self.pendingPairing?.ceremony = .typed(controller, revealed: false)
                self.pairingState = .waitingForWords
                self.armPairingDeadline(generation: generation, until: controller.deadline, failure: .expired)
                try await relay.send(linkID: targetOfferID, frame: commitFrame)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.pendingPairing?.generation == generation else { return }
                self.failPairing(Self.mapPairingError(error))
            }
        }
    }

    func confirmWords(matches: Bool) {
        guard let relay, let current = pendingPairing,
              case .typed(let controller, revealed: true)? = current.ceremony,
              case .comparing(_, let offerID, let expiresAt) = pairingState else { return }
        let generation = current.generation
        if matches {
            pairingState = .waitingForRaven(offerID: offerID, expiresAt: expiresAt)
            armPairingDeadline(generation: generation, until: expiresAt, failure: .ravenDidNotFinish)
        }
        pairingTask?.cancel()
        pairingTask = Task { [weak self] in
            do {
                let frame = try matches ? controller.approveWords() : controller.rejectWords()
                try await relay.send(linkID: offerID, frame: frame)
                guard let self, self.pendingPairing?.generation == generation else { return }
                if !matches {
                    self.failPairing(.wordsMismatch)
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.pendingPairing?.generation == generation else { return }
                self.failPairing(Self.mapPairingError(error))
            }
        }
    }

    private func armPairingDeadline(generation: UUID, duration: Duration, failure: PairingFailure) {
        pairingTimer?.cancel()
        pairingTimer = Task { [weak self] in
            do { try await self?.sleep(duration) } catch { return }
            guard let self, self.pendingPairing?.generation == generation else { return }
            self.failPairing(failure)
        }
    }

    private func armPairingDeadline(generation: UUID, until deadline: Date, failure: PairingFailure) {
        let remaining = deadline.timeIntervalSince(now())
        guard remaining > 0 else {
            failPairing(failure)
            return
        }
        let capped = min(remaining, NativeRavenControllerCrypto.maximumPairingLifetime)
        armPairingDeadline(generation: generation, duration: .milliseconds(Int64(capped * 1000)), failure: failure)
    }

    private static func mapPairingError(_ error: any Error) -> PairingFailure {
        if let relayError = error as? NativeDeviceLinkRelayError {
            switch relayError {
            case .http(401, _), .http(403, _), .sessionUnavailable: return .unauthorized
            case .http(410, .revoked), .http(404, _), .http(409, _): return .expired
            case .http(429, _), .http(_, .limit): return .limit
            case .transportUnavailable, .streamInterrupted, .http(503, _): return .unreachable
            default: return .verification
            }
        }
        if error is NativeDeviceLinkStorageError { return .storageUnavailable }
        return .verification
    }

    private func processPairingFrame(_ frame: String, linkID: String, relay: any NativeDeviceLinkRelaying) async throws {
        guard var current = pendingPairing, current.offerID == linkID, let ceremony = current.ceremony else { return }
        let receipt = Data(SHA256.hash(data: Data(frame.utf8)))
        if current.receipts.contains(receipt) { return }
        let generation = current.generation
        do {
            let material: NativeDeviceLinkMaterial
            switch ceremony {
            case .qr(let controller):
                material = try controller.finish(frame)
            case .typed(let controller, revealed: false):
                let revealFrame = try controller.reveal(frame)
                let words = try controller.comparisonWords()
                current.ceremony = .typed(controller, revealed: true)
                current.receipts.append(receipt)
                pendingPairing = current
                try await relay.send(linkID: linkID, frame: revealFrame)
                guard pendingPairing?.generation == generation else { return }
                pairingState = .comparing(words: words, offerID: linkID, expiresAt: controller.deadline)
                armPairingDeadline(generation: generation, until: controller.deadline, failure: .expired)
                return
            case .typed(let controller, revealed: true):
                material = try controller.finish(frame)
            }

            try mutatePersisted { state in
                state.link = SavedLink(
                    material: material,
                    linkedAt: now(),
                    confirmed: false,
                    attachedSessionID: relay.binding.sessionID,
                    receivedDigests: current.receipts + [receipt]
                )
            }
            pendingPairing?.ceremony = nil
            pairingState = .waitingForRaven(offerID: linkID, expiresAt: now().addingTimeInterval(30))
            armPairingDeadline(generation: generation, duration: Self.pairingWaitTimeout, failure: .ravenDidNotFinish)
            requestConfirmation(linkID: linkID, relay: relay)
        } catch {
            guard pendingPairing?.generation == generation else { return }
            failPairing(Self.mapPairingError(error))
        }
    }

    private func requestConfirmation(linkID: String, relay: any NativeDeviceLinkRelaying) {
        guard confirmingLinks.insert(linkID).inserted else { return }
        Task { [weak self] in
            guard let self else { return }
            defer { self.confirmingLinks.remove(linkID) }
            do {
                let isNowLinked = try await relay.confirm(linkID: linkID)
                guard isNowLinked else { return }
                try self.markLinked(linkID: linkID)
                await self.attachLink(linkID: linkID, relay: relay)
                self.refreshProjects(refreshModels: true)
            } catch {
                guard self.pendingPairing?.offerID == linkID else { return }
                if let relayError = error as? NativeDeviceLinkRelayError {
                    switch relayError {
                    case .http(410, .revoked), .http(404, _), .http(400, .unavailable):
                        self.failPairing(.expired)
                    default:
                        // Keep provisional material so a reconnect can finish confirming.
                        break
                    }
                }
            }
        }
    }

    private func markLinked(linkID: String) throws {
        guard persisted?.link?.material.linkId == linkID else { return }
        if persisted?.link?.confirmed != true {
            try mutatePersisted { $0.link?.confirmed = true }
        }
        if pendingPairing?.offerID == linkID {
            cancelPairingInternal(nextState: .linked)
        }
    }

    func forget() {
        unlink()
    }

    func unlink() {
        let existingID = persisted?.link?.material.linkId
        let currentRelay = relay
        cancelPairingInternal(nextState: .idle)
        resetChatState()
        isPeerOnline = false
        isPaused = false
        try? mutatePersisted { $0.link = nil }
        if let existingID, let currentRelay {
            Task { try? await currentRelay.revoke(linkID: existingID) }
        }
    }

    // MARK: - Stream events & reconciliation

    private func receive(_ event: NativeDeviceLinkEvent, from relay: any NativeDeviceLinkRelaying,
                         listenerID: UUID, streamID: UUID) async throws {
        guard ownsTransport(relay, listener: listenerID, stream: streamID) else { return }
        defer {
            // The terminal reply is recorded and acknowledged before the hidden listener closes.
            if self.listenerID == listenerID { stopReceivingWhenHiddenAndIdle() }
        }
        switch event {
        case .ready:
            isConnected = true
            try await reconcile(relay: relay, listenerID: listenerID, streamID: streamID)
        case .presence, .presenceReset:
            break
        case .claimed(let delivery, let linkID):
            if pendingPairing?.offerID == linkID {
                try await relay.acknowledge(id: delivery)
            }
        case .linked(let delivery, let linkID):
            guard persisted?.link?.material.linkId == linkID else { return }
            try markLinked(linkID: linkID)
            try await relay.acknowledge(id: delivery)
            guard ownsTransport(relay, listener: listenerID, stream: streamID) else { return }
            await attachLink(linkID: linkID, relay: relay)
            refreshProjects(refreshModels: true)
        case .revoked(let delivery, let linkID):
            var owned = false
            if pendingPairing?.offerID == linkID {
                owned = true
                let failure: PairingFailure
                if case .waitingForRaven = pairingState {
                    failure = .ravenDidNotFinish
                } else {
                    failure = .expired
                }
                failPairing(failure)
            }
            if persisted?.link?.material.linkId == linkID {
                owned = true
                resetChatState()
                isPeerOnline = false
                isPaused = false
                try? mutatePersisted { $0.link = nil }
                statusMessage = "Raven link was removed."
            }
            if owned {
                try await relay.acknowledge(id: delivery)
            }
        case .frame(let delivery, let linkID, let frame):
            if pendingPairing?.offerID == linkID {
                try await processPairingFrame(frame, linkID: linkID, relay: relay)
                try await relay.acknowledge(id: delivery)
            } else if let link = persisted?.link, link.confirmed, link.material.linkId == linkID,
                      link.attachedSessionID == relay.binding.sessionID,
                      link.material.origin == relay.binding.issuer.rawValue,
                      link.material.accountBinding == relay.binding.accountBinding {
                if let discarded = try handleEncryptedFrame(frame, delivery: delivery, stream: streamID) {
                    for id in discarded + [delivery] {
                        guard ownsTransport(relay, listener: listenerID, stream: streamID),
                              let link = persisted?.link, link.confirmed, link.material.linkId == linkID,
                              link.attachedSessionID == relay.binding.sessionID else { return }
                        try await relay.acknowledge(id: id)
                    }
                }
            }
        }
    }

    private func reconcile(relay: any NativeDeviceLinkRelaying, listenerID: UUID, streamID: UUID) async throws {
        guard let link = persisted?.link else { return }
        if !link.confirmed {
            requestConfirmation(linkID: link.material.linkId, relay: relay)
            return
        }
        let listed = Set(try await relay.links().map(\.linkID))
        guard ownsTransport(relay, listener: listenerID, stream: streamID) else { return }
        if !listed.contains(link.material.linkId) {
            await attachLink(linkID: link.material.linkId, relay: relay)
        }
        guard ownsTransport(relay, listener: listenerID, stream: streamID) else { return }
        scheduleFlush()
        refreshProjects(refreshModels: true)
    }

    private func attachLink(linkID: String, relay: any NativeDeviceLinkRelaying) async {
        guard let signingData = persisted?.signingIdentity,
              let signingKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: signingData) else { return }
        do {
            try await relay.attach(linkID: linkID, identity: signingKey, role: "phone")
            try? mutatePersisted { state in
                if state.link?.material.linkId == linkID {
                    state.link?.attachedSessionID = relay.binding.sessionID
                }
            }
        } catch let error as NativeDeviceLinkRelayError {
            if case .http(410, .revoked) = error {
                try? mutatePersisted { $0.link = nil }
                isPeerOnline = false
                statusMessage = "Raven link was removed."
            }
        } catch {
            // Transient attach errors are retried on the next reconnect.
        }
    }

    // MARK: - Encrypted frame transport

    private func enqueue(_ body: NativeDeviceLinkBody) throws {
        guard persisted?.link?.confirmed == true else {
            throw NativeDeviceLinkRelayError.sessionUnavailable
        }
        let timestamp = Int64(now().timeIntervalSince1970 * 1_000)
        try mutatePersisted { state in
            guard var link = state.link, link.confirmed else {
                throw NativeDeviceLinkRelayError.sessionUnavailable
            }
            let frame = try NativeDeviceLinkEnvelope.seal(body, counter: link.sendCounter,
                                                          timestamp: timestamp, material: link.material)
            link.sendCounter += 1
            link.outbox.append(frame)
            state.link = link
        }
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard flushTask == nil, let relay, persisted?.link?.outbox.isEmpty == false else { return }
        flushTask = Task { [weak self] in
            defer { self?.flushTask = nil }
            while !Task.isCancelled, let self,
                  let link = self.persisted?.link, link.confirmed,
                  let nextFrame = link.outbox.first {
                do {
                    try await relay.send(linkID: link.material.linkId, frame: nextFrame)
                    try self.mutatePersisted { state in
                        if state.link?.outbox.first == nextFrame {
                            state.link?.outbox.removeFirst()
                        }
                    }
                } catch is CancellationError {
                    return
                } catch {
                    return
                }
            }
        }
    }

    // `nil` means no authenticated progress. The relay delivery ID is opaque and
    // must not advance the receive counter or be acknowledged on this path.
    // Extra IDs are exact older deliveries made unusable by a durable forward
    // advance in this same ordered stream.
    private func handleEncryptedFrame(_ frame: String, delivery: String, stream: UUID) throws -> [String]? {
        guard let link = persisted?.link, link.confirmed else { return nil }
        let digest = Data(SHA256.hash(data: Data(frame.utf8)))
        if link.receivedDigests.contains(digest) || link.receiveRecovery?.discardedIDs.contains(delivery) == true {
            return []
        }
        guard link.receiveCounter < .max else {
            try recordReceiveIssue(.receiveCounterExhausted, needsPairing: true)
            return nil
        }
        let timestamp = Int64(now().timeIntervalSince1970 * 1_000)
        let passed = link.receiveRecovery?.hasPassed(digest) == true
        if receiveFailures.previouslyFailed(delivery, digest: digest, in: stream, at: timestamp, passed: passed) {
            try recordReceiveIssue(.frameNotAuthenticated, needsPairing: receiveFailures.needsPairing)
            return nil
        }
        let forward: NativeDeviceLinkEnvelope.ForwardOpened
        do {
            forward = try NativeDeviceLinkEnvelope.openForward(frame, expectedCounter: link.receiveCounter,
                                                                now: timestamp, material: link.material)
        } catch {
            receiveFailures.record(delivery, digest: digest, in: stream, at: timestamp, passed: passed)
            try recordReceiveIssue(.frameNotAuthenticated, needsPairing: receiveFailures.needsPairing)
            return nil
        }
        let skipped = forward.counter > link.receiveCounter
        let olderIDs = skipped ? receiveFailures.superseded(in: stream, skipped: forward.counter - link.receiveCounter) : []
        let failed = receiveFailures.digests
        try mutatePersisted { state in
            guard var saved = state.link, saved.material.linkId == link.material.linkId else { return }
            saved.receiveCounter = forward.counter + 1
            if skipped { saved.receiveIssue = .counterGapRecovered }
            if saved.receiveRecovery != nil || !failed.isEmpty {
                var recovery = saved.receiveRecovery ?? .init()
                recovery.progressed(discarding: olderIDs, failed: failed)
                saved.receiveRecovery = recovery
            }
            saved.receivedDigests.append(digest)
            if saved.receivedDigests.count > 256 {
                saved.receivedDigests.removeFirst(saved.receivedDigests.count - 256)
            }
            state.link = saved
        }
        receiveFailures = NativeDeviceLinkReceiveFailures()
        if skipped, let run = activeRun {
            markReplyFinished(runID: run.id)
            lastStartExpiredPrompt = nil
            finishRun(error: "Raven's reply was interrupted while reconnecting. Send a new message if needed.")
            return olderIDs
        }
        if case .message(let body) = forward.opened, !body.originatesFromPhone {
            dispatch(body)
        }
        return olderIDs
    }

    private func recordReceiveIssue(_ issue: NativeDeviceLinkReceiveIssue, needsPairing: Bool) throws {
        let enteringRepair = needsPairing && !self.needsPairing
        guard persisted?.link?.receiveIssue != issue || enteringRepair else { return }
        try mutatePersisted { state in
            state.link?.receiveIssue = issue
            if enteringRepair {
                var recovery = state.link?.receiveRecovery ?? .init()
                recovery.needsPairing = true
                state.link?.receiveRecovery = recovery
            }
        }
    }

    // MARK: - Discovery & chat actions (Step 4)

    func refreshProjects(refreshModels: Bool = true) {
        guard ravenVisibilityEnabled, isLinked, isConnected else { return }
        let requestID = "models-v1_" + UUID().uuidString.lowercased()
        requestedProjectsID = requestID
        requestedProjectsRefreshModels = refreshModels
        projectDeadlineTask?.cancel()
        projectDeadlineTask = Task { [weak self] in
            do { try await self?.sleep(Self.projectProbeTimeout) } catch { return }
            guard let self, self.requestedProjectsID == requestID else { return }
            self.isPeerOnline = false
        }
        try? enqueue(.listProjects(requestId: requestID))
    }

    func refreshModels() {
        guard ravenVisibilityEnabled, isLinked, isConnected, supportsModels else { return }
        let requestID = UUID().uuidString.lowercased()
        requestedModelsID = requestID
        try? enqueue(.listModels(requestId: requestID))
    }

    func selectProject(_ id: String) {
        guard projects.contains(where: { $0.id == id }) else { return }
        selectedProjectID = id
        try? mutatePersisted { $0.link?.selectedProjectID = id }
    }

    func selectModel(_ id: String) {
        guard activeRun == nil, supportsModels, models.contains(where: { $0.id == id }) else { return }
        selectedModelID = id
        try? mutatePersisted { $0.link?.selectedModelID = id }
    }

    func sendDraft() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        send(prompt: trimmed)
    }

    func send(prompt: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, canSend, let projectID = selectedProjectID else { return }
        let runID = UUID().uuidString.lowercased()
        let modelID = supportsModels ? selectedModelID : nil
        chatError = nil
        lastStartExpiredPrompt = nil
        activeRun = ActiveRun(id: runID, chatID: chatID, projectID: projectID,
                              modelID: modelID, prompt: trimmed, admitted: false,
                              stopping: false, decisionsSent: [])
        draft = ""
        do {
            try enqueue(.start(runId: runID, chatId: chatID, projectId: projectID,
                               mode: approvalMode, prompt: trimmed, modelId: modelID))
            armStartTimer(runID: runID)
        } catch {
            activeRun = nil
            draft = trimmed
            chatError = "Couldn't send your message to Raven. Try again."
        }
    }

    func stop() {
        guard var run = activeRun, !run.stopping else { return }
        run.stopping = true
        activeRun = run
        try? enqueue(.stop(runId: run.id))
    }

    func decide(approvalID: String, allow: Bool) {
        guard var run = activeRun, run.admitted, !run.stopping,
              !run.decisionsSent.contains(approvalID),
              let card = messages.first(where: { $0.id == "approval:" + approvalID }),
              case .approval(_, let deadline, let result) = card.kind,
              result == nil, deadline > now() else { return }
        do {
            try enqueue(.decision(runId: run.id, approvalId: approvalID, allow: allow))
            run.decisionsSent.insert(approvalID)
            activeRun = run
        } catch {
            chatError = "Couldn't send your decision. Try again."
        }
    }

    func dismissChatError() {
        chatError = nil
    }

    func retryExpiredPrompt() {
        guard let prompt = lastStartExpiredPrompt else { return }
        lastStartExpiredPrompt = nil
        send(prompt: prompt)
    }

    func startNewChat() {
        guard activeRun == nil else { return }
        chatID = UUID().uuidString.lowercased()
        messages.removeAll()
        chatError = nil
        lastStartExpiredPrompt = nil
    }

    private func armStartTimer(runID: String) {
        startTimerTask?.cancel()
        startTimerTask = Task { [weak self] in
            do { try await self?.sleep(Self.startAdmissionTimeout) } catch { return }
            guard let self, let run = self.activeRun, run.id == runID, !run.admitted else { return }
            if self.ravenVisibilityEnabled { try? self.enqueue(.stop(runId: runID)) }
            self.finishRun(error: "Raven didn't respond in time. Try sending again.")
            self.stopReceivingWhenHiddenAndIdle()
        }
    }

    private func dispatch(_ body: NativeDeviceLinkBody) {
        switch body {
        case .projects(let requestID, let list, let supportsModels):
            guard requestedProjectsID == requestID else { return }
            requestedProjectsID = nil
            projectDeadlineTask?.cancel()
            projectDeadlineTask = nil
            isPeerOnline = true
            projects = list
            projectsLoaded = true
            self.supportsModels = supportsModels
            if let saved = selectedProjectID, list.contains(where: { $0.id == saved }) {
                selectedProjectID = saved
            } else {
                selectedProjectID = list.first?.id
            }
            if supportsModels {
                if requestedProjectsRefreshModels || !modelsLoaded {
                    refreshModels()
                }
            } else {
                requestedModelsID = nil
                models = []
                modelsLoaded = false
                defaultModelID = nil
                selectedModelID = nil
            }
            scheduleNextPeerProbe()

        case .models(let requestID, let list, let defaultID):
            guard supportsModels, requestedModelsID == requestID else { return }
            requestedModelsID = nil
            models = list
            defaultModelID = defaultID
            modelsLoaded = true
            if let current = selectedModelID, !list.contains(where: { $0.id == current }) {
                selectedModelID = nil
            }

        case .started(let runID):
            guard var run = activeRun, run.id == runID, !run.admitted else { return }
            startTimerTask?.cancel()
            startTimerTask = nil
            run.admitted = true
            activeRun = run
            messages.append(Message(id: "user:" + runID, text: run.prompt, kind: .user))

        case .reply(let runID, let text):
            guard let run = activeRun, run.id == runID, run.admitted else { return }
            let messageID = "reply:" + runID
            if let index = messages.firstIndex(where: { $0.id == messageID }) {
                messages[index].text += text
                messages[index].kind = .reply(isStreaming: true)
            } else {
                messages.append(Message(id: messageID, text: text, kind: .reply(isStreaming: true)))
            }

        case .approval(let runID, let approvalID, let summary, let deadlineMS):
            guard let run = activeRun, run.id == runID, run.admitted else { return }
            let deadline = Date(timeIntervalSince1970: Double(deadlineMS) / 1_000)
            let cardID = "approval:" + approvalID
            guard deadline > now(), !messages.contains(where: { $0.id == cardID }) else { return }
            messages.append(Message(id: cardID, text: summary, kind: .approval(id: approvalID, deadline: deadline, result: nil)))

        case .approvalResult(let runID, let approvalID, let allow):
            guard let run = activeRun, run.id == runID,
                  let index = messages.firstIndex(where: { $0.id == "approval:" + approvalID }),
                  case .approval(_, let deadline, let previous) = messages[index].kind,
                  previous == nil else { return }
            messages[index].kind = .approval(id: approvalID, deadline: deadline, result: allow)

        case .finished(let runID, let reason):
            guard let run = activeRun, run.id == runID, run.admitted else { return }
            markReplyFinished(runID: runID)
            if reason == .stopped {
                messages.append(Message(id: "stop:" + runID, text: "Reply stopped.", kind: .status))
            }
            finishRun(error: reason == .failed ? "Raven couldn't finish the reply." : nil)

        case .error(let runID, let code):
            // Late errors from a superseded run must never clear or alter a newer run.
            guard let run = activeRun, run.id == runID else { return }
            markReplyFinished(runID: runID)
            switch code {
            case .startExpired:
                let prompt = run.prompt
                finishRun(error: "That message expired before Raven could start it. Send it again.")
                if draft.isEmpty { draft = prompt }
                lastStartExpiredPrompt = prompt
            case .modelUnavailable:
                if let badModel = run.modelID {
                    models.removeAll { $0.id == badModel }
                    if defaultModelID == badModel { defaultModelID = nil }
                    if selectedModelID == badModel { selectedModelID = nil }
                }
                lastModelUnavailableCount += 1
                finishRun(error: "That model isn't available on Raven anymore. Choose another.")
                requestedModelsID = nil
                refreshModels()
            case .approvalModeForbidden:
                finishRun(error: "Raven doesn't allow this approval mode.")
            case .projectUnavailable, .chatUnavailable:
                finishRun(error: "This project is no longer available on Raven.")
            case .deliveryUnconfirmed:
                finishRun(error: "Delivery could not be confirmed. Check this chat before sending again.")
            case .runBusy:
                finishRun(error: "Raven is already running a task. Try again when it finishes.")
            case .deviceOff:
                finishRun(error: "Raven isn't accepting requests right now. Check that Raven is running.")
            }

        // This controller requests neither linked-device catalogs nor history.
        case .listProjects, .listModels, .start, .startInChat, .startProjectless, .stop, .decision,
             .computerName, .catalogOffer, .catalog, .history:
            break
        }
    }

    private func markReplyFinished(runID: String) {
        let messageID = "reply:" + runID
        if let index = messages.firstIndex(where: { $0.id == messageID }),
           case .reply = messages[index].kind {
            messages[index].kind = .reply(isStreaming: false)
        }
    }

    private func finishRun(error: String?) {
        startTimerTask?.cancel()
        startTimerTask = nil
        activeRun = nil
        chatError = error
    }

    private func scheduleNextPeerProbe() {
        peerProbeTask?.cancel()
        peerProbeTask = Task { [weak self] in
            do { try await self?.sleep(Self.projectProbeInterval) } catch { return }
            guard let self, self.isConnected, self.isLinked else { return }
            self.peerProbeTask = nil
            self.refreshProjects(refreshModels: false)
        }
    }

    private func resetChatState() {
        startTimerTask?.cancel()
        startTimerTask = nil
        projectDeadlineTask?.cancel()
        projectDeadlineTask = nil
        peerProbeTask?.cancel()
        peerProbeTask = nil
        activeRun = nil
        messages.removeAll()
        projects.removeAll()
        projectsLoaded = false
        selectedProjectID = nil
        supportsModels = false
        models.removeAll()
        modelsLoaded = false
        defaultModelID = nil
        selectedModelID = nil
        chatError = nil
        lastStartExpiredPrompt = nil
        draft = ""
    }

    // MARK: - QA / Preview configuration

    #if !FUSION_RELEASE_BUILD && (FUSION_VISUAL_QA_PROFILE || DEBUG)
    static func preview(
        status: PresenceStatus = .online,
        pairingState: PairingState = .idle,
        messages: [Message] = [],
        models: [NativeDeviceLinkBody.Model] = [],
        selectedModelID: String? = nil,
        isThinking: Bool = false,
        chatError: String? = nil,
        showRaven: Bool = true
    ) -> NativeRavenController {
        let controller = NativeRavenController(storage: InMemoryRavenPreviewStorage(), defaults: nil)
        controller.applyPreview(status: status, pairingState: pairingState, messages: messages,
                                models: models, selectedModelID: selectedModelID,
                                isThinking: isThinking, chatError: chatError, showRaven: showRaven)
        return controller
    }

    func applyPreview(
        status: PresenceStatus = .online,
        pairingState: PairingState = .idle,
        messages: [Message] = [],
        models: [NativeDeviceLinkBody.Model] = [],
        selectedModelID: String? = nil,
        isThinking: Bool = false,
        chatError: String? = nil,
        showRaven: Bool = true
    ) {
        isPreviewMode = true
        forceShowInSidebarPreview = true
        showRavenOverride = showRaven
        self.pairingState = pairingState
        linkedAgent = LinkedAgent(linkID: "preview-raven", linkedAt: Date().addingTimeInterval(-3600), confirmed: true)
        isConnected = status != .offline
        isPeerOnline = status != .offline
        isPaused = status == .paused && !messages.contains {
            if case .approval(_, _, let result) = $0.kind { return result == nil }
            return false
        }
        projects = [NativeDeviceLinkBody.Project(id: "default", name: "Raven Workspace")]
        projectsLoaded = true
        selectedProjectID = "default"
        supportsModels = !models.isEmpty
        self.models = models
        modelsLoaded = !models.isEmpty
        defaultModelID = models.first?.id
        self.selectedModelID = selectedModelID ?? models.first?.id
        self.messages = messages
        self.chatError = chatError
        if isThinking || hasPendingApproval {
            activeRun = ActiveRun(id: "preview-run", chatID: "preview-chat", projectID: "default",
                                  modelID: self.selectedModelID, prompt: "Preview",
                                  admitted: true, stopping: false, decisionsSent: [])
        } else {
            activeRun = nil
        }
    }
    #endif
}

#if !FUSION_RELEASE_BUILD && (FUSION_VISUAL_QA_PROFILE || DEBUG)
private final class InMemoryRavenPreviewStorage: NativeDeviceLinkSecretStorage, @unchecked Sendable {
    private var data: Data?
    func load() throws -> Data? { data }
    func save(_ data: Data) throws { self.data = data }
    func replace(_ data: Data, expected: Data?) throws { self.data = data }
    func delete() throws { data = nil }
}
#endif
