#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import Foundation
import FusionCore
import Observation

/// A dedicated first pairing. The public discovery slot is independent of the
/// private six characters used by the existing typed pairing ceremony.
@Observable @MainActor
final class NativeMacPeerFirstPair {
    enum State: Equatable {
        case idle, opening, waiting, compare([String]), approved, paired, failed(Problem)
    }

    enum WorkspaceConnection: Equatable {
        case offline, connecting, connected

        var label: String {
            switch self {
            case .offline: "Offline"
            case .connecting: "Connecting to the other Mac…"
            case .connected: "Connected on your network"
            }
        }
    }

    enum Problem: String, Codable, Error, Sendable {
        case invalidCode, notFound, wrongCode, expired, declined, networkChanged, unavailable, ambiguous

        var message: String {
            switch self {
            case .invalidCode: "A code has 8 letters and digits. Check it and try again."
            case .notFound: "No nearby Mac matched that code. Check the code and try again."
            case .wrongCode: "That code didn’t match. Create a new code and try again."
            case .expired: "Time ran out. Create a new code and try again."
            case .declined: "The other Mac said no. Start again if you both want to pair."
            case .networkChanged: "The network changed. Choose a network and try again."
            case .unavailable: "The connection ended. Try pairing again."
            case .ambiguous: "More than one nearby Mac matched. Create a new code and try again."
            }
        }
    }

    struct AccountAccess {
        let account: NativeAccountKey
        let hasDeviceLinkPermission: Bool
        let web: (any NativeMacPeerWebFallbackRelaying)?

        var eligibleRelay: (any NativeMacPeerWebFallbackRelaying)? {
            guard hasDeviceLinkPermission, let web, web.isAdvertised,
                  web.binding.issuer == account.issuer,
                  web.binding.accountBinding == NativeDeviceLinkRelay.accountBinding(for: account) else { return nil }
            return web
        }
    }

    enum PairScope: Equatable {
        case homeOnly, needsPermissionHere(otherMac: String?), needsPermissionThere(String?), homeAndWeb
    }

    private(set) var pairingScope: PairScope?
    @ObservationIgnored private var pairingAccountAccess: @MainActor () -> AccountAccess? = { nil }
    @ObservationIgnored private var pairingName: @MainActor () -> String? = { nil }

    func bindPairingAccount(computerName: @escaping @MainActor () -> String? = { nil },
                            _ access: @escaping @MainActor () -> AccountAccess?) {
        pairingAccountAccess = access
        pairingName = computerName
    }

    var comparisonDisclosure: String {
        switch pairingScope {
        case .homeAndWeb: "Approving links these Macs on your home network and through Fusion Web."
        case .needsPermissionHere(let otherMac):
            if let otherMac {
                "Approving links these Macs on your home network. Both this Mac and \(otherMac) need Device Link permission before pairing again for Fusion Web."
            } else {
                "Approving links these Macs on your home network. Allow Fusion Web and pair again to use it away from home."
            }
        case .needsPermissionThere(let name):
            "This pairs for your home network because \(name ?? "the other Mac") needs Device Link permission. Pair again to use Fusion Web."
        case .homeOnly, nil: "Approving links these Macs on your home network."
        }
    }

    var needsPermissionBeforeWords: Bool {
        if case .needsPermissionHere = pairingScope { return true }
        return pairingScope == nil && pairingAccountAccess()?.hasDeviceLinkPermission == false
    }

    private var currentPairWebBinding: NativeDeviceLinkBinding? {
        guard let saved = recovery.record, saved.settingsWebInstallation != nil else { return nil }
        return try? recovery.localFirstPairBinding(saved)
    }

    var webUnavailableReason: String? {
        guard let binding = currentPairWebBinding else { return nil }
        guard let advertised = pairingAccountAccess()?.eligibleRelay else {
            return "Away from home: off. Fusion Web needs the original sign-in and Device Link permission."
        }
        guard advertised.binding == binding else {
            return "Away from home: off. This sign-in is different from the one that paired these Macs."
        }
        return nil
    }

    private var webClientGeneration: UUID?
    private var automaticWebApproval: Task<Void, Never>?
    private var webControl: Task<Void, Never>?
    private var webControlGeneration = UUID()
    private(set) var settingsSharingPaused = false

    var hasSettingsWebPair: Bool { currentPairWebBinding != nil }

    func stopWebControl() {
        webControlGeneration = UUID()
        webControl?.cancel()
        webControl = nil
    }

