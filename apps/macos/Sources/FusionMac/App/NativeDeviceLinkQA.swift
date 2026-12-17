#if FUSION_QA_DEVICE_LINK
import CryptoKit
import Foundation
import FusionCore
import Security

enum NativeDeviceLinkQA {
    static let keychainService = "com.obsidian-raven.fusion.mac.qa.device-link-78j3"
    static let issuer = try! NativeIssuer("http://127.0.0.1:3411")
    // The relay uses this issuer only when computing the account binding.
    static let accountBindingIssuer = "https://fusion-ios-d2-fixture.example.test"

    /// Process HOME is validated by the QA app before its stores are constructed.
    /// Keep the fixture's login-style Keychain independent of the user's login.
    static func isolatedKeychain() throws -> SecKeychain {
        guard let home = ProcessInfo.processInfo.environment["HOME"],
              ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] == home else {
            throw NativeDeviceLinkStorageError.unavailable
        }
        let path = URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("device-link-qa.keychain-db").path
        let passphrase = "isolated-device-link-qa:" + (Bundle.main.bundleIdentifier ?? "")
        var keychain: SecKeychain?
        let status = passphrase.withCString { password in
            path.withCString { file in
                if FileManager.default.fileExists(atPath: path) {
                    let opened = SecKeychainOpen(file, &keychain)
                    guard opened == errSecSuccess, let keychain else { return opened }
                    return SecKeychainUnlock(keychain, UInt32(passphrase.utf8.count), password, true)
                }
                return SecKeychainCreate(file, UInt32(passphrase.utf8.count), password, false, nil, &keychain)
            }
        }
        guard status == errSecSuccess, let keychain else { throw NativeDeviceLinkStorageError.unavailable }
        return keychain
    }

    private struct SessionRequest: Encodable {
        let id: String
        let client = "macos"
    }

    private struct SessionResponse: Decodable {
        let issuer: NativeIssuer
        let sessionId: UUID
        let ownerId: String
        let accessToken: String
        let expiresAt: Date
        let hasSendingGrant: Bool
        let hasDeviceLinkGrant: Bool
    }

    static func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0,
        ]
        return configuration
    }

    static func signIn() async throws -> NativeSessionGrant {
        guard let value = ProcessInfo.processInfo.environment["FUSION_QA_DEVICE_LINK_ID"],
              let id = UUID(uuidString: value) else { throw NativeQAProfile.Disabled() }
        let fixtureID = id.uuidString.lowercased()
        let expectedOwner = "fusion-" + SHA256.hash(data: Data("ios-d2-\(fixtureID)".utf8))
            .prefix(16).map { String(format: "%02x", $0) }.joined()
        let url = issuer.endpoint("/__ios_d2/session")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(SessionRequest(id: fixtureID))
        let result = try await CookieFreeNativeHTTPTransport(configuration: sessionConfiguration())
            .send(request, maximumResponseBytes: 8_192)
        guard result.url == url, result.statusCode == 200, result.mimeType == "application/json" else {
            throw NativeQAProfile.Disabled()
        }
        try StrictLocalJSONDocument.validate(result.data)
        let response = try JSONDecoder().decode(SessionResponse.self, from: result.data)
        guard response.issuer == issuer, response.ownerId == expectedOwner, response.expiresAt > Date(),
              response.hasDeviceLinkGrant, !response.hasSendingGrant else { throw NativeQAProfile.Disabled() }

        let account = try NativeAccount(ownerId: expectedOwner, displayName: "Device-link QA",
                                        email: "device-link@example.test")
        let session = try NativeSession(issuer: issuer, sessionId: response.sessionId, account: account,
            expiresAt: response.expiresAt, capabilities: NativeCapability.allCases, consentScope: .deviceLink)
        return try NativeSessionGrant(session: session, accessToken: NativeAccessToken(response.accessToken))
    }
}
#endif
