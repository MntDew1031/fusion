#if DEBUG && !FUSION_RELEASE_BUILD
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor struct NativeMacPoint6LoopbackFixture {
    struct Account {
        let credential: NativeCredentialKey
        let access: NativeMacPeerFirstPair.AccountAccess
    }

    struct Request: Decodable {
        let phase: String?
        let side: String?
        let action: String?
        let status: Int?
        let reachedRelay: Bool?
        let frameType: String?
        let receipt: String?
    }

    private struct Configuration: Decodable {
        let origin: NativeIssuer
        let issuer: NativeIssuer
        let ownerBinding: String
        let host: Grant
        let guest: Grant
        let pairs: [Pair]?
    }

    private struct Pair: Decodable {
        let host: Grant
        let guest: Grant
    }

    private struct Grant: Decodable {
        let installationId: UUID
        let sessionId: UUID
        let accessToken: String
        let expiresAt: String
        let account: NativeAccount
        let capabilities: [String]

        func session(issuer: NativeIssuer, ownerBinding: String) throws -> NativeSessionGrant {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard account.ownerId.hasPrefix("fusion-"),
                  account.email == "joined-mac-fixture@example.test",
                  let expiry = formatter.date(from: expiresAt), expiry > Date(),
                  Set(capabilities).count == capabilities.count,
                  capabilities.compactMap(NativeHostedConsentScope.init(rawValue:)) == [.deviceLink] else {
                throw NativeDeviceLinkRelayError.sessionUnavailable
            }
            let session = try NativeSession(issuer: issuer, sessionId: sessionId, account: account,
                expiresAt: expiry, capabilities: capabilities.compactMap(NativeCapability.init(rawValue:)),
                consentScope: .deviceLink)
            guard NativeDeviceLinkRelay.accountBinding(for: session) == ownerBinding else {
                throw NativeDeviceLinkRelayError.sessionUnavailable
            }
            return NativeSessionGrant(session: session, accessToken: try NativeAccessToken(accessToken))
        }
    }

    private struct Control: Encodable {
        let phase: String
        let offline: [String]
    }

    let host: Account
    let guest: Account
    private let directory: URL

    static func load(pairIndex: Int = 0) async throws -> Self {
        guard let path = ProcessInfo.processInfo.environment["FUSION_POINT6_RELAY_CONFIG"] else {
            throw XCTSkip("Requires the local rc.21 relay fixture (FUSION_POINT6_RELAY_CONFIG).")
        }
        let file = URL(fileURLWithPath: path)
        let directory = file.deletingLastPathComponent()
        var info = stat()
        guard path.hasPrefix("/"), file.lastPathComponent == "web-proof-config.json",
              lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o777 == 0o700,
              lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o777 == 0o600, (1...32_768).contains(info.st_size) else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        let bytes = try Data(contentsOf: file)
        try StrictLocalJSONDocument.validate(bytes)
        let config = try JSONDecoder().decode(Configuration.self, from: bytes)
        let transport = try NativeMacPoint6HTTPTransport(issuer: config.issuer, origin: config.origin)
        let capabilities = try await transport.capabilities()
        let pairs = config.pairs ?? [.init(host: config.host, guest: config.guest)]
        let grants = pairs.flatMap { [$0.host, $0.guest] }
        guard capabilities.contains(NativeMacPeerWebFallbackClient.capability),
              capabilities.contains(NativeMacPeerWebFallbackClient.pauseCapability),
              pairs.indices.contains(pairIndex),
              Set(grants.map(\.installationId)).count == grants.count,
              Set(grants.map(\.sessionId)).count == grants.count else {
            throw NativeDeviceLinkRelayError.sessionUnavailable
        }
        func account(_ issued: Grant) throws -> Account {
            let grant = try issued.session(issuer: config.issuer, ownerBinding: config.ownerBinding)
            let web = NativeMacPeerWebFallbackClient(grant: grant, installationID: issued.installationId,
                advertised: true, pauseAdvertised: true, transport: transport, authorize: {})
            return Account(credential: grant.session.credentialKey,
                access: .init(account: grant.session.key, hasDeviceLinkPermission: true, web: web))
        }
        let pair = pairs[pairIndex]
        let host = try account(pair.host), guest = try account(pair.guest)
        guard host.credential.account == guest.credential.account else {
            throw NativeDeviceLinkRelayError.sessionUnavailable
        }
        return Self(host: host, guest: guest, directory: directory)
    }

    func mark(_ phase: String, offline: [String] = []) throws {
        let data = try JSONEncoder().encode(Control(phase: phase, offline: offline))
        try data.write(to: directory.appendingPathComponent("web-proof-control.json"), options: .atomic)
    }

    func recordQuietMinute(_ phase: String, staysOnline: () -> Bool) async throws {
        try mark(phase)
        let interval = ContinuousClock.now
        let start = Date()
        for second in 1...60 {
            try await Task.sleep(until: interval.advanced(by: .seconds(second)), clock: .continuous)
            XCTAssertTrue(staysOnline(), "The Web-only carriers should stay online during \(phase)")
        }
        try mark("drain")
        let utc = ISO8601DateFormatter()
        utc.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        struct Sample: Encodable {
            let phase: String
            let start: String
            let end: String
        }
        let sample = Sample(phase: phase, start: utc.string(from: start),
                            end: utc.string(from: start.addingTimeInterval(60)))
        let file = directory.appendingPathComponent("quiet-\(phase).json")
        try JSONEncoder().encode(sample).write(to: file, options: .atomic)
    }

    func requests(in phase: String) throws -> [Request] {
        let file = directory.appendingPathComponent("web-proof-requests.jsonl")
        let contents = try Data(contentsOf: file)
        let completeLines = contents.split(separator: 0x0a, omittingEmptySubsequences: false).dropLast()
        let decoder = JSONDecoder()
        return try completeLines.filter { !$0.isEmpty }.map { try decoder.decode(Request.self, from: Data($0)) }
            .filter { $0.phase == phase }
    }
}