    func setSettingsSharingPaused(_ paused: Bool) throws {
        guard let id = localPairID, let saved = try recovery.loadLocalFirstPair(),
              saved.paired.linkId == id, saved.settingsWebInstallation != nil else {
            throw NativeMacPeerLink.Failure.notPaired
        }
        stopWebControl()
        if saved.settingsSharingPaused != paused {
            try recovery.change {
                $0.settingsSharingPaused = paused
                if $0.webEnrollment == .active {
                    $0.webPauseIntent = .init(generation: UUID(),
                        paused: paused || $0.fusionWebAllowed == false, attemptedRevision: nil)
                } else if paused && $0.webEnrollment == .pending {
                    $0.webVoteInvalidated = true
                }
            }
        }
        settingsSharingPaused = paused
        driveSavedWebControl()
    }

    private func driveSavedWebControl() {
        guard webControl == nil, link == nil,
              let pending = recovery.record, let installation = pending.settingsWebInstallation,
              let binding = try? recovery.localFirstPairBinding(pending),
              let web = pairingAccountAccess()?.eligibleRelay, web.installationID == installation else { return }
        let revoke = pending.revoked == true && pending.webRevocationPending == true
        if revoke {
            guard web.binding.issuer == binding.issuer, web.binding.accountBinding == binding.accountBinding else { return }
        } else {
            guard pending.revoked != true, pending.webPauseIntent != nil, web.binding == binding else { return }
        }
        let generation = webControlGeneration
        let id = pending.paired.linkId
        webControl = Task { [weak self] in
            defer { if self?.webControlGeneration == generation { self?.webControl = nil } }
            var delay = 1
            while !Task.isCancelled {
                do {
                    guard let self, self.webControlGeneration == generation else { return }
                    if revoke {
                        do { try await web.revoke(linkID: id) }
                        catch NativeDeviceLinkRelayError.http(404, .macFallbackUnavailable)
                            where pending.webEnrollment == .pending {
                            // rc.21 handles revoke even while fallback is off. It found
                            // no endpoint for this installation. A late prepare cannot
                            // activate the pair without this Mac's own final vote.
                        }
                        try Task.checkCancellation()
                        try self.recovery.completeWebRevocation(linkID: id)
                    } else {
                        let relay = NativeMacPeerLocalBootstrap.withoutLocalCarrier(binding: binding)
                        guard let control = NativeMacPeerLink(enabled: true, relay: relay, recovery: self.recovery,
                            settingsWebInstallation: installation, host: { _ in }, controller: { _ in }) else { return }
                        try control.configureWebFallback(web)
                        try await control.reconcileSavedSettingsPause(linkID: id)
                    }
                    return
                } catch {
                    guard NativeMacPeerLink.isRetryableWebRevocation(error) else { return }
                    let limited: Bool
                    if case .http(429, _) = error as? NativeDeviceLinkRelayError { limited = true }
                    else { limited = false }
                    do { try await Task.sleep(for: .seconds(limited ? 60 : delay)) }
                    catch { return }
                    delay = min(delay * 2, 60)
                }
            }
        }
    }

    func updateWebAuthority(generation: UUID?) {
        if webClientGeneration != generation || pairingAccountAccess()?.eligibleRelay == nil { stopWebControl() }
        guard let link, link.linkedID != nil, currentPairWebBinding != nil else {
            webClientGeneration = generation
            driveSavedWebControl()
            return
        }
        guard let client = pairingAccountAccess()?.eligibleRelay, client.binding == currentPairWebBinding else {
            webClientGeneration = nil
            automaticWebApproval?.cancel()
            automaticWebApproval = nil
            link.detachWebAuthority()
            return
        }
        guard webClientGeneration != generation else { return }
        webClientGeneration = generation
        automaticWebApproval?.cancel()
        automaticWebApproval = nil
        do { try link.configureWebFallback(client) }
        catch { link.detachWebAuthority() }
    }

    func driveWebEnrollment() {
        guard let link else { return }
        if relay?.hasLocalCarrier == false, !link.canKeepWorkspaceWithoutBootstrap {
            reset(to: .paired)
            driveSavedWebControl()
            return
        }
        guard currentPairWebBinding != nil, automaticWebApproval == nil,
              link.fusionWebPreference == true, link.canApproveWebFallback else { return }
        automaticWebApproval = Task { [weak self, weak link] in
            guard let self, let link else { return }
            defer { self.automaticWebApproval = nil }
            try? await link.approveWebFallback()
        }
    }

