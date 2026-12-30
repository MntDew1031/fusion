#if DEBUG && !FUSION_RELEASE_BUILD
import AppKit
import CryptoKit
import Foundation
import FusionCore
import SwiftUI

/// Developer-only pair of already saved Mac profiles. Each profile has its own
/// installation, session, recovery record and protected witness. No real profile,
/// Keychain, account session or external relay is opened by this preview.
@MainActor enum NativeMacPeerConsentPreview {
    @MainActor final class Endpoint {
        let owner: NativeMacPeerLink
        let consent: NativeMacPeerDirectConsent
        private(set) var window: NSWindow?

        init(owner: NativeMacPeerLink, consent: NativeMacPeerDirectConsent) {
            self.owner = owner
            self.consent = consent
        }

        fileprivate func show(title: String, origin: NSPoint) {
            if let window {
                window.makeKeyAndOrderFront(nil)
                return
            }
            let window = NSWindow(contentRect: NSRect(origin: origin, size: NSSize(width: 500, height: 312)),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.title = title
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: NativeMacPeerConsentView(consent: consent))
            window.contentMinSize = NSSize(width: 440, height: 300)
            window.makeKeyAndOrderFront(nil)
            self.window = window
        }

        fileprivate func close() {
            window?.delegate = nil
            owner.disconnectDirect()
            window?.close()
            window = nil
        }
    }

    @MainActor final class Session: NSObject, NSWindowDelegate {
        let cedar: Endpoint
        let juniper: Endpoint
        let relay: RelayHub
        private var worker: Task<Void, Never>?
        private var closed = false

        fileprivate init(cedar: Endpoint, juniper: Endpoint, relay: RelayHub) {
            self.cedar = cedar
            self.juniper = juniper
            self.relay = relay
            super.init()
            worker = Task { [weak self] in
                while let self, !Task.isCancelled, !self.closed {
                    // Keep one reader per owner. Relay sends only queue a frame;
                    // callbacks may enqueue a reply for the next iteration.
                    try? await self.cedar.owner.listen()
                    try? await self.juniper.owner.listen()
                    try? await Task.sleep(for: .milliseconds(30))
                }
            }
        }

        func close() {
            guard !closed else { return }
            closed = true
            worker?.cancel()
            worker = nil
            cedar.close()
            juniper.close()
            Task { [relay] in await relay.close() }
            if NativeMacPeerConsentPreview.active === self { NativeMacPeerConsentPreview.active = nil }
        }

        func windowWillClose(_ notification: Notification) {
            Task { [weak self] in self?.close() }
        }
    }

    private static var active: Session?
    private static var opening: Task<Session, Error>?

