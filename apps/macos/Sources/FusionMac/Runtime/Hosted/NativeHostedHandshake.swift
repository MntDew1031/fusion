import Foundation
import FusionCore

enum NativeHostedError: Error, LocalizedError, Equatable, Sendable {
    case updateRequired, clientUpdateRequired, serverUpdateRequired, invalidResponse, unavailable, sessionUnavailable, unauthorized

    var requiresUpdate: Bool { [.updateRequired, .clientUpdateRequired, .serverUpdateRequired].contains(self) }

    static func compatibility(minimum: Int, maximum: Int) -> Self {
        if minimum > NativeHostedHandshake.clientProtocol { return .clientUpdateRequired }
        if maximum < NativeHostedHandshake.clientProtocol { return .serverUpdateRequired }
        return .updateRequired
    }

    var errorDescription: String? {
        switch self {
        case .updateRequired: "Update Fusion Mac or the server to compatible versions, then reconnect this account. Hosted access is blocked for this session."
        case .clientUpdateRequired: "This server requires a newer hosted protocol. Update Fusion Mac, then reconnect this account. Hosted access is blocked for this session."
        case .serverUpdateRequired: "This server supports an older hosted protocol. Update the Fusion server, then reconnect this account. Hosted access is blocked for this session."
        case .invalidResponse: "The server returned an invalid hosted response."
        case .unavailable: "Could not reach the Cloud server securely. Try again."
        case .sessionUnavailable, .unauthorized: "Reconnect this account before checking hosted access."
        }
    }
}

struct NativeHostedHandshake: Decodable, Equatable, Sendable {
    static let clientProtocol = 1
    let serverVersion: String
    let protocolVersion: Int
    let minClientProtocol: Int
    let maxClientProtocol: Int
    let capabilities: [String]

    var isCompatible: Bool { incompatibility == nil }

    var incompatibility: NativeHostedError? {
        if minClientProtocol > Self.clientProtocol || maxClientProtocol < Self.clientProtocol {
            return .compatibility(minimum: minClientProtocol, maximum: maxClientProtocol)
        }
        if protocolVersion > Self.clientProtocol { return .clientUpdateRequired }
        if protocolVersion < Self.clientProtocol { return .serverUpdateRequired }
        return nil
    }

    /// Optional future bounds can refine a refusal; remote message text is never presented.
    static func refusalError(_ data: Data) -> NativeHostedError {
        struct Refusal: Decodable {
            struct Failure: Decodable { let code: String; let message: String; let retryable: Bool }
            let protocolVersion: Int
            let error: Failure
            let minClientProtocol: Int?
            let maxClientProtocol: Int?
        }
        guard let refusal = try? JSONDecoder().decode(Refusal.self, from: data),
              refusal.protocolVersion == clientProtocol,
              refusal.error.code == "unsupported_protocol", !refusal.error.retryable,
              let minimum = refusal.minClientProtocol, let maximum = refusal.maxClientProtocol,
              minimum >= 0, maximum >= minimum else { return .updateRequired }
        return .compatibility(minimum: minimum, maximum: maximum)
    }

    static func decode(_ data: Data) throws -> Self {
        guard let value = try? JSONDecoder().decode(Self.self, from: data),
              value.serverVersion.utf8.count <= 80,
              value.serverVersion.range(of: #"\A(?:development|(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?)\z"#, options: .regularExpression) != nil,
              value.minClientProtocol >= 0, value.maxClientProtocol >= value.minClientProtocol,
              value.protocolVersion >= 0,
              Set(value.capabilities).count == value.capabilities.count,
              value.capabilities.allSatisfy({ $0.range(of: #"\A[a-z][a-z0-9-]*\z"#, options: .regularExpression) != nil })
        else { throw NativeHostedError.invalidResponse }
        return value
    }
}

protocol NativeHostedHandshaking: Sendable {
    func handshake(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws -> NativeHostedHandshake
}

struct URLSessionNativeHostedHandshakeClient: NativeHostedHandshaking {
    private let transport: any NativeHTTPTransport
    init(transport: any NativeHTTPTransport = CookieFreeNativeHTTPTransport()) { self.transport = transport }

    func handshake(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws -> NativeHostedHandshake {
        let url = issuer.endpoint("/api/native/v1/handshake")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: CookieFreeNativeHTTPTransport.requestTimeout)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "X-Fusion-Hosted-Protocol")
        request.setValue("Bearer " + accessToken.rawValue, forHTTPHeaderField: "Authorization")
        let response = try await transport.send(request, maximumResponseBytes: 65_536)
        try Task.checkCancellation()
        guard response.url == url, response.data.count <= 65_536 else { throw NativeHostedError.invalidResponse }
        if response.statusCode == 401 { throw NativeHostedError.unauthorized }
        if response.statusCode == 426 {
            throw response.mimeType?.lowercased() == "application/json" ?
                NativeHostedHandshake.refusalError(response.data) : NativeHostedError.updateRequired
        }
        guard response.statusCode == 200 else { throw NativeHostedError.unavailable }
        guard response.mimeType?.lowercased() == "application/json" else { throw NativeHostedError.invalidResponse }
        return try NativeHostedHandshake.decode(response.data)
    }
}
