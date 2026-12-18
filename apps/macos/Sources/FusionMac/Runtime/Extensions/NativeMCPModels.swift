import Foundation

enum NativeMCPAuthType: String, Codable, CaseIterable, Sendable { case none, bearer, header }

struct NativeMCPTool: Codable, Equatable, Sendable, Identifiable {
    var id: String { name }
    var name: String
    var description: String
    var readOnly: Bool = false
    var destructive: Bool = false
    var available: Bool = true
    var inputSchema: Data = Data("{\"type\":\"object\"}".utf8)
}

/// Credentials are deliberately absent: this is safe profile metadata, not a request.
struct NativeMCPServer: Codable, Equatable, Sendable, Identifiable {
    var id: UUID = UUID()
    var name: String
    var description: String = ""
    var url: String
    var authType: NativeMCPAuthType = .none
    var headerName: String? = nil
    var allowedToolNames: [String] = []
    var enabledWorkspaceKeys: [String] = []
    var discoveredTools: [NativeMCPTool] = []
    var hasCredential: Bool = false
    var credentialRevision: UUID? = nil
}

enum NativeMCPError: Error, LocalizedError, Equatable {
    case invalidName, duplicateName, serverLimit, invalidDescription, invalidToolSelections, invalidDiscoveredTools, invalidWorkspaceSelections
    case invalidEndpoint, invalidCredential, invalidHeader, unavailable, invalidResponse, toolUnavailable, keychainUnavailable
    var errorDescription: String? {
        switch self {
        case .invalidName: return "Server name must be 1–48 characters. Use lowercase letters, numbers, and single dashes between words."
        case .duplicateName: return "Server name is already in use. Choose a different name."
        case .serverLimit: return "MCP servers are limited to eight. Remove a server before adding another."
        case .invalidDescription: return "Description must be at most 400 characters."
        case .invalidToolSelections: return "Tool selections must contain at most 32 unique, valid tool names."
        case .invalidDiscoveredTools: return "Discovered tools must have unique valid names, descriptions of at most 400 characters, and safe schemas."
        case .invalidWorkspaceSelections: return "Workspace selections must contain at most 32 keys of 1–120 bytes using lowercase letters, numbers, and dashes."
        case .invalidEndpoint: return "Server URL must use HTTPS, or HTTP on localhost, 127.0.0.1 or ::1. Omit credentials, queries and fragments."
        case .invalidCredential: return "Enter a credential without spaces and keep it out of the server name, description, URL and header name."
        case .invalidHeader: return "Header name must use 1–80 letters, numbers or dashes. Use a custom API-key header such as X-API-Key."
        case .unavailable: return "MCP connection failed. Check the endpoint and credential, then try again."
        case .invalidResponse: return "The MCP server returned an unsupported or unsafe response."
        case .toolUnavailable: return "This MCP tool is not currently allowed and available."
        case .keychainUnavailable: return "The MCP credential could not be accessed in Keychain."
        }
    }
}

enum NativeMCPValidation {
    static let serverLimit = 8
    static let toolLimit = 32
    static let schemaByteLimit = 16_384
    static let responseByteLimit = 262_144
    static let resultByteLimit = 16_384

    static func editingServerName(_ value: String) -> String {
        value.lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
    }

    static func normalizedServerName(_ value: String) -> String {
        editingServerName(value)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    static func endpoint(_ value: String) throws -> URL {
        guard value.utf16.count <= 2_048, value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.contains("\\"), let parts = URLComponents(string: value),
              let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased(),
              parts.percentEncodedHost?.contains("%") != true,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              !host.isEmpty, parts.port.map({ (1...65_535).contains($0) }) ?? true,
              scheme == "https" || (scheme == "http" && ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)),
              let url = parts.url else { throw NativeMCPError.invalidEndpoint }
        return url
    }

    static func toolName(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.range(of: "^[A-Za-z0-9_.:/-]+$", options: .regularExpression) != nil
    }

    static func header(_ value: String?) throws -> String {
        let name = value?.lowercased() ?? ""
        let forbidden: Set<String> = ["authorization", "connection", "content-length", "content-type", "accept", "accept-encoding",
            "cookie", "cookie2", "host", "proxy-authorization", "proxy-connection", "transfer-encoding", "te", "trailer", "upgrade",
            "x-forwarded-for", "x-forwarded-host", "x-forwarded-proto", "mcp-session-id", "mcp-protocol-version"]
        guard (1...80).contains(name.utf8.count), name.range(of: "^[a-z0-9-]+$", options: .regularExpression) != nil,
              !forbidden.contains(name), !name.hasPrefix("sec-"), !name.hasPrefix("proxy-") else { throw NativeMCPError.invalidHeader }
        return name
    }

