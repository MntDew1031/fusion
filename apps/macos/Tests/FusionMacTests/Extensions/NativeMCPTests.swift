import Foundation
import Network
import XCTest
@testable import FusionMac

final class NativeMCPTests: XCTestCase {
    func testSaveValidationNamesFieldAndRule() throws {
        XCTAssertEqual(NativeMCPValidation.editingServerName("My Server "), "my-server-")
        XCTAssertEqual(NativeMCPValidation.normalizedServerName("My Server "), "my-server")
        var server = NativeMCPServer(name: "", url: "http://localhost/mcp")
        func expect(_ expected: NativeMCPError) {
            XCTAssertThrowsError(try NativeMCPValidation.validate(server)) { error in
                XCTAssertEqual(error as? NativeMCPError, expected)
                XCTAssertFalse(expected.localizedDescription.isEmpty)
            }
        }
        expect(.invalidName)
        server.name = "valid"
        server.description = String(repeating: "x", count: 401)
        expect(.invalidDescription)
        server.description = ""
        server.allowedToolNames = ["same", "same"]
        expect(.invalidToolSelections)
        server.allowedToolNames = []
        server.discoveredTools = [.init(name: "invalid name", description: "")]
        expect(.invalidDiscoveredTools)
        server.discoveredTools = []
        server.enabledWorkspaceKeys = ["Invalid key"]
        expect(.invalidWorkspaceSelections)
    }

    func testServerNamesNormalizeBeforeValidation() throws {
        for (input, expected) in [
            ("Hindsight", "hindsight"),
            ("My Server", "my-server"),
            ("  My__Server -- 2  ", "my-server-2"),
            ("already-valid-9", "already-valid-9"),
        ] {
            let name = NativeMCPValidation.normalizedServerName(input)
            XCTAssertEqual(name, expected)
            XCTAssertNoThrow(try NativeMCPValidation.validate(.init(name: name, url: "http://127.0.0.1/mcp")))
        }
        let empty = NativeMCPValidation.normalizedServerName(" --!? ")
        XCTAssertEqual(empty, "")
        XCTAssertThrowsError(try NativeMCPValidation.validate(.init(name: empty, url: "http://127.0.0.1/mcp")))
    }

    func testEndpointQueriesCannotPersistCredentialsInMetadata() {
        for url in ["https://mcp.example/mcp?token=synthetic-query-token", "http://localhost/mcp?key=synthetic-query-token"] {
            XCTAssertThrowsError(try NativeMCPValidation.endpoint(url)) { error in
                XCTAssertEqual(error as? NativeMCPError, .invalidEndpoint)
            }
        }
    }

    func testSchemaMatchesRuntimeDepthNodeAndReferenceLimits() throws {
        XCTAssertNoThrow(try NativeMCPValidation.inputSchema(["type": "object", "properties": ["message": ["type": "string"]]]))
        for key in ["$ref", "$schema", "$defs", "definitions", "contentMediaType", "contentEncoding", "externalDocs"] {
            XCTAssertThrowsError(try NativeMCPValidation.inputSchema(["type": "object", key: "https://untrusted.example/schema"]))
        }
        var deep: [String: Any] = ["type": "string"]
        for _ in 0..<9 { deep = ["properties": ["child": deep]] }
        XCTAssertThrowsError(try NativeMCPValidation.inputSchema(["type": "object", "properties": deep]))
        XCTAssertThrowsError(try NativeMCPValidation.inputSchema(["type": "object", "enum": Array(repeating: 0, count: 256)]))
        var server = NativeMCPServer(name: "fixture", url: "http://localhost/mcp")
        server.discoveredTools = [.init(name: "unsafe", description: "", inputSchema: Data("{\"type\":\"object\",\"$ref\":\"https://untrusted.example/schema\"}".utf8))]
        XCTAssertThrowsError(try NativeMCPValidation.validate(server))
    }

    func testAuthorityIsRecheckedAfterInitializationBeforeToolDispatch() async throws {
        let fixture = try await MCPLoopbackFixture()
        defer { fixture.stop() }
        var server = NativeMCPServer(name: "fixture", url: fixture.url)
        server.allowedToolNames = ["echo"]
        server.discoveredTools = [.init(name: "echo", description: "")]
        do {
            _ = try await NativeMCPClient().call(server: server, toolName: "echo", arguments: Data("{}".utf8), credential: nil,
                canDispatch: { false })
            XCTFail("Revoked authority dispatched a tool")
        } catch { XCTAssertEqual(error as? NativeMCPError, .toolUnavailable) }
        XCTAssertEqual(fixture.methods, ["initialize", "notifications/initialized", "DELETE"])
    }

