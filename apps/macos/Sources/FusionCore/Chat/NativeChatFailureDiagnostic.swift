import Foundation

/// Bounded structural evidence only. Raw provider messages, bodies, headers,
/// addresses and credentials cannot be represented by this persisted value.
public struct NativeChatFailureDiagnostic: Codable, Equatable, Sendable {
    public enum Category: String, Codable, Sendable {
        case authentication = "provider-authentication", rejected = "provider-request-rejected"
        case contextExceeded = "provider-context-exceeded", modelUnavailable = "provider-model-unavailable"
        case rateLimited = "provider-rate-limited", serverUnavailable = "provider-unavailable"
        case connection = "provider-unreachable", secureConnection = "provider-secure-connection"
        case beforeRequest = "provider-connection-failed-before-request", invalidResponse = "provider-response-invalid"
        case emptyReply = "provider-empty-reply", reasoningOnly = "provider-reasoning-only"
        case errorEnvelope = "provider-error-envelope"
        case incomplete = "provider-output-incomplete", disconnected = "provider-stream-disconnected"
        case toolSchema = "provider-tool-schema-rejected", toolChoice = "provider-tool-choice-rejected"
        case promptRejected = "provider-prompt-rejected", timeout, unknown = "provider-failure"
        public var label: String {
            switch self {
            case .authentication: "Authentication refused"
            case .rejected: "Request rejected"
            case .contextExceeded: "Context limit exceeded"
            case .modelUnavailable: "Model unavailable"
            case .rateLimited: "Server busy or rate limited"
            case .serverUnavailable: "Server unavailable"
            case .connection: "Connection failed"
            case .secureConnection: "Secure connection failed"
            case .beforeRequest: "Connection failed before request"
            case .invalidResponse: "Invalid response"
            case .emptyReply: "Empty model reply"
            case .reasoningOnly: "Reasoning without an answer"
            case .errorEnvelope: "Server error in place of a reply"
            case .incomplete: "Reply reached output limit"
            case .disconnected: "Reply disconnected"
            case .toolSchema: "Tool schema rejected"
            case .toolChoice: "Tool choice rejected"
            case .promptRejected: "Prompt rejected"
            case .timeout: "Response timed out"
            case .unknown: "Unclassified provider failure"
            }
        }
    }
    public enum BodyType: String, Codable, Sendable { case empty, json, html, text }
    public enum Transport: String, Codable, Sendable {
        case refused = "ECONNREFUSED", reset = "ECONNRESET", networkUnreachable = "ENETUNREACH"
        case networkDown = "ENETDOWN", hostUnreachable = "EHOSTUNREACH", hostDown = "EHOSTDOWN"
        case addressNotAvailable = "EADDRNOTAVAIL"
        case notFound = "ENOTFOUND", dnsTemporary = "EAI_AGAIN", timeout = "ETIMEDOUT"
        case access = "EACCES", permission = "EPERM", connectTimeout = "UND_ERR_CONNECT_TIMEOUT", socket = "UND_ERR_SOCKET"
        public var label: String {
            switch self {
            case .refused: "Connection refused"
            case .timeout, .connectTimeout: "Connection timed out"
            case .access, .permission: "Connection permission refused"
            case .notFound, .dnsTemporary: "Server name could not be resolved"
            case .networkDown, .networkUnreachable, .hostDown, .hostUnreachable, .addressNotAvailable: "Server network unavailable"
            case .reset, .socket: "Connection closed unexpectedly"
            }
        }
    }
    public let category: Category
    public let httpStatus: Int?
    public let transport: Transport?
    public let errorBodyType: BodyType?
    /// Runtime-verified private LAN destination on a zero-output pre-request connection failure.
    public let localNetworkEndpoint: Bool?
    public init(category: Category, httpStatus: Int? = nil, transport: Transport? = nil,
                errorBodyType: BodyType? = nil, localNetworkEndpoint: Bool? = nil) throws {
        guard httpStatus.map({ (400...599).contains($0) }) != false,
              errorBodyType == nil || httpStatus != nil,
              localNetworkEndpoint == nil || (localNetworkEndpoint == true && category == .beforeRequest &&
                  httpStatus == nil && errorBodyType == nil &&
                  transport.map { [.hostUnreachable, .networkUnreachable, .addressNotAvailable].contains($0) } == true)
        else { throw NativeChatLibraryError.invalidExecution }
        self.category = category; self.httpStatus = httpStatus
        self.transport = transport; self.errorBodyType = errorBodyType
        self.localNetworkEndpoint = localNetworkEndpoint
    }
    public var details: String {
        [category.label, httpStatus.map { "HTTP \($0)" }, transport?.label,
         errorBodyType.map { "Error body type: \($0.rawValue.uppercased())" }].compactMap { $0 }.joined(separator: ". ") + "."
    }
    private enum CodingKeys: String, CodingKey { case category, httpStatus, transport, errorBodyType, localNetworkEndpoint }
    public init(from decoder: Decoder) throws {
        do {
            let raw = try decoder.container(keyedBy: NativeChatPersistedKey.self)
            let keys = Set(raw.allKeys.map(\.stringValue))
            guard keys.contains("category"), keys.isSubset(of: ["category", "httpStatus", "transport", "errorBodyType", "localNetworkEndpoint"]) else {
                throw NativeChatLibraryError.corrupt
            }
            for key in raw.allKeys where try raw.decodeNil(forKey: key) { throw NativeChatLibraryError.corrupt }
            let values = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(category: values.decode(Category.self, forKey: .category),
                httpStatus: values.decodeIfPresent(Int.self, forKey: .httpStatus),
                transport: values.decodeIfPresent(Transport.self, forKey: .transport),
                errorBodyType: values.decodeIfPresent(BodyType.self, forKey: .errorBodyType),
                localNetworkEndpoint: values.decodeIfPresent(Bool.self, forKey: .localNetworkEndpoint))
        } catch { throw NativeChatLibraryError.corrupt }
    }
}