    var usesFusionWeb: Bool {
        currentPairWebBinding != nil && recovery.record?.fusionWebAllowed == true
    }

    var webState: NativeMacPeerLink.WebFallbackDisplayState? {
        if let link { return link.webFallbackDisplayState }
        if recovery.record?.fusionWebAllowed == false, recovery.record?.webPauseIntent != nil { return .offUnconfirmed }
        return nil
    }

    func turnFusionWebOff() throws {
        if let link, let id = localPairID, link.linkedID == id {
            try link.setFusionWebAllowed(false)
        } else {
            stopWebControl()
            guard let id = localPairID, try recovery.loadLocalFirstPair()?.paired.linkId == id else {
                throw NativeMacPeerLink.Failure.notPaired
            }
            try recovery.change {
                $0.fusionWebAllowed = false
                if $0.webEnrollment == .active {
                    $0.webPauseIntent = .init(generation: UUID(), paused: true, attemptedRevision: nil)
                } else if $0.webEnrollment == .pending {
                    $0.webVoteInvalidated = true
                }
            }
            driveSavedWebControl()
        }
    }

    struct Code: Equatable {
        let slot: String
        let secret: String

        init?(_ raw: String) {
            let compact = raw.filter { !$0.isWhitespace && $0 != "-" }
            guard compact.utf8.count == 8, compact.utf8.allSatisfy({ $0 < 128 }) else { return nil }
            let text = String(compact.uppercased().map { character -> Character in
                switch character {
                case "O": "0"
                case "I", "L": "1"
                default: character
                }
            })
            guard text.utf8.allSatisfy(NativeRavenControllerCrypto.codeAlphabet.contains) else { return nil }
            slot = String(text.prefix(2))
            secret = String(text.suffix(6))
        }

        var grouped: String {
            let text = slot + secret
            return "\(text.prefix(4)) \(text.suffix(4))"
        }

