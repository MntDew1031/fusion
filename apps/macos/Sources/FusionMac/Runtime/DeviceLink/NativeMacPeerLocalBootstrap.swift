#if DEBUG && !FUSION_RELEASE_BUILD
import Foundation
import FusionCore

/// Two disposable app processes and one loopback listener.
/// This is an untrusted transport for the existing code/word pairing protocol.
/// It neither approves comparison words nor creates an authenticated Web binding.
/// Queues and link registration exist only for this process lifetime.
@MainActor
final class NativeMacPeerLocalBootstrap: NativeDeviceLinkRelaying {
    static let fixtureOrigin = "https://mac-peer-fixture.example.test"
    nonisolated let binding: NativeDeviceLinkBinding
    nonisolated let supportsMacPeers = true
    private(set) var port: UInt16 = 0
    private(set) var isDisconnectedJoinedProofBootstrap = false
    private let owner: Bool
    private var listener: NativeMacPeerLoopbackListener?
    private var socket: NativeMacPeerLoopbackSocket?
    private var reader: Task<Void, Never>?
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
        let account: String
        let expiry: Date
        init(_ offer: NativeDeviceLinkOffer) {
            linkID = offer.linkID; account = offer.accountBinding; expiry = offer.expiresAt
        }
        var value: NativeDeviceLinkOffer { .init(linkID: linkID, accountBinding: account, expiresAt: expiry) }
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

        init(_ kind: Kind, _ action: Action, id: UUID = UUID(), linkID: String? = nil,
             frame: String? = nil, offer: WireOffer? = nil, accepted: Bool? = nil) {
            version = 1; self.kind = kind; self.action = action; self.id = id
            self.linkID = linkID; self.frame = frame; self.offer = offer; self.accepted = accepted
        }
    }

    private init(binding: NativeDeviceLinkBinding, owner: Bool, resumedLinkID: String? = nil) {
        self.binding = binding
        self.owner = owner
        resumedLink = resumedLinkID.map {
            .init(linkID: $0, accountBinding: binding.accountBinding, expiresAt: .distantPast)
        }
        var saved: AsyncThrowingStream<NativeDeviceLinkEvent, Error>.Continuation!
        events = AsyncThrowingStream(bufferingPolicy: .bufferingOldest(64)) { saved = $0 }
        continuation = saved
    }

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
        let relay = NativeMacPeerLocalBootstrap(binding: binding, owner: true, resumedLinkID: resumedLinkID)
        let listener = try await NativeMacPeerLoopbackListener.start()
        relay.listener = listener
        relay.port = listener.port
        relay.reader = Task { @MainActor [weak relay] in
            do {
                let socket = try await listener.accept()
                listener.close()
                guard let relay, !relay.closed else { socket.close(); return }
                relay.socket = socket
                await relay.readPackets(socket)
            } catch { relay?.close() }
        }
        return relay
    }

    static func connect(port: UInt16, binding: NativeDeviceLinkBinding) async throws -> NativeMacPeerLocalBootstrap {
        guard binding.issuer.rawValue == Self.fixtureOrigin else { throw NativeDeviceLinkRelayError.sessionUnavailable }
        return try await openGuest(port: port, binding: binding)
    }

    static func connect(port: UInt16, joinedProofGrant: NativeSessionGrant, resuming linkID: String? = nil) async throws
        -> NativeMacPeerLocalBootstrap {
        try await openGuest(port: port, binding: joinedProofBinding(joinedProofGrant), resumedLinkID: linkID)
    }

    /// Restoring an already enrolled pair uses only its Web binding. A closed
    /// bootstrap supplies the exact local identity and supports no transport.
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
        let relay = NativeMacPeerLocalBootstrap(binding: binding, owner: false, resumedLinkID: resumedLinkID)
        let socket = try await NativeMacPeerLoopbackSocket.connect(port: port)
        relay.socket = socket
        relay.port = port
        relay.reader = Task { @MainActor [weak relay] in
            guard let relay else { return }
            await relay.readPackets(socket)
        }
        var hello = Packet(.request, .hello)
        hello.origin = binding.issuer.rawValue
        hello.account = binding.accountBinding
        hello.linkID = resumedLinkID
        do {
            let response = try await relay.request(hello)
            guard response.linkID == resumedLinkID else { throw NativeDeviceLinkRelayError.sessionUnavailable }
            relay.joined = true
            return relay
        } catch { relay.close(); throw error }
    }

    /// Only one consumer owns a queue. A closed/full queue never accepts a frame.
    func receive(_ event: @escaping @Sendable (NativeDeviceLinkEvent) async throws -> Void) async throws {
        guard !closed, !receiving else { throw NativeDeviceLinkRelayError.streamInterrupted }
        receiving = true
        defer { receiving = false }
        try await event(.ready)
        do {
            for try await item in events {
                try Task.checkCancellation()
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
        return reply.offer.map { [$0.value] } ?? []
    }

    func claim(linkID: String) async throws -> NativeDeviceLinkOffer {
        guard !owner else { throw NativeDeviceLinkRelayError.invalidResponse }
        let reply = try await request(Packet(.request, .claim, linkID: linkID))
        guard let offer = reply.offer?.value, offer.linkID == linkID,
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
        guard !closed, let socket else { throw NativeDeviceLinkRelayError.streamInterrupted }
        try await socket.send(JSONEncoder().encode(packet))
    }

    private func enqueue(_ event: NativeDeviceLinkEvent) throws {
        guard !closed else { throw NativeDeviceLinkRelayError.streamInterrupted }
        switch continuation.yield(event) {
        case .enqueued: return
        case .dropped, .terminated: close(); throw NativeDeviceLinkRelayError.streamInterrupted
        @unknown default: close(); throw NativeDeviceLinkRelayError.streamInterrupted
        }
    }

    private func readPackets(_ socket: NativeMacPeerLoopbackSocket) async {
        do {
            while let bytes = try await socket.receive() {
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

    private func answer(_ packet: Packet) async throws {
        var reply = Packet(.response, packet.action, id: packet.id)
        if packet.action == .hello {
            guard !joined, packet.origin == binding.issuer.rawValue, packet.account == binding.accountBinding,
                  packet.linkID == resumedLink?.linkID else {
                throw NativeDeviceLinkRelayError.sessionUnavailable
            }
            reply.linkID = resumedLink?.linkID
            try await write(reply)
            joined = true
            return
        } else {
            guard joined else { throw NativeDeviceLinkRelayError.sessionUnavailable }
            switch packet.action {
            case .offers:
                if let offered, !claimed, offered.expiresAt > Date() { reply.offer = WireOffer(offered) }
            case .claim:
                guard let offered, !claimed, offered.linkID == packet.linkID, offered.expiresAt > Date() else {
                    throw NativeDeviceLinkRelayError.invalidResponse
                }
                claimed = true
                reply.offer = WireOffer(offered)
                try enqueue(.claimed(id: packet.id.uuidString.lowercased(), linkID: offered.linkID))
            case .links:
                if let resumedLink { reply.offer = WireOffer(resumedLink) }
                else if confirmations.count == 2, let offered { reply.offer = WireOffer(offered) }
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
            clearLink()
            try enqueue(.revoked(id: delivery, linkID: id))
        default: throw NativeDeviceLinkRelayError.invalidResponse
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        listener?.close()
        socket?.close()
        reader?.cancel()
        reader = nil
        continuation.finish(throwing: NativeDeviceLinkRelayError.streamInterrupted)
        let waiting = Array(pending.values)
        pending.removeAll()
        waiting.forEach { $0.resume(throwing: NativeDeviceLinkRelayError.streamInterrupted) }
    }
}
#endif
