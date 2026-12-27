import CryptoKit
import Foundation
import FusionCore

/// Fixed IDs for this computer and its projects on linked devices. They are derived from the install
/// identity and never stored, so an older version of the app cannot lose or change them.
struct NativeLinkedLibraryIDs: Equatable, Sendable {
    let hostID: String
    private let projectSecret: SymmetricKey

    /// `installIdentity` is the private key that this Mac already keeps in its protected link storage.
    init(installIdentity: Data) throws {
        let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: installIdentity)
        hostID = Self.text(SHA256.hash(data: Data("fusion-linked-host-v1\0".utf8) + key.publicKey.rawRepresentation))
        projectSecret = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: installIdentity),
                                               info: Data("fusion-linked-project-v1".utf8), outputByteCount: 32)
    }

    /// The project's own key is a plain hash of its path. It must not leave this Mac, because someone
    /// could test guessed paths against it. This value cannot be tested without the secret.
    func projectID(_ project: NativeChatProjectReference, profile: LocalProfileID) -> String {
        let input = Data("\(profile.rawValue.uuidString.lowercased())\0\(project.key)".utf8)
        return Self.text(HMAC<SHA256>.authenticationCode(for: input, using: projectSecret))
    }

    private static func text(_ digest: some Sequence<UInt8>) -> String {
        NativeDeviceLinkCrypto.base64url(Data(digest))
    }
}
