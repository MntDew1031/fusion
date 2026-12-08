import CoreFoundation
import Foundation
import Security

/// Created only after signature and claim verification; retain with its credential owner.
struct NativeChatGPTVerifiedIDToken: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let identity: NativeChatGPTAccountIdentity
    let audiences: [String]
    let issuedAt: Date
    let authenticationTime: Date?
    let nonce: String
    var description: String { "NativeChatGPTVerifiedIDToken([redacted])" }
    var debugDescription: String { description }

    fileprivate init(identity: NativeChatGPTAccountIdentity, audiences: [String], issuedAt: Date,
                     authenticationTime: Date?, nonce: String) {
        self.identity = identity; self.audiences = audiences; self.issuedAt = issuedAt
        self.authenticationTime = authenticationTime; self.nonce = nonce
    }
}

/// Offline JWS verification. RS256 is a local supported subset, not an issuer-algorithm claim.
enum NativeChatGPTTokenValidation {
    static func verify(_ idToken: String, jwks: Data, clientID: String, nonce: String?,
                       now: Date = Date(), expectedIdentity: NativeChatGPTAccountIdentity? = nil) throws -> NativeChatGPTAccountIdentity {
        guard let nonce else { throw NativeChatGPTAuthorizationError.invalidIdentity }
        return try verifyClaims(idToken, jwks: jwks, clientID: clientID, nonce: nonce,
                                now: now, expectedIdentity: expectedIdentity).identity
    }

    static func verifyClaims(_ idToken: String, jwks: Data, clientID: String, nonce: String,
                             now: Date = Date(), expectedIdentity: NativeChatGPTAccountIdentity? = nil) throws -> NativeChatGPTVerifiedIDToken {
        do {
            return try verifyIdentity(idToken, jwks: jwks, clientID: clientID, nonce: nonce,
                                      now: now, expectedIdentity: expectedIdentity)
        } catch let error as NativeChatGPTAuthorizationError {
            throw error
        } catch {
            throw NativeChatGPTAuthorizationError.invalidIdentity
        }
    }

    static func verifyRefresh(_ idToken: String, jwks: Data, original: NativeChatGPTVerifiedIDToken,
                              refreshStartedAt: Date, now: Date = Date()) throws -> NativeChatGPTVerifiedIDToken {
        do {
            return try verifyIdentity(idToken, jwks: jwks, clientID: original.identity.clientID,
                                      nonce: original.nonce, now: now, expectedIdentity: original.identity,
                                      original: original, refreshStartedAt: refreshStartedAt)
        } catch let error as NativeChatGPTAuthorizationError {
            throw error
        } catch {
            throw NativeChatGPTAuthorizationError.invalidIdentity
        }
    }