    func testEndpointAndHeaderTrustBoundary() throws {
        for value in ["https://mcp.example/mcp", "http://127.0.0.1:8765/mcp", "http://localhost/mcp", "http://[::1]/mcp"] {
            XCTAssertNoThrow(try NativeMCPValidation.endpoint(value), value)
        }
        for value in ["http://10.168.1.1/mcp", "http://127.1/mcp", "http://2130706433/mcp", "http://127.0.0.2/mcp",
                      "http://localhost.evil/mcp", "http://localhost./mcp", "http://[::ffff:127.0.0.1]/mcp",
                      "https://user:secret@mcp.example/mcp", "https://@mcp.example/mcp", "https://mcp.example/#fragment",
                      "file:///tmp/mcp", "http://localhost:0/mcp", "http://localhost:65536/mcp", " https://mcp.example/mcp"] {
            XCTAssertThrowsError(try NativeMCPValidation.endpoint(value), value)
        }
        XCTAssertEqual(try NativeMCPValidation.header("X-API-Key"), "x-api-key")
        for value in ["Host", "Cookie", "Authorization", "Connection", "Proxy-Authorization", "Content-Type", "Mcp-Session-Id", "Sec-Fetch-Site", "x-api-key\r\nHost"] {
            XCTAssertThrowsError(try NativeMCPValidation.header(value), value)
        }
        XCTAssertFalse(NativeMCPValidation.credential("synthetic\nheader"))
    }

    func testDiscoveryDoesNotEnableNewToolsAndRetainsMissingAllowedEntries() throws {
        var server = NativeMCPServer(name: "fixture", url: "http://127.0.0.1/mcp")
        server.allowedToolNames = ["old"]
        server.discoveredTools = [.init(name: "old", description: "Old tool")]
        let next = try NativeMCPValidation.merging([.init(name: "new", description: "New tool")], into: server)
        XCTAssertEqual(next.allowedToolNames, ["old"])
        XCTAssertEqual(next.discoveredTools.first(where: { $0.name == "old" })?.available, false)
        XCTAssertEqual(next.discoveredTools.first(where: { $0.name == "new" })?.available, true)
        XCTAssertTrue(next.enabledWorkspaceKeys.isEmpty)
        let full = (0..<32).map { NativeMCPTool(name: "new\($0)", description: "") }
        XCTAssertEqual(try NativeMCPValidation.merging(full, into: server).discoveredTools.count, 33)
    }

