#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import Foundation
import FusionCore

/// The offerer and claimant each own both directions of the same Mac link.
/// A recoverable Mac link uses a separate profile and witness. It starts
/// only after the Linked Macs owner is enabled.
@MainActor final class NativeMacPeerLink {
    enum Failure: Error, Equatable {
        case unavailable, alreadyStarted, unknownOffer, notPaired, unexpectedFrame, busy
    }

    struct Offer: Equatable {
        let linkID: String
        let code: String
        let expiresAt: Date
    }

    private enum Phase {
        case idle, opening
        case offering(NativeDeviceLinkPairing)
        case claiming(NativeRavenTypedController, ClaimStage)
        case confirming(NativeDeviceLinkMaterial)
        case resuming
        case linked(NativeDeviceLinkMaterial)
        case closed
    }

    private enum ClaimStage { case frozenKey, comparison, proof }

    private typealias Epoch = NativeMacPeerSessionWire.Epoch
    private struct RecoverySession {
        let local: Epoch
        var remote: Epoch?
        var repliedTo: Epoch?
        var waitingFor: Epoch?
    }

    typealias HostDelivery = @MainActor (NativeDeviceLinkEnvelope.Opened) throws -> Void
    typealias ControllerDelivery = @MainActor (NativeDeviceLinkBody) throws -> Void

    static let enabledByDefault = false
    private static let receiptWindow = 64
    private let relay: any NativeDeviceLinkRelaying
    private let now: () -> Date
    private let host: HostDelivery
    private let controller: ControllerDelivery
    private let recovery: NativeMacPeerRecoveryStore?
    private var session: RecoverySession?
    private var phase = Phase.idle
    private var offer: NativeDeviceLinkOffer?
    private(set) var comparisonWords: [String] = []
    private var nextSend: UInt64 = 1
    private var nextReceive: UInt64 = 1
    private var pendingFrame: String?
    private var pendingFrameMayHaveBeenSent = false
    private var sending = false
    private var receiving = false
    private var seenFrames: [Data] = []
    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    private let directEnabled: Bool
    private let allowHomeNetworkAfterComparison: Bool
    private let settingsWebInstallation: UUID?
    private var homeNetworkPaused = false
    private var directApproval: NativeMacPeerSocket?
    private var direct: NativeMacPeerDirectRoute?
    private(set) var directDeliveryCount = 0
    private(set) var relayDeliveryCount = 0
    private(set) var duplicateDeliveryCount = 0
    private(set) var directFallbackCount = 0
    private var nextDirectSignal: UInt64 = 1
    private var receivedDirectSignal: UInt64 = 0
    private var directWriting = false
    private var web: (any NativeMacPeerWebFallbackRelaying)?
    private var webRole: NativeMacPeerWebFallbackRole?
    private var webTask: Task<Void, Never>?
    private var webPolicy = UUID()
    private var webLocallyPaused = false
    private var webOffNotSaved = false
    private var webPauseObservation = UUID()
    private var webPeerPaused = false
    private var webPausePeerUnavailable = false
    private var webPauseTask: Task<Void, Never>?
    private var restoringPausedWebPair = false
    private var webResumeHelloPending = false
    private var webRevokeTask: Task<Void, Never>?
    private var webActive = false
    private var webReachable = false
    private var webStatusAt: Date?
    private var webApproving = false
    private var webPreparing = false
    private var webTicket: String?
    private var peerWebTicket: (value: String, seenAt: Date)?
    private var webEnrollmentExpiry: Date?
    private var webRegistrationAfter: ContinuousClock.Instant?
    private var applicationReceipt: (linkID: String, received: Bool)?
    private var applicationHost: (@MainActor (NativeDeviceLinkEnvelope.Opened, Data) throws -> Void)?
    private var applicationController: ControllerDelivery?
    private var applicationRunController: (@MainActor (NativeDeviceLinkBody, Data) throws -> Void)?
    private var applicationEnabled = false
    private var applicationProbe: (id: UUID, sentAt: Date, answered: Bool, retried: Bool)?
    private(set) var lastApplicationPresence: Date?
    private var receiptQueryAt: Date?
    private(set) var webDeliveryCount = 0
    var onDirectSignal: (@MainActor (NativeMacPeerDirectSignal) -> Void)?
    var onDirectEnd: (@MainActor () -> Void)?
    var onSettingsWebRevoked: (@MainActor () -> Void)?
    #endif

    init?(enabled: Bool = NativeMacPeerLink.enabledByDefault, relay: any NativeDeviceLinkRelaying,
          now: @escaping () -> Date = Date.init, recovery: NativeMacPeerRecoveryStore? = nil,
          directEnabled: Bool = false, allowHomeNetworkAfterComparison: Bool = false,
          settingsWebInstallation: UUID? = nil,
          host: @escaping HostDelivery, controller: @escaping ControllerDelivery) {
        guard enabled, relay.supportsMacPeers else { return nil }
        self.relay = relay
        self.now = now
        self.recovery = recovery
        self.host = host
        self.controller = controller
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        self.directEnabled = directEnabled
        self.allowHomeNetworkAfterComparison = allowHomeNetworkAfterComparison
        self.settingsWebInstallation = settingsWebInstallation
        #endif
    }

    var linkedID: String? {
        guard case .linked = phase else { return nil }
        return offer?.linkID
    }

    /// Reopening uses the same authorized relay session and exact link. It
    /// cannot send or dispatch application messages until the peer proves its current session.
    func restore() async throws {
        guard let recovery else { throw NativeMacPeerRecoveryFailure.unavailable }
        try beginOnce()
        do {
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            do {
                if try await retryWebRevocation() { throw NativeMacPeerRecoveryFailure.revoked }
            } catch {
                scheduleWebRevocation(after: error)
                throw error
            }
            #endif
            let saved = try recovery.load(binding: relay.binding)
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            if web?.supportsPause == true, saved.webEnrollment == .active,
               saved.fusionWebAllowed != nil,
               saved.webPauseIntent != nil || saved.webPauseConfirmedPaused == nil {
                do { try await reconcileWebPause(linkID: saved.paired.linkId, policy: webPolicy) }
                catch {
                    guard case .opening = phase else { throw error }
                    try fenceWebIfNeeded(error)
                    if case .closed = phase { throw error }
                }
            }
            if let web, webStatusAt == nil, saved.fusionWebAllowed != false, recovery.record?.webPauseIntent == nil,
               saved.canCheckWebEnrollment,
               (permitsFusionWeb || web.supportsPause && saved.webEnrollment == .active) {
                do {
                    let pause = web.supportsPause && saved.webEnrollment == .active
                        ? try await web.pauseStatus(linkID: saved.paired.linkId) : nil
                    let state = pause == nil ? try await web.status(linkID: saved.paired.linkId) : nil
                    try Task.checkCancellation()
                    guard case .opening = phase, let current = recovery.record,
                          current.paired.linkId == saved.paired.linkId,
                          current.webEnrollment == saved.webEnrollment,
                          current.webVoteInvalidated == saved.webVoteInvalidated,
                          current.canCheckWebEnrollment else { throw Failure.notPaired }
                    if let pause {
                        switch pause {
                        case .active(let view):
                            if view.local.paused { webActive = false; webReachable = false }
                            try rememberWebPauseObservation(view, linkID: saved.paired.linkId, policy: webPolicy)
                            if view.local.paused {
                                webPeerPaused = view.peer.paused
                                webActive = false
                                webReachable = false
                            } else {
                                try applyWebState(.active)
                                applyWebPauseView(view, peerAvailable: true)
                            }
                        case .peerUnavailable(let view):
                            webActive = false
                            webReachable = false
                            try rememberWebPauseObservation(view, linkID: saved.paired.linkId, policy: webPolicy)
                            webPeerPaused = view.peer.paused
                            webPausePeerUnavailable = true
                            webActive = false
                            webReachable = false
                        case .pending(let expiry): try applyWebState(.pending(expiresAt: expiry))
                        }
                    } else if let state { try applyWebState(state) }
                    webStatusAt = now()
                } catch {
                    guard case .opening = phase else { throw error }
                    try fenceWebIfNeeded(error)
                    if case .closed = phase { throw error }
                }
            }
            if !webActive {
                do { try await requireClassicLink(saved.paired.linkId) }
                catch {
                    guard case .opening = phase,
                          canRestorePausedWebWithoutClassic(linkID: saved.paired.linkId, error: error) else { throw error }
                    restoringPausedWebPair = true
                    webResumeHelloPending = true
                }
            }
            #else
            try await requireClassicLink(saved.paired.linkId)
            #endif
            guard case .opening = phase else { throw Failure.notPaired }
            offer = .init(linkID: saved.paired.linkId, accountBinding: saved.paired.accountBinding,
                          expiresAt: .distantPast)
            try await startFreshSession(using: recovery)
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            if permitsFusionWeb, recovery.record?.webEnrollment == .active { startWebLoop() }
            if web?.supportsPause == true, let saved = recovery.record,
               saved.webEnrollment == .active,
               saved.fusionWebAllowed != nil,
               saved.webPauseIntent != nil || saved.webPauseConfirmedPaused == nil,
               let linkID = linkedID ?? pausedWebRestoreID {
                scheduleWebPauseReconciliation(linkID: linkID, policy: webPolicy)
            }
            #endif
        } catch {
            end()
            throw error
        }
    }

    private func requireClassicLink(_ id: String) async throws {
        let listed = try await relay.links().filter { $0.linkID == id }
        guard listed.count == 1 else { throw NativeMacPeerRecoveryFailure.revoked }
    }

    var hasStagedMessage: Bool { recovery?.record?.pending != nil }
    var hasInterruptedDelivery: Bool { recovery?.record?.pending?.mayHaveBeenSent == true }

    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    var isDirectConnected: Bool { direct?.isOpen == true }

    var canCarryApplication: Bool {
        linkedID != nil && session?.waitingFor == nil && (isDirectConnected || (webActive && webReachable))
    }

    var applicationScope: NativeDeviceLinkHost.MacApplicationScope? {
        guard let linkedID, let paired = recovery?.record?.paired, paired.linkId == linkedID else { return nil }
        return .init(linkID: linkedID, binding: relay.binding, localKey: paired.localPublicKey, peerKey: paired.peerPublicKey)
    }

    var hasSavedApplicationPair: Bool {
        recovery?.record.map { $0.revoked != true } == true
    }

    func setApplicationHandlers(host: (@MainActor (NativeDeviceLinkEnvelope.Opened, Data) throws -> Void)?,
                                controller: ControllerDelivery?,
                                runController: (@MainActor (NativeDeviceLinkBody, Data) throws -> Void)? = nil,
                                enabled: Bool = true) {
        applicationHost = host
        applicationController = controller
        applicationRunController = runController
        applicationEnabled = enabled
        applicationProbe = nil
        lastApplicationPresence = nil
    }

    func controllerInbox(owner: LocalProfileID) throws -> NativeMacPeerRecoveryStore.ControllerInbox {
        guard let recovery else { throw Failure.notPaired }
        return try recovery.controllerInbox(owner: owner)
    }

    func retainControllerEvent(_ body: NativeDeviceLinkBody, digest: Data, owner: LocalProfileID) throws -> Bool {
        guard let recovery else { throw Failure.notPaired }
        return try recovery.retainControllerEvent(body, digest: digest, owner: owner, now: now())
    }

    func saveControllerCheckpoint(_ checkpoint: NativeMacLinkedChatClient.Checkpoint,
                                  owner: LocalProfileID, consumed: Data? = nil) throws {
        guard let recovery else { throw Failure.notPaired }
        try recovery.saveControllerCheckpoint(checkpoint, owner: owner, consumed: consumed)
    }

