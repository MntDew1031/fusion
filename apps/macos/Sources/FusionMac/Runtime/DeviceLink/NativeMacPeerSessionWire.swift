#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import CryptoKit
import Foundation

/// Control frames use the pairing keys only for authentication. The existing
/// traffic envelope receives distinct CryptoKit-derived keys for each session.
enum NativeMacPeerSessionWire {
    struct Epoch: Codable, Equatable {
        let generation: UInt64
        let challenge: String

        var isValid: Bool {
            generation > 0 && (try? NativeDeviceLinkCrypto.decodeBase64url(challenge, expectedLength: 32)) != nil
        }
    }

    enum Kind: String, Codable {
        case hello, ready, data
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        case direct
        #endif
    }

    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    private static let directTag = Data([2, 0, 0])

    static func isDirectSignal(_ raw: String) -> Bool {
        raw.hasPrefix(NativeDeviceLinkCrypto.base64url(directTag))
    }
    #endif

    struct Frame: Codable {
        let version: Int
        let kind: Kind
        let from: Epoch
        let to: Epoch?
        let payload: String?

        func encode() throws -> String {
            guard kind == .data else {
                let bytes = try JSONEncoder().encode(self)
                #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
                if kind == .direct { return NativeDeviceLinkCrypto.base64url(directTag + bytes) }
                #endif
                return NativeDeviceLinkCrypto.base64url(bytes)
            }
            guard let to, let payload else { throw NativeMacPeerRecoveryFailure.damaged }
            // Keep the existing relay's byte ceiling. Only the complete frame is base64 encoded.
            let sealed = try NativeDeviceLinkCrypto.decodeBase64url(payload)
            let bytes = try Data([1]) + epochBytes(from) + epochBytes(to) + sealed
            guard bytes.count <= 72 * 1_024 else { throw NativeDeviceLinkWireError.invalidEnvelope }
            return NativeDeviceLinkCrypto.base64url(bytes)
        }
    }

    static func decode(_ raw: String) throws -> Frame {
        let bytes = try NativeDeviceLinkCrypto.decodeBase64url(raw)
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        if bytes.starts(with: directTag) {
            guard bytes.count <= 1_024 else { throw NativeMacPeerRecoveryFailure.damaged }
            let frame = try JSONDecoder().decode(Frame.self, from: Data(bytes.dropFirst(directTag.count)))
            guard frame.version == 1, frame.kind == .direct, frame.from.isValid, frame.to?.isValid == true,
                  frame.payload != nil else { throw NativeMacPeerRecoveryFailure.damaged }
            return frame
        }
        #endif
        if bytes.first == 1 {
            guard bytes.count > 81 + 16 else { throw NativeMacPeerRecoveryFailure.damaged }
            let from = readEpoch(bytes.dropFirst().prefix(40))
            let to = readEpoch(bytes.dropFirst(41).prefix(40))
            guard from.isValid, to.isValid else { throw NativeMacPeerRecoveryFailure.damaged }
            return Frame(version: 1, kind: .data, from: from, to: to,
                         payload: NativeDeviceLinkCrypto.base64url(Data(bytes.dropFirst(81))))
        }
        guard bytes.count <= 1_024 else { throw NativeMacPeerRecoveryFailure.damaged }
        let frame = try JSONDecoder().decode(Frame.self, from: bytes)
        guard frame.version == 1, frame.kind == .hello || frame.kind == .ready,
              frame.from.isValid, frame.to?.isValid != false,
              frame.payload != nil, (frame.kind == .hello) == (frame.to == nil) else {
            throw NativeMacPeerRecoveryFailure.damaged
        }
        return frame
    }

    private static func epochBytes(_ epoch: Epoch) throws -> Data {
        let number = withUnsafeBytes(of: epoch.generation.bigEndian) { Data($0) }
        return try number + NativeDeviceLinkCrypto.decodeBase64url(epoch.challenge, expectedLength: 32)
    }

    private static func readEpoch(_ bytes: Data) -> Epoch {
        let generation = bytes.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return Epoch(generation: generation, challenge: NativeDeviceLinkCrypto.base64url(Data(bytes.dropFirst(8))))
    }

    static func control(_ kind: Kind, from: Epoch, to: Epoch?, paired: NativeDeviceLinkMaterial) throws -> String {
        precondition(kind == .hello || kind == .ready)
        let transcript = context(from, to, paired, sending: true)
        let tag = NativeDeviceLinkCrypto.proof(root: SymmetricKey(data: paired.sendKey), transcript: transcript,
                                              role: "mac-peer-control-v1/" + kind.rawValue)
        return try Frame(version: 1, kind: kind, from: from, to: to,
                         payload: NativeDeviceLinkCrypto.base64url(tag)).encode()
    }

    static func authenticate(_ frame: Frame, paired: NativeDeviceLinkMaterial) throws {
        guard frame.kind == .hello || frame.kind == .ready, let payload = frame.payload,
              let tag = try? NativeDeviceLinkCrypto.decodeBase64url(payload, expectedLength: 32),
              NativeDeviceLinkCrypto.verify(tag, root: SymmetricKey(data: paired.receiveKey),
                transcript: context(frame.from, frame.to, paired, sending: false),
                role: "mac-peer-control-v1/" + frame.kind.rawValue) else {
            throw NativeMacPeerRecoveryFailure.damaged
        }
    }

    static func traffic(local: Epoch, remote: Epoch, paired: NativeDeviceLinkMaterial) -> NativeDeviceLinkMaterial {
        let send = NativeDeviceLinkCrypto.key(root: SymmetricKey(data: paired.sendKey),
            transcript: context(local, remote, paired, sending: true), role: "mac-peer-traffic-v1")
        let receive = NativeDeviceLinkCrypto.key(root: SymmetricKey(data: paired.receiveKey),
            transcript: context(remote, local, paired, sending: false), role: "mac-peer-traffic-v1")
        return NativeDeviceLinkMaterial(origin: paired.origin, accountBinding: paired.accountBinding, linkId: paired.linkId,
            localPublicKey: paired.localPublicKey, peerPublicKey: paired.peerPublicKey,
            sendKey: send.withUnsafeBytes { Data($0) }, receiveKey: receive.withUnsafeBytes { Data($0) })
    }

    private static func context(_ from: Epoch, _ to: Epoch?, _ paired: NativeDeviceLinkMaterial,
                                sending: Bool) -> Data {
        let sender = sending ? paired.localPublicKey : paired.peerPublicKey
        let receiver = sending ? paired.peerPublicKey : paired.localPublicKey
        return NativeDeviceLinkCrypto.framed([
            paired.origin, paired.accountBinding, paired.linkId, sender, receiver,
            String(from.generation), from.challenge, to.map { String($0.generation) } ?? "", to?.challenge ?? "",
        ].map(NativeDeviceLinkCrypto.utf8))
    }
}
#endif
