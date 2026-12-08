import FusionCore
import XCTest
@testable import FusionMac

final class NativePKCETests: XCTestCase {
    func testRFC7636ChallengeVector() throws {
        XCTAssertEqual(try NativePKCE.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"), "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }
    func testGeneratedAttemptsUseIndependentSecureStateAndVerifier() throws {
        let issuer = try NativeIssuer("https://fusion.example")
        let first = try NativePKCE.makeAttempt(issuer: issuer), second = try NativePKCE.makeAttempt(issuer: issuer)
        XCTAssertTrue(NativeAuthValidation.isBase64URL(first.state, count: 43))
        XCTAssertTrue(NativeAuthValidation.isBase64URL(first.codeVerifier, count: 43))
        XCTAssertNotEqual(first.state, first.codeVerifier)
        XCTAssertNotEqual(first.state, second.state)
        XCTAssertEqual(first.codeChallenge, try NativePKCE.challenge(for: first.codeVerifier))
    }
    func testInvalidVerifierFailsRatherThanHashingArbitraryInput() {
        for invalid in ["short", String(repeating: "a", count: 129), String(repeating: "a", count: 42) + "/"] {
            XCTAssertThrowsError(try NativePKCE.challenge(for: invalid))
        }
    }
}
