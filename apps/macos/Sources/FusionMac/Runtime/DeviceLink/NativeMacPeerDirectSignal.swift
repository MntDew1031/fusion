#if DEBUG && !FUSION_RELEASE_BUILD
import CryptoKit
import Foundation

struct NativeMacPeerDirectSignal: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case ask, automaticAsk, allow, address, decline, stop
        case fallbackTicket, deliveryQuery, deliveryReceipt
        case applicationPing, applicationPong
    }

    struct Address: Codable, Equatable, Sendable {
        let host: String
        let port: UInt16

        init(host: String = "127.0.0.1", port: UInt16) {
            self.host = host
            self.port = port
        }

        var isLoopback: Bool { host == "127.0.0.1" && port != 0 }
    }

    let kind: Kind
    let requestID: UUID
    let address: Address?
    let role: NativeMacPeerWebFallbackRole?
    let value: String?

    init(_ kind: Kind, requestID: UUID, address: Address? = nil,
         role: NativeMacPeerWebFallbackRole? = nil, value: String? = nil) {
        self.kind = kind
        self.requestID = requestID
        self.address = address
        self.role = role
        self.value = value
    }

    var isValid: Bool {
        switch kind {
        case .allow, .address: address?.isLoopback == true && role == nil && value == nil
        case .ask, .automaticAsk, .decline, .stop, .applicationPing, .applicationPong: address == nil && role == nil && value == nil
        case .fallbackTicket: address == nil && role != nil && hasValue
        case .deliveryQuery, .deliveryReceipt: address == nil && role == nil && hasValue
        }
    }

    private var hasValue: Bool {
        guard let value else { return false }
        return (try? NativeDeviceLinkCrypto.decodeBase64url(value, expectedLength: 32)) != nil
    }
}

/// Negotiation is ephemeral. Its key and sequence are separate from the
/// journaled application writer, so a lost request leaves the relay usable.
enum NativeMacPeerDirectSignalWire {
    struct Message: Codable {
        let sequence: UInt64
        let sentAt: Int64
        let signal: NativeMacPeerDirectSignal
    }

    static func seal(_ message: Message, material: NativeDeviceLinkMaterial) throws -> String {
        guard message.sequence > 0, message.signal.isValid else { throw NativeMacPeerLink.Failure.unexpectedFrame }
        let plaintext = try JSONEncoder().encode(message)
        let box = try ChaChaPoly.seal(plaintext, using: key(material.sendKey, linkID: material.linkId))
        return NativeDeviceLinkCrypto.base64url(box.combined)
    }

    static func open(_ payload: String, material: NativeDeviceLinkMaterial, now: Int64) throws -> Message {
        let box = try ChaChaPoly.SealedBox(combined: NativeDeviceLinkCrypto.decodeBase64url(payload))
        let data = try ChaChaPoly.open(box, using: key(material.receiveKey, linkID: material.linkId))
        let message = try JSONDecoder().decode(Message.self, from: data)
        guard message.sequence > 0, message.signal.isValid,
              message.sentAt >= now - 30_000, message.sentAt <= now + 5_000 else {
            throw NativeMacPeerLink.Failure.unexpectedFrame
        }
        return message
    }

    private static func key(_ key: Data, linkID: String) -> SymmetricKey {
        NativeDeviceLinkCrypto.key(root: SymmetricKey(data: key), transcript: Data(linkID.utf8),
                                   role: "mac-peer-direct-negotiation-v1")
    }
}
#endif