    /// Makes the same two owners as the window preview, for a private UI harness.
    /// The consent models begin Off and the worker keeps draining the relay.
    static func prepare() async throws -> Session {
        let issuer = try NativeIssuer("https://mac-consent-preview.example.test")
        let account = NativeDeviceLinkCrypto.accountBinding(
            issuer: issuer.rawValue, ownerID: "synthetic-\(UUID().uuidString)")
        let linkID = NativeDeviceLinkCrypto.base64url(try NativeDeviceLinkCrypto.randomBytes(count: 24))
        let cedarKey = try NativeDeviceLinkCrypto.randomBytes(count: 32)
        let juniperKey = try NativeDeviceLinkCrypto.randomBytes(count: 32)
        let cedarPublic = NativeDeviceLinkCrypto.base64url(try NativeDeviceLinkCrypto.randomBytes(count: 32))
        let juniperPublic = NativeDeviceLinkCrypto.base64url(try NativeDeviceLinkCrypto.randomBytes(count: 32))
        let cedarBinding = NativeDeviceLinkBinding(issuer: issuer, sessionID: UUID(), accountBinding: account)
        let juniperBinding = NativeDeviceLinkBinding(issuer: issuer, sessionID: UUID(), accountBinding: account)
        let cedarMaterial = NativeDeviceLinkMaterial(origin: issuer.rawValue, accountBinding: account,
            linkId: linkID, localPublicKey: cedarPublic, peerPublicKey: juniperPublic,
            sendKey: cedarKey, receiveKey: juniperKey)
        let juniperMaterial = NativeDeviceLinkMaterial(origin: issuer.rawValue, accountBinding: account,
            linkId: linkID, localPublicKey: juniperPublic, peerPublicKey: cedarPublic,
            sendKey: juniperKey, receiveKey: cedarKey)

        let cedarRoot = ProfileRoot()
        let juniperRoot = ProfileRoot()
        let cedarRecovery = NativeMacPeerRecoveryStore(installation: cedarRoot.installation,
            profile: cedarRoot.profile, witness: cedarRoot.witness)
        let juniperRecovery = NativeMacPeerRecoveryStore(installation: juniperRoot.installation,
            profile: juniperRoot.profile, witness: juniperRoot.witness)
        try cedarRecovery.create(material: cedarMaterial, binding: cedarBinding)
        try juniperRecovery.create(material: juniperMaterial, binding: juniperBinding)

        let relay = try await RelayHub.open(linkID: linkID)
        var prepared = false
        defer {
            if !prepared { Task { await relay.close() } }
        }
        guard let cedarOwner = NativeMacPeerLink(enabled: true,
            relay: Client(binding: cedarBinding, side: .cedar, hub: relay),
            recovery: cedarRecovery, directEnabled: true, host: { _ in }, controller: { _ in }),
              let juniperOwner = NativeMacPeerLink(enabled: true,
            relay: Client(binding: juniperBinding, side: .juniper, hub: relay),
            recovery: juniperRecovery, directEnabled: true, host: { _ in }, controller: { _ in }) else {
            throw NativeMacPeerRecoveryFailure.unavailable
        }
        try await cedarOwner.restore()
        try await juniperOwner.restore()
        let deadline = ContinuousClock.now + .seconds(3)
        while cedarOwner.linkedID == nil || juniperOwner.linkedID == nil {
            guard ContinuousClock.now < deadline else { throw NativeMacPeerRecoveryFailure.unavailable }
            try await cedarOwner.listen()
            try await juniperOwner.listen()
            try await Task.sleep(for: .milliseconds(10))
        }
        guard cedarOwner.linkedID == linkID, juniperOwner.linkedID == linkID else {
            throw NativeMacPeerRecoveryFailure.unavailable
        }
        let cedar = Endpoint(owner: cedarOwner, consent: NativeMacPeerDirectConsent(
            owner: cedarOwner, localName: "Cedar Mac", peerName: "Juniper Mac"))
        let juniper = Endpoint(owner: juniperOwner, consent: NativeMacPeerDirectConsent(
            owner: juniperOwner, localName: "Juniper Mac", peerName: "Cedar Mac"))
        prepared = true
        return Session(cedar: cedar, juniper: juniper, relay: relay)
    }

    @discardableResult static func open() async throws -> Session {
        if let opening { return try await opening.value }
        active?.close()
        let request = Task { try await showPreview() }
        opening = request
        defer { opening = nil }
        return try await request.value
    }

    private static func showPreview() async throws -> Session {
        let session = try await prepare()
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1100, height: 700)
        let y = screen.midY - 170
        session.cedar.show(title: "Cedar Mac — Direct Mac connections",
                           origin: NSPoint(x: max(screen.minX, screen.midX - 512), y: y))
        session.juniper.show(title: "Juniper Mac — Direct Mac connections",
                             origin: NSPoint(x: min(screen.maxX - 500, screen.midX + 12), y: y))
        session.cedar.window?.delegate = session
        session.juniper.window?.delegate = session
        active = session
        return session
    }
}

private enum PreviewSide: Hashable, Sendable { case cedar, juniper }

