#if DEBUG && !FUSION_RELEASE_BUILD
import CryptoKit
import Foundation

/// A disposable route for one already authenticated Mac peer session.
/// The owner still seals, opens and sequences every application frame.
@MainActor final class NativeMacPeerDirectRoute {
    enum Failure: Error { case unavailable, unconfirmed, invalidPacket }

    private enum Packet: UInt8 { case frame = 1, receipt = 2 }
    private enum Receipt {
        case sending(Data)
        case waiting(Data, CheckedContinuation<Void, any Error>)
        case received
    }

    private let socket: NativeMacPeerLoopbackSocket
    private let material: NativeDeviceLinkMaterial
    private let consentContext: Data
    private let localHello: Data
    private let peerHello: Data
    private var receipt: Receipt?

    var isOpen: Bool { socket.isOpen }

    private init(socket: NativeMacPeerLoopbackSocket, material: NativeDeviceLinkMaterial,
                 consentContext: Data, localHello: Data, peerHello: Data) {
        self.socket = socket
        self.material = material
        self.consentContext = consentContext
        self.localHello = localHello
        self.peerHello = peerHello
    }

    deinit { Task { @MainActor [socket] in socket.close() } }

    static func authenticate(_ socket: NativeMacPeerLoopbackSocket, material: NativeDeviceLinkMaterial,
                             nextSend: UInt64, nextReceive: UInt64,
                             consentContext: Data) async throws -> NativeMacPeerDirectRoute {
        let timeout = deadline(for: socket)
        defer { timeout.cancel() }
        let send = withUnsafeBytes(of: nextSend.bigEndian) { Data($0) }
        let receive = withUnsafeBytes(of: nextReceive.bigEndian) { Data($0) }
        let hello = try NativeDeviceLinkCrypto.randomBytes(count: 32) + send + receive
        try await socket.send(hello)
        // Both owners must have drained the relay before switching routes.
        guard let peer = try await socket.receive(), peer.count == 48,
              peer.dropFirst(32).elementsEqual(receive + send) else { throw Failure.unconfirmed }
        let route = NativeMacPeerDirectRoute(socket: socket, material: material, consentContext: consentContext,
                                             localHello: hello, peerHello: peer)
        let role = "mac-peer-direct-consent-v1"
        try await socket.send(route.proof(role: role))
        guard let proof = try await socket.receive(), route.verifies(proof, role: role) else {
            throw Failure.unconfirmed
        }
        return route
    }

    func start(deliver: @escaping @MainActor (String) throws -> Void, closed: @escaping @MainActor () -> Void) {
        Task { [weak self, socket] in
            defer {
                socket.close()
                self?.close()
                closed()
            }
            do {
                while let packet = try await socket.receive(), socket.isOpen, let self {
                    try await consume(packet, deliver: deliver)
                }
            } catch {
                // An invalid packet or a closed socket ends this route. The
                // owner settles any outstanding write through its saved journal.
            }
        }
    }

    func send(_ frame: String) async throws {
        // Distinguish an unopened write from an ambiguous interrupted write.
        // The owner may retry either only under the same confirmed session.
        guard socket.isOpen else { throw Failure.unavailable }
        let bytes = Data(frame.utf8)
        receipt = .sending(NativeDeviceLinkCrypto.hash(bytes))
        let timeout = Self.deadline(for: socket)
        defer {
            timeout.cancel()
            receipt = nil
        }
        do {
            try await socket.send(Data([Packet.frame.rawValue]) + bytes)
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    switch receipt {
                    case .received:
                        continuation.resume()
                    case .sending(let digest) where socket.isOpen:
                        receipt = .waiting(digest, continuation)
                    default:
                        continuation.resume(throwing: NativeMacPeerRecoveryFailure.interruptedSend)
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.close() }
            }
        } catch {
            close()
            throw NativeMacPeerRecoveryFailure.interruptedSend
        }
    }

    func close() {
        socket.close()
        if case .waiting(_, let continuation) = receipt {
            receipt = nil
            continuation.resume(throwing: NativeMacPeerRecoveryFailure.interruptedSend)
        }
    }

    private func consume(_ packet: Data, deliver: (String) throws -> Void) async throws {
        let body = Data(packet.dropFirst())
        let role = "mac-peer-direct-receipt-v1"
        switch packet.first.flatMap(Packet.init(rawValue:)) {
        case .frame:
            guard let frame = String(data: body, encoding: .utf8) else { throw Failure.invalidPacket }
            try deliver(frame)
            let tag = proof(role: role, digest: NativeDeviceLinkCrypto.hash(body))
            try await socket.send(Data([Packet.receipt.rawValue]) + tag)
        case .receipt:
            switch receipt {
            case .sending(let digest) where verifies(body, role: role, digest: digest):
                receipt = .received
            case .waiting(let digest, let continuation) where verifies(body, role: role, digest: digest):
                receipt = .received
                continuation.resume()
            default:
                throw Failure.invalidPacket
            }
        case nil:
            throw Failure.invalidPacket
        }
    }

    private func proof(role: String, digest: Data = Data()) -> Data {
        NativeDeviceLinkCrypto.proof(root: SymmetricKey(data: material.sendKey),
            transcript: NativeDeviceLinkCrypto.framed([consentContext, localHello, peerHello, digest]), role: role)
    }

    private func verifies(_ mac: Data, role: String, digest: Data = Data()) -> Bool {
        mac.count == 32 && NativeDeviceLinkCrypto.verify(mac, root: SymmetricKey(data: material.receiveKey),
            transcript: NativeDeviceLinkCrypto.framed([consentContext, peerHello, localHello, digest]), role: role)
    }

    private static func deadline(for socket: NativeMacPeerLoopbackSocket) -> Task<Void, Never> {
        Task {
            do { try await Task.sleep(for: .seconds(3)) }
            catch { return }
            socket.close()
        }
    }
}
#endif
