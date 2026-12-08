import Foundation
import CoreFoundation

struct NativeMCPClient: Sendable {
    private let transport: any NativeMCPTransport
    init(transport: any NativeMCPTransport = URLSessionNativeMCPTransport()) { self.transport = transport }

    func discover(server: NativeMCPServer, credential: String?) async throws -> [NativeMCPTool] {
        do {
            return try await withConnection(server, credential: credential) { connection in
            var tools: [NativeMCPTool] = [], cursor: String?
            var cursors = Set<String>()
            for page in 0..<8 {
                let result = try await rpc(server, credential: credential, session: connection.session,
                    version: connection.version, id: 2 + page, method: "tools/list", params: cursor.map { ["cursor": $0] } ?? [:])
                guard let entries = result.object["tools"] as? [[String: Any]], tools.count + entries.count <= NativeMCPValidation.toolLimit else {
                    throw NativeMCPError.invalidResponse
                }
                let secrets = sensitive(server, credential, connection.session)
                for entry in entries {
                    guard let name = entry["name"] as? String, NativeMCPValidation.toolName(name),
                          !tools.contains(where: { $0.name == name }),
                          let schema = entry["inputSchema"] as? [String: Any], schema["type"] as? String == "object" else {
                        throw NativeMCPError.invalidResponse
                    }
                    try rejectSecrets(entry, secrets: secrets)
                    let schemaData = try NativeMCPValidation.inputSchema(schema)
                    let annotations = entry["annotations"] as? [String: Any]
                    let description = try NativeMCPValidation.sanitized(entry["description"] as? String ?? "No description supplied.", limit: 400, secrets: secrets, utf16Limit: true)
                    tools.append(.init(name: name, description: description,
                        readOnly: annotations?["readOnlyHint"] as? Bool == true,
                        destructive: annotations?["destructiveHint"] as? Bool == true, inputSchema: schemaData))
                }
                guard let next = result.object["nextCursor"] else { return tools.sorted { $0.name < $1.name } }
                guard let next = next as? String, (1...1_024).contains(next.utf8.count), cursors.insert(next).inserted else {
                    throw NativeMCPError.invalidResponse
                }
                cursor = next
            }
            throw NativeMCPError.invalidResponse
            }
        } catch is CancellationError { throw CancellationError() }
        catch let error as NativeMCPError { throw error }
        catch { throw NativeMCPError.unavailable }
    }

    /// The caller must perform project admission and approval immediately before this call.
    func call(server: NativeMCPServer, toolName: String, arguments: Data, credential: String?,
              canDispatch: @Sendable () async -> Bool = { true }) async throws -> String {
        guard server.allowedToolNames.contains(toolName), server.discoveredTools.contains(where: { $0.name == toolName && $0.available }) else {
            throw NativeMCPError.toolUnavailable
        }
        guard arguments.count <= NativeMCPValidation.schemaByteLimit,
              let object = try? JSONSerialization.jsonObject(with: arguments) as? [String: Any] else { throw NativeMCPError.invalidResponse }
        do {
            return try await withConnection(server, credential: credential) { connection in
            guard await canDispatch() else { throw NativeMCPError.toolUnavailable }
            let response = try await rpc(server, credential: credential, session: connection.session,
                version: connection.version, id: 2, method: "tools/call", params: ["name": toolName, "arguments": object])
            guard response.object["isError"] as? Bool != true else { throw NativeMCPError.unavailable }
            let secrets = sensitive(server, credential, connection.session)
            try rejectSecrets(response.object, secrets: secrets)
            var text: String
            if let structured = response.object["structuredContent"] as? [String: Any] {
                text = String(decoding: try JSONSerialization.data(withJSONObject: structured, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
            } else if let content = response.object["content"] as? [[String: Any]] {
                text = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
            } else { throw NativeMCPError.invalidResponse }
            text = try NativeMCPValidation.sanitized(text, limit: NativeMCPValidation.resultByteLimit, secrets: secrets)
            return text.isEmpty ? "MCP tool completed without text output." : text
            }
        } catch is CancellationError { throw CancellationError() }
        catch let error as NativeMCPError { throw error }
        catch { throw NativeMCPError.unavailable }
    }

    private func initialize(_ server: NativeMCPServer, credential: String?) async throws -> (session: String?, version: String) {
        try NativeMCPValidation.validate(server)
        let response = try await rpc(server, credential: credential, session: nil, version: nil, id: 1, method: "initialize",
            params: ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "Fusion", "version": "1.0.0"]])
        guard let version = response.object["protocolVersion"] as? String,
              ["2025-11-25", "2025-06-18", "2025-03-26"].contains(version),
              let capabilities = response.object["capabilities"] as? [String: Any], capabilities["tools"] is [String: Any] else {
            await close(server, credential: credential, session: response.session, version: "2025-11-25")
            throw NativeMCPError.invalidResponse
        }
        do {
            _ = try await rpc(server, credential: credential, session: response.session, version: version, id: nil,
                method: "notifications/initialized", params: [:])
        } catch {
            await close(server, credential: credential, session: response.session, version: version)
            throw error
        }
        return (response.session, version)
    }

