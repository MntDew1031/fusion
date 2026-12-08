import Foundation
import XCTest
@testable import FusionCore

final class NativeAuthorizationTests: XCTestCase {
    private let issuerText = "https://fusion.example"
    private let state = String(repeating: "s", count: 43)
    private let code = String(repeating: "c", count: 43)

    func testIssuerRejectsDowngradePathsCredentialsAndNoncanonicalOrigins() throws {
        XCTAssertEqual(try NativeIssuer(issuerText).rawValue, issuerText)
        for invalid in ["http://fusion.example", "https://fusion.example/", "https://fusion.example/path", "https://fusion.example?x=1",
                        "https://fusion.example#x", "https://name@fusion.example", "https://FUSION.example", "https://fusion.example:443",
                        " https://fusion.example", "https://fusion.example.", "https://%66usion.example", "https://fusion.example:0"] {
            XCTAssertThrowsError(try NativeIssuer(invalid), invalid)
        }
    }

    func testServerChoiceAllowsOnlyExactLoopbackHTTP() throws {
        for address in ["http://localhost", "http://127.0.0.1:8080", "http://[::1]:8080"] {
            XCTAssertEqual(try? NativeIssuer(address).rawValue, address)
        }
        for address in ["http://127.0.0.2", "http://127.1", "http://0x7f000001",
                        "http://localhost.bad.example", "http://localhost/", "http://localhost?q=x",
                        "http://[::1]#x", "http://name@localhost", "http://[::ffff:127.0.0.1]"] {
            XCTAssertThrowsError(try NativeIssuer(address), address)
        }
    }

    func testCallbackRequiresFixedRedirectAndAllBindings() throws {
        let (attempt, start) = try fixture()
        XCTAssertEqual(try NativeAuthCallback.parse(callback(start: start), start: start, attempt: attempt).code, code)
        for replacement in ["state=wrong", "issuer=https%3A%2F%2Fevil.example", "transactionId=\(UUID().uuidString)"] {
            let key = replacement.components(separatedBy: "=")[0]
            var components = URLComponents(url: callback(start: start), resolvingAgainstBaseURL: false)!
            components.queryItems?.removeAll { $0.name == key }
            let replacementParts = URLComponents(string: "?" + replacement)!.queryItems!
            components.queryItems?.append(contentsOf: replacementParts)
            XCTAssertThrowsError(try NativeAuthCallback.parse(components.url!, start: start, attempt: attempt))
        }
        for prefix in ["https://fusion.example/auth/callback", "com.obsidian-raven.fusion.mac.dev://auth/callback",
                       "com.obsidian-raven.fusion.mac.dev:/auth/other", "other:/auth/callback"] {
            let url = URL(string: prefix + "?" + URLComponents(url: callback(start: start), resolvingAgainstBaseURL: false)!.percentEncodedQuery!)!
            XCTAssertThrowsError(try NativeAuthCallback.parse(url, start: start, attempt: attempt))
        }
    }

    func testDuplicateUnknownEncodedDuplicateAndTwoOutcomeCallbacksFail() throws {
        let (attempt, start) = try fixture()
        for suffix in ["&state=\(state)", "&%73tate=\(state)", "&error=access_denied", "&unknown=x", "#fragment"] {
            XCTAssertThrowsError(try NativeAuthCallback.parse(URL(string: callback(start: start).absoluteString + suffix)!, start: start, attempt: attempt))
        }
    }

    func testDeniedAndExpiredCallbacksAreSafeDistinctFailures() throws {
        let (attempt, start) = try fixture()
        var parts = URLComponents(url: callback(start: start), resolvingAgainstBaseURL: false)!
        parts.queryItems?.removeAll { $0.name == "code" }; parts.queryItems?.append(URLQueryItem(name: "error", value: "access_denied"))
        XCTAssertThrowsError(try NativeAuthCallback.parse(parts.url!, start: start, attempt: attempt)) { XCTAssertEqual($0 as? NativeIdentityError, .authorizationDenied) }
        XCTAssertThrowsError(try NativeAuthCallback.parse(callback(start: start), start: start, attempt: attempt, now: start.expiresAt)) {
            XCTAssertEqual($0 as? NativeIdentityError, .expired)
        }
    }

    func testAuthorizationURLCannotEscapeIssuerOrTransaction() throws {
        let issuer = try NativeIssuer(issuerText), transaction = UUID()
        for value in ["https://evil.example/native/auth/authorize?transactionId=\(transaction)",
                      "https://fusion.example/native/auth/authorize?transactionId=\(UUID())",
                      "https://fusion.example/native/auth/authorize?transactionId=\(transaction)&next=evil"] {
            XCTAssertThrowsError(try NativeAuthStart(issuer: issuer, transactionId: transaction, authorizationURL: URL(string: value)!, expiresAt: Date()))
        }
    }

    func testSecretContainersRedactDescriptionsAndAreNotMetadataTypes() throws {
        let token = try NativeAccessToken("fna1_" + String(repeating: "x", count: 43))
        let (attempt, _) = try fixture()
        XCTAssertFalse(String(describing: token).contains(token.rawValue))
        XCTAssertFalse(String(reflecting: token).contains(token.rawValue))
        XCTAssertFalse(String(reflecting: attempt).contains(attempt.codeVerifier))
        XCTAssertThrowsError(try NativeAccessToken("Bearer other"))
    }

    private func fixture() throws -> (NativeAuthAttempt, NativeAuthStart) {
        let issuer = try NativeIssuer(issuerText), transaction = UUID()
        return (try NativeAuthAttempt(issuer: issuer, state: state, codeVerifier: String(repeating: "v", count: 43), codeChallenge: String(repeating: "h", count: 43)),
                try NativeAuthStart(issuer: issuer, transactionId: transaction,
                    authorizationURL: URL(string: issuerText + "/native/auth/authorize?transactionId=\(transaction)")!, expiresAt: Date().addingTimeInterval(120)))
    }
    private func callback(start: NativeAuthStart) -> URL {
        var parts = URLComponents(string: NativeAuthCallback.redirectURI)!
        parts.queryItems = [URLQueryItem(name: "transactionId", value: start.transactionId.uuidString), URLQueryItem(name: "state", value: state),
                            URLQueryItem(name: "issuer", value: issuerText), URLQueryItem(name: "code", value: code)]
        return parts.url!
    }
}