        static func newSlot() throws -> String {
            let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)
            return String(decoding: try NativeDeviceLinkCrypto.randomBytes(count: 2).map { alphabet[Int($0 & 31)] }, as: UTF8.self)
        }
    }

    static let nearbyOrigin = "https://mac-peer-nearby.example.test"
    private let recovery: NativeMacPeerRecoveryStore
    private let installationIsCurrent: @MainActor () -> Bool
    @ObservationIgnored private var settingsOwnerIsCurrent: (@MainActor () -> Bool)?
    @ObservationIgnored private var generation: UUID?
    @ObservationIgnored private var onWorkspaceCarrier: (@MainActor (NativeMacPeerLink?, NativeMacPeerDirectTransport?) -> Void)?
    @ObservationIgnored private var workspaceTransport: NativeMacPeerDirectTransport?
    @ObservationIgnored private var deliveredCarrier: NativeMacPeerLink?
    @ObservationIgnored private var relay: NativeMacPeerLocalBootstrap?
    @ObservationIgnored private var link: NativeMacPeerLink?
    @ObservationIgnored private var reader: Task<Void, Never>?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var lifecycle: NativeMacPeerNearbyLifecycle?
    @ObservationIgnored private var unpairPending = false
    @ObservationIgnored private let preferredOffer = NativeMacPeerNearbyDiscovery.Preference()

    private(set) var state: State = .idle
    private(set) var code: String?
    private(set) var localPairID: String?
    var isPaired: Bool { state == .paired }
    private(set) var showsSavedPair = false
    private(set) var workspaceConnection: WorkspaceConnection = .offline
    var workspaceLink: NativeMacPeerLink? {
        guard workspaceConnection == .connected, let link, link.applicationScope != nil else { return nil }
        return link
    }
    var words: [String] {
        if case .compare(let words) = state { return words }
        return []
    }

    init(recovery: NativeMacPeerRecoveryStore, ownerIsCurrent: @escaping @MainActor () -> Bool = { true }) {
        self.recovery = recovery
        installationIsCurrent = ownerIsCurrent
    }

    func bindSettingsOwner(_ isCurrent: @escaping @MainActor () -> Bool) {
        settingsOwnerIsCurrent = isCurrent
    }

    func observeWorkspaceCarrier(_ change: @escaping @MainActor (NativeMacPeerLink?, NativeMacPeerDirectTransport?) -> Void) {
        onWorkspaceCarrier = change
    }

    private func ownerIsCurrent() -> Bool {
        installationIsCurrent() && (settingsOwnerIsCurrent?() ?? true)
    }

    func create(over transport: NativeMacPeerDirectTransport) async throws -> String {
        let (id, active) = try begin(over: transport)
        do {
            let slot = try Code.newSlot()
            let binding = try Self.binding(for: id)
            let candidate = try await NativeMacPeerLocalBootstrap.openFirstPair(
                binding: binding, advertisement: id, slot: slot, transport: transport,
                access: pairingAccountAccess(), computerName: pairingName(),
                isCurrent: active)
            guard active(), !Task.isCancelled else { candidate.close(); throw CancellationError() }
            relay = candidate
            let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)
            let secret = String(decoding: try NativeDeviceLinkCrypto.randomBytes(count: 6).map { alphabet[Int($0 & 31)] },
                                as: UTF8.self)
            candidate.firstPairSelected { [weak self, weak candidate] in
                guard let self, let candidate, active() else { throw CancellationError() }
                self.pairingScope = candidate.firstPairScope
                do {
                    let link = try self.attach(candidate, active: active)
                    _ = try await link.beginOffer(typedCode: secret)
                } catch {
                    if active() { self.reset(to: .failed(.unavailable)) }
                    throw error
                }
            }
            let text = slot + secret
            code = text
            state = .waiting
            scheduleExpiry(at: Date().addingTimeInterval(300), generation: id)
            return text
        } catch {
            if generation == id { reset(to: .failed(error as? Problem ?? .unavailable)) }
            throw error
        }
    }

    func join(code raw: String, over transport: NativeMacPeerDirectTransport) async throws {
        guard generation == nil, ownerIsCurrent(), !Task.isCancelled else {
            throw NativeMacPeerLink.Failure.alreadyStarted
        }
        guard let parsed = Code(raw) else {
            state = .failed(.invalidCode)
            throw Problem.invalidCode
        }
        let (id, active) = try begin(over: transport)
        do {
            let matches = try await transport.firstPairOffers(matching: parsed.slot).filter { $0.slot == parsed.slot }
            guard active(), !Task.isCancelled else { throw CancellationError() }
            // Even a coincident slot cannot cause the secret to be tried on two Macs.
            let offers = NativeMacPeerNearbyDiscovery.orderedCandidates(matches)
            guard let offer = offers.first else { throw Problem.notFound }
            guard offers.count == 1 else { throw Problem.ambiguous }
            let binding = try Self.binding(for: offer.id)
            let candidate = try await NativeMacPeerLocalBootstrap.joinFirstPair(
                binding: binding, offer: offer, transport: transport,
                access: pairingAccountAccess(), computerName: pairingName(),
                isCurrent: active)
            pairingScope = candidate.firstPairScope
            let link = try attach(candidate, active: active)
            let visible = try await candidate.macPeerOffers()
            guard active(), !Task.isCancelled else { throw CancellationError() }
            guard visible.count == 1, let remote = visible.first else { throw Problem.notFound }
            guard remote.expiresAt > Date() else { throw Problem.expired }
            scheduleExpiry(at: remote.expiresAt, generation: id)
            state = .waiting
            try await link.claim(linkID: remote.linkID, code: parsed.secret)
            guard active(), !Task.isCancelled else { throw CancellationError() }
            refresh()
        } catch {
            let problem = error as? Problem ?? ((error as? NativeMacPeerNearbyDiscovery.Failure) == .timedOut ? .notFound : .unavailable)
            if generation == id { reset(to: .failed(problem)) }
            throw problem
        }
    }

    func approve() async throws {
        guard let link, !words.isEmpty, ownerIsCurrent(), generation != nil else {
            throw NativeMacPeerLink.Failure.notPaired
        }
        if pairingScope == .homeAndWeb {
            guard let client = pairingAccountAccess()?.eligibleRelay, self.relay?.binding == client.binding else {
                reset(to: .failed(.unavailable))
                throw Problem.unavailable
            }
        }
        let active = generation
        state = .approved
        do {
            try await link.approveComparison()
            guard generation == active, ownerIsCurrent() else { throw CancellationError() }
            refresh()
        } catch {
            if generation == active { reset(to: .failed(error as? Problem ?? .unavailable)) }
            throw error
        }
    }

    func decline() async {
        guard !words.isEmpty, let relay else { cancel(); return }
        let id = generation
        try? await relay.rejectFirstPair(.declined)
        if generation == id { reset(to: .idle) }
    }

    func readSavedPair() throws {
        guard generation == nil, !unpairPending else { throw NativeMacPeerLink.Failure.alreadyStarted }
        localPairID = try recovery.loadLocalFirstPair()?.paired.linkId
        showsSavedPair = localPairID != nil
        settingsSharingPaused = localPairID != nil && recovery.record?.settingsSharingPaused == true
        state = showsSavedPair ? .paired : .idle
    }

    func finishSettingsPairing() {
        if isPaired { showsSavedPair = true }
    }

    /// Settings reopens the protected pair over a fresh carrier.
    func reconnectWorkspace(over transport: NativeMacPeerDirectTransport) async throws {
#if DEBUG && !FUSION_RELEASE_BUILD
        try await reconnectWorkspace(over: transport, loopbackInvitation: nil, publishLoopback: { _ in })
#else
        try await reconnectSavedWorkspace(over: transport)
#endif
    }