    func pollApplicationPresence() {
        guard applicationEnabled, canCarryApplication else { return }
        let interval: TimeInterval = isDirectConnected ? 10 : 60
        let current = now()
        var isRetry = false
        if let probe = applicationProbe {
            let elapsed = current.timeIntervalSince(probe.sentAt)
            if !isDirectConnected && !probe.answered && !probe.retried &&
               (lastApplicationPresence.map { $0 < probe.sentAt } ?? true) &&
               elapsed >= 20 && elapsed < interval {
                isRetry = true
            } else if elapsed < interval {
                return
            }
        }
        if !isRetry, !isDirectConnected,
           let lastPresence = lastApplicationPresence,
           current.timeIntervalSince(lastPresence) < interval {
            return
        }
        let id = UUID()
        applicationProbe = (id, current, false, isRetry)
        Task { [weak self] in
            try? await self?.sendApplicationSignal(.init(.applicationPing, requestID: id))
        }
    }

    private func sendApplicationSignal(_ signal: NativeMacPeerDirectSignal) async throws {
        guard applicationEnabled, canCarryApplication, !sending, !directWriting, directApproval == nil else {
            throw Failure.notPaired
        }
        let (linkID, frame) = try sealDirectSignal(signal)
        if let direct, isDirectConnected {
            try await writeDirect(frame, using: direct)
        } else if let web, webActive, webReachable {
            try await sendWebControlFrame(frame, linkID: linkID, using: web)
        }
    }

    func sendDirectSignal(_ signal: NativeMacPeerDirectSignal) async throws {
        let (linkID, frame) = try sealDirectSignal(signal)
        if (relay as? NativeMacPeerLocalBootstrap)?.hasLocalCarrier == false,
           canNegotiateDirectThroughWeb(signal.kind), let web, webActive, webReachable {
            try await sendWebControlFrame(frame, linkID: linkID, using: web)
        } else {
            try await relay.send(linkID: linkID, frame: frame)
        }
    }

    private func canNegotiateDirectThroughWeb(_ kind: NativeMacPeerDirectSignal.Kind) -> Bool {
        guard settingsWebInstallation != nil, homeNetworkPreference == true, !homeNetworkPaused,
              permitsFusionWeb else { return false }
        switch kind {
        case .automaticAsk, .allow, .address, .decline, .stop: return true
        default: return false
        }
    }

    private func sealDirectSignal(_ signal: NativeMacPeerDirectSignal) throws -> (String, String) {
        guard directEnabled, let session, let remote = session.remote, session.waitingFor == nil,
              case .linked(let material) = phase, nextDirectSignal < UInt64.max else {
            throw NativeMacPeerDirectRoute.Failure.unavailable
        }
        let message = NativeMacPeerDirectSignalWire.Message(sequence: nextDirectSignal, sentAt: milliseconds(now()),
                                                            signal: signal)
        let payload = try NativeMacPeerDirectSignalWire.seal(message, material: material)
        let frame = try NativeMacPeerSessionWire.Frame(version: 1, kind: .direct, from: session.local,
                                                       to: remote, payload: payload).encode()
        nextDirectSignal += 1
        return (material.linkId, frame)
    }

    private func readDirectSignal(_ frame: NativeMacPeerSessionWire.Frame, session: RecoverySession,
                                  overDirect: Bool = false, overWeb: Bool = false) {
        guard directEnabled, frame.to == session.local, frame.from == session.remote,
              session.waitingFor == nil, case .linked(let material) = phase, let payload = frame.payload,
              let message = try? NativeMacPeerDirectSignalWire.open(payload, material: material, now: milliseconds(now())),
              message.sequence > receivedDirectSignal else { return }
        let signal = message.signal
        switch signal.kind {
        case .fallbackTicket:
            guard permitsFusionWeb, overDirect, let role = recovery?.record?.pairRole, signal.role != role,
                  let ticket = signal.value, web != nil else { return }
            peerWebTicket = (ticket, now())
            Task { [weak self] in try? await self?.voteForWebFallback() }
        case .deliveryQuery, .deliveryReceipt:
            guard (overDirect || overWeb), webActive, let value = signal.value,
                  let digest = try? NativeDeviceLinkCrypto.decodeBase64url(value, expectedLength: 32) else { return }
            Task { [weak self] in try? await self?.handleWebReceipt(signal.kind, digest: digest) }
        case .applicationPing:
            guard applicationEnabled, overDirect || overWeb else { return }
            lastApplicationPresence = now()
            Task { [weak self] in
                try? await self?.sendApplicationSignal(.init(.applicationPong, requestID: signal.requestID))
            }
        case .applicationPong:
            guard applicationEnabled, overDirect || overWeb, applicationProbe?.id == signal.requestID else { return }
            applicationProbe?.answered = true
            lastApplicationPresence = now()
        default:
            guard !overDirect, !overWeb || canNegotiateDirectThroughWeb(signal.kind) else { return }
            onDirectSignal?(signal)
        }
        receivedDirectSignal = message.sequence
    }

    /// Called only after this profile approves this socket for its saved peer.
    /// The peer must independently approve its socket in the same session.
    func approveDirect(_ socket: NativeMacPeerSocket, consentContext: Data = Data()) async throws {
        guard directEnabled, !homeNetworkPaused, homeNetworkPreference != false,
              !isDirectConnected, directApproval == nil,
              let session, let remote = session.remote, session.waitingFor == nil,
              case .linked(let material) = phase,
              !sending, !receiving, !hasStagedMessage, pendingFrame == nil else {
            socket.close()
            throw NativeMacPeerDirectRoute.Failure.unavailable
        }
        let sent = nextSend
        let received = nextReceive
        directApproval = socket
        defer { if directApproval === socket { directApproval = nil } }
        do {
            let route = try await NativeMacPeerDirectRoute.authenticate(
                socket, material: material, nextSend: sent, nextReceive: received, consentContext: consentContext
            )
            try Task.checkCancellation()
            guard directApproval === socket, self.session?.remote == remote, self.session?.waitingFor == nil,
                  nextSend == sent, nextReceive == received, route.isOpen else {
                throw NativeMacPeerDirectRoute.Failure.unconfirmed
            }
            direct = route
            route.start(deliver: { [weak self, weak route] wire in
                guard let self, let route, self.direct === route else { throw Failure.notPaired }
                try self.readDirectFrame(wire)
            }, closed: { [weak self, weak route] in
                guard let self, let route, self.direct === route else { return }
                self.invalidatePendingWebVote()
                self.onDirectEnd?()
            })
        } catch {
            socket.close()
            throw error
        }
    }

    private(set) var homeNetworkOffNotSaved = false
    var homeNetworkPreference: Bool? { homeNetworkOffNotSaved ? false : recovery?.record?.homeNetworkAllowed }

    var initiatesAutomaticDirect: Bool {
        guard case .linked(let material) = phase else { return false }
        return material.localPublicKey < material.peerPublicKey
    }

    func setHomeNetworkAllowed(_ allowed: Bool) throws {
        if !allowed {
            homeNetworkPaused = true
            homeNetworkOffNotSaved = true
            disconnectDirect()
            (relay as? NativeMacPeerLocalBootstrap)?.closeSavedPairCarrier()
        }
        guard let linkID = linkedID, let recovery else { throw Failure.notPaired }
        let current = try recovery.record ?? recovery.load(binding: relay.binding)
        guard current.paired.linkId == linkID, current.homeNetworkAllowed != nil else { throw Failure.notPaired }
        if current.homeNetworkAllowed != allowed {
            do {
                try recovery.change {
                    $0.homeNetworkAllowed = allowed
                    $0.homeNetworkConsentGeneration = UUID()
                    if $0.webEnrollment == .pending { $0.webVoteInvalidated = true }
                }
            }
            catch {
                guard let saved = try? recovery.load(binding: relay.binding),
                      saved.paired.linkId == linkID, saved.homeNetworkAllowed == allowed else { throw error }
            }
        }
        homeNetworkOffNotSaved = false
        if allowed { homeNetworkPaused = false }
    }

    func suspendWorkspaceLink(preservingPendingWebVote: Bool = true) {
        if !preservingPendingWebVote { invalidatePendingWebVote() }
        end()
    }

    func disconnectDirect() {
        closeDirect(preservingPendingWebVote: false)
    }

    private func closeDirect(preservingPendingWebVote: Bool) {
        if !preservingPendingWebVote,
           direct != nil || directApproval != nil || webPreparing || webApproving {
            invalidatePendingWebVote()
        }
        let socket = directApproval
        let route = direct
        directApproval = nil
        direct = nil
        if route != nil, webActive {
            webReachable = false
            webStatusAt = nil
        }
        socket?.close()
        route?.close()
        onDirectEnd?()
    }

    private func invalidatePendingWebVote() {
        guard let recovery, let saved = recovery.record, saved.webEnrollment == .pending else { return }
        webPolicy = UUID()
        stopWebTraffic()
        webTicket = nil
        peerWebTicket = nil
        webEnrollmentExpiry = nil
        guard saved.webVoteInvalidated == false else { return }
        do {
            try recovery.change { $0.webVoteInvalidated = true }
        } catch {
            // Reconcile the protected write before retrying. A prepared
            // replacement may already contain the canceled vote.
            guard let current = try? recovery.load(binding: relay.binding),
                  current.paired.linkId == saved.paired.linkId, current.webEnrollment == .pending,
                  current.webVoteInvalidated == false else { return }
            try? recovery.change { $0.webVoteInvalidated = true }
        }
    }

    private func endDirectSession(preservingPendingWebVote: Bool = false) {
        nextDirectSignal = 1
        receivedDirectSignal = 0
        webTicket = nil
        peerWebTicket = nil
        receiptQueryAt = nil
        closeDirect(preservingPendingWebVote: preservingPendingWebVote)
    }

    private func readDirectFrame(_ wire: String) throws {
        let frame = try NativeMacPeerSessionWire.decode(wire)
        guard let session, session.waitingFor == nil,
              frame.to == session.local, frame.from == session.remote, let payload = frame.payload,
              case .linked(let material) = phase else { throw Failure.unexpectedFrame }
        if frame.kind == .direct {
            readDirectSignal(frame, session: session, overDirect: true)
            return
        }
        guard frame.kind == .data else { throw Failure.unexpectedFrame }
        let digest = NativeDeviceLinkCrypto.hash(Data(wire.utf8))
        guard !seenFrames.contains(digest) else {
            duplicateDeliveryCount += 1
            return
        }
        guard try readBody(payload, material: material, digest: digest) else { throw Failure.unexpectedFrame }
        remember(digest)
        directDeliveryCount += 1
    }
    #endif

    var canDiscardInterruptedDelivery: Bool {
        guard linkedID != nil, let session, let remote = session.remote, session.waitingFor == nil,
              let pending = recovery?.record?.pending, pending.mayHaveBeenSent,
              pendingFrame == nil, !sending else { return false }
        return pending.attempt.map { $0.from != session.local || $0.to != remote } ?? true
    }

