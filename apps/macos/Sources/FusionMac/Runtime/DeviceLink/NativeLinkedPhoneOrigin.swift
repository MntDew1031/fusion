import Foundation
import FusionCore

/// Local journal metadata. It takes part in the same durable write as the
/// visible message and is never put in ordinary chat records or exports.
struct NativeLinkedPhoneOrigin: Codable, Equatable, Sendable {
    struct Scope: Codable, Equatable, Sendable {
        let ownerID: LocalProfileID
        let issuer: String
        let accountBinding: String
        let linkID: String
    }

    let scope: Scope
    let threadID: UUID
    let runID: String

    func validate(ownerID: LocalProfileID, threadID: UUID) throws {
        guard scope.ownerID == ownerID, self.threadID == threadID,
              NativeDeviceLinkWire.isUUIDv4(runID) else { throw NativeChatLibraryError.invalidMessage }
        try NativeDeviceLinkCrypto.validate(origin: scope.issuer, accountBinding: scope.accountBinding,
                                            offerId: scope.linkID)
    }
}
