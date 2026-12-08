import Foundation
import Security
import XCTest
@testable import FusionMac

final class NativeChatGPTTokenValidationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let nonce = "fixture-nonce"

    func testSignedIdentityMustMatchTheSelectedRegistration() throws {
        let fixture = try NativeChatGPTSigningFixture()
        let token = try fixture.token(claims())
        let expected = try NativeChatGPTAccountIdentity(clientID: "oaiapp_fixture", subject: "user-A")
        XCTAssertEqual(try verify(token, fixture: fixture), expected)
        XCTAssertEqual(try NativeChatGPTTokenValidation.verify(token, jwks: fixture.jwks, clientID: expected.clientID,
            nonce: nonce, now: now, expectedIdentity: expected), expected)
        let other = try NativeChatGPTAccountIdentity(clientID: "oaiapp_fixture", subject: "user-B")
        XCTAssertThrowsError(try NativeChatGPTTokenValidation.verify(token, jwks: fixture.jwks, clientID: other.clientID,
            nonce: nonce, now: now, expectedIdentity: other))
        XCTAssertThrowsError(try NativeChatGPTTokenValidation.verify(token, jwks: fixture.jwks, clientID: expected.clientID,
            nonce: nil, now: now, expectedIdentity: expected))
    }

    func testSignedWrongClaimsAndInvalidNumericDatesAreRejected() throws {
        let fixture = try NativeChatGPTSigningFixture()
        let changes: [(String, Any)] = [
            ("iss", "https://wrong.example"), ("aud", "oaiapp_other"), ("nonce", "wrong"),
            ("exp", now.timeIntervalSince1970 - 6), ("exp", true), ("exp", 1.5),
            ("iat", now.timeIntervalSince1970 + 6), ("nbf", now.timeIntervalSince1970 + 6),
            ("sub", ""), ("aud", ["oaiapp_fixture", "another-client"])
        ]
        for (name, value) in changes {
            var body = claims(); body[name] = value
            XCTAssertThrowsError(try verify(fixture.token(body), fixture: fixture), name)
        }
        for name in ["sub", "exp", "iat", "nonce", "aud"] {
            var body = claims(); body.removeValue(forKey: name)
            XCTAssertThrowsError(try verify(fixture.token(body), fixture: fixture), name)
        }
    }

    func testTamperedSignaturePayloadUnknownKeyAndAlgorithmAreRejected() throws {
        let fixture = try NativeChatGPTSigningFixture(), other = try NativeChatGPTSigningFixture()
        let token = try fixture.token(claims())
        XCTAssertThrowsError(try verify(token, fixture: other))
        var pieces = token.split(separator: ".").map(String.init)
        var changed = claims(); changed["sub"] = "attacker"
        pieces[1] = NativeChatGPTSigningFixture.encode(try JSONSerialization.data(withJSONObject: changed))
        XCTAssertThrowsError(try verify(pieces.joined(separator: "."), fixture: fixture))
        let headers: [[String: Any]] = [
            ["alg": "none", "kid": "fixture"], ["alg": "HS256", "kid": "fixture"],
            ["alg": "RS256", "kid": "unknown"], ["alg": "RS256", "kid": "fixture", "crit": ["custom"]],
            ["alg": "RS256", "kid": "fixture", "jku": "https://wrong.example/keys"]
        ]
        for header in headers {
            XCTAssertThrowsError(try verify(fixture.token(claims(), header: header), fixture: fixture))
        }
        XCTAssertThrowsError(try verify(token + ".extra", fixture: fixture))
    }

    func testDuplicateClaimOrKeyAndMalformedJWKFailClosed() throws {
        let fixture = try NativeChatGPTSigningFixture()
        let json = String(data: try JSONSerialization.data(withJSONObject: claims(), options: [.sortedKeys]), encoding: .utf8)!
        let duplicate = "{\"sub\":\"user-A\"," + json.dropFirst()
        XCTAssertThrowsError(try verify(fixture.token(payload: Data(duplicate.utf8)), fixture: fixture))
        let token = try fixture.token(claims())
        let duplicateKeys = try JSONSerialization.data(withJSONObject: ["keys": [fixture.jwk, fixture.jwk]])
        XCTAssertThrowsError(try NativeChatGPTTokenValidation.verify(token, jwks: duplicateKeys, clientID: "oaiapp_fixture", nonce: nonce, now: now))
        for (name, value) in [("use", "enc"), ("kty", "oct"), ("e", "AA"), ("n", "AQ")] {
            var key = fixture.jwk; key[name] = value
            let jwks = try JSONSerialization.data(withJSONObject: ["keys": [key]])
            XCTAssertThrowsError(try NativeChatGPTTokenValidation.verify(token, jwks: jwks, clientID: "oaiapp_fixture", nonce: nonce, now: now))
        }
    }

    func testMultipleAudiencesRequireMatchingAuthorizedParty() throws {
        let fixture = try NativeChatGPTSigningFixture()
        var body = claims(); body["aud"] = ["oaiapp_fixture", "another-client"]
        body["azp"] = "oaiapp_fixture"
        XCTAssertEqual(try verify(fixture.token(body), fixture: fixture).subject, "user-A")
        body["azp"] = "another-client"
        XCTAssertThrowsError(try verify(fixture.token(body), fixture: fixture))
    }

    func testInitialAuthenticationTimeMustBeValidAndIsRetained() throws {
        let fixture = try NativeChatGPTSigningFixture()
        var body = claims(); body["auth_time"] = now.timeIntervalSince1970 - 100
        let original = try NativeChatGPTTokenValidation.verifyClaims(fixture.token(body), jwks: fixture.jwks,
            clientID: "oaiapp_fixture", nonce: nonce, now: now)
        XCTAssertEqual(original.authenticationTime, now.addingTimeInterval(-100))
        XCTAssertEqual(original.issuedAt, now.addingTimeInterval(-10))
        XCTAssertEqual(original.audiences, ["oaiapp_fixture"])
        XCTAssertFalse(String(reflecting: original).contains(nonce))
        let invalidValues: [Any] = [true, -1, 1.5, now.timeIntervalSince1970, "invalid"]
        for invalid in invalidValues {
            body["auth_time"] = invalid
            XCTAssertThrowsError(try NativeChatGPTTokenValidation.verifyClaims(fixture.token(body), jwks: fixture.jwks,
                clientID: "oaiapp_fixture", nonce: nonce, now: now))
        }
    }

    func testRefreshMayOmitNonceAndAuthenticationTimeWithoutLosingTheirBinding() throws {
        let fixture = try NativeChatGPTSigningFixture()
        var body = claims(); body["auth_time"] = now.timeIntervalSince1970 - 100
        let original = try NativeChatGPTTokenValidation.verifyClaims(fixture.token(body), jwks: fixture.jwks,
            clientID: "oaiapp_fixture", nonce: nonce, now: now)
        body.removeValue(forKey: "nonce"); body.removeValue(forKey: "auth_time")
        body["iat"] = now.timeIntervalSince1970
        let first = try NativeChatGPTTokenValidation.verifyRefresh(fixture.token(body), jwks: fixture.jwks,
            original: original, refreshStartedAt: now, now: now)
        XCTAssertEqual(first.identity, original.identity)
        XCTAssertEqual(first.nonce, original.nonce)
        XCTAssertEqual(first.authenticationTime, original.authenticationTime)
        body["iat"] = now.timeIntervalSince1970 + 30
        body["auth_time"] = now.timeIntervalSince1970 - 100
        body["nonce"] = nonce
        let second = try NativeChatGPTTokenValidation.verifyRefresh(fixture.token(body), jwks: fixture.jwks,
            original: first, refreshStartedAt: now.addingTimeInterval(30), now: now.addingTimeInterval(30))
        XCTAssertEqual(second.authenticationTime, original.authenticationTime)
        XCTAssertEqual(second.nonce, original.nonce)
    }

    func testRefreshRejectsChangedIdentityAudienceNonceAuthTimeAndStaleIssueTime() throws {
        let fixture = try NativeChatGPTSigningFixture()
        var initial = claims(); initial["auth_time"] = now.timeIntervalSince1970 - 100
        let original = try NativeChatGPTTokenValidation.verifyClaims(fixture.token(initial), jwks: fixture.jwks,
            clientID: "oaiapp_fixture", nonce: nonce, now: now)
        var refreshed = initial; refreshed["iat"] = now.timeIntervalSince1970
        let variants: [(String, Any)] = [
            ("sub", "user-B"), ("iss", "https://wrong.example"), ("aud", "oaiapp_other"),
            ("nonce", "wrong"), ("nonce", NSNull()), ("auth_time", now.timeIntervalSince1970 - 90),
            ("auth_time", NSNull()), ("iat", now.timeIntervalSince1970 - 20),
            ("iat", now.timeIntervalSince1970 - 6), ("exp", now.timeIntervalSince1970 - 1)
        ]
        for (name, value) in variants {
            var body = refreshed; body[name] = value
            XCTAssertThrowsError(try NativeChatGPTTokenValidation.verifyRefresh(fixture.token(body), jwks: fixture.jwks,
                original: original, refreshStartedAt: now, now: now), name)
        }
        let otherKey = try NativeChatGPTSigningFixture()
        XCTAssertThrowsError(try NativeChatGPTTokenValidation.verifyRefresh(otherKey.token(refreshed), jwks: fixture.jwks,
            original: original, refreshStartedAt: now, now: now))
        let noAuthenticationTime = try NativeChatGPTTokenValidation.verifyClaims(fixture.token(claims()), jwks: fixture.jwks,
            clientID: "oaiapp_fixture", nonce: nonce, now: now)
        XCTAssertThrowsError(try NativeChatGPTTokenValidation.verifyRefresh(fixture.token(refreshed), jwks: fixture.jwks,
            original: noAuthenticationTime, refreshStartedAt: now, now: now))
    }

    func testRefreshAudienceSetMayReorderButCannotAddOrRemoveRecipients() throws {
        let fixture = try NativeChatGPTSigningFixture()
        var body = claims(); body["aud"] = ["oaiapp_fixture", "other-audience"]; body["azp"] = "oaiapp_fixture"
        let original = try NativeChatGPTTokenValidation.verifyClaims(fixture.token(body), jwks: fixture.jwks,
            clientID: "oaiapp_fixture", nonce: nonce, now: now)
        body["iat"] = now.timeIntervalSince1970; body["aud"] = ["other-audience", "oaiapp_fixture"]
        body.removeValue(forKey: "nonce")
        XCTAssertEqual(try NativeChatGPTTokenValidation.verifyRefresh(fixture.token(body), jwks: fixture.jwks,
            original: original, refreshStartedAt: now, now: now).identity, original.identity)
        for audience in [["oaiapp_fixture"], ["oaiapp_fixture", "other-audience", "new-audience"]] {
            body["aud"] = audience
            XCTAssertThrowsError(try NativeChatGPTTokenValidation.verifyRefresh(fixture.token(body), jwks: fixture.jwks,
                original: original, refreshStartedAt: now, now: now))
        }
    }

    private func claims() -> [String: Any] {
        ["iss": "https://auth.openai.com", "sub": "user-A", "aud": "oaiapp_fixture", "nonce": nonce,
         "iat": now.timeIntervalSince1970 - 10, "exp": now.timeIntervalSince1970 + 3600]
    }
    private func verify(_ token: String, fixture: NativeChatGPTSigningFixture) throws -> NativeChatGPTAccountIdentity {
        try NativeChatGPTTokenValidation.verify(token, jwks: fixture.jwks, clientID: "oaiapp_fixture", nonce: nonce, now: now)
    }
}