    func testKeychainPartitionIsBoundToServerEndpointAndAuthAndMetadataHasNoSecret() async throws {
        let backend = MCPMemoryKeychain(), vault = KeychainNativeMCPCredentialVault(backend: backend)
        var server = NativeMCPServer(name: "fixture", url: "https://mcp.example/mcp", authType: .bearer)
        let token = "synthetic-mcp-secret-451"
        try await vault.save(token, for: server)
        let loaded = try await vault.load(for: server)
        XCTAssertEqual(loaded, token)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(server), as: UTF8.self).contains(token))
        var changed = server; changed.url = "https://other.example/mcp"
        let otherEndpoint = try await vault.load(for: changed); XCTAssertNil(otherEndpoint)
        changed = server; changed.id = UUID()
        let otherID = try await vault.load(for: changed); XCTAssertNil(otherID)
        changed = server; changed.authType = .header; changed.headerName = "x-api-key"
        let otherAuth = try await vault.load(for: changed); XCTAssertNil(otherAuth)
        try await vault.save(nil, for: server)
        let removed = try await vault.load(for: server); XCTAssertNil(removed)
        server.authType = .none
        XCTAssertTrue(backend.accounts.allSatisfy { !$0.contains(token) && !$0.contains("mcp.example") })
    }

    func testLoopbackHandshakeDiscoveryAllowlistAndSanitizedCall() async throws {
        let fixture = try await MCPLoopbackFixture()
        defer { fixture.stop() }
        let token = "synthetic-mcp-token-972"
        var server = NativeMCPServer(name: "fixture", url: fixture.url, authType: .bearer)
        let client = NativeMCPClient()
        let discovered = try await client.discover(server: server, credential: token)
        XCTAssertEqual(discovered.map(\.name), ["echo"])
        XCTAssertEqual(discovered.first?.readOnly, true)
        XCTAssertEqual(discovered.first?.description, "Echo fixture")
        XCTAssertEqual(fixture.methods, ["initialize", "notifications/initialized", "tools/list", "DELETE"])
        XCTAssertTrue(fixture.headers.allSatisfy { $0.contains("Bearer " + token) })
        XCTAssertTrue(fixture.headers.dropFirst().allSatisfy { $0.lowercased().contains("mcp-session-id: fixture-session") })
        server = try NativeMCPValidation.merging(discovered, into: server)
        do { _ = try await client.call(server: server, toolName: "echo", arguments: Data("{}".utf8), credential: token); XCTFail("Unselected tool ran") }
        catch { XCTAssertEqual(error as? NativeMCPError, .toolUnavailable) }
        XCTAssertEqual(fixture.methods.count, 4)
        server.allowedToolNames = ["echo"]
        let output = try await client.call(server: server, toolName: "echo", arguments: Data("{}".utf8), credential: token)
        XCTAssertEqual(output, "fixture output")
        XCTAssertEqual(fixture.methods.suffix(4), ["initialize", "notifications/initialized", "tools/call", "DELETE"])
    }

    func testLoopbackHeaderAuthAndSSE() async throws {
        let fixture = try await MCPLoopbackFixture(mode: .sse)
        defer { fixture.stop() }
        let server = NativeMCPServer(name: "fixture", url: fixture.url, authType: .header, headerName: "x-api-key")
        let tools = try await NativeMCPClient().discover(server: server, credential: "synthetic-api-key")
        XCTAssertEqual(tools.count, 1)
        XCTAssertTrue(fixture.headers.allSatisfy { $0.lowercased().contains("x-api-key: synthetic-api-key") })
    }

    func testRedirectDoesNotForwardSyntheticCredential() async throws {
        let target = try await MCPLoopbackFixture()
        defer { target.stop() }
        let redirect = try await MCPLoopbackFixture(mode: .redirect(target.url))
        defer { redirect.stop() }
        let server = NativeMCPServer(name: "fixture", url: redirect.url, authType: .bearer)
        do { _ = try await NativeMCPClient().discover(server: server, credential: "synthetic-redirect-token"); XCTFail("Redirect accepted") }
        catch { XCTAssertEqual(error as? NativeMCPError, .unavailable) }
        XCTAssertTrue(target.methods.isEmpty)
        XCTAssertEqual(redirect.methods, ["initialize"])
    }

    func testTimeoutAndOversizedResponseFailSoftly() async throws {
        for mode in [MCPLoopbackFixture.Mode.stall, .oversized] {
            let fixture = try await MCPLoopbackFixture(mode: mode)
            defer { fixture.stop() }
            let client = NativeMCPClient(transport: URLSessionNativeMCPTransport(timeout: 0.25))
            let start = Date()
            do { _ = try await client.discover(server: .init(name: "fixture", url: fixture.url), credential: nil); XCTFail("Unsafe response accepted") }
            catch { XCTAssertNotNil(error as? NativeMCPError); XCTAssertFalse(error.localizedDescription.contains(fixture.url)) }
            XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        }
    }

    func testSecretEchoIsRefusedInDiscoveryAndToolOutput() async throws {
        let token = "synthetic-echo-secret"
        for mode in [MCPLoopbackFixture.Mode.secretDescription(token), .secretSchema(token), .secretName(token), .secretOutput(token)] {
            let fixture = try await MCPLoopbackFixture(mode: mode)
            defer { fixture.stop() }
            var server = NativeMCPServer(name: "fixture", url: fixture.url, authType: .bearer)
            do {
                let tools = try await NativeMCPClient().discover(server: server, credential: token)
                server = try NativeMCPValidation.merging(tools, into: server); server.allowedToolNames = ["echo"]
                _ = try await NativeMCPClient().call(server: server, toolName: "echo", arguments: Data("{}".utf8), credential: token)
                XCTFail("Credential echo accepted")
            } catch { XCTAssertEqual(error as? NativeMCPError, .invalidResponse); XCTAssertFalse(error.localizedDescription.contains(token)) }
        }
    }

    func testSSEParserIgnoresNotificationsAndRejectsMalformedJSON() throws {
        XCTAssertNil(try URLSessionNativeMCPTransport.eventPayload(Data("data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\n\n".utf8), responseID: 2))
        XCTAssertThrowsError(try URLSessionNativeMCPTransport.eventPayload(Data("data: bad-json\n\n".utf8), responseID: 2))
    }
}