#if DEBUG && !FUSION_RELEASE_BUILD
    func reconnectWorkspace(over transport: NativeMacPeerDirectTransport,
                            loopbackInvitation: NativeMacPeerLocalBootstrap.SavedPairInvitation? = nil,
                            publishLoopback: @escaping @MainActor (NativeMacPeerLocalBootstrap.SavedPairInvitation) -> Void = { _ in }) async throws {
        try await reconnectSavedWorkspace(over: transport, fixture: (loopbackInvitation, publishLoopback))
    }

    private typealias ReconnectFixture = (invitation: NativeMacPeerLocalBootstrap.SavedPairInvitation?,
        publish: @MainActor (NativeMacPeerLocalBootstrap.SavedPairInvitation) -> Void)
#else
    private typealias ReconnectFixture = Never
#endif

    private func reconnectSavedWorkspace(over transport: NativeMacPeerDirectTransport,
                                         fixture: ReconnectFixture? = nil) async throws {
        guard isPaired, !unpairPending, workspaceConnection == .offline, ownerIsCurrent(),
              let saved = try recovery.loadLocalFirstPair(), saved.homeNetworkAllowed == true,
              saved.paired.linkId == localPairID,
              let role = saved.pairRole else { throw NativeMacPeerLink.Failure.notPaired }
        let binding = try recovery.localFirstPairBinding(saved)
        stopWebControl()
        let (id, active) = try begin(over: transport, reconnecting: true)
        do {
            let candidate: NativeMacPeerLocalBootstrap
            switch (role, transport.binding) {
            case (.host, _):
                let host = try await NativeMacPeerLocalBootstrap.hostSavedPair(binding: binding, recovery: recovery,
                    transport: transport, isCurrent: active)
                candidate = host.relay
#if DEBUG && !FUSION_RELEASE_BUILD
                if case .loopback = transport.binding { fixture?.publish(host.invitation) }
#endif
            case (.guest, .nearby(let interface)):
                candidate = try await NativeMacPeerLocalBootstrap.discoverSavedPair(binding: binding,
                    recovery: recovery, on: interface, preference: preferredOffer, isCurrent: active)
#if DEBUG && !FUSION_RELEASE_BUILD
            case (.guest, .loopback):
                guard let invitation = fixture?.invitation else { throw NativeMacPeerLink.Failure.unavailable }
                candidate = try await NativeMacPeerLocalBootstrap.connectSavedPair(binding: binding, recovery: recovery,
                    transport: transport, invitation: invitation, isCurrent: active)
#endif
            }
            let link = try attach(candidate, active: active)
            try await link.restore()
            guard active(), !Task.isCancelled else { throw CancellationError() }
            refresh()
        } catch {
            if generation == id {
                reset(to: .paired)
                driveSavedWebControl()
            }
            throw error
        }
    }

    func unpairWorkspace() async throws {
        guard let localPairID else { throw NativeMacPeerLink.Failure.notPaired }
        // Withdraw this carrier before a protected write can fail. A retry
        // still uses the same saved link ID even with sharing already Off.
        unpairPending = true
        stopWebControl()
        reset(to: .paired)
        try recovery.revokeLocalFirstPair(linkID: localPairID)
        self.localPairID = nil
        unpairPending = false
        showsSavedPair = false
        settingsSharingPaused = false
        state = .idle
        driveSavedWebControl()
    }

    func cancel() { reset(to: isPaired ? .paired : .idle) }

    static func binding(for advertisement: UUID) throws -> NativeDeviceLinkBinding {
        let issuer = try NativeIssuer(nearbyOrigin)
        return .init(issuer: issuer, sessionID: advertisement,
                     accountBinding: NativeDeviceLinkCrypto.accountBinding(
                        issuer: issuer.rawValue, ownerID: advertisement.uuidString.lowercased()))
    }

    private func begin(over transport: NativeMacPeerDirectTransport, reconnecting: Bool = false) throws
        -> (UUID, @MainActor () -> Bool) {
        guard generation == nil, !unpairPending, ownerIsCurrent(), !Task.isCancelled else {
            throw NativeMacPeerLink.Failure.alreadyStarted
        }
        if reconnecting {
            workspaceConnection = .connecting
        } else {
            try recovery.requireLocalFirstPairingStorage()
            state = .opening
        }
        let id = UUID()
        generation = id
        workspaceTransport = transport
        if case .nearby(let interface) = transport.binding {
            lifecycle = NativeMacPeerNearbyLifecycle(interface: interface.name) { [weak self] in
                guard let self, self.generation == id else { return }
                self.homeNetworkUnavailable()
            }
        }
        let active: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.generation == id && self.ownerIsCurrent() && (self.lifecycle?.canConnect ?? true)
        }
        return (id, active)
    }

    func homeNetworkUnavailable() {
        if isPaired, let link {
            link.disconnectDirect()
            if link.canKeepWorkspaceWithoutBootstrap {
                relay?.close()
                return
            }
        }
        reset(to: isPaired ? .paired : .failed(.networkChanged))
    }

    private func scheduleExpiry(at date: Date, generation id: UUID) {
        expiry?.cancel()
        let interval = min(300, max(0, date.timeIntervalSinceNow))
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(interval)) }
            catch { return }
            guard let self, self.generation == id, !self.isPaired else { return }
            self.reset(to: .failed(.expired))
        }
    }

    private func attach(_ candidate: NativeMacPeerLocalBootstrap, active: @escaping @MainActor () -> Bool) throws
        -> NativeMacPeerLink {
        let savedInstallation = recovery.record?.settingsWebInstallation
        let access = pairingAccountAccess()?.eligibleRelay
        let web = access?.binding == candidate.binding ? access : nil
        let installation = savedInstallation ?? (pairingScope == .homeAndWeb ? web?.installationID : nil)
        guard active(), !Task.isCancelled,
              let link = NativeMacPeerLink(enabled: true, relay: candidate, recovery: recovery,
                  directEnabled: true, allowHomeNetworkAfterComparison: true, settingsWebInstallation: installation,
                  host: { _ in }, controller: { _ in })
        else { candidate.close(); throw CancellationError() }
        if installation != nil, let web { try link.configureWebFallback(web) }
        relay = candidate
        self.link = link
        link.onSettingsWebRevoked = { [weak self, weak link] in
            guard let self, let link, self.link === link else { return }
            self.localPairID = nil
            self.showsSavedPair = false
            self.settingsSharingPaused = false
            self.reset(to: .idle)
        }
        reader = Task { [weak self, weak link] in
            do {
                try await candidate.receive { [weak self, weak link] event in
                    guard let link, await active() else { throw CancellationError() }
                    try await link.receive(event)
                    await self?.refresh()
                }
            } catch {
                guard let self, active() else { return }
                if self.isPaired, link?.canKeepWorkspaceWithoutBootstrap == true { return }
                self.reset(to: self.isPaired ? .paired : .failed(error as? Problem ?? .unavailable))
            }
        }
        return link
    }

    private func refresh() {
        guard let link else { return }
        if let linkedID = link.linkedID {
            localPairID = linkedID
            settingsSharingPaused = recovery.record?.settingsSharingPaused == true
            state = .paired
            workspaceConnection = .connected
            code = nil
            expiry?.cancel()
            expiry = nil
            if deliveredCarrier !== link {
                deliveredCarrier = link
                onWorkspaceCarrier?(link, workspaceTransport)
            }
        } else if !link.comparisonWords.isEmpty {
            state = .compare(link.comparisonWords)
            code = nil
        }
    }

    private func reset(to next: State) {
        generation = nil
        pairingScope = nil
        webClientGeneration = nil
        automaticWebApproval?.cancel()
        automaticWebApproval = nil
        workspaceTransport = nil
        if deliveredCarrier != nil {
            deliveredCarrier = nil
            onWorkspaceCarrier?(nil, nil)
        }
        expiry?.cancel()
        expiry = nil
        reader?.cancel()
        reader = nil
        lifecycle?.stop()
        lifecycle = nil
        link?.suspendWorkspaceLink()
        link = nil
        relay?.close()
        relay = nil
        code = nil
        workspaceConnection = .offline
        state = next
    }
}
#endif