    func discardInterruptedDelivery() throws {
        // A still-live wire owns its sequence. Wait until the saved pair
        // authenticates a fresh epoch before explicitly retiring the frame.
        guard canDiscardInterruptedDelivery, let recovery else { throw Failure.busy }
        try recovery.change { state in
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            if let pending = state.pending, let counter = pending.hostDelivery,
               pending.requiresPeerReceipt == true {
                state.retiredHostDelivery = .init(counter: counter,
                    bodyDigest: NativeDeviceLinkCrypto.hash(Data(pending.body.utf8)))
            } else if let pending = state.pending, pending.requiresPeerReceipt == true,
                      let body = try? NativeDeviceLinkBody.parse(NativeDeviceLinkWire.parseObject(Data(pending.body.utf8))),
                      body.startsMacRun, let run = state.controller?.checkpoint.activeRun,
                      body.macRunIdentifier == run.id, !run.started {
                state.controller?.checkpoint.activeRun?.error = .deliveryUnconfirmed
            }
            #endif
            state.pending = nil
        }
    }

    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    func beginOffer(typedCode: String? = nil) async throws -> Offer {
        try beginOnce()
        if directEnabled, relay.binding.issuer.rawValue == NativeMacPeerFirstPair.nearbyOrigin ||
            !NativeMacPeerLocalBootstrap.isFixtureOrigin(relay.binding.issuer) {
            webRole = .host
        }
        do {
            let offered = try await relay.offerMacPeer()
            try reserve(offered)
            let pairing = try NativeDeviceLinkPairing(identity: NativeDeviceLinkPairing.newIdentity())
            let shown = try pairing.begin(origin: relay.binding.issuer.rawValue, accountBinding: offered.accountBinding,
                                          offerId: offered.linkID, expiresAt: milliseconds(offered.expiresAt),
                                          now: milliseconds(now()), typedCode: typedCode)
            phase = .offering(pairing)
            return Offer(linkID: offered.linkID, code: shown.code, expiresAt: offered.expiresAt)
        } catch {
            end()
            throw error
        }
    }

    func claim(linkID: String, code: String) async throws {
        try beginOnce()
        if directEnabled, relay.binding.issuer.rawValue == NativeMacPeerFirstPair.nearbyOrigin ||
            !NativeMacPeerLocalBootstrap.isFixtureOrigin(relay.binding.issuer) {
            webRole = .guest
        }
        do {
            let visible = try await relay.macPeerOffers().filter { $0.linkID == linkID }
            guard visible.count == 1, let expected = visible.first else { throw Failure.unknownOffer }
            try checkScope(expected)
            guard case .opening = phase else { throw Failure.unavailable }
            let claimed = try await relay.claim(linkID: linkID)
            guard claimed == expected else { throw Failure.unknownOffer }
            try reserve(claimed)
            let pairing = try NativeRavenTypedController(offerID: linkID, code: code,
                origin: relay.binding.issuer.rawValue, accountBinding: claimed.accountBinding,
                expiresAt: claimed.expiresAt, now: now)
            phase = .claiming(pairing, .frozenKey)
            try await relay.send(linkID: linkID, frame: pairing.commit())
        } catch {
            end()
            throw error
        }
    }
    #endif

    func approveComparison() async throws {
        guard !comparisonWords.isEmpty, let offer, offer.expiresAt > now() else { throw Failure.notPaired }
        comparisonWords = []
        do {
            switch phase {
            case .offering(let pairing):
                try await apply(pairing.approveWords(now: milliseconds(now())), linkID: offer.linkID)
            case .claiming(let pairing, .comparison):
                phase = .claiming(pairing, .proof)
                try await relay.send(linkID: offer.linkID, frame: pairing.approveWords())
            default:
                throw Failure.notPaired
            }
        } catch {
            end()
            throw error
        }
    }

    /// Subscribe through the session's existing multiplexer alongside phone and Raven.
    func listen() async throws {
        try await relay.receive { [weak self] event in
            guard let self else { throw CancellationError() }
            try await self.receive(event)
        }
    }

    func receive(_ event: NativeDeviceLinkEvent) async throws {
        guard let offer else { return }
        switch event {
        case .claimed(let delivery, let linkID) where linkID == offer.linkID:
            guard case .offering = phase else { return }
            try await relay.acknowledge(id: delivery)
        case .linked(let delivery, let linkID) where linkID == offer.linkID:
            if case .confirming(let material) = phase { try await establish(material) }
            switch phase {
            case .linked, .resuming: try await relay.acknowledge(id: delivery)
            default: return
            }
        case .revoked(let delivery, let linkID) where linkID == offer.linkID:
            end()
            if let recovery, recovery.record != nil { try recovery.revokeSavedPair() }
            try await relay.acknowledge(id: delivery)
        case .frame(let delivery, let linkID, let frame) where linkID == offer.linkID:
            if case .closed = phase { return }
            guard !receiving else { throw Failure.busy }
            receiving = true
            defer { receiving = false }
            let digest = NativeDeviceLinkCrypto.hash(Data(frame.utf8))
            if !seenFrames.contains(digest) {
                let recordReceipt: Bool
                do { recordReceipt = try await read(frame, linkID: linkID) }
                catch { end(); throw error }
                if case .closed = phase { return }
                if recordReceipt { remember(digest) }
            } else {
                #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
                if (try? NativeMacPeerSessionWire.decode(frame).kind) == .data {
                    duplicateDeliveryCount += 1
                }
                #endif
            }
            try await relay.acknowledge(id: delivery)
        default:
            break
        }
    }

    /// Host replies and controller requests use the same writer and counter.
    func send(_ body: NativeDeviceLinkBody, requiringPeerReceipt: Bool = false) async throws {
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        if requiringPeerReceipt {
            do {
                guard applicationReceipt == nil else { throw Failure.busy }
                guard isDirectConnected || webActive else { throw Failure.notPaired }
                try stage(body, requiresPeerReceipt: true)
            } catch {
                guard case .decision = body else { throw error }
                throw NativeMacLinkedChatClient.WriteFailure.notSubmitted
            }
            try await sendPending()
            return
        }
        guard applicationReceipt == nil else { throw Failure.busy }
        #else
        guard !requiringPeerReceipt else { throw Failure.unavailable }
        #endif
        if recovery != nil {
            try stage(body)
        } else {
            try reserveFrame(for: body)
        }
        try await sendPending()
    }

    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    /// The host outbox owns this number until the peer's delivery is recorded.
    /// A retry after that receipt returns without reserving another peer frame.
    func sendHostApplication(_ body: NativeDeviceLinkBody, delivery: UInt64,
                             isAuthorized: @MainActor () -> Bool = { true }) async throws {
        guard delivery > 0, let recovery, let record = recovery.record else { throw Failure.notPaired }
        if record.lastHostDelivery == delivery { return }
        if let retired = record.retiredHostDelivery, retired.counter == delivery {
            guard retired.bodyDigest == NativeDeviceLinkCrypto.hash(Data(try body.json().utf8)) else {
                throw NativeMacPeerRecoveryFailure.damaged
            }
            throw NativeMacPeerRecoveryFailure.hostDeliveryUnconfirmed
        }
        guard delivery > max(record.lastHostDelivery ?? 0, record.retiredHostDelivery?.counter ?? 0) else {
            throw Failure.notPaired
        }
        if !isAuthorized() {
            if let pending = record.pending, pending.hostDelivery == delivery {
                if pending.mayHaveBeenSent || pendingFrame != nil || sending {
                    // Retain the original attempt for authenticated receipt
                    // recovery. Nothing else may be sent around that attempt.
                    if !canDiscardInterruptedDelivery { suspendWorkspaceLink() }
                    throw NativeDeviceLinkRelayError.streamInterrupted
                }
                try recovery.change {
                    $0.retiredHostDelivery = .init(counter: delivery,
                        bodyDigest: NativeDeviceLinkCrypto.hash(Data(pending.body.utf8)))
                    $0.pending = nil
                }
            }
            throw NativeMacPeerRecoveryFailure.hostDeliveryUnconfirmed
        }
        guard canCarryApplication else { throw Failure.notPaired }
        if let pending = record.pending {
            guard pending.hostDelivery == delivery, pending.body == (try body.json()) else { throw Failure.busy }
        } else { try stage(body, requiresPeerReceipt: true, hostDelivery: delivery) }
        try await sendPendingForApplication(isAuthorized: isAuthorized)
    }

    /// History pages are scoped to a request and authorization snapshot. Like a
    /// Classic history page, this can leave once and is never written to disk or
    /// replayed. An uncertain failure retires the counter epoch.
    func sendEphemeralHostPage(_ body: NativeDeviceLinkBody, isAuthorized: @MainActor () -> Bool = { true }) async throws {
        try await waitForApplicationWrite()
        guard isAuthorized() else { throw NativeDeviceLinkRelayError.streamInterrupted }
        guard canCarryApplication, let linkedID, applicationReceipt == nil, !sending,
              pendingFrame == nil, recovery?.record?.pending == nil else { throw Failure.busy }
        try reserveFrame(for: body)
        guard let pendingFrame else { throw Failure.unavailable }
        sending = true
        defer { sending = false }
        do {
            _ = try await sendApplicationFrame(pendingFrame, linkID: linkedID, requiringPeerReceipt: true,
                                               isAuthorized: isAuthorized)
            self.pendingFrame = nil
            pendingFrameMayHaveBeenSent = false
        } catch {
            end()
            throw error
        }
    }

    func hasUnsubmittedControllerWrite(_ body: String) -> Bool {
        guard let pending = recovery?.record?.pending else { return false }
        return pending.requiresPeerReceipt == true && pending.hostDelivery == nil &&
            pending.body == body && !pending.mayHaveBeenSent
    }

    func hasStagedControllerStop(runID: String) -> Bool {
        guard let pending = recovery?.record?.pending, pending.requiresPeerReceipt == true,
              pending.hostDelivery == nil, let stop = try? NativeDeviceLinkBody.stop(runId: runID).json() else {
            return false
        }
        return pending.body == stop
    }

    func retryStagedControllerStop(runID: String) async throws {
        let body = try NativeDeviceLinkBody.stop(runId: runID).json()
        guard let recovery, let pending = recovery.record?.pending,
              pending.requiresPeerReceipt == true, pending.hostDelivery == nil,
              pending.body == body else { throw NativeMacLinkedChatClient.WriteFailure.notSubmitted }
        if pendingFrame == nil, pending.mayHaveBeenSent {
            // A new authenticated traffic session has no old frame to reuse.
            // Stop is idempotent for the original admitted run.
            try recovery.change {
                $0.pending?.mayHaveBeenSent = false
                $0.pending?.attempt = nil
            }
        }
        try await sendPending()
    }

    func waitForApplicationWrite() async throws {
        while canCarryApplication && (directWriting || directApproval != nil) {
            try await Task.sleep(for: .milliseconds(25))
        }
        try Task.checkCancellation()
    }

