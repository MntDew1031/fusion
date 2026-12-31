#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import CryptoKit
import Foundation

/// Protects the nearby relay's control packets after the saved pair has proved
/// its fresh challenges. Existing application frames retain their own keys,
/// counters and delivery receipts inside this transport.
@MainActor
final class NativeMacPeerBootstrapChannel {
    private let outgoing: SymmetricKey
    private let incoming: SymmetricKey
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    init(material: NativeDeviceLinkMaterial, context: Data, local: Data, remote: Data) {
        let role = "mac-peer-bootstrap-packet-v1"
        outgoing = NativeDeviceLinkCrypto.key(root: SymmetricKey(data: material.sendKey),
            transcript: NativeDeviceLinkCrypto.framed([context, local, remote]), role: role)
        incoming = NativeDeviceLinkCrypto.key(root: SymmetricKey(data: material.receiveKey),
            transcript: NativeDeviceLinkCrypto.framed([context, remote, local]), role: role)
    }

    func seal(_ bytes: Data) throws -> Data {
        guard sent < UInt64.max else { throw NativeMacPeerDirectRoute.Failure.invalidPacket }
        let box = try ChaChaPoly.seal(bytes, using: outgoing, authenticating: Self.sequence(sent))
        sent += 1
        return box.combined
    }

    func open(_ frame: Data) throws -> Data {
        guard received < UInt64.max else { throw NativeMacPeerDirectRoute.Failure.invalidPacket }
        let bytes = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: frame), using: incoming,
                                        authenticating: Self.sequence(received))
        received += 1
        return bytes
    }

    private static func sequence(_ value: UInt64) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}
#endif
