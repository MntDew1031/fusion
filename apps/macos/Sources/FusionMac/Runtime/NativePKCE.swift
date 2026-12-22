import CryptoKit
import Foundation
import FusionCore
import Security

enum NativePKCE {
    static func challenge(for verifier: String) throws -> String {
        guard NativeAuthValidation.isVerifier(verifier) else { throw NativeIdentityError.invalidSecret }
        return base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func makeAttempt(issuer: NativeIssuer, consentScope: NativeHostedConsentScope? = nil,
                            consentScopes: Set<NativeHostedConsentScope> = [], installationID: UUID? = nil) throws -> NativeAuthAttempt {
        let verifier = try randomValue()
        return try NativeAuthAttempt(issuer: issuer, state: randomValue(), codeVerifier: verifier,
                                     codeChallenge: challenge(for: verifier), consentScope: consentScope, consentScopes: consentScopes, installationID: installationID)
    }

    private static func randomValue() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw NativeIdentityError.invalidSecret }
        return base64URL(Data(bytes))
    }
    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
