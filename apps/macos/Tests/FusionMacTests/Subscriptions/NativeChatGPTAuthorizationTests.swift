import Foundation
import XCTest
@testable import FusionMac

final class NativeChatGPTAuthorizationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let state = String(repeating: "s", count: 43)
    private let callback = URL(string: "http://127.0.0.1:54321/auth/callback")!

    private func attempt(expected: NativeChatGPTAccountIdentity? = nil) throws -> NativeChatGPTAuthorizationAttempt {
        try .init(hostID: "urn:uuid:8e9d0118-9743-4db4-a23c-30a45f62f99d", redirectURI: callback,
                  state: state, nonce: String(repeating: "n", count: 43), codeVerifier: String(repeating: "v", count: 43),
                  expectedIdentity: expected, expiresAt: now.addingTimeInterval(300))
    }
    private func returned(_ fields: [(String, String)]) -> URL {
        var components = URLComponents(url: callback, resolvingAgainstBaseURL: false)!
        components.queryItems = fields.map { URLQueryItem(name: $0.0, value: $0.1) }
        return components.url!
    }

    func testInitialAuthorizationBindsExactRedirectAndUsesIssuedClientForExchange() throws {
        var value = try attempt()
        let url = try value.authorizationURL()
        let items = Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value!) })
        XCTAssertEqual(url.host, "auth.openai.com")
        XCTAssertEqual(url.path, "/api/accounts/authorize")
        XCTAssertEqual(items["client_id"], "dynamic_agent_client")
        XCTAssertEqual(items["agent_name_hint"], "Fusion")
        XCTAssertEqual(items["redirect_uri"], callback.absoluteString)
        XCTAssertEqual(items["code_challenge_method"], "S256")
        XCTAssertEqual(items["resource"], "https://api.openai.com/v1")
        let code = try value.consumeCallback(returned([("state", state), ("code", "synthetic-code"), ("client_id", "oaiapp_fixture")]), now: now)
        XCTAssertEqual(code.clientID, "oaiapp_fixture")
        XCTAssertEqual(code.redirectURI, callback)
        XCTAssertEqual(code.nonce, value.nonce)
        XCTAssertEqual(code.codeVerifier, value.codeVerifier)
        XCTAssertThrowsError(try value.consumeCallback(returned([("state", state), ("code", "synthetic-code"), ("client_id", "oaiapp_fixture")]), now: now)) {
            XCTAssertEqual($0 as? NativeChatGPTAuthorizationError, .replayedCallback)
        }
    }

    func testReturningClientCannotBeReplacedAndMayBeOmitted() throws {
        let identity = try NativeChatGPTAccountIdentity(clientID: "oaiapp_saved", subject: "user-A")
        var value = try attempt(expected: identity)
        let items = URLComponents(url: try value.authorizationURL(), resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertFalse(items.contains { $0.name == "agent_name_hint" })
        XCTAssertEqual(items.first { $0.name == "client_id" }?.value, "oaiapp_saved")
        XCTAssertEqual(try value.consumeCallback(returned([("state", state), ("code", "synthetic-code")]), now: now).clientID, "oaiapp_saved")
        var wrong = try attempt(expected: identity)
        XCTAssertThrowsError(try wrong.consumeCallback(returned([("state", state), ("code", "synthetic-code"), ("client_id", "oaiapp_other")]), now: now))
        XCTAssertTrue(wrong.isConsumed)
        XCTAssertThrowsError(try wrong.authorizationURL())
    }

    func testWrongDuplicateMissingOrConflictingCallbackFieldsFailClosed() throws {
        let variants: [[(String, String)]] = [
            [("state", "wrong"), ("code", "synthetic-code"), ("client_id", "oaiapp_fixture")],
            [("state", state), ("state", state), ("code", "synthetic-code"), ("client_id", "oaiapp_fixture")],
            [("state", state), ("code", "synthetic-code")],
            [("state", state), ("code", "synthetic-code"), ("client_id", "dynamic_agent_client")],
            [("state", state), ("code", "synthetic-code"), ("error", "access_denied"), ("client_id", "oaiapp_fixture")],
            [("state", state), ("code", "synthetic-code"), ("client_id", "oaiapp_fixture"), ("unexpected", "value")]
        ]
        for fields in variants {
            var value = try attempt()
            XCTAssertThrowsError(try value.consumeCallback(returned(fields), now: now))
        }
    }

    func testUnrelatedOrWrongStateCallbackPreservesTheLegitimateAttempt() throws {
        let valid = returned([("state", state), ("code", "synthetic-code"), ("client_id", "oaiapp_fixture")])
        let unrelated = [
            URL(string: valid.absoluteString.replacingOccurrences(of: "127.0.0.1", with: "localhost"))!,
            URL(string: valid.absoluteString.replacingOccurrences(of: ":54321/", with: ":54322/"))!,
            URL(string: valid.absoluteString.replacingOccurrences(of: "/auth/callback", with: "/other"))!,
            returned([("state", "wrong"), ("code", "synthetic-code"), ("client_id", "oaiapp_fixture")]),
            returned([("state", state), ("state", state), ("code", "synthetic-code"), ("client_id", "oaiapp_fixture")]),
            returned([("state", "wrong"), ("error", "access_denied")])
        ]
        for callback in unrelated {
            var value = try attempt()
            XCTAssertThrowsError(try value.consumeCallback(callback, now: now))
            XCTAssertFalse(value.isConsumed)
            XCTAssertNoThrow(try value.authorizationURL())
            XCTAssertEqual(try value.consumeCallback(valid, now: now).code, "synthetic-code")
            XCTAssertTrue(value.isConsumed)
            XCTAssertThrowsError(try value.consumeCallback(valid, now: now)) {
                XCTAssertEqual($0 as? NativeChatGPTAuthorizationError, .replayedCallback)
            }
        }
    }

    func testDenialExpiryAndWrongLoopbackNeverProduceExchangeMaterial() throws {
        var denied = try attempt()
        XCTAssertThrowsError(try denied.consumeCallback(returned([("state", state), ("error", "access_denied")]), now: now)) {
            XCTAssertEqual($0 as? NativeChatGPTAuthorizationError, .authorizationDenied)
        }
        XCTAssertTrue(denied.isConsumed)
        var expired = try attempt()
        XCTAssertThrowsError(try expired.consumeCallback(returned([("state", state), ("code", "synthetic-code")]), now: now.addingTimeInterval(300))) {
            XCTAssertEqual($0 as? NativeChatGPTAuthorizationError, .expiredAttempt)
        }
        XCTAssertTrue(expired.isConsumed)
        for text in ["http://localhost:54321/auth/callback", "http://127.0.0.1:54322/auth/callback", "http://127.0.0.1:54321/callback", "http://127.0.0.1:54321/auth/%63allback", "http://user@127.0.0.1:54321/auth/callback"] {
            var value = try attempt()
            XCTAssertThrowsError(try value.consumeCallback(URL(string: text)!, now: now))
        }
    }

    func testMonotonicDeadlineCapsAttemptDespiteWallClockRollback() throws {
        let start = ContinuousClock.now
        var value = try NativeChatGPTAuthorizationAttempt(
            hostID: "urn:uuid:8e9d0118-9743-4db4-a23c-30a45f62f99d", redirectURI: callback,
            state: state, nonce: String(repeating: "n", count: 43), codeVerifier: String(repeating: "v", count: 43),
            expiresAt: now.addingTimeInterval(3600), instant: start)
        let valid = returned([("state", state), ("code", "synthetic-code"), ("client_id", "oaiapp_fixture")])
        XCTAssertThrowsError(try value.consumeCallback(
            returned([("state", "wrong"), ("code", "synthetic-code")]),
            now: now.addingTimeInterval(-3600), instant: start.advanced(by: .seconds(299))))
        XCTAssertFalse(value.isConsumed)
        XCTAssertThrowsError(try value.consumeCallback(valid, now: now.addingTimeInterval(-3600),
                                                       instant: start.advanced(by: .seconds(300)))) {
            XCTAssertEqual($0 as? NativeChatGPTAuthorizationError, .expiredAttempt)
        }
        XCTAssertTrue(value.isConsumed)
        XCTAssertThrowsError(try value.consumeCallback(valid, now: now, instant: start)) {
            XCTAssertEqual($0 as? NativeChatGPTAuthorizationError, .replayedCallback)
        }
    }

    func testPrivateMaterialIsRedactedAndIdentityComparisonIsByteExact() throws {
        var value = try attempt()
        let code = try value.consumeCallback(returned([("state", state), ("code", "synthetic-code"), ("client_id", "oaiapp_fixture")]), now: now)
        for text in [String(describing: value), String(reflecting: value), String(describing: code), String(reflecting: code)] {
            XCTAssertFalse(text.contains(state)); XCTAssertFalse(text.contains("synthetic-code"))
            XCTAssertFalse(text.contains(value.codeVerifier)); XCTAssertFalse(text.contains(value.nonce))
        }
        XCTAssertNotEqual(try NativeChatGPTAccountIdentity(clientID: "oaiapp_fixture", subject: "caf\u{e9}"),
                          try NativeChatGPTAccountIdentity(clientID: "oaiapp_fixture", subject: "cafe\u{301}"))
    }
}