    static func credential(_ value: String) -> Bool {
        (1...8_192).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    static func validate(_ server: NativeMCPServer) throws {
        guard (1...48).contains(server.name.utf8.count),
              server.name.range(of: "^[a-z0-9]+(?:-[a-z0-9]+)*$", options: .regularExpression) != nil
        else { throw NativeMCPError.invalidName }
        guard server.description.utf16.count <= 400 else { throw NativeMCPError.invalidDescription }
        guard server.allowedToolNames.count <= toolLimit,
              Set(server.allowedToolNames).count == server.allowedToolNames.count,
              server.allowedToolNames.allSatisfy(toolName) else { throw NativeMCPError.invalidToolSelections }
        guard server.discoveredTools.count <= toolLimit * 2,
              server.discoveredTools.filter(\.available).count <= toolLimit,
              Set(server.discoveredTools.map(\.name)).count == server.discoveredTools.count
        else { throw NativeMCPError.invalidDiscoveredTools }
        guard server.enabledWorkspaceKeys.count <= 32,
              server.enabledWorkspaceKeys.allSatisfy({ (1...120).contains($0.utf8.count) && $0.range(of: "^[a-z0-9-]+$", options: .regularExpression) != nil })
        else { throw NativeMCPError.invalidWorkspaceSelections }
        _ = try endpoint(server.url)
        if server.authType == .header { _ = try header(server.headerName) }
        for tool in server.discoveredTools {
            guard toolName(tool.name), tool.description.utf16.count <= 400, tool.inputSchema.count <= schemaByteLimit,
                  let schema = try? JSONSerialization.jsonObject(with: tool.inputSchema) as? [String: Any],
                  (try? inputSchema(schema)) != nil else { throw NativeMCPError.invalidDiscoveredTools }
        }
    }

    /// The same deliberately bounded schema subset accepted by Runtime/native-extensions.ts.
    static func inputSchema(_ schema: [String: Any]) throws -> Data {
        var nodes = 0
        func walk(_ value: Any, depth: Int) -> Bool {
            nodes += 1
            guard nodes <= 256, depth <= 8 else { return false }
            if let array = value as? [Any] {
                return array.count <= 256 && array.allSatisfy { walk($0, depth: depth + 1) }
            }
            if let object = value as? [String: Any] {
                return object.allSatisfy { key, child in
                    !key.hasPrefix("$") && !["definitions", "contentMediaType", "contentEncoding", "externalDocs"].contains(key)
                        && walk(child, depth: depth + 1)
                }
            }
            return true
        }
        guard schema["type"] as? String == "object", walk(schema, depth: 0),
              let data = try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys, .withoutEscapingSlashes]),
              data.count <= schemaByteLimit else { throw NativeMCPError.invalidResponse }
        return data
    }

    /// Discovery changes availability, never consent; absent entries remain visible and disabled.
    static func merging(_ discovered: [NativeMCPTool], into server: NativeMCPServer) throws -> NativeMCPServer {
        var next = server
        let names = Set(discovered.map(\.name))
        var missing = server.discoveredTools.filter { !names.contains($0.name) && server.allowedToolNames.contains($0.name) }
        for name in server.allowedToolNames where !names.contains(name) && !missing.contains(where: { $0.name == name }) {
            missing.append(.init(name: name, description: "Unavailable from the last discovery."))
        }
        next.discoveredTools = discovered + missing.map { var tool = $0; tool.available = false; return tool }
        try validate(next)
        return next
    }

    static func sanitized(_ text: String, limit: Int, secrets: [String], utf16Limit: Bool = false) throws -> String {
        guard !secrets.contains(where: { !$0.isEmpty && text.contains($0) }) else { throw NativeMCPError.invalidResponse }
        var result = "", count = 0
        for scalar in text.unicodeScalars {
            guard !CharacterSet.controlCharacters.contains(scalar) || scalar == "\n" || scalar == "\t" else { continue }
            let character = String(scalar), size = utf16Limit ? character.utf16.count : character.utf8.count
            guard count + size <= limit else { break }
            result.unicodeScalars.append(scalar); count += size
        }
        return result
    }
}