/// Ephemeral test-only keys; no Keychain access or imported credentials.
struct NativeChatGPTSigningFixture {
    let key: SecKey
    let jwk: [String: String]
    let jwks: Data
    init() throws {
        key = try XCTUnwrap(SecKeyCreateRandomKey([
            kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048
        ] as CFDictionary, nil))
        let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(key))
        let data = try XCTUnwrap(SecKeyCopyExternalRepresentation(publicKey, nil)) as Data
        var reader = DERReader(bytes: Array(data))
        _ = try reader.tag(0x30)
        let modulus = try reader.integer(), exponent = try reader.integer()
        jwk = ["kid": "fixture", "kty": "RSA", "alg": "RS256", "use": "sig",
               "n": Self.encode(modulus), "e": Self.encode(exponent)]
        jwks = try JSONSerialization.data(withJSONObject: ["keys": [jwk]])
    }
    func token(_ claims: [String: Any], header: [String: Any] = ["alg": "RS256", "kid": "fixture", "typ": "JWT"]) throws -> String {
        try token(payload: JSONSerialization.data(withJSONObject: claims), header: header)
    }
    func token(payload: Data, header: [String: Any] = ["alg": "RS256", "kid": "fixture", "typ": "JWT"]) throws -> String {
        let input = Self.encode(try JSONSerialization.data(withJSONObject: header)) + "." + Self.encode(payload)
        let signature = try XCTUnwrap(SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(input.utf8) as CFData, nil)) as Data
        return input + "." + Self.encode(signature)
    }
    static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    private struct DERReader {
        let bytes: [UInt8]
        var offset = 0
        mutating func tag(_ expected: UInt8) throws -> Int {
            guard offset + 2 <= bytes.count, bytes[offset] == expected else { throw NativeChatGPTAuthorizationError.invalidIdentity }
            offset += 1
            let first = Int(bytes[offset]); offset += 1
            if first < 128 { return first }
            let width = first & 127
            guard (1...2).contains(width), offset + width <= bytes.count else { throw NativeChatGPTAuthorizationError.invalidIdentity }
            var count = 0
            for _ in 0..<width { count = count * 256 + Int(bytes[offset]); offset += 1 }
            return count
        }
        mutating func integer() throws -> Data {
            let count = try tag(0x02)
            guard count > 0, offset + count <= bytes.count else { throw NativeChatGPTAuthorizationError.invalidIdentity }
            var result = Data(bytes[offset..<offset + count]); offset += count
            if result.first == 0 { result.removeFirst() }
            return result
        }
    }
}