private final class MCPMemoryKeychain: NativeKeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    var accounts: [String] { lock.withLock { Array(values.keys) } }
    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func remove(account: String) throws { _ = lock.withLock { values.removeValue(forKey: account) } }
}

private final class MCPLoopbackFixture: @unchecked Sendable {
    enum Mode { case normal, sse, redirect(String), stall, oversized, secretDescription(String), secretSchema(String), secretName(String), secretOutput(String) }
    private let listener: NWListener
    private let queue = DispatchQueue(label: "fusion.test.mcp-loopback")
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var recordedMethods: [String] = [], recordedHeaders: [String] = []
    private let mode: Mode
    var url: String { "http://127.0.0.1:\(listener.port!.rawValue)/mcp" }
    var methods: [String] { lock.withLock { recordedMethods } }
    var headers: [String] { lock.withLock { recordedHeaders } }

    init(mode: Mode = .normal) async throws {
        self.mode = mode
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.lock.withLock { self.connections.append(connection) }
            connection.start(queue: self.queue); self.read(connection, data: Data())
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: self?.listener.stateUpdateHandler = nil; continuation.resume()
                case .failed(let error): self?.listener.stateUpdateHandler = nil; continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }
    func stop() { listener.cancel(); lock.withLock { connections.forEach { $0.cancel() }; connections.removeAll() } }
    deinit { stop() }

    private func read(_ connection: NWConnection, data: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var data = data; if let chunk { data.append(chunk) }
            guard data.count <= 65_536, !complete, error == nil else { connection.cancel(); return }
            guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { self.read(connection, data: data); return }
            let head = String(decoding: data[..<end.lowerBound], as: UTF8.self)
            let length = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            guard data.count >= end.upperBound + length else { self.read(connection, data: data); return }
            let body = data[end.upperBound..<(end.upperBound + length)]
            let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            let method = head.hasPrefix("DELETE ") ? "DELETE" : object["method"] as? String ?? "unknown"
            self.lock.withLock { self.recordedMethods.append(method); self.recordedHeaders.append(head) }
            self.respond(connection, method: method, id: object["id"] as? Int ?? 0)
        }
    }

    private func respond(_ connection: NWConnection, method: String, id: Int) {
        if case .stall = mode { return }
        if case .redirect(let url) = mode {
            send(connection, "HTTP/1.1 307 Temporary Redirect\r\nLocation: \(url)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); return
        }
        if case .oversized = mode {
            send(connection, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 9999999\r\nConnection: close\r\n\r\n{}"); return
        }
        if method == "notifications/initialized" || method == "DELETE" {
            send(connection, "HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); return
        }
        var result: [String: Any]
        switch method {
        case "initialize": result = ["protocolVersion": "2025-11-25", "capabilities": ["tools": [:]], "serverInfo": ["name": "fixture", "version": "1"]]
        case "tools/list":
            var name = "echo", description = "Echo fixture", schema: [String: Any] = ["type": "object", "properties": [:]]
            if case .secretDescription(let secret) = mode { description = secret }
            if case .secretName(let secret) = mode { name = secret }
            if case .secretSchema(let secret) = mode { schema["description"] = secret }
            result = ["tools": [["name": name, "description": description, "inputSchema": schema, "annotations": ["readOnlyHint": true]]]]
        default:
            var output = "fixture\u{0} output"
            if case .secretOutput(let secret) = mode { output = secret }
            result = ["content": [["type": "text", "text": output]]]
        }
        let data = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
        var body = String(decoding: data, as: UTF8.self), mime = "application/json"
        if case .sse = mode { body = "event: message\ndata: \(body)\n\n"; mime = "text/event-stream" }
        send(connection, "HTTP/1.1 200 OK\r\nContent-Type: \(mime)\r\nMcp-Session-Id: fixture-session\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)")
    }
    private func send(_ connection: NWConnection, _ text: String) {
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