/// Carries only the fixture issuer's allowlisted authenticated routes to its literal loopback socket.
private struct NativeMacPoint6HTTPTransport: NativeHTTPTransport {
    private static let discovery = "/api/native/v1/capabilities"
    private static let fallback = "/api/native/v1/device-link-fallback"
    private let issuer: NativeIssuer
    private let origin: NativeIssuer
    private let upstream = CookieFreeNativeHTTPTransport()

    init(issuer: NativeIssuer, origin: NativeIssuer) throws {
        guard issuer.url.scheme == "https", origin.url.scheme == "http",
              issuer.url.host == "127.0.0.1", origin.url.host == "127.0.0.1",
              let port = issuer.url.port, origin.url.port == port else {
            throw NativeDeviceLinkRelayError.sessionUnavailable
        }
        self.issuer = issuer
        self.origin = origin
    }

    func capabilities() async throws -> Set<String> {
        struct Discovery: Decodable {
            let protocolVersion: Int
            let issuer: NativeIssuer
            let capabilities: [String]
        }
        var request = URLRequest(url: issuer.endpoint(Self.discovery))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "X-Fusion-Native-Protocol")
        request.setValue("1", forHTTPHeaderField: "X-Fusion-Hosted-Protocol")
        request.httpShouldHandleCookies = false
        let reply = try await send(request, maximumResponseBytes: 16_384)
        guard reply.statusCode == 200, reply.mimeType == "application/json" else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        try StrictLocalJSONDocument.validate(reply.data)
        let value = try JSONDecoder().decode(Discovery.self, from: reply.data)
        guard value.protocolVersion == 1, value.issuer == issuer else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        return Set(value.capabilities)
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        guard let url = request.url, [Self.discovery, Self.fallback].contains(url.path),
              url == issuer.endpoint(url.path) else {
            throw NativeDeviceLinkRelayError.sessionUnavailable
        }
        let local = origin.endpoint(url.path)
        var rewritten = request
        rewritten.url = local
        let reply = try await upstream.send(rewritten, maximumResponseBytes: maximumResponseBytes)
        guard reply.url == local else { throw NativeDeviceLinkRelayError.invalidResponse }
        return NativeHTTPResult(statusCode: reply.statusCode, url: url, mimeType: reply.mimeType,
            data: reply.data, retryAfter: reply.retryAfter)
    }
}
#endif
