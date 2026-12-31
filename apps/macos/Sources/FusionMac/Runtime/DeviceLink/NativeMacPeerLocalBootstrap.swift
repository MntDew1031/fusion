#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import Foundation
import FusionCore
import Network

/// Local relay for the existing code/word pairing and saved session protocol.
/// First pairing uses a disposable invitation. Reopening on a named interface
/// requires the saved pair's proof before exchanging relay metadata.
/// Queue registration lasts only for this process lifetime.
@MainActor
final class NativeMacPeerLocalBootstrap: NativeDeviceLinkRelaying {
#if DEBUG && !FUSION_RELEASE_BUILD
    nonisolated static let fixtureOrigin = "https://mac-peer-fixture.example.test"
#endif

    nonisolated static func isFixtureOrigin(_ issuer: NativeIssuer) -> Bool {
#if DEBUG && !FUSION_RELEASE_BUILD
        issuer.rawValue == fixtureOrigin
#else
        // The shipped transport never enrolls an issuer from the fixture namespace.
        URL(string: issuer.rawValue)?.host?.hasSuffix(".example.test") == true
#endif
    }
    // The bootstrap selects its immutable application binding before a
    // peer is attached. The protocol exposes that binding across actors.
    private final class BindingSelection: @unchecked Sendable {
        private let lock = NSLock()
        private var value: NativeDeviceLinkBinding

        init(_ value: NativeDeviceLinkBinding) { self.value = value }
        func read() -> NativeDeviceLinkBinding { lock.withLock { value } }
        func select(_ binding: NativeDeviceLinkBinding) { lock.withLock { value = binding } }
    }

    private nonisolated let bindingSelection: BindingSelection
    nonisolated var binding: NativeDeviceLinkBinding { bindingSelection.read() }
    private let firstPairAccess: NativeMacPeerFirstPair.AccountAccess?
    private let nearbyInvitation: UUID?
    private let computerName: String?
    private(set) var firstPairScope: NativeMacPeerFirstPair.PairScope?
    private var onFirstPairSelected: (@MainActor () async throws -> Void)?

    private struct NearbyAccess: Codable {
        let match: String?
        let permitsWeb: Bool
        let needsPermission: Bool
        let name: String?
    }
    nonisolated let supportsMacPeers = true
    private(set) var port: UInt16 = 0
#if DEBUG && !FUSION_RELEASE_BUILD
    private(set) var isDisconnectedJoinedProofBootstrap = false
#endif
    private let owner: Bool
    private var listener: NativeMacPeerListener?
    private var socket: NativeMacPeerSocket?
    private var reader: Task<Void, Never>?
    private var channel: NativeMacPeerBootstrapChannel?
    private let isCurrent: @MainActor () -> Bool
    private let isSavedPairCarrier: Bool

    private var mayUseSocket: Bool { !closed && isCurrent() }
    private var invitationExpiry: Task<Void, Never>?
    private var closed = false
    private var receiving = false
    private var joined = false
    private var offered: NativeDeviceLinkOffer?
    private var claimed = false
    private var confirmations: Set<Bool> = []
    private var resumedLink: NativeDeviceLinkOffer?
    private var pending: [UUID: CheckedContinuation<Packet, Error>] = [:]
    private let events: AsyncThrowingStream<NativeDeviceLinkEvent, Error>
    private let continuation: AsyncThrowingStream<NativeDeviceLinkEvent, Error>.Continuation

    private struct WireOffer: Codable {
        let linkID: String
        let account: String?
        let expiry: Date
        init(_ offer: NativeDeviceLinkOffer, hideAccount: Bool = false) {
            linkID = offer.linkID
            account = hideAccount ? nil : offer.accountBinding
            expiry = offer.expiresAt
        }
        func offer(boundTo binding: NativeDeviceLinkBinding) -> NativeDeviceLinkOffer {
            .init(linkID: linkID, accountBinding: account ?? binding.accountBinding, expiresAt: expiry)
        }
    }

    private struct Packet: Codable {
        enum Kind: String, Codable { case request, response, event, receipt }
        enum Action: String, Codable { case hello, offers, claim, links, send, confirm, revoke, claimed, linked, revoked }
        let version: Int
        let kind: Kind
        let id: UUID
        let action: Action
        var linkID: String?
        var frame: String?
        var origin: String?
        var account: String?
        var offer: WireOffer?
        var accepted: Bool?
        var firstPairProblem: NativeMacPeerFirstPair.Problem?
        var nearbyAccess: NearbyAccess?