    private func rpc(_ server: NativeMCPServer, credential: String?, session: String?, version: String?, id: Int?, method: String,
                     params: [String: Any]) async throws -> (object: [String: Any], session: String?) {
        try Task.checkCancellation()
        var request = try request(server, credential: credential, session: session, version: version)
        var payload: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
        if let id { payload["id"] = id }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let response = try await transport.send(request, responseID: id)
        guard response.data.count <= NativeMCPValidation.responseByteLimit else { throw NativeMCPError.invalidResponse }
        guard let id else { return ([:], response.sessionID) }
        guard let object = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any],
              object["jsonrpc"] as? String == "2.0", let responseID = object["id"] as? NSNumber,
              CFGetTypeID(responseID) != CFBooleanGetTypeID(), responseID.doubleValue == Double(id), object["error"] == nil,
              let result = object["result"] as? [String: Any] else { throw NativeMCPError.invalidResponse }
        return (result, response.sessionID)
    }

    private func request(_ server: NativeMCPServer, credential: String?, session: String?, version: String?) throws -> URLRequest {
        var request = URLRequest(url: try NativeMCPValidation.endpoint(server.url))
        request.httpMethod = "POST"; request.timeoutInterval = 8
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if server.authType != .none {
            guard let credential, NativeMCPValidation.credential(credential) else { throw NativeMCPError.invalidCredential }
            if server.authType == .bearer { request.setValue("Bearer " + credential, forHTTPHeaderField: "Authorization") }
            else { request.setValue(credential, forHTTPHeaderField: try NativeMCPValidation.header(server.headerName)) }
        }
        if let session { request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
        if let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
        return request
    }

    private func withConnection<T>(_ server: NativeMCPServer, credential: String?,
                                   operation: ((session: String?, version: String)) async throws -> T) async throws -> T {
        let connection = try await initialize(server, credential: credential)
        do {
            let value = try await operation(connection)
            await close(server, credential: credential, session: connection.session, version: connection.version)
            return value
        } catch {
            await close(server, credential: credential, session: connection.session, version: connection.version)
            throw error
        }
    }

    private func close(_ server: NativeMCPServer, credential: String?, session: String?, version: String) async {
        guard session != nil, var request = try? request(server, credential: credential, session: session, version: version) else { return }
        request.httpMethod = "DELETE"; request.timeoutInterval = 1
        // Servers may reject session termination; never replace the actual operation result.
        _ = try? await transport.send(request, responseID: nil)
    }

    private func sensitive(_ server: NativeMCPServer, _ credential: String?, _ session: String?) -> [String] {
        [credential, session, server.url, server.authType == .header ? server.headerName : nil].compactMap { $0 }
    }

    private func rejectSecrets(_ value: Any, secrets: [String], depth: Int = 0) throws {
        guard depth <= 32 else { throw NativeMCPError.invalidResponse }
        if let string = value as? String {
            guard !secrets.contains(where: { !$0.isEmpty && string.contains($0) }) else { throw NativeMCPError.invalidResponse }
        } else if let object = value as? [String: Any] {
            for (key, item) in object {
                try rejectSecrets(key, secrets: secrets, depth: depth + 1)
                try rejectSecrets(item, secrets: secrets, depth: depth + 1)
            }
        } else if let items = value as? [Any] {
            for item in items { try rejectSecrets(item, secrets: secrets, depth: depth + 1) }
        }
    }
}