    private static func verifyIdentity(_ token: String, jwks: Data, clientID: String, nonce: String,
                                       now: Date, expectedIdentity: NativeChatGPTAccountIdentity?,
                                       original: NativeChatGPTVerifiedIDToken? = nil,
                                       refreshStartedAt: Date? = nil) throws -> NativeChatGPTVerifiedIDToken {
        let invalid = NativeChatGPTAuthorizationError.invalidIdentity
        guard token.utf8.count <= 32_768, jwks.count <= 65_536,
              NativeChatGPTAccountIdentity.valid(clientID, maximum: 256), clientID != "dynamic_agent_client",
              NativeChatGPTAccountIdentity.valid(nonce, maximum: 256), now.timeIntervalSince1970.isFinite else { throw invalid }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let headerData = decode(String(parts[0])), let payloadData = decode(String(parts[1])),
              let signature = decode(String(parts[2])), headerData.count <= 4096 else { throw invalid }
        let header = try object(headerData)
        guard let algorithm = header["alg"] as? String else { throw invalid }
        guard algorithm == "RS256" else { throw NativeChatGPTAuthorizationError.unsupportedAlgorithm }
        guard header["crit"] == nil, header["b64"] == nil, header["jku"] == nil, header["jwk"] == nil,
              header["x5u"] == nil, header["x5c"] == nil,
              header["typ"] == nil || header["typ"] as? String == "JWT",
              let kid = header["kid"] as? String, NativeChatGPTAccountIdentity.valid(kid, maximum: 256) else { throw invalid }
        let document = try object(jwks)
        guard let keys = document["keys"] as? [[String: Any]], (1...32).contains(keys.count) else { throw invalid }
        let matching = keys.filter { ($0["kid"] as? String)?.utf8.elementsEqual(kid.utf8) == true }
        guard matching.count == 1, let key = matching.first, key["kty"] as? String == "RSA",
              key["alg"] == nil || key["alg"] as? String == "RS256",
              key["use"] == nil || key["use"] as? String == "sig",
              key["key_ops"] == nil || (key["key_ops"] as? [String]) == ["verify"],
              let modulus = key["n"] as? String, let exponent = key["e"] as? String,
              let n = decode(modulus), let e = decode(exponent), (256...512).contains(n.count),
              let first = n.first, first != 0, (1...4).contains(e.count), e.first != 0,
              e.last.map({ $0 & 1 == 1 }) == true else { throw invalid }
        let exponentValue = e.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        let bits = n.count * 8 - first.leadingZeroBitCount
        guard (2048...4096).contains(bits), exponentValue >= 3, signature.count == n.count else { throw invalid }
        let der = sequence(integer(n) + integer(e))
        guard let publicKey = SecKeyCreateWithData(der as CFData, [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits: bits
        ] as CFDictionary, nil), SecKeyIsAlgorithmSupported(publicKey, .verify, .rsaSignatureMessagePKCS1v15SHA256),
              SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256,
                                    Data((String(parts[0]) + "." + String(parts[1])).utf8) as CFData,
                                    signature as CFData, nil) else { throw invalid }
        let claims = try object(payloadData)
        guard claims["iss"] as? String == NativeChatGPTAuthorizationAttempt.issuer,
              let subject = claims["sub"] as? String, let expiry = numericDate(claims["exp"]),
              let issued = numericDate(claims["iat"]), expiry > issued,
              expiry > now.timeIntervalSince1970 - 5, issued <= now.timeIntervalSince1970 + 5 else { throw invalid }
        let audiences: [String]
        if let audience = claims["aud"] as? String { audiences = [audience] }
        else if let values = claims["aud"] as? [String], !values.isEmpty, values.count <= 16,
                Set(values.map { Data($0.utf8) }).count == values.count { audiences = values }
        else { throw invalid }
        guard audiences.contains(where: { $0.utf8.elementsEqual(clientID.utf8) }) else { throw invalid }
        if audiences.count > 1 || claims["azp"] != nil {
            guard let authorizedParty = claims["azp"] as? String,
                  authorizedParty.utf8.elementsEqual(clientID.utf8) else { throw invalid }
        }
        if let raw = claims["nbf"] {
            guard let notBefore = numericDate(raw), notBefore <= now.timeIntervalSince1970 + 5 else { throw invalid }
        }
        let identity = try NativeChatGPTAccountIdentity(clientID: clientID, subject: subject)
        guard expectedIdentity == nil || expectedIdentity == identity else { throw invalid }
        var authenticationTime: Date?
        if let raw = claims["auth_time"] {
            guard let authenticated = numericDate(raw), authenticated <= issued,
                  authenticated <= now.timeIntervalSince1970 + 5 else { throw invalid }
            authenticationTime = Date(timeIntervalSince1970: authenticated)
        }
        if let original {
            guard let refreshStartedAt, refreshStartedAt.timeIntervalSince1970.isFinite,
                  refreshStartedAt <= now.addingTimeInterval(5),
                  issued >= original.issuedAt.timeIntervalSince1970,
                  issued >= refreshStartedAt.timeIntervalSince1970 - 5,
                  Set(audiences.map { Data($0.utf8) }) == Set(original.audiences.map { Data($0.utf8) }) else { throw invalid }
            if claims["nonce"] != nil {
                guard let returnedNonce = claims["nonce"] as? String,
                      returnedNonce.utf8.elementsEqual(original.nonce.utf8) else { throw invalid }
            }
            if claims["auth_time"] != nil {
                guard authenticationTime == original.authenticationTime else { throw invalid }
            }
            // Omitted refresh claims retain the original binding for later rotations.
            authenticationTime = original.authenticationTime
        } else {
            guard let returnedNonce = claims["nonce"] as? String,
                  returnedNonce.utf8.elementsEqual(nonce.utf8) else { throw invalid }
        }
        return NativeChatGPTVerifiedIDToken(identity: identity, audiences: audiences,
            issuedAt: Date(timeIntervalSince1970: issued), authenticationTime: authenticationTime, nonce: nonce)
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        try NativeCodexJSONStructure.validate(data)
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NativeChatGPTAuthorizationError.invalidIdentity
        }
        return value
    }
    private static func numericDate(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0,
              number.doubleValue.rounded(.towardZero) == number.doubleValue else { return nil }
        return number.doubleValue
    }
    private static func decode(_ value: String) -> Data? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }),
              value.utf8.count % 4 != 1 else { return nil }
        let padded = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") +
            String(repeating: "=", count: (4 - value.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: padded), encode(data) == value else { return nil }
        return data
    }
    private static func encode(_ value: Data) -> String {
        value.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    private static func integer(_ value: Data) -> Data {
        let content = value.first.map { $0 & 0x80 != 0 } == true ? Data([0]) + value : value
        return Data([0x02]) + length(content.count) + content
    }
    private static func sequence(_ value: Data) -> Data { Data([0x30]) + length(value.count) + value }
    private static func length(_ count: Int) -> Data {
        if count < 128 { return Data([UInt8(count)]) }
        if count <= 255 { return Data([0x81, UInt8(count)]) }
        return Data([0x82, UInt8(count >> 8), UInt8(count & 255)])
    }
}