        init(_ kind: Kind, _ action: Action, id: UUID = UUID(), linkID: String? = nil,
             frame: String? = nil, offer: WireOffer? = nil, accepted: Bool? = nil) {
            version = 1; self.kind = kind; self.action = action; self.id = id
            self.linkID = linkID; self.frame = frame; self.offer = offer; self.accepted = accepted
        }
    }

    private init(binding: NativeDeviceLinkBinding, owner: Bool, resumedLinkID: String? = nil,
                 isCurrent: @escaping @MainActor () -> Bool = { true }, isSavedPairCarrier: Bool = false,
                 nearbyInvitation: UUID? = nil, firstPairAccess: NativeMacPeerFirstPair.AccountAccess? = nil,
                 computerName: String? = nil) {
        bindingSelection = BindingSelection(binding)
        self.nearbyInvitation = nearbyInvitation
        self.firstPairAccess = firstPairAccess
        self.computerName = computerName.flatMap(NativeDeviceLinkNames.normalizedComputerName)
        self.owner = owner
        self.isCurrent = isCurrent
        self.isSavedPairCarrier = isSavedPairCarrier
        resumedLink = resumedLinkID.map {
            .init(linkID: $0, accountBinding: binding.accountBinding, expiresAt: .distantPast)
        }
        var saved: AsyncThrowingStream<NativeDeviceLinkEvent, Error>.Continuation!
        events = AsyncThrowingStream(bufferingPolicy: .bufferingOldest(64)) { saved = $0 }
        continuation = saved
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    static func host(binding: NativeDeviceLinkBinding) async throws -> NativeMacPeerLocalBootstrap {
        guard binding.issuer.rawValue == Self.fixtureOrigin else { throw NativeDeviceLinkRelayError.sessionUnavailable }
        return try await openHost(binding: binding)
    }

    static func host(joinedProofGrant: NativeSessionGrant, resuming linkID: String? = nil) async throws
        -> NativeMacPeerLocalBootstrap {
        try await openHost(binding: joinedProofBinding(joinedProofGrant), resumedLinkID: linkID)
    }

    private static func openHost(binding: NativeDeviceLinkBinding, resumedLinkID: String? = nil) async throws
        -> NativeMacPeerLocalBootstrap {
        let listener = try await NativeMacPeerListener.start()
        return hostOnListener(binding: binding, listener: listener, resumedLinkID: resumedLinkID)
    }

#endif
    static func openFirstPair(binding: NativeDeviceLinkBinding, advertisement: UUID, slot: String,
                              transport: NativeMacPeerDirectTransport,
                              access: NativeMacPeerFirstPair.AccountAccess? = nil, computerName: String? = nil,
                              isCurrent: @escaping @MainActor () -> Bool) async throws -> NativeMacPeerLocalBootstrap {
        guard isCurrent(), binding == (try NativeMacPeerFirstPair.binding(for: advertisement)) else {
            throw NativeDeviceLinkRelayError.sessionUnavailable
        }
        let opened = try await transport.listen(advertisement: advertisement, slot: slot)
        guard isCurrent(), !Task.isCancelled else { opened.listener.close(); throw CancellationError() }
        return hostOnListener(binding: binding, listener: opened.listener, resumedLinkID: nil, isCurrent: isCurrent,
                              nearbyInvitation: advertisement, firstPairAccess: access, computerName: computerName)
    }

    func firstPairSelected(_ callback: @escaping @MainActor () async throws -> Void) {
        onFirstPairSelected = callback
    }

    static func joinFirstPair(binding: NativeDeviceLinkBinding, offer: NativeMacPeerNearbyDiscovery.Match,
                              transport: NativeMacPeerDirectTransport,
                              access: NativeMacPeerFirstPair.AccountAccess? = nil, computerName: String? = nil,
                              isCurrent: @escaping @MainActor () -> Bool) async throws -> NativeMacPeerLocalBootstrap {
        guard isCurrent(), binding == (try NativeMacPeerFirstPair.binding(for: offer.id)) else {
            throw NativeDeviceLinkRelayError.sessionUnavailable
        }
        let socket = try await transport.connect(to: offer)
        guard isCurrent(), !Task.isCancelled else { socket.close(); throw CancellationError() }
        return try await guestOnSocket(socket, port: 0, binding: binding, resumedLinkID: nil, isCurrent: isCurrent,
                                       nearbyInvitation: offer.id, firstPairAccess: access, computerName: computerName)
    }

    /// An address hint is opaque and time-limited. Finding the service grants
    /// no access to a saved pair. Even the relay hello is behind pair proof.
    struct SavedPairInvitation {
        let address: NativeMacPeerDirectSignal.Address
        let challenge: UUID
    }

    static func hostSavedPair(binding: NativeDeviceLinkBinding, recovery: NativeMacPeerRecoveryStore,
                              transport: NativeMacPeerDirectTransport,
                              isCurrent: @escaping @MainActor () -> Bool) async throws
        -> (relay: NativeMacPeerLocalBootstrap, invitation: SavedPairInvitation) {
        guard isCurrent() else { throw CancellationError() }
        let saved = try recovery.load(binding: binding)
        guard saved.homeNetworkAllowed == true, saved.pairRole == .host else { throw NativeMacPeerLink.Failure.notPaired }
        let authorization = savedAuthorization(saved, recovery: recovery, ownerIsCurrent: isCurrent)
        let opened = try await transport.listen()
        guard authorization(), !Task.isCancelled else { opened.listener.close(); throw CancellationError() }
        let invitation = SavedPairInvitation(address: opened.address,
                                            challenge: opened.address.advertisement ?? UUID())
        let relay = hostOnListener(binding: binding, listener: opened.listener,
                                   resumedLinkID: saved.paired.linkId, isCurrent: authorization) { socket in
            try await NativeMacPeerDirectRoute.authenticateBootstrap(socket, material: saved.paired,
                                                                     advertisement: invitation.challenge)
        }
        relay.invitationExpiry = Task { [weak relay] in
            do { try await Task.sleep(for: .seconds(12)) }
            catch { return }
            relay?.close()
        }
        return (relay, invitation)
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    static func connectSavedPair(binding: NativeDeviceLinkBinding, recovery: NativeMacPeerRecoveryStore,
                                 transport: NativeMacPeerDirectTransport, invitation: SavedPairInvitation,
                                 isCurrent: @escaping @MainActor () -> Bool) async throws -> NativeMacPeerLocalBootstrap {
        guard isCurrent(), invitation.address.advertisement.map({ $0 == invitation.challenge }) ?? true else {
            throw NativeMacPeerLink.Failure.notPaired
        }
        let saved = try recovery.load(binding: binding)
        guard saved.homeNetworkAllowed == true, saved.pairRole == .guest else { throw NativeMacPeerLink.Failure.notPaired }
        let authorization = savedAuthorization(saved, recovery: recovery, ownerIsCurrent: isCurrent)
        let socket = try await transport.connect(to: invitation.address)
        do {
            guard authorization() else { throw CancellationError() }
            let channel = try await NativeMacPeerDirectRoute.authenticateBootstrap(socket, material: saved.paired,
                                                                                    advertisement: invitation.challenge)
            guard authorization(), !Task.isCancelled else { throw CancellationError() }
            return try await guestOnSocket(socket, port: invitation.address.port, binding: binding,
                                           resumedLinkID: saved.paired.linkId, channel: channel, isCurrent: authorization)
        } catch {
            socket.close()
            throw error
        }
    }

#endif
    /// A saved guest can select a fresh serverless invitation when its old
    /// relay has disappeared. No candidate supplies identity or enrollment.
    static func discoverSavedPair(binding: NativeDeviceLinkBinding, recovery: NativeMacPeerRecoveryStore,
                                  on interface: NWInterface,
                                  preference: NativeMacPeerNearbyDiscovery.Preference? = nil,
                                  isCurrent: @escaping @MainActor () -> Bool) async throws -> NativeMacPeerLocalBootstrap {
        guard isCurrent() else { throw CancellationError() }
        let saved = try recovery.load(binding: binding)
        guard saved.homeNetworkAllowed == true, saved.pairRole == .guest else { throw NativeMacPeerLink.Failure.notPaired }
        let authorization = savedAuthorization(saved, recovery: recovery, ownerIsCurrent: isCurrent)
        let candidates = try await NativeMacPeerNearbyDiscovery.candidates(on: interface)
        let preferred = preference?.linkID == saved.paired.linkId ? preference?.advertisement : nil
        let (candidate, relay) = try await NativeMacPeerNearbyDiscovery.trySavedOffers(
            candidates, preferred: preferred, isCurrent: authorization
        ) { candidate in
            let socket = try await NativeMacPeerSocket.connect(to: candidate.endpoint, using: .nearby(interface))
            do {
                guard authorization() else { throw CancellationError() }
                let channel = try await NativeMacPeerDirectRoute.authenticateBootstrap(socket, material: saved.paired,
                                                                                        advertisement: candidate.id)
                guard authorization(), !Task.isCancelled else { throw CancellationError() }
                return try await guestOnSocket(socket, port: 0, binding: binding,
                    resumedLinkID: saved.paired.linkId, channel: channel, isCurrent: authorization)
            } catch {
                socket.close()
                throw error
            }
        }
        guard authorization() else { relay.close(); throw CancellationError() }
        preference?.linkID = saved.paired.linkId
        preference?.advertisement = candidate.id
        return relay
    }

    private static func savedAuthorization(_ saved: NativeMacPeerRecoveryStore.Record,
                                           recovery: NativeMacPeerRecoveryStore,
                                           ownerIsCurrent: @escaping @MainActor () -> Bool) -> @MainActor () -> Bool {
        let material = saved.paired
        let session = saved.session
        let role = saved.pairRole
        let generation = saved.homeNetworkConsentGeneration
        return { [weak recovery] in
            guard ownerIsCurrent(), let current = recovery?.record else { return false }
            return current.revoked != true && current.homeNetworkAllowed == true &&
                current.homeNetworkConsentGeneration == generation && current.session == session &&
                current.pairRole == role && current.paired == material
        }
    }

    private static func hostOnListener(binding: NativeDeviceLinkBinding, listener: NativeMacPeerListener,
                                       resumedLinkID: String?, isCurrent: @escaping @MainActor () -> Bool = { true },
                                       nearbyInvitation: UUID? = nil,
                                       firstPairAccess: NativeMacPeerFirstPair.AccountAccess? = nil, computerName: String? = nil,
                                       authenticate: (@MainActor (NativeMacPeerSocket) async throws -> NativeMacPeerBootstrapChannel)? = nil)
        -> NativeMacPeerLocalBootstrap {
        let relay = NativeMacPeerLocalBootstrap(binding: binding, owner: true, resumedLinkID: resumedLinkID,
                                                isCurrent: isCurrent, isSavedPairCarrier: authenticate != nil,
                                                nearbyInvitation: nearbyInvitation, firstPairAccess: firstPairAccess,
                                                computerName: computerName)
        relay.listener = listener
        relay.port = listener.port
        relay.reader = Task { @MainActor [weak relay] in
            do {
                while !Task.isCancelled {
                    let socket = try await listener.accept()
                    guard let relay else { socket.close(); return }
                    guard relay.mayUseSocket else { socket.close(); relay.close(); return }
                    relay.socket = socket
                    do { relay.channel = try await authenticate?(socket) }
                    catch {
                        socket.close()
                        if relay.socket === socket { relay.socket = nil }
                        if !relay.mayUseSocket { relay.close(); return }
                        continue
                    }
                    guard relay.mayUseSocket, !Task.isCancelled else { relay.close(); return }
                    relay.invitationExpiry?.cancel()
                    relay.invitationExpiry = nil
                    listener.close()
                    await relay.readPackets(socket)
                    return
                }
            } catch { relay?.close() }
        }
        return relay
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    static func connect(port: UInt16, binding: NativeDeviceLinkBinding) async throws -> NativeMacPeerLocalBootstrap {
        guard binding.issuer.rawValue == Self.fixtureOrigin else { throw NativeDeviceLinkRelayError.sessionUnavailable }
        return try await openGuest(port: port, binding: binding)
    }

    static func connect(port: UInt16, joinedProofGrant: NativeSessionGrant, resuming linkID: String? = nil) async throws
        -> NativeMacPeerLocalBootstrap {
        try await openGuest(port: port, binding: joinedProofBinding(joinedProofGrant), resumedLinkID: linkID)
    }

    /// The Web fallback still has to establish its own authorized peer route.
    /// This carrier supplies only the local scope and no classic transport.
#endif
    static func withoutLocalCarrier(binding: NativeDeviceLinkBinding) -> NativeMacPeerLocalBootstrap {
        let relay = NativeMacPeerLocalBootstrap(binding: binding, owner: false)
        relay.close()
        return relay
    }

    var hasLocalCarrier: Bool { !closed }
    var isFirstPairBootstrap: Bool { nearbyInvitation != nil && resumedLink == nil }

    /// Restoring an already enrolled pair uses only its Web binding. A closed
    /// bootstrap supplies the exact local identity and supports no transport.
#if DEBUG && !FUSION_RELEASE_BUILD
    static func disconnected(joinedProofGrant: NativeSessionGrant) throws -> NativeMacPeerLocalBootstrap {
        let relay = try NativeMacPeerLocalBootstrap(binding: joinedProofBinding(joinedProofGrant), owner: false)
        relay.isDisconnectedJoinedProofBootstrap = true
        relay.close()
        return relay
    }

    static func joinedProofBinding(_ grant: NativeSessionGrant) throws -> NativeDeviceLinkBinding {
        let session = grant.session
        let issuer = session.issuer
        guard session.consentScopes == [.deviceLink], session.expiresAt > Date(),
              issuer.url.scheme == "https", issuer.url.host == "127.0.0.1", issuer.url.port != nil,
              session.account.ownerId.hasPrefix("fusion-"),
              session.account.email == "joined-mac-fixture@example.test" else {
            throw NativeDeviceLinkRelayError.sessionUnavailable
        }
        return NativeDeviceLinkBinding(issuer: issuer, sessionID: session.sessionId,
            accountBinding: NativeDeviceLinkRelay.accountBinding(for: session))
    }

    private static func openGuest(port: UInt16, binding: NativeDeviceLinkBinding, resumedLinkID: String? = nil) async throws
        -> NativeMacPeerLocalBootstrap {
        let socket = try await NativeMacPeerSocket.connect(port: port)
        return try await guestOnSocket(socket, port: port, binding: binding, resumedLinkID: resumedLinkID)
    }

#endif

    private static func guestOnSocket(_ socket: NativeMacPeerSocket, port: UInt16,
                                      binding: NativeDeviceLinkBinding, resumedLinkID: String?,
                                      channel: NativeMacPeerBootstrapChannel? = nil,
                                      isCurrent: @escaping @MainActor () -> Bool = { true },
                                      nearbyInvitation: UUID? = nil,
                                      firstPairAccess: NativeMacPeerFirstPair.AccountAccess? = nil,
                                      computerName: String? = nil) async throws -> NativeMacPeerLocalBootstrap {
        let relay = NativeMacPeerLocalBootstrap(binding: binding, owner: false, resumedLinkID: resumedLinkID,
                                                isCurrent: isCurrent, isSavedPairCarrier: channel != nil,
                                                nearbyInvitation: nearbyInvitation, firstPairAccess: firstPairAccess,
                                                computerName: computerName)
        relay.socket = socket
        relay.channel = channel
        relay.port = port
        relay.reader = Task { @MainActor [weak relay] in
            guard let relay else { return }
            await relay.readPackets(socket)
        }
        var hello = Packet(.request, .hello)
        hello.origin = binding.issuer.rawValue
        hello.account = binding.accountBinding
        hello.linkID = resumedLinkID
        if let nearbyInvitation { hello.nearbyAccess = relay.nearbyAccess(invitation: nearbyInvitation, host: false) }
        do {
            let response = try await relay.request(hello)
            guard relay.mayUseSocket, response.linkID == resumedLinkID else { throw NativeDeviceLinkRelayError.sessionUnavailable }
            if let nearbyInvitation {
                let local = relay.nearbyAccess(invitation: nearbyInvitation, host: false)
                relay.selectFirstPair(local: local, remote: response.nearbyAccess, invitation: nearbyInvitation)
            }
            relay.joined = true
            return relay
        } catch { relay.close(); throw error }
    }

    /// Only one consumer owns a queue. A closed/full queue never accepts a frame.
    func receive(_ event: @escaping @Sendable (NativeDeviceLinkEvent) async throws -> Void) async throws {
        guard mayUseSocket, !receiving else { throw NativeDeviceLinkRelayError.streamInterrupted }
        receiving = true
        defer { receiving = false }
        try await event(.ready)
        do {
            for try await item in events {
                try Task.checkCancellation()
                guard mayUseSocket else { throw NativeDeviceLinkRelayError.streamInterrupted }
                try await event(item)
            }
            throw NativeDeviceLinkRelayError.streamInterrupted
        } catch { close(); throw error }
    }

    func offer() async throws -> NativeDeviceLinkOffer { throw NativeDeviceLinkRelayError.transportUnavailable }

    func offerMacPeer() async throws -> NativeDeviceLinkOffer {
        guard owner, !closed, offered == nil, resumedLink == nil else { throw NativeDeviceLinkRelayError.invalidResponse }
        let id = NativeDeviceLinkCrypto.base64url(try NativeDeviceLinkCrypto.randomBytes(count: 24))
        let offer = NativeDeviceLinkOffer(linkID: id, accountBinding: binding.accountBinding,
                                         expiresAt: Date().addingTimeInterval(300))
        offered = offer
        return offer
    }

    func macPeerOffers() async throws -> [NativeDeviceLinkOffer] {
        guard !owner else { return [] }
        let reply = try await request(Packet(.request, .offers))
        return reply.offer.map { [$0.offer(boundTo: binding)] } ?? []
    }

    func claim(linkID: String) async throws -> NativeDeviceLinkOffer {
        guard !owner else { throw NativeDeviceLinkRelayError.invalidResponse }
        let reply = try await request(Packet(.request, .claim, linkID: linkID))
        guard let offer = reply.offer?.offer(boundTo: binding), offer.linkID == linkID,
              offer.accountBinding == binding.accountBinding else { throw NativeDeviceLinkRelayError.invalidResponse }
        offered = offer
        claimed = true
        return offer
    }

    func links() async throws -> [NativeDeviceLinkRelayLink] {
        if owner {
            if resumedLink != nil {
                let deadline = ContinuousClock.now + .seconds(12)
                while !joined, !closed, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(25))
                }
                guard joined, !closed, let resumedLink else { return [] }
                return [.init(linkID: resumedLink.linkID, createdAt: resumedLink.expiresAt)]
            }
            guard !closed, confirmations.count == 2, let offered else { return [] }
            return [.init(linkID: offered.linkID, createdAt: offered.expiresAt.addingTimeInterval(-300))]
        }
        let reply = try await request(Packet(.request, .links))
        return reply.offer.map { [.init(linkID: $0.linkID, createdAt: $0.expiry.addingTimeInterval(-300))] } ?? []
    }

    func send(linkID: String, frame: String) async throws {
        try requireLink(linkID)
        guard !frame.isEmpty, frame.utf8.count <= 98_304 else { throw NativeDeviceLinkRelayError.invalidResponse }
        if owner {
            // Success means the claimant acknowledged its bounded event queue.
            _ = try await request(Packet(.event, .send, linkID: linkID, frame: frame))
        } else {
            // The owner responds only after accepting into its bounded queue.
            _ = try await request(Packet(.request, .send, linkID: linkID, frame: frame))
        }
    }

    func confirm(linkID: String) async throws -> Bool {
        try requireLink(linkID)
        if owner { return try await confirmSide(true, linkID: linkID) }
        return try await request(Packet(.request, .confirm, linkID: linkID)).accepted == true
    }

    func acknowledge(id: String) async throws {
        guard !closed else { throw NativeDeviceLinkRelayError.streamInterrupted }
        // Queue transfer has already been receipted. There is no durable replay log.
    }

    func revoke(linkID: String) async throws {
        try requireLink(linkID)
        if owner {
            try await write(Packet(.event, .revoked, linkID: linkID))
            clearLink()
        } else {
            _ = try await request(Packet(.request, .revoke, linkID: linkID))
            clearLink()
        }
    }

    func rejectFirstPair(_ problem: NativeMacPeerFirstPair.Problem) async throws {
        guard isFirstPairBootstrap, let id = offered?.linkID else { throw NativeDeviceLinkRelayError.invalidResponse }
        try requireLink(id)
        var packet = Packet(owner ? .event : .request, owner ? .revoked : .revoke, linkID: id)
        packet.firstPairProblem = problem
        if owner { try await write(packet) } else { _ = try await request(packet) }
    }

    private func clearLink() {
        resumedLink = nil
        claimed = false
        confirmations.removeAll()
    }

    private func requireLink(_ id: String) throws {
        let permitsID = resumedLink?.linkID == id || (claimed && offered?.linkID == id)
        guard !closed, joined, permitsID else { throw NativeDeviceLinkRelayError.invalidResponse }
    }

    private func confirmSide(_ side: Bool, linkID: String) async throws -> Bool {
        try requireLink(linkID)
        let wasLinked = confirmations.count == 2
        confirmations.insert(side)
        if confirmations.count == 2, !wasLinked {
            try enqueue(.linked(id: UUID().uuidString.lowercased(), linkID: linkID))
            try await write(Packet(.event, .linked, linkID: linkID))
        }
        return confirmations.count == 2
    }

    private func request(_ packet: Packet) async throws -> Packet {
        guard !closed, socket != nil, pending.count < 64 else { throw NativeDeviceLinkRelayError.streamInterrupted }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[packet.id] = continuation
                Task { @MainActor [weak self] in
                    do { try await self?.write(packet) }
                    catch { self?.close() }
                }
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(10))
                    if self?.pending[packet.id] != nil { self?.close() }
                }
            }
        } onCancel: { Task { @MainActor in self.close() } }
    }

    private func write(_ packet: Packet) async throws {
        guard mayUseSocket, let socket else { throw NativeDeviceLinkRelayError.streamInterrupted }
        let bytes = try JSONEncoder().encode(packet)
        try await socket.send(channel?.seal(bytes) ?? bytes)
    }

    private func enqueue(_ event: NativeDeviceLinkEvent) throws {
        guard !closed else { throw NativeDeviceLinkRelayError.streamInterrupted }
        switch continuation.yield(event) {
        case .enqueued: return
        case .dropped, .terminated: close(); throw NativeDeviceLinkRelayError.streamInterrupted
        @unknown default: close(); throw NativeDeviceLinkRelayError.streamInterrupted
        }
    }

    private func readPackets(_ socket: NativeMacPeerSocket) async {
        do {
            while let frame = try await socket.receive() {
                guard mayUseSocket else { throw NativeDeviceLinkRelayError.streamInterrupted }
                let bytes = try channel?.open(frame) ?? frame
                try StrictLocalJSONDocument.validate(bytes)
                let packet = try JSONDecoder().decode(Packet.self, from: bytes)
                guard packet.version == 1 else { throw NativeDeviceLinkRelayError.invalidResponse }
                switch packet.kind {
                case .response, .receipt:
                    guard let waiting = pending.removeValue(forKey: packet.id) else { throw NativeDeviceLinkRelayError.invalidResponse }
                    waiting.resume(returning: packet)
                case .request:
                    guard owner else { throw NativeDeviceLinkRelayError.invalidResponse }
                    try await answer(packet)
                case .event:
                    guard !owner, joined else { throw NativeDeviceLinkRelayError.invalidResponse }
                    try await acceptEvent(packet)
                }
            }
        } catch { /* Any malformed/closed peer ends this disposable transport. */ }
        close()
    }

    private func nearbyTag(invitation: UUID, host: Bool) -> String? {
        guard let account = firstPairAccess?.account else { return nil }
        return NativeDeviceLinkCrypto.base64url(NativeDeviceLinkCrypto.hash(NativeDeviceLinkCrypto.framed([
            Data("fusion-local-pair-account-v1".utf8), Data(invitation.uuidString.lowercased().utf8),
            Data((host ? "host" : "guest").utf8), Data(NativeDeviceLinkRelay.accountBinding(for: account).utf8)
        ])))
    }

    private func nearbyAccess(invitation: UUID, host: Bool) -> NearbyAccess {
        NearbyAccess(match: nearbyTag(invitation: invitation, host: host),
            permitsWeb: firstPairAccess?.eligibleRelay != nil,
            needsPermission: firstPairAccess?.hasDeviceLinkPermission == false, name: computerName)
    }

    private func selectFirstPair(local: NearbyAccess, remote: NearbyAccess?, invitation: UUID) {
        guard let remote, let match = remote.match,
              match == nearbyTag(invitation: invitation, host: !owner) else {
            firstPairScope = .homeOnly
            return
        }
        if local.permitsWeb, remote.permitsWeb, let web = firstPairAccess?.eligibleRelay {
            bindingSelection.select(web.binding)
            firstPairScope = .homeAndWeb
        } else if local.needsPermission {
            let otherMac = remote.needsPermission
                ? (remote.name.flatMap(NativeDeviceLinkNames.normalizedComputerName) ?? "the other Mac") : nil
            firstPairScope = .needsPermissionHere(otherMac: otherMac)
        } else if remote.needsPermission {
            firstPairScope = .needsPermissionThere(remote.name.flatMap(NativeDeviceLinkNames.normalizedComputerName))
        } else {
            firstPairScope = .homeOnly
        }
    }

    private func answer(_ packet: Packet) async throws {
        var reply = Packet(.response, packet.action, id: packet.id)
        if packet.action == .hello {
            guard !joined, packet.origin == binding.issuer.rawValue, packet.account == binding.accountBinding,
                  packet.linkID == resumedLink?.linkID else {
                throw NativeDeviceLinkRelayError.sessionUnavailable
            }
            reply.linkID = resumedLink?.linkID
            if let nearbyInvitation {
                let local = nearbyAccess(invitation: nearbyInvitation, host: true)
                selectFirstPair(local: local, remote: packet.nearbyAccess, invitation: nearbyInvitation)
                var response = local
                if packet.nearbyAccess?.match != nearbyTag(invitation: nearbyInvitation, host: false) {
                    response = NearbyAccess(match: nil, permitsWeb: false, needsPermission: false, name: local.name)
                }
                reply.nearbyAccess = response
            }
            try await write(reply)
            joined = true
            if let ready = onFirstPairSelected {
                onFirstPairSelected = nil
                try await ready()
            }
            return
        } else {
            guard joined else { throw NativeDeviceLinkRelayError.sessionUnavailable }
            switch packet.action {
            case .offers:
                if let offered, !claimed, offered.expiresAt > Date() {
                    reply.offer = WireOffer(offered, hideAccount: nearbyInvitation != nil)
                }
            case .claim:
                guard let offered, !claimed, offered.linkID == packet.linkID, offered.expiresAt > Date() else {
                    throw NativeDeviceLinkRelayError.invalidResponse
                }
                claimed = true
                reply.offer = WireOffer(offered, hideAccount: nearbyInvitation != nil)
                try enqueue(.claimed(id: packet.id.uuidString.lowercased(), linkID: offered.linkID))
            case .links:
                if let resumedLink { reply.offer = WireOffer(resumedLink) }
                else if confirmations.count == 2, let offered {
                    reply.offer = WireOffer(offered, hideAccount: nearbyInvitation != nil)
                }
            case .send, .confirm, .revoke:
                guard let id = packet.linkID else { throw NativeDeviceLinkRelayError.invalidResponse }
                try requireLink(id)
                switch packet.action {
                case .send:
                    guard let frame = packet.frame, !frame.isEmpty, frame.utf8.count <= 98_304 else {
                        throw NativeDeviceLinkRelayError.invalidResponse
                    }
                    try enqueue(.frame(id: packet.id.uuidString.lowercased(), linkID: id, frame: frame))
                case .confirm: reply.accepted = try await confirmSide(false, linkID: id)
                case .revoke:
                    if nearbyInvitation != nil, resumedLink == nil, let problem = packet.firstPairProblem {
                        try await write(reply)
                        close(failure: problem)
                        return
                    }
                    try enqueue(.revoked(id: packet.id.uuidString.lowercased(), linkID: id))
                    clearLink()
                default: break
                }
            default: throw NativeDeviceLinkRelayError.invalidResponse
            }
        }
        try await write(reply)
    }

    private func acceptEvent(_ packet: Packet) async throws {
        guard let id = packet.linkID else { throw NativeDeviceLinkRelayError.invalidResponse }
        try requireLink(id)
        let delivery = packet.id.uuidString.lowercased()
        switch packet.action {
        case .send:
            guard let frame = packet.frame, !frame.isEmpty, frame.utf8.count <= 98_304 else {
                throw NativeDeviceLinkRelayError.invalidResponse
            }
            try enqueue(.frame(id: delivery, linkID: id, frame: frame))
            try await write(Packet(.receipt, .send, id: packet.id))
        case .linked:
            try enqueue(.linked(id: delivery, linkID: id))
        case .revoked:
            if nearbyInvitation != nil, resumedLink == nil, let problem = packet.firstPairProblem {
                close(failure: problem)
                return
            }
            clearLink()
            try enqueue(.revoked(id: delivery, linkID: id))
        default: throw NativeDeviceLinkRelayError.invalidResponse
        }
    }

    func closeSavedPairCarrier() {
        if isSavedPairCarrier { close() }
    }

    func close(failure: any Error = NativeDeviceLinkRelayError.streamInterrupted) {
        guard !closed else { return }
        closed = true
        invitationExpiry?.cancel()
        invitationExpiry = nil
        listener?.close()
        socket?.close()
        channel = nil
        reader?.cancel()
        reader = nil
        continuation.finish(throwing: failure)
        let waiting = Array(pending.values)
        pending.removeAll()
        waiting.forEach { $0.resume(throwing: failure) }
    }
}
#endif