/// Inspection is deliberately limited to opaque wire frames and counts.
actor RelayHub {
    fileprivate let linkID: String
    private let sockets: [PreviewSide: NativeMacPeerLoopbackSocket]
    private var readers: [Task<Void, Never>] = []
    private var queues: [PreviewSide: [NativeDeviceLinkEvent]] = [:]
    private var paused = false
    private(set) var frames: [String] = []
    private(set) var acknowledgements = 0
    private(set) var pairingAttempts = 0

    private init(linkID: String, cedar: NativeMacPeerLoopbackSocket, juniper: NativeMacPeerLoopbackSocket) {
        self.linkID = linkID
        sockets = [.cedar: cedar, .juniper: juniper]
    }

    @MainActor fileprivate static func open(linkID: String) async throws -> RelayHub {
        let listener = try await NativeMacPeerLoopbackListener.start()
        defer { listener.close() }
        let cedar = try await NativeMacPeerLoopbackSocket.connect(port: listener.port)
        do {
            let juniper = try await listener.accept()
            let relay = RelayHub(linkID: linkID, cedar: cedar, juniper: juniper)
            await relay.beginReading()
            return relay
        } catch {
            cedar.close()
            throw error
        }
    }

    /// The usual-path fixture also carries opaque frames over localhost.
    /// Pausing delivery holds them after they have arrived at the other Mac.
    private func beginReading() {
        for (side, socket) in sockets {
            readers.append(Task { [weak self] in
                do {
                    while let bytes = try await socket.receive(), let frame = String(data: bytes, encoding: .utf8) {
                        guard let self else { return }
                        await self.enqueue(frame, for: side)
                    }
                } catch {
                    // Closing the pair ends its local relay stream.
                }
            })
        }
    }

    fileprivate func close() async {
        for reader in readers { reader.cancel() }
        readers.removeAll()
        queues.removeAll()
        for socket in sockets.values { await socket.close() }
    }

    private func enqueue(_ frame: String, for side: PreviewSide) {
        queues[side, default: []].append(.frame(id: UUID().uuidString, linkID: linkID, frame: frame))
    }

    func pauseDelivery() { paused = true }
    func resumeDelivery() { paused = false }
    func queuedCount() -> Int { queues.values.reduce(0) { $0 + $1.count } }
    func outboundCount() -> Int { frames.count }
    func directFrameCount() -> Int {
        frames.reduce(0) { count, frame in
            count + ((try? NativeMacPeerSessionWire.decode(frame).kind) == .direct ? 1 : 0)
        }
    }

    fileprivate func take(_ side: PreviewSide) -> [NativeDeviceLinkEvent] {
        guard !paused else { return [] }
        return queues.removeValue(forKey: side) ?? []
    }

    fileprivate func send(_ frame: String, linkID: String, from side: PreviewSide) async throws {
        guard linkID == self.linkID, let socket = sockets[side] else { throw NativeDeviceLinkRelayError.invalidResponse }
        try await socket.send(Data(frame.utf8))
        frames.append(frame)
    }

    fileprivate func acknowledge() { acknowledgements += 1 }
    fileprivate func attemptedPairing() { pairingAttempts += 1 }
}

private struct Client: NativeDeviceLinkRelaying {
    let binding: NativeDeviceLinkBinding
    let side: PreviewSide
    let hub: RelayHub
    let supportsMacPeers = true

    func receive(_ event: @escaping @Sendable (NativeDeviceLinkEvent) async throws -> Void) async throws {
        for frame in await hub.take(side) { try await event(frame) }
    }
    func links() async throws -> [NativeDeviceLinkRelayLink] {
        [NativeDeviceLinkRelayLink(linkID: hub.linkID, createdAt: .distantPast)]
    }
    func send(linkID: String, frame: String) async throws {
        try await hub.send(frame, linkID: linkID, from: side)
    }
    func acknowledge(id: String) async throws { await hub.acknowledge() }
    func offer() async throws -> NativeDeviceLinkOffer {
        await hub.attemptedPairing()
        throw NativeDeviceLinkRelayError.invalidResponse
    }
    func offerMacPeer() async throws -> NativeDeviceLinkOffer { try await offer() }
    func offers() async throws -> [NativeDeviceLinkOffer] {
        await hub.attemptedPairing()
        throw NativeDeviceLinkRelayError.invalidResponse
    }
    func macPeerOffers() async throws -> [NativeDeviceLinkOffer] { try await offers() }
    func claim(linkID: String) async throws -> NativeDeviceLinkOffer { // Unused by saved links.
        await hub.attemptedPairing()
        throw NativeDeviceLinkRelayError.invalidResponse
    }
    func confirm(linkID: String) async throws -> Bool {
        await hub.attemptedPairing()
        throw NativeDeviceLinkRelayError.invalidResponse
    }
    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey) async throws {
        await hub.attemptedPairing()
        throw NativeDeviceLinkRelayError.invalidResponse
    }
    func revoke(linkID: String) async throws { throw NativeDeviceLinkRelayError.invalidResponse }
}

/// Atomic memory stores model distinct profile and protected witness boundaries.
private struct ProfileRoot {
    let installation = UUID()
    let profile = MemoryStorage()
    let witness = MemoryStorage()
}

private final class MemoryStorage: NativeDeviceLinkSecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data?

    func load() throws -> Data? { lock.withLock { bytes } }
    func save(_ data: Data) throws { lock.withLock { bytes = data } }
    func delete() throws { lock.withLock { bytes = nil } }
    func replace(_ data: Data, expected: Data?) throws {
        try lock.withLock {
            guard bytes == expected else { throw NativeDeviceLinkStorageError.recordChanged }
            bytes = data
        }
    }
}
#endif