    /// A Classic enqueue cannot settle a host or client application write.
    /// The receipt that clears the protected frame is the same one this writer awaits.
    private func sendPendingForApplication(isAuthorized: @MainActor () -> Bool = { true }) async throws {
        guard let linkID = linkedID, isDirectConnected || webActive else {
            throw Failure.notPaired
        }
        applicationReceipt = (linkID, false)
        defer { applicationReceipt = nil }
        let deadline = ContinuousClock.now + .seconds(30)
        do {
            try await flushPending(requiringPeerReceipt: true, isAuthorized: isAuthorized)
        } catch {
            try Task.checkCancellation()
            guard isAuthorized(), linkedID == linkID,
                  hasInterruptedDelivery || applicationReceipt?.received == true else { throw error }
        }
        while true {
            try Task.checkCancellation()
            guard linkedID == linkID else { throw Failure.notPaired }
            if applicationReceipt?.received == true { return }
            guard isAuthorized() else { throw NativeDeviceLinkRelayError.streamInterrupted }
            guard ContinuousClock.now < deadline, hasStagedMessage else {
                throw NativeMacPeerRecoveryFailure.interruptedSend
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
    #endif

    /// An unsent message is stored before any transport action. Reopening
    /// restores it for an explicit Send after fresh session confirmation.
    func stage(_ body: NativeDeviceLinkBody) throws {
        try stage(body, requiresPeerReceipt: nil)
    }

    private func stage(_ body: NativeDeviceLinkBody, requiresPeerReceipt: Bool?, hostDelivery: UInt64? = nil) throws {
        guard let recovery, linkedID != nil, session?.waitingFor == nil else { throw Failure.notPaired }
        guard recovery.record?.pending == nil, !sending else { throw Failure.busy }
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        guard directApproval == nil, !directWriting else { throw Failure.busy }
        #endif
        let encoded = try body.json()
        do {
            try recovery.change {
                $0.pending = .init(body: encoded, mayHaveBeenSent: false, requiresPeerReceipt: requiresPeerReceipt,
                                   hostDelivery: hostDelivery)
            }
        }
        catch { end(); throw error }
    }

    /// An explicit retry in the same session uses the identical sealed frame.
    /// An ambiguous delivery from a previous process is never replayed.
    func sendPending() async throws {
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        guard applicationReceipt == nil else { throw Failure.busy }
        if recovery?.record?.pending?.requiresPeerReceipt == true {
            try await sendPendingForApplication()
            return
        }
        #else
        guard recovery?.record?.pending?.requiresPeerReceipt != true else { throw Failure.unavailable }
        #endif
        try await flushPending(requiringPeerReceipt: false)
    }

    private func flushPending(requiringPeerReceipt: Bool, isAuthorized: @MainActor () -> Bool = { true }) async throws {
        guard let linkedID, session?.waitingFor == nil else { throw Failure.notPaired }
        guard !sending else { throw Failure.busy }
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        guard directApproval == nil, !directWriting else { throw Failure.busy }
        #endif
        let local = session?.local
        let remote = session?.remote
        if let recovery, let pending = recovery.record?.pending {
            if let attempt = pending.attempt, !attempt.isWithinReceiptWindow(at: now()) {
                throw NativeMacPeerRecoveryFailure.interruptedSend
            }
            guard pendingFrame != nil || !pending.mayHaveBeenSent else {
                throw NativeMacPeerRecoveryFailure.interruptedSend
            }
            let reservedBody = pendingFrame == nil
                ? try NativeDeviceLinkBody.parse(NativeDeviceLinkWire.parseObject(Data(pending.body.utf8))) : nil
            if let reservedBody { try reserveFrame(for: reservedBody) }
            do {
                try recovery.change { state in
                    state.pending?.mayHaveBeenSent = true
                    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
                    if requiringPeerReceipt, case .decision(let runID, let approvalID, _)? = reservedBody,
                       state.controller?.checkpoint.activeRun?.id == runID,
                       state.controller?.checkpoint.activeRun?.approval?.id == approvalID {
                        state.controller?.checkpoint.activeRun?.approval?.submitted = true
                    }
                    if state.webEnrollment != nil, state.pending?.attempt == nil,
                       let local, let remote, let pendingFrame {
                        state.pending?.attempt = .init(
                            digest: NativeDeviceLinkCrypto.hash(Data(pendingFrame.utf8)),
                            from: local, to: remote, firstAttemptAt: now())
                    }
                    #endif
                }
            }
            catch { end(); throw error }
        }
        guard let pendingFrame else { return }
        sending = true
        defer { sending = false }
        let delivered: Bool
        do {
            delivered = try await sendApplicationFrame(pendingFrame, linkID: linkedID,
                requiringPeerReceipt: requiringPeerReceipt, isAuthorized: isAuthorized)
        }
        catch {
            if let recovery, recovery.record?.pending == nil, self.linkedID == linkedID,
               session?.local == local, session?.remote == remote { return }
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            let paused = error is NativeMacPeerWebPauseError
            #else
            let paused = false
            #endif
            let definitivelyUnsent = paused ||
                (error as? NativeDeviceLinkRelayError).map {
                    if case .http(429, _) = $0 { return true }
                    return false
                } == true
            if definitivelyUnsent, !pendingFrameMayHaveBeenSent,
               let recovery, self.linkedID == linkedID, session?.remote == remote {
                do {
                    try recovery.change {
                        $0.pending?.mayHaveBeenSent = false
                        $0.pending?.attempt = nil
                    }
                }
                catch { end(); throw error }
            }
            throw error
        }
        guard self.linkedID == linkedID, session?.local == local, session?.remote == remote,
              session?.waitingFor == nil else { throw Failure.notPaired }
        guard delivered else { return }
        try clearPending()
    }

    private func clearPending() throws {
        if let recovery {
            do {
                try recovery.change {
                    if let delivery = $0.pending?.hostDelivery { $0.lastHostDelivery = delivery }
                    $0.pending = nil
                }
            }
            catch { end(); throw error }
        }
        self.pendingFrame = nil
        pendingFrameMayHaveBeenSent = false
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        if let linkedID, applicationReceipt?.linkID == linkedID { applicationReceipt?.received = true }
        #endif
    }

    private func sendApplicationFrame(_ frame: String, linkID: String, requiringPeerReceipt: Bool,
                                      isAuthorized: @MainActor () -> Bool = { true }) async throws -> Bool {
        guard isAuthorized() else { throw NativeDeviceLinkRelayError.streamInterrupted }
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        if let direct {
            let local = session?.local
            let remote = session?.remote
            do {
                try await writeDirect(frame, using: direct)
                return true
            } catch {
                if case NativeMacPeerDirectRoute.Failure.unavailable = error {
                    // No write was attempted on this already closed route.
                } else {
                    pendingFrameMayHaveBeenSent = true
                }
                disconnectDirect()
                try Task.checkCancellation()
                guard linkedID == linkID, session?.local == local, session?.remote == remote,
                      session?.waitingFor == nil else { throw Failure.notPaired }
                // The same sealed frame keeps its counter. Both routes share
                // receipts, so losing the direct receipt cannot dispatch twice.
                directFallbackCount += 1
            }
        }
        if let web, recovery?.record?.webEnrollment == .active {
            let local = session?.local
            let remote = session?.remote
            try await requireWebStatus(linkID: linkID)
            guard linkedID == linkID, session?.local == local, session?.remote == remote,
                  session?.waitingFor == nil, pendingFrame == frame else { throw Failure.notPaired }
            try Task.checkCancellation()
            guard isAuthorized() else { throw NativeDeviceLinkRelayError.streamInterrupted }
            let previouslyAmbiguous = pendingFrameMayHaveBeenSent
            let policy = webPolicy
            pendingFrameMayHaveBeenSent = true
            do { _ = try await web.send(linkID: linkID, frame: frame) }
            catch {
                guard webPolicy == policy, session?.local == local, session?.remote == remote,
                      pendingFrame == frame, linkedID == linkID else { throw error }
                if Self.webRefusal(error, status: [429]) || error is NativeMacPeerWebPauseError {
                    pendingFrameMayHaveBeenSent = previouslyAmbiguous
                }
                if error is NativeMacPeerWebPauseError {
                    await observeWebPauseRefusal(linkID: linkID, policy: policy, local: local, remote: remote)
                } else {
                    try fenceWebIfNeeded(error)
                }
                throw error
            }
            return false
        }
        #endif
        guard !requiringPeerReceipt else { throw Failure.notPaired }
        let previouslyAmbiguous = pendingFrameMayHaveBeenSent
        pendingFrameMayHaveBeenSent = true
        do {
            try await relay.send(linkID: linkID, frame: frame)
        } catch {
            if let refusal = error as? NativeDeviceLinkRelayError, case .http(429, _) = refusal {
                // A refusal says nothing about an earlier direct or relay write.
                pendingFrameMayHaveBeenSent = previouslyAmbiguous
            }
            throw error
        }
        return true
    }

    private func reserveFrame(for body: NativeDeviceLinkBody) throws {
        guard case .linked(let material) = phase else { throw Failure.notPaired }
        guard pendingFrame == nil, !sending, nextSend < UInt64.max else { throw Failure.busy }
        pendingFrameMayHaveBeenSent = false
        let sealed = try NativeDeviceLinkEnvelope.seal(body, counter: nextSend,
                                                       timestamp: milliseconds(now()), material: material)
        if let session, let remote = session.remote {
            pendingFrame = try NativeMacPeerSessionWire.Frame(version: 1, kind: .data, from: session.local,
                                                               to: remote, payload: sealed).encode()
        } else {
            pendingFrame = sealed
        }
        nextSend += 1
    }

    func revoke() async throws {
        let linkID = offer?.linkID
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        let needsWebRevoke = recovery?.record?.webEnrollment != nil
        #else
        let needsWebRevoke = false
        #endif
        end()
        var failure: (any Error)?
        do {
            if let recovery, recovery.record != nil { try recovery.revokeSavedPair(web: needsWebRevoke) }
        } catch { failure = error }
        do {
            if needsWebRevoke {
                #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
                _ = try await retryWebRevocation()
                #endif
            } else if let linkID { try await relay.revoke(linkID: linkID) }
        } catch {
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            if needsWebRevoke { scheduleWebRevocation(after: error) }
            #endif
            if failure == nil { failure = error }
        }
        if let failure { throw failure }
    }

    private func beginOnce() throws {
        guard case .idle = phase else { throw Failure.alreadyStarted }
        phase = .opening
    }

    private func reserve(_ offer: NativeDeviceLinkOffer) throws {
        guard case .opening = phase else { throw Failure.unavailable }
        try checkScope(offer)
        self.offer = offer
    }

    private func checkScope(_ offer: NativeDeviceLinkOffer) throws {
        guard offer.accountBinding == relay.binding.accountBinding, offer.expiresAt > now() else {
            throw Failure.unknownOffer
        }
        try NativeDeviceLinkCrypto.validate(origin: relay.binding.issuer.rawValue,
                                            accountBinding: offer.accountBinding, offerId: offer.linkID)
    }

    private func read(_ frame: String, linkID: String) async throws -> Bool {
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        if NativeMacPeerSessionWire.isDirectSignal(frame) {
            if let session, let frame = try? NativeMacPeerSessionWire.decode(frame) {
                readDirectSignal(frame, session: session)
            }
            return false
        }
        #endif
        switch phase {
        case .offering(let pairing):
            do {
                try await apply(pairing.receive(frame, offerId: linkID, now: milliseconds(now())), linkID: linkID)
            } catch {
                #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
                if pairing.rejectedTypedCode, let local = relay as? NativeMacPeerLocalBootstrap,
                   local.isFirstPairBootstrap {
                    try? await local.rejectFirstPair(.wrongCode)
                    throw NativeMacPeerFirstPair.Problem.wrongCode
                }
                #endif
                throw error
            }
        case .claiming(let pairing, .frozenKey):
            let reveal = try pairing.reveal(frame)
            comparisonWords = try pairing.comparisonWords()
            phase = .claiming(pairing, .comparison)
            try await relay.send(linkID: linkID, frame: reveal)
        case .claiming(let pairing, .proof):
            try await confirm(pairing.finish(frame), proof: nil, linkID: linkID)
        case .resuming:
            return try await readRecoveryFrame(frame)
        case .linked(let material):
            if recovery != nil { return try await readRecoveryFrame(frame) }
            try readBody(frame, material: material, digest: NativeDeviceLinkCrypto.hash(Data(frame.utf8)))
        default:
            throw Failure.unexpectedFrame
        }
        return true
    }

    @discardableResult
    private func readBody(_ frame: String, material: NativeDeviceLinkMaterial, digest: Data) throws -> Bool {
        guard nextReceive < UInt64.max else { throw Failure.unexpectedFrame }
        let opened = try NativeDeviceLinkEnvelope.open(frame, expectedCounter: nextReceive,
                                                       now: milliseconds(now()), material: material)
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        if case .message(let body) = opened, body.isMacRunEvent, let applicationRunController {
            try applicationRunController(body, digest)
            nextReceive += 1
            if applicationEnabled { lastApplicationPresence = now() }
            return true
        }
        #endif
        nextReceive += 1
        if case .stale = opened { return false }
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        let journal = recovery?.record?.webEnrollment != nil ? recovery : nil
        // A durable host persists the exact admission before the transport can
        // persist its receipt. Its inbox deduplicates by this frame's digest.
        if let applicationHost {
            switch opened {
            case .message(let body) where !body.originatesFromPhone: break
            case .message, .startExpired: try applicationHost(opened, digest)
            case .stale: break
            }
        }
        if applicationEnabled { lastApplicationPresence = now() }
        if let journal, try !journal.beginReceiving(digest: digest, now: now()) {
            return journal.receivedDelivery(digest: digest, now: now()) == .delivered
        }
        #endif
        switch opened {
        case .message(let body) where !body.originatesFromPhone:
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            if let applicationController { try applicationController(body) }
            else { try controller(body) }
            #else
            try controller(body)
            #endif
        case .message, .startExpired:
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            if applicationHost == nil { try host(opened) }
            #else
            try host(opened)
            #endif
        case .stale:
            break
        }
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        try journal?.confirmReceived(digest: digest)
        #endif
        return true
    }

    private func startFreshSession(using recovery: NativeMacPeerRecoveryStore) async throws {
        try recovery.change { saved in
            guard saved.generation < UInt64.max else { throw NativeMacPeerRecoveryFailure.unavailable }
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            if let pending = saved.pending, !pending.mayHaveBeenSent, pending.requiresPeerReceipt == true,
               pending.hostDelivery == nil,
               case .decision(let runID, let approvalID, _)? = try? NativeDeviceLinkBody.parse(
                   NativeDeviceLinkWire.parseObject(Data(pending.body.utf8))),
               saved.controller?.checkpoint.activeRun?.id == runID,
               saved.controller?.checkpoint.activeRun?.approval?.id == approvalID {
                // The writer never reserved an attempt. Ask for a new click
                // instead of replaying a decision across a restart.
                saved.pending = nil
                saved.controller?.checkpoint.activeRun?.approval?.submitted = false
            }
            #endif
            saved.generation += 1
        }
        guard let saved = recovery.record else { throw NativeMacPeerRecoveryFailure.unavailable }
        let challenge = NativeDeviceLinkCrypto.base64url(try NativeDeviceLinkCrypto.randomBytes(count: 32))
        let local = Epoch(generation: saved.generation, challenge: challenge)
        session = .init(local: local)
        phase = .resuming
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        if webResumeHelloPending { return }
        #endif
        do { try await sendControl(.hello, from: local, to: nil, paired: saved.paired) }
        catch { throw NativeMacPeerRecoveryFailure.unavailable }
    }

    private func readRecoveryFrame(_ wire: String, overWeb: Bool = false) async throws -> Bool {
        guard let recovery, let saved = recovery.record, let current = session else {
            throw NativeMacPeerRecoveryFailure.unavailable
        }
        let frame = try NativeMacPeerSessionWire.decode(wire)
        if frame.kind == .data {
            // Old streams can leave a delivery queued on the relay. It must
            // never be opened or dispatched under the replacement session.
            guard frame.to == current.local, frame.from == current.remote,
                  current.waitingFor == nil, let payload = frame.payload,
                  case .linked(let material) = phase else { return true }
            try readBody(payload, material: material, digest: NativeDeviceLinkCrypto.hash(Data(wire.utf8)))
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            if overWeb { webDeliveryCount += 1 }
            else { relayDeliveryCount += 1 }
            #endif
            return true
        }

        try NativeMacPeerSessionWire.authenticate(frame, paired: saved.paired)
        if let known = current.waitingFor ?? saved.peerEpoch {
            if frame.from.generation < known.generation { return true }
            if frame.from.generation == known.generation, frame.from != known {
                throw NativeMacPeerRecoveryFailure.olderState
            }
        }

        switch frame.kind {
        case .hello:
            if current.remote != frame.from {
                #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
                endDirectSession()
                #endif
                session?.waitingFor = frame.from
            }
            try await replyReady(to: frame.from, local: current.local, paired: saved.paired)
        case .ready:
            guard frame.to == current.local, frame.from != current.remote else { return true }
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            endDirectSession()
            #endif
            session?.waitingFor = frame.from
            try await replyReady(to: frame.from, local: current.local, paired: saved.paired)
            guard session?.local == current.local, session?.waitingFor == frame.from else { return true }
            try recovery.change { $0.peerEpoch = frame.from }
            pendingFrame = nil
            pendingFrameMayHaveBeenSent = false
            nextSend = 1
            nextReceive = 1
            session?.remote = frame.from
            session?.waitingFor = nil
            phase = .linked(NativeMacPeerSessionWire.traffic(local: current.local, remote: frame.from, paired: saved.paired))
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            restoringPausedWebPair = false
            webResumeHelloPending = false
            if web?.supportsPause == true, saved.webEnrollment == .active,
               saved.fusionWebAllowed != nil,
               saved.webPauseIntent != nil || saved.webPauseConfirmedPaused == nil {
                scheduleWebPauseReconciliation(linkID: saved.paired.linkId, policy: webPolicy)
            }
            #endif
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            Task { [weak self] in try? await self?.queryWebReceipt() }
            #endif
        case .data:
            break
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        case .direct:
            break
        #endif
        }
        return true
    }

    private func replyReady(to remote: Epoch, local: Epoch, paired: NativeDeviceLinkMaterial) async throws {
        guard session?.repliedTo != remote else { return }
        try await sendControl(.ready, from: local, to: remote, paired: paired)
        if session?.local == local { session?.repliedTo = remote }
    }

    private func sendControl(_ kind: NativeMacPeerSessionWire.Kind, from: Epoch, to: Epoch?,
                             paired: NativeDeviceLinkMaterial) async throws {
        let wire = try NativeMacPeerSessionWire.control(kind, from: from, to: to, paired: paired)
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        if webActive, let web {
            try await sendWebControlFrame(wire, linkID: paired.linkId, using: web)
            return
        }
        #endif
        try await relay.send(linkID: paired.linkId, frame: wire)
    }

    private func apply(_ step: NativeDeviceLinkPairing.Step, linkID: String) async throws {
        switch step {
        case .send(let frame):
            try await relay.send(linkID: linkID, frame: frame)
        case .words(let words):
            comparisonWords = words
        case .completed(let frame, let material):
            try await confirm(material, proof: frame, linkID: linkID)
        case .waiting:
            break
        }
    }

    private func confirm(_ material: NativeDeviceLinkMaterial, proof: String?, linkID: String) async throws {
        guard offer?.linkID == linkID, material.linkId == linkID,
              material.origin == relay.binding.issuer.rawValue,
              material.accountBinding == relay.binding.accountBinding else { throw Failure.unknownOffer }
        if let recovery {
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            try recovery.create(material: material, binding: relay.binding, role: webRole,
                                allowHomeNetworkAfterComparison: allowHomeNetworkAfterComparison,
                                settingsWebInstallation: settingsWebInstallation)
            #else
            try recovery.create(material: material, binding: relay.binding)
            #endif
        }
        if let proof { try await relay.send(linkID: linkID, frame: proof) }
        if case .closed = phase { throw Failure.notPaired }
        phase = .confirming(material)
        let linked = try await relay.confirm(linkID: linkID)
        if linked, case .confirming = phase { try await establish(material) }
    }

    private func establish(_ material: NativeDeviceLinkMaterial) async throws {
        if let recovery {
            try await startFreshSession(using: recovery)
        } else {
            phase = .linked(material)
        }
    }

    private func remember(_ digest: Data) {
        if seenFrames.count == Self.receiptWindow { seenFrames.removeFirst() }
        seenFrames.append(digest)
    }

    private func end() {
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        restoringPausedWebPair = false
        webResumeHelloPending = false
        webPauseTask?.cancel()
        webPauseTask = nil
        webTask?.cancel()
        webTask = nil
        webActive = false
        webReachable = false
        // Ending an app session is different from closing a live Direct
        // route. Web may already have committed the authorized final vote.
        endDirectSession(preservingPendingWebVote: true)
        (relay as? NativeMacPeerLocalBootstrap)?.closeSavedPairCarrier()
        #endif
        if case .offering(let pairing) = phase { pairing.cancel() }
        if case .claiming(let pairing, _) = phase { pairing.cancel() }
        phase = .closed
        session = nil
        comparisonWords = []
        pendingFrame = nil
        pendingFrameMayHaveBeenSent = false
        seenFrames.removeAll()
    }

    private func milliseconds(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1_000) }
}

#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
extension NativeMacPeerLink {
    enum WebFallbackDisplayState: String {
        case off, offNotSaved, offUnconfirmed, pending, active, pausedOnThisMac, pausedByOtherMac, unavailable
    }

    var fusionWebPreference: Bool? { webOffNotSaved ? false : recovery?.record?.fusionWebAllowed }

    private var pausedWebRestoreID: String? {
        guard restoringPausedWebPair, case .resuming = phase,
              let linkID = offer?.linkID, let saved = recovery?.record, saved.paired.linkId == linkID,
              saved.webEnrollment == .active, saved.revoked != true else { return nil }
        return linkID
    }

    var canManageSavedWebPause: Bool { pausedWebRestoreID != nil }

    private func canRestorePausedWebWithoutClassic(linkID: String, error: Error) -> Bool {
        let networkUnavailable = (error as? NativeDeviceLinkRelayError) == .transportUnavailable ||
            Self.webRefusal(error, status: [503])
        // The local bootstrap lists no entries before the peer is reachable.
        let bootstrap = relay as? NativeMacPeerLocalBootstrap
        let localPeerAbsent = bootstrap != nil && (error as? NativeMacPeerRecoveryFailure) == .revoked
        var peerUnavailable = networkUnavailable || localPeerAbsent
#if DEBUG && !FUSION_RELEASE_BUILD
        // The deliberately disconnected proof has no Classic transport.
        peerUnavailable = peerUnavailable || (bootstrap?.isDisconnectedJoinedProofBootstrap == true &&
            (error as? NativeDeviceLinkRelayError) == .streamInterrupted)
#endif
        guard peerUnavailable, web?.supportsPause == true,
              let saved = recovery?.record, saved.paired.linkId == linkID,
              saved.webEnrollment == .active, saved.revoked != true,
              let allowed = saved.fusionWebAllowed else { return false }
        return !allowed || saved.webPauseConfirmedPaused == true || saved.webPauseIntent != nil ||
            webPeerPaused || webPausePeerUnavailable
    }

    private var permitsFusionWeb: Bool {
        guard !webLocallyPaused, fusionWebPreference != false,
              recovery?.record?.settingsSharingPaused != true else { return false }
        guard web?.supportsPause == true, recovery?.record?.webEnrollment == .active,
              recovery?.record?.fusionWebAllowed != nil else { return true }
        return recovery?.record?.webPauseIntent == nil && recovery?.record?.webPauseConfirmedPaused == false
    }

    func setFusionWebAllowed(_ allowed: Bool) throws {
        let policy = UUID()
        webPolicy = policy
        webLocallyPaused = true
        if !allowed { webOffNotSaved = true }
        webPauseTask?.cancel()
        webPauseTask = nil
        stopWebTraffic()
        webTicket = nil
        peerWebTicket = nil
        webEnrollmentExpiry = nil
        guard let recovery, let linkID = linkedID ?? pausedWebRestoreID else { throw Failure.notPaired }
        let current = try recovery.record ?? recovery.load(binding: relay.binding)
        guard current.paired.linkId == linkID, current.fusionWebAllowed != nil else { throw Failure.notPaired }
        let needsPauseIntent = current.webEnrollment == .active &&
            (web?.supportsPause == true || current.settingsWebInstallation != nil)
        let choice = UUID()
        if current.fusionWebAllowed != allowed || needsPauseIntent {
            do {
                try recovery.change { state in
                    state.fusionWebAllowed = allowed
                    if needsPauseIntent {
                        state.webPauseIntent = .init(generation: choice,
                            paused: !allowed || state.settingsSharingPaused == true, attemptedRevision: nil)
                    } else {
                        state.webPauseIntent = nil
                        state.webPauseConfirmedPaused = nil
                    }
                    if !allowed, state.webEnrollment == .pending {
                        state.webVoteInvalidated = true
                    }
                }
            } catch {
                guard let saved = try? recovery.load(binding: relay.binding),
                      saved.paired.linkId == linkID, saved.fusionWebAllowed == allowed,
                      !needsPauseIntent || saved.webPauseIntent?.generation == choice else { throw error }
            }
        }
        webOffNotSaved = false
        if needsPauseIntent {
            scheduleWebPauseReconciliation(linkID: linkID, policy: policy)
            return
        }
        guard allowed else { return }
        webLocallyPaused = false
        // Resume a registered route or a vote still authorized by the saved pair.
        guard recovery.record?.canCheckWebEnrollment == true else { return }
        webStatusAt = nil
        Task { [weak self] in
            guard let self, webPolicy == policy, permitsFusionWeb, linkedID == linkID else { return }
            do {
                try await refreshWebStatus(linkID: linkID)
                if webPolicy == policy, permitsFusionWeb, linkedID == linkID, webActive { startWebLoop() }
            } catch {
                // Keep the saved choice. The next authorized discovery will retry.
            }
        }
    }

    private func stopWebTraffic() {
        webTask?.cancel()
        webTask = nil
        webActive = false
        webReachable = false
        webStatusAt = nil
    }

    var webFallbackDisplayState: WebFallbackDisplayState {
        if webOffNotSaved { return .offNotSaved }
        if fusionWebPreference == false {
            return recovery?.record?.webEnrollment == .active &&
                (recovery?.record?.webPauseIntent != nil ||
                 web?.supportsPause == true && recovery?.record?.webPauseConfirmedPaused != true)
                ? .offUnconfirmed : .off
        }
        if webLocallyPaused { return .unavailable }
        if fusionWebPreference == true, web?.supportsPause == true,
           recovery?.record?.webEnrollment == .active,
           recovery?.record?.webPauseIntent == nil,
           recovery?.record?.webPauseConfirmedPaused == true { return .pausedOnThisMac }
        guard permitsFusionWeb else { return .unavailable }
        if webPeerPaused { return .pausedByOtherMac }
        if webPausePeerUnavailable { return .unavailable }
        if webActive { return .active }
        switch recovery?.record?.webEnrollment {
        case .active: return .unavailable
        case .pending: return recovery?.record?.canCheckWebEnrollment == true || isDirectConnected ? .pending : .off
        case nil: return .off
        }
    }

    private var canRegisterWebNow: Bool {
        webRegistrationAfter.map { ContinuousClock.now >= $0 } ?? true
    }

    private func deferWebRegistration(after error: Error) {
        if settingsWebInstallation != nil, Self.webRefusal(error, status: [429]) {
            // rc.21 uses a one-minute registration budget for the account.
            webRegistrationAfter = ContinuousClock.now + .seconds(60)
        }
    }

    var canApproveWebFallback: Bool {
        canRegisterWebNow && permitsFusionWeb && web?.isAdvertised == true && isDirectConnected &&
            recovery?.record?.webEnrollment != .active && !webActive && !webApproving && !webPreparing
    }

    func detachWebAuthority() {
        webPolicy = UUID()
        webPauseTask?.cancel()
        webPauseTask = nil
        webRevokeTask?.cancel()
        webRevokeTask = nil
        stopWebTraffic()
        webTicket = nil
        peerWebTicket = nil
        webEnrollmentExpiry = nil
        web = nil
    }

    var canKeepWorkspaceWithoutBootstrap: Bool {
        isDirectConnected || (web != nil && hasSavedApplicationPair &&
            fusionWebPreference != false && recovery?.record?.webEnrollment == .active)
    }

    /// A scoped client alone does not contact Web.
    func configureWebFallback(_ client: any NativeMacPeerWebFallbackRelaying) throws {
        switch phase {
        case .idle, .linked: break
        default: throw Failure.notPaired
        }
        guard client.binding == relay.binding,
              client.installationID == (settingsWebInstallation ?? recovery?.installation),
              !NativeMacPeerLocalBootstrap.isFixtureOrigin(client.binding.issuer) else {
            throw NativeMacPeerRecoveryFailure.differentAccount
        }
        webPolicy = UUID()
        webPauseTask?.cancel()
        webPauseTask = nil
        stopWebTraffic()
        webPeerPaused = false
        webPausePeerUnavailable = false
        web = client
        if let saved = recovery?.record, let linkID = linkedID,
           saved.paired.linkId == linkID, saved.canCheckWebEnrollment {
            if client.supportsPause, saved.webEnrollment == .active,
               saved.fusionWebAllowed != nil,
               saved.webPauseIntent != nil || saved.webPauseConfirmedPaused == nil {
                scheduleWebPauseReconciliation(linkID: linkID, policy: webPolicy)
            } else if saved.fusionWebAllowed != false {
                let policy = webPolicy
                webLocallyPaused = false
                Task { [weak self] in
                    guard let self, webPolicy == policy, linkedID == linkID else { return }
                    try? await refreshWebStatus(linkID: linkID, force: true)
                    if webPolicy == policy, linkedID == linkID, permitsFusionWeb { startWebLoop() }
                }
            }
        }
    }

    /// A visible retry uses only the newest protected intent. It never repairs
    /// application delivery, replays a frame, or changes Direct availability.
    func retryFusionWebPause() async throws {
        if webOffNotSaved {
            try setFusionWebAllowed(false)
            guard webFallbackDisplayState == .offUnconfirmed else { return }
        }
        guard let linkID = linkedID ?? pausedWebRestoreID else { throw Failure.notPaired }
        webPauseTask?.cancel()
        webPauseTask = nil
        try await reconcileWebPause(linkID: linkID, policy: webPolicy)
    }

    /// Apply a saved sharing choice with no application carrier or peer session.
    func reconcileSavedSettingsPause(linkID: String) async throws {
        guard let record = recovery?.record, record.settingsWebInstallation != nil,
              record.paired.linkId == linkID, record.webPauseIntent != nil else {
            throw Failure.notPaired
        }
        try beginOnce()
        defer { end() }
        try await reconcileWebPause(linkID: linkID, policy: webPolicy)
    }

    private func scheduleWebPauseReconciliation(linkID: String, policy: UUID) {
        webPauseTask?.cancel()
        webPauseTask = Task { [weak self] in
            defer { if self?.webPolicy == policy { self?.webPauseTask = nil } }
            var delay = 1
            while !Task.isCancelled {
                do {
                    try await self?.reconcileWebPause(linkID: linkID, policy: policy)
                    return
                } catch {
                    guard let self, self.webPolicy == policy, self.settingsWebInstallation != nil,
                          self.recovery?.record?.webPauseIntent != nil,
                          Self.isRetryableWebRevocation(error) else { return }
                    let wait = Self.webRefusal(error, status: [429]) ? 60 : delay
                    do { try await Task.sleep(for: .seconds(wait)) }
                    catch { return }
                    delay = min(delay * 2, 60)
                }
            }
        }
    }

    private func rememberWebPauseObservation(_ view: NativeMacPeerWebPauseView,
                                             linkID: String, policy: UUID) throws {
        guard webPolicy == policy, let recovery, let current = recovery.record,
              current.paired.linkId == linkID, current.webEnrollment == .active,
              current.fusionWebAllowed == true, current.webPauseIntent == nil,
              current.webPauseConfirmedPaused != view.local.paused else { return }
        try recovery.change { state in
            guard state.paired.linkId == linkID, state.webEnrollment == .active,
                  state.fusionWebAllowed == true, state.webPauseIntent == nil else { throw Failure.notPaired }
            state.webPauseConfirmedPaused = view.local.paused
        }
    }

    private func reconcileWebPause(linkID: String, policy: UUID) async throws {
        guard let web, web.supportsPause, let recovery,
              web.binding == relay.binding,
              web.installationID == (settingsWebInstallation ?? recovery.installation) else {
            throw NativeDeviceLinkRelayError.transportUnavailable
        }
        let local = session?.local, remote = session?.remote
        func isCurrentSession() -> Bool {
            if linkedID == linkID || pausedWebRestoreID == linkID {
                return session?.local == local && session?.remote == remote
            }
            if case .opening = phase { return session == nil && local == nil && remote == nil }
            return false
        }
        func scoped() -> NativeMacPeerRecoveryStore.Record? {
            guard webPolicy == policy, !Task.isCancelled, isCurrentSession(),
                  let state = recovery.record, state.paired.linkId == linkID,
                  state.webEnrollment == .active, state.revoked != true,
                  state.fusionWebAllowed != nil else { return nil }
            return state
        }
        guard let initial = scoped() else { throw Failure.notPaired }
        if initial.webPauseIntent == nil {
            guard initial.webPauseConfirmedPaused == nil else { return }
            let status: NativeMacPeerWebPauseStatus
            do { status = try await web.pauseStatus(linkID: linkID) }
            catch {
                if scoped() != nil { try fenceWebIfNeeded(error) }
                throw error
            }
            try Task.checkCancellation()
            guard let current = scoped(), current.webPauseIntent == nil,
                  current.webPauseConfirmedPaused == nil,
                  current.fusionWebAllowed == initial.fusionWebAllowed else { throw Failure.notPaired }
            let view: NativeMacPeerWebPauseView
            let peerAvailable: Bool
            switch status {
            case .pending: throw NativeDeviceLinkRelayError.transportUnavailable
            case .active(let snapshot): view = snapshot; peerAvailable = true
            case .peerUnavailable(let snapshot): view = snapshot; peerAvailable = false
            }
            webPeerPaused = view.peer.paused
            webPausePeerUnavailable = !peerAvailable
            webStatusAt = now()
            if view.local.paused { webActive = false; webReachable = false }
            if current.fusionWebAllowed == true {
                // An old saved On preference is not a new authorization to
                // unpause a server that now says this Mac is paused.
                try rememberWebPauseObservation(view, linkID: linkID, policy: policy)
                webActive = peerAvailable && !view.local.paused && !view.peer.paused
                webReachable = webActive
                if linkedID == linkID || pausedWebRestoreID == linkID { startWebLoop() }
                return
            }
            let generation = UUID()
            try recovery.change { state in
                guard state.paired.linkId == linkID, state.webEnrollment == .active,
                      state.fusionWebAllowed == false, state.webPauseIntent == nil,
                      state.webPauseConfirmedPaused == nil else { throw Failure.notPaired }
                state.webPauseIntent = .init(generation: generation, paused: true, attemptedRevision: nil)
            }
        }
        guard let generation = scoped()?.webPauseIntent?.generation else { throw Failure.notPaired }
        for _ in 0..<3 {
            guard let intent = scoped()?.webPauseIntent, intent.generation == generation else { throw Failure.notPaired }
            let status: NativeMacPeerWebPauseStatus
            do { status = try await web.pauseStatus(linkID: linkID) }
            catch {
                if scoped() != nil { try fenceWebIfNeeded(error) }
                throw error
            }
            try Task.checkCancellation()
            guard scoped()?.webPauseIntent?.generation == generation else { throw Failure.notPaired }
            let view: NativeMacPeerWebPauseView
            let peerAvailable: Bool
            switch status {
            case .pending: throw NativeDeviceLinkRelayError.transportUnavailable
            case .active(let snapshot): view = snapshot; peerAvailable = true
            case .peerUnavailable(let snapshot): view = snapshot; peerAvailable = false
            }
            webPeerPaused = view.peer.paused
            webReachable = false
            if let attempted = intent.attemptedRevision {
                guard view.local.revision >= attempted else { throw NativeDeviceLinkRelayError.transportUnavailable }
                if view.local.revision > attempted, view.local.paused == intent.paused {
                    try confirmWebPause(view, peerAvailable: peerAvailable, generation: generation,
                                        linkID: linkID, policy: policy)
                    return
                }
            }
            let expected = view.local.revision
            try recovery.change { state in
                guard state.paired.linkId == linkID, state.webPauseIntent?.generation == generation else {
                    throw Failure.notPaired
                }
                state.webPauseIntent?.attemptedRevision = expected
            }
            guard scoped()?.webPauseIntent?.attemptedRevision == expected else { throw Failure.notPaired }
            let result: NativeMacPeerWebPauseWriteResult
            do { result = try await web.setPause(linkID: linkID, paused: intent.paused, expectedRevision: expected) }
            catch {
                if let refusal = error as? NativeDeviceLinkRelayError,
                   case .http = refusal {
                    if scoped() != nil { try fenceWebIfNeeded(error) }
                    throw error
                }
                // A lost write answer can still have changed Web. One fresh
                // read may confirm it; otherwise leave the exact intent saved.
                let observed = try? await web.pauseStatus(linkID: linkID)
                try Task.checkCancellation()
                guard scoped()?.webPauseIntent?.generation == generation else { throw Failure.notPaired }
                if let observed {
                    let snapshot: NativeMacPeerWebPauseView
                    let available: Bool
                    switch observed {
                    case .pending: throw error
                    case .active(let value): snapshot = value; available = true
                    case .peerUnavailable(let value): snapshot = value; available = false
                    }
                    guard snapshot.local.revision >= expected else { throw NativeDeviceLinkRelayError.transportUnavailable }
                    if snapshot.local.revision > expected, snapshot.local.paused == intent.paused {
                        try confirmWebPause(snapshot, peerAvailable: available, generation: generation,
                                            linkID: linkID, policy: policy)
                        return
                    }
                }
                throw error
            }
            try Task.checkCancellation()
            guard scoped()?.webPauseIntent?.generation == generation else { throw Failure.notPaired }
            switch result {
            case .applied(let snapshot):
                try confirmWebPause(snapshot, peerAvailable: true, generation: generation,
                                    linkID: linkID, policy: policy)
                return
            case .peerUnavailable(let snapshot):
                guard snapshot.local.revision >= expected else { throw NativeDeviceLinkRelayError.transportUnavailable }
                if snapshot.local.revision > expected, snapshot.local.paused == intent.paused {
                    try confirmWebPause(snapshot, peerAvailable: false, generation: generation,
                                        linkID: linkID, policy: policy)
                    return
                }
                throw NativeDeviceLinkRelayError.transportUnavailable
            case .conflict(let snapshot):
                guard snapshot.local.revision > expected else { throw NativeDeviceLinkRelayError.invalidResponse }
                webPeerPaused = snapshot.peer.paused
                // A definite conflict is not our receipt, even when its value
                // agrees. Retire this attempt before another status read or
                // restart, then reserve a new revision for the newest intent.
                try recovery.change { state in
                    guard state.paired.linkId == linkID, state.webPauseIntent?.generation == generation else {
                        throw Failure.notPaired
                    }
                    state.webPauseIntent?.attemptedRevision = nil
                }
            }
        }
        throw NativeDeviceLinkRelayError.transportUnavailable
    }

    private func confirmWebPause(_ view: NativeMacPeerWebPauseView, peerAvailable: Bool,
                                 generation: UUID, linkID: String, policy: UUID) throws {
        let opening: Bool
        if case .opening = phase { opening = session == nil } else { opening = false }
        guard webPolicy == policy, linkedID == linkID || pausedWebRestoreID == linkID || opening, let recovery,
              let intent = recovery.record?.webPauseIntent, intent.generation == generation,
              view.local.paused == intent.paused,
              intent.attemptedRevision.map({ view.local.revision > $0 }) == true else { throw Failure.notPaired }
        try recovery.change { state in
            guard state.paired.linkId == linkID, state.webPauseIntent?.generation == generation else {
                throw Failure.notPaired
            }
            state.webPauseConfirmedPaused = intent.paused
            state.webPauseIntent = nil
        }
        webPeerPaused = view.peer.paused
        webPausePeerUnavailable = !peerAvailable
        webStatusAt = now()
        if intent.paused {
            webLocallyPaused = true
            stopWebTraffic()
            return
        }
        webLocallyPaused = false
        webActive = peerAvailable && !view.peer.paused
        webReachable = peerAvailable && !view.peer.paused
        startWebLoop()
    }

    func approveWebFallback() async throws {
        guard let web, let recovery, let role = recovery.record?.pairRole,
              let direct, let linkID = linkedID, canApproveWebFallback else { throw Failure.notPaired }
        let local = session?.local
        let remote = session?.remote
        let policy = webPolicy
        func isCurrent() -> Bool {
            webPolicy == policy && permitsFusionWeb && session?.local == local &&
                session?.remote == remote && linkedID == linkID && self.direct === direct && isDirectConnected
        }
        if let expiry = webEnrollmentExpiry, expiry <= now() {
            webTicket = nil
            peerWebTicket = nil
        }
        let ticket = try webTicket ?? NativeDeviceLinkCrypto.base64url(NativeDeviceLinkCrypto.randomBytes(count: 32))
        webPreparing = true
        defer { webPreparing = false }
        webTicket = ticket
        do {
            try recovery.change {
                if $0.webEnrollment != .pending || $0.webVoteInvalidated == nil {
                    $0.webVoteInvalidated = true
                }
                $0.webEnrollment = .pending
            }
            let state = try await web.prepare(linkID: linkID, role: role, ticket: ticket)
            try Task.checkCancellation()
            guard isCurrent() else { throw Failure.notPaired }
            try applyWebState(state)
            let deadline = ContinuousClock.now + .seconds(8)
            while !webActive && (sending || directWriting) {
                guard isCurrent() else { throw Failure.notPaired }
                guard ContinuousClock.now < deadline else { throw Failure.busy }
                try await Task.sleep(for: .milliseconds(25))
            }
            try Task.checkCancellation()
            guard isCurrent() else { throw Failure.notPaired }
            if !webActive {
                let (_, wire) = try sealDirectSignal(.init(
                    .fallbackTicket, requestID: UUID(), role: role, value: ticket))
                try await writeDirect(wire, using: direct)
                try Task.checkCancellation()
                guard isCurrent() else { throw Failure.notPaired }
                try await voteForWebFallback()
            }
            try Task.checkCancellation()
            guard isCurrent() else { throw Failure.notPaired }
            startWebLoop()
        } catch {
            if isCurrent() {
                deferWebRegistration(after: error)
                try fenceWebIfNeeded(error)
            }
            throw error
        }
    }

    private func voteForWebFallback() async throws {
        guard canRegisterWebNow, permitsFusionWeb, !webApproving, !webActive, let web,
              let linkID = linkedID, isDirectConnected,
              let role = recovery?.record?.pairRole, let webTicket, let peerWebTicket,
              let expiry = webEnrollmentExpiry, now() < expiry,
              now().timeIntervalSince(peerWebTicket.seenAt) < 300 else { return }
        guard let direct, isDirectConnected else { return }
        let local = session?.local
        let remote = session?.remote
        let policy = webPolicy
        webApproving = true
        defer { webApproving = false }
        do {
            try Task.checkCancellation()
            guard let recovery else { throw Failure.notPaired }
            if recovery.record?.webVoteInvalidated != false {
                try recovery.change { $0.webVoteInvalidated = false }
            }
            let state = try await web.approve(linkID: linkID,
                hostTicket: role == .host ? webTicket : peerWebTicket.value,
                guestTicket: role == .guest ? webTicket : peerWebTicket.value)
            try Task.checkCancellation()
            guard webPolicy == policy, permitsFusionWeb, linkedID == linkID,
                  session?.local == local, session?.remote == remote,
                  self.direct === direct, isDirectConnected else { throw Failure.notPaired }
            try applyWebState(state)
        } catch {
            if webPolicy == policy, permitsFusionWeb, linkedID == linkID, self.direct === direct {
                deferWebRegistration(after: error)
                try fenceWebIfNeeded(error)
            }
            throw error
        }
    }

    private func writeDirect(_ wire: String, using route: NativeMacPeerDirectRoute) async throws {
        guard !directWriting else { throw Failure.busy }
        directWriting = true
        defer { directWriting = false }
        try await route.send(wire)
    }

    private func applyWebState(_ state: NativeMacPeerWebFallbackState) throws {
        guard permitsFusionWeb else { throw Failure.notPaired }
        switch state {
        case .pending(let expiry):
            webEnrollmentExpiry = expiry
        case .active:
            guard let recovery, recovery.record?.canCheckWebEnrollment == true else { throw Failure.notPaired }
            if recovery.record?.webEnrollment != .active {
                try recovery.change {
                    $0.webEnrollment = .active
                    if web?.supportsPause == true, $0.webPauseIntent == nil,
                       $0.fusionWebAllowed == true {
                        // Newly activated pairs begin unpaused at revision 0.
                        $0.webPauseConfirmedPaused = false
                    }
                }
            }
            webActive = true
            webReachable = web?.supportsPause != true || recovery.record?.webPauseConfirmedPaused == false
            webTicket = nil
            peerWebTicket = nil
            webEnrollmentExpiry = nil
            if web?.supportsPause == true, recovery.record?.webPauseConfirmedPaused == nil,
               let linkID = linkedID {
                scheduleWebPauseReconciliation(linkID: linkID, policy: webPolicy)
            }
        case .revoked:
            try fenceWebIfNeeded(NativeDeviceLinkRelayError.http(status: 410, code: nil))
            throw NativeMacPeerRecoveryFailure.revoked
        }
    }

    private func requireWebStatus(linkID: String) async throws {
        if webPeerPaused { throw NativeMacPeerWebPauseError.paused }
        try await refreshWebStatus(linkID: linkID, force: true)
        guard webActive, webReachable else {
            if webPeerPaused { throw NativeMacPeerWebPauseError.paused }
            throw NativeDeviceLinkRelayError.transportUnavailable
        }
    }

    private func applyWebPauseView(_ view: NativeMacPeerWebPauseView, peerAvailable: Bool) {
        webPeerPaused = view.peer.paused
        webPausePeerUnavailable = !peerAvailable
        webActive = peerAvailable && !view.local.paused && !view.peer.paused
        webReachable = peerAvailable && !view.local.paused && !view.peer.paused && permitsFusionWeb
    }

    private func sendWebControlFrame(_ wire: String, linkID: String,
                                     using web: any NativeMacPeerWebFallbackRelaying) async throws {
        let policy = webPolicy
        let local = session?.local, remote = session?.remote
        do { _ = try await web.send(linkID: linkID, frame: wire) }
        catch NativeMacPeerWebPauseError.paused {
            await observeWebPauseRefusal(linkID: linkID, policy: policy, local: local, remote: remote)
            throw NativeMacPeerWebPauseError.paused
        }
    }

    private func observeWebPauseRefusal(linkID: String, policy: UUID, local: Epoch?, remote: Epoch?) async {
        guard webPolicy == policy, permitsFusionWeb, offer?.linkID == linkID,
              session?.local == local, session?.remote == remote, webActive || webReachable else { return }
        // Fence traffic before asking which Mac paused. A receive or status
        // sampled before the refusal cannot make the route reachable again.
        webPauseObservation = UUID()
        webActive = false
        webReachable = false
        webStatusAt = nil
        try? await refreshWebStatus(linkID: linkID, force: true)
    }

    private func refreshWebStatus(linkID: String, force: Bool = false) async throws {
        guard permitsFusionWeb, let web, offer?.linkID == linkID,
              recovery?.record?.paired.linkId == linkID, let local = session?.local else {
            throw Failure.notPaired
        }
        guard recovery?.record?.canCheckWebEnrollment == true else { return }
        let policy = webPolicy
        let pauseObservation = webPauseObservation
        let remote = session?.remote
        if let webStatusAt, now().timeIntervalSince(webStatusAt) < 10,
           !force || webPeerPaused { return }
        webStatusAt = now()
        do {
            let pause = web.supportsPause && recovery?.record?.webEnrollment == .active
                ? try await web.pauseStatus(linkID: linkID) : nil
            let state = pause == nil ? try await web.status(linkID: linkID) : nil
            try Task.checkCancellation()
            guard webPolicy == policy, webPauseObservation == pauseObservation,
                  permitsFusionWeb, offer?.linkID == linkID, recovery?.record?.paired.linkId == linkID,
                  recovery?.record?.canCheckWebEnrollment == true,
                  session?.local == local, session?.remote == remote else { throw Failure.notPaired }
            if let pause {
                switch pause {
                case .active(let view):
                    if view.local.paused { webActive = false; webReachable = false }
                    try rememberWebPauseObservation(view, linkID: linkID, policy: policy)
                    if !view.local.paused { try applyWebState(.active) }
                    applyWebPauseView(view, peerAvailable: true)
                case .peerUnavailable(let view):
                    webActive = false
                    webReachable = false
                    try rememberWebPauseObservation(view, linkID: linkID, policy: policy)
                    applyWebPauseView(view, peerAvailable: false)
                case .pending(let expiry): try applyWebState(.pending(expiresAt: expiry))
                }
            } else if let state { try applyWebState(state) }
        } catch {
            if webPolicy == policy, webPauseObservation == pauseObservation, permitsFusionWeb,
               offer?.linkID == linkID, session?.local == local, session?.remote == remote {
                try fenceWebIfNeeded(error)
            }
            throw error
        }
    }
}
#endif

#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
extension NativeMacPeerLink {
    private func startWebLoop() {
        guard permitsFusionWeb, webTask == nil, session != nil, recovery?.record?.webEnrollment != nil else { return }
        let policy = webPolicy
        webTask = Task { [weak self] in await self?.runWebLoop(policy: policy) }
    }

    private func runWebLoop(policy: UUID) async {
        defer { if webPolicy == policy { webTask = nil } }
        guard let web, let linkID = offer?.linkID else { return }
        var delay = 1
        var receivingFromWeb = false
        while !Task.isCancelled, webPolicy == policy, permitsFusionWeb {
            let local = session?.local, remote = session?.remote
            do {
                if let expiry = webEnrollmentExpiry, expiry <= now(), !webActive {
                    webTicket = nil
                    peerWebTicket = nil
                    return
                }
                if webPeerPaused || webPausePeerUnavailable {
                    receivingFromWeb = false
                    try await refreshWebStatus(linkID: linkID)
                    try await Task.sleep(for: .seconds(1))
                    continue
                }
                if webActive && !isDirectConnected {
                    if !receivingFromWeb {
                        try await requireWebStatus(linkID: linkID)
                        if webResumeHelloPending {
                            guard let local = session?.local, let paired = recovery?.record?.paired else {
                                throw Failure.notPaired
                            }
                            try await sendControl(.hello, from: local, to: nil, paired: paired)
                            try Task.checkCancellation()
                            guard webPolicy == policy, session?.local == local else { return }
                            webResumeHelloPending = false
                        }
                        receivingFromWeb = true
                    }
                    try Task.checkCancellation()
                    try await queryWebReceipt()
                    try Task.checkCancellation()
                    guard session != nil, offer?.linkID == linkID else { return }
                    let pauseObservation = webPauseObservation
                    let events = try await web.receive(linkID: linkID, waitMilliseconds: 15_000)
                    try Task.checkCancellation()
                    guard webPolicy == policy, permitsFusionWeb else { return }
                    guard webPauseObservation == pauseObservation, webActive,
                          session?.local == local, session?.remote == remote else { continue }
                    webReachable = true
                    if !isDirectConnected {
                        for event in events { try await readWebEvent(event, web: web) }
                    }
                } else if webActive && isDirectConnected {
                    receivingFromWeb = false
                    try await Task.sleep(for: .milliseconds(250))
                } else {
                    receivingFromWeb = false
                    try await refreshWebStatus(linkID: linkID)
                    try await Task.sleep(for: .milliseconds(250))
                }
                delay = 1
            } catch is CancellationError {
                return
            } catch {
                guard webPolicy == policy, permitsFusionWeb else { return }
                guard session?.local == local, session?.remote == remote else { continue }
                if error is NativeMacPeerWebPauseError {
                    await observeWebPauseRefusal(linkID: linkID, policy: policy, local: local, remote: remote)
                } else {
                    webReachable = false
                }
                do { try fenceWebIfNeeded(error) }
                catch { return }
                if Self.webRefusal(error, status: [401, 403, 404, 410]) ||
                    (error as? NativeDeviceLinkRelayError) == .sessionUnavailable { return }
                let wait = Self.webRefusal(error, status: [429]) ? 60 : delay
                do { try await Task.sleep(for: .seconds(wait)) }
                catch { return }
                delay = min(delay * 2, 60)
            }
        }
    }

    private func readWebEvent(_ event: NativeMacPeerWebFallbackEvent,
                              web: any NativeMacPeerWebFallbackRelaying) async throws {
        guard webActive, offer?.linkID == event.linkID, let current = session else { throw Failure.notPaired }
        let frame = try NativeMacPeerSessionWire.decode(event.frame)
        if frame.kind == .direct {
            readDirectSignal(frame, session: current, overWeb: true)
        } else {
            let digest = NativeDeviceLinkCrypto.hash(Data(event.frame.utf8))
            if !seenFrames.contains(digest) {
                do {
                    if try await readRecoveryFrame(event.frame, overWeb: true) { remember(digest) }
                } catch NativeMacPeerWebPauseError.paused {
                    // A pause can race the reply to an already-released hello.
                    throw NativeMacPeerWebPauseError.paused
                } catch {
                    end()
                    throw error
                }
            } else if frame.kind == .data {
                duplicateDeliveryCount += 1
            }
            if frame.kind == .data, recovery?.receivedDelivery(digest: digest, now: now()) == .delivered {
                try await sendWebReceipt(.deliveryReceipt, digest: digest)
            }
        }
        try Task.checkCancellation()
        guard webActive, offer?.linkID == event.linkID else { throw Failure.notPaired }
        try await web.acknowledge(linkID: event.linkID, id: event.id)
    }

    private func sendWebReceipt(_ kind: NativeMacPeerDirectSignal.Kind, digest: Data) async throws {
        guard let web, webActive else { throw Failure.notPaired }
        let signal = NativeMacPeerDirectSignal(kind, requestID: UUID(),
                                              value: NativeDeviceLinkCrypto.base64url(digest))
        let (linkID, wire) = try sealDirectSignal(signal)
        if let direct, isDirectConnected {
            try await writeDirect(wire, using: direct)
        } else {
            try await sendWebControlFrame(wire, linkID: linkID, using: web)
        }
    }

    private func queryWebReceipt() async throws {
        guard webActive, linkedID != nil, session?.waitingFor == nil, !sending,
              let attempt = recovery?.record?.pending?.attempt,
              attempt.isWithinReceiptWindow(at: now()),
              receiptQueryAt.map({ now().timeIntervalSince($0) >= 10 }) ?? true else { return }
        receiptQueryAt = now()
        try await sendWebReceipt(.deliveryQuery, digest: attempt.digest)
    }

    private func handleWebReceipt(_ kind: NativeMacPeerDirectSignal.Kind, digest: Data) async throws {
        guard webActive, linkedID != nil, session?.waitingFor == nil, let recovery else { return }
        if kind == .deliveryQuery, recovery.receivedDelivery(digest: digest, now: now()) == .delivered {
            try await sendWebReceipt(.deliveryReceipt, digest: digest)
        } else if kind == .deliveryReceipt, let attempt = recovery.record?.pending?.attempt,
                  attempt.digest == digest, attempt.isWithinReceiptWindow(at: now()) {
            try clearPending()
        }
    }

    private func fenceWebIfNeeded(_ error: Error) throws {
        if Self.webRefusal(error, status: [410]) {
            end()
            if let recovery, let record = recovery.record {
                try recovery.revokeSavedPair()
                if settingsWebInstallation != nil {
                    defer { onSettingsWebRevoked?() }
                    try recovery.completeWebRevocation(linkID: record.paired.linkId)
                }
            }
        } else if Self.webRefusal(error, status: [401, 403, 404]) ||
                    (error as? NativeDeviceLinkRelayError) == .sessionUnavailable {
            webActive = false
            webReachable = false
            webTask?.cancel()
        }
    }

    private static func webRefusal(_ error: Error, status: Set<Int>) -> Bool {
        guard let relayError = error as? NativeDeviceLinkRelayError,
              case .http(let code, _) = relayError else { return false }
        return status.contains(code)
    }

    @discardableResult
    func retryWebRevocation() async throws -> Bool {
        guard let web, let recovery, let linkID = try recovery.loadWebRevocation(binding: web.binding) else {
            return false
        }
        try await web.revoke(linkID: linkID)
        try recovery.completeWebRevocation(linkID: linkID)
        return true
    }

    private func scheduleWebRevocation(after failure: Error) {
        guard webRevokeTask == nil, Self.isRetryableWebRevocation(failure) else { return }
        webRevokeTask = Task { [weak self] in
            var delay = Self.webRefusal(failure, status: [429]) ? 60 : 1
            defer { self?.webRevokeTask = nil }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(delay))
                    _ = try await self?.retryWebRevocation()
                    return
                } catch {
                    guard Self.isRetryableWebRevocation(error) else { return }
                    delay = Self.webRefusal(error, status: [429]) ? 60 : min(delay * 2, 60)
                }
            }
        }
    }

    static func isRetryableWebRevocation(_ error: Error) -> Bool {
        Self.webRefusal(error, status: [409, 429, 503]) || error is URLError ||
            (error as? NativeDeviceLinkRelayError) == .transportUnavailable
    }
}
#endif
#endif
