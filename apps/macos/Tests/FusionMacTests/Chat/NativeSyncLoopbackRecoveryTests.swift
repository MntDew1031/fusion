import Foundation
import FusionCore
import Network
import XCTest
@testable import FusionMac

/// Real TCP plus the production HTTP transport, with synthetic requests only.
/// Coordinator durability is covered separately; this does not simulate OS wake.
final class NativeSyncLoopbackRecoveryTests: XCTestCase {
    func testChatCommittedPushWithTruncatedResponseRecoversByReceiptOverLoopback() async throws {
        let server = try await SyncRecoveryLoopbackServer()
        defer { server.stop() }
        let grant = try grant(port: server.port, scope: .chatSync)
        let chatID = UUID().uuidString.lowercased(), messageID = UUID().uuidString.lowercased()
        let request = try NativeChatSyncPrepared([.init(entry: .message(.init(chatId: chatID,
            messageId: messageID, createdAt: 1_000, role: .user, text: "Synthetic loopback message",
            reasoningSummary: nil, citations: nil, toolSummaries: nil, attachments: nil)), expectedRevision: nil)])
        let outcome = NativeChatSyncOutcome(results: [.init(status: .applied, chatId: chatID,
            messageId: messageID, revision: nil, currentRevision: nil, code: nil)])
        let result = try JSONSerialization.jsonObject(with: JSONEncoder().encode(outcome))
        try server.setReceipt(operationID: request.operationId, result: result)
        let client = NativeChatSyncClient(grant: grant, transport: transport(), authorize: {}, now: { .now })
        do {
            _ = try await client.dispatch(request)
            XCTFail("A truncated response cannot acknowledge the committed push")
        } catch { XCTAssertEqual(error as? NativeIdentityError, .transportUnavailable) }
        let reopened = try JSONDecoder().decode(NativeChatSyncPrepared.self, from: JSONEncoder().encode(request))
        let recovered = try await client.receipt(reopened)
        XCTAssertEqual(recovered, outcome)
        assertRequests(server, path: "/api/native/v1/chat-sync", operationID: request.operationId, body: request.bytes)
    }

    func testVaultCommittedPushWithTruncatedResponseRecoversByReceiptOverLoopback() async throws {
        let server = try await SyncRecoveryLoopbackServer()
        defer { server.stop() }
        let grant = try grant(port: server.port, scope: .vaultSync)
        let handshake = NativeHostedHandshake(serverVersion: "0.19.14", protocolVersion: 1,
            minClientProtocol: 1, maxClientProtocol: 1, capabilities: ["vault-sync-v1"])
        let client = NativeVaultSyncClient(grant: grant, handshake: handshake,
            handshakeIssuer: grant.session.issuer, transport: transport())
        let text = "Synthetic loopback note"
        let request = try client.prepareBatch([.write(path: "shared/loopback.md", expectedRevision: nil, content: text)])
        let revision = NativeMemoryVaultPortability.digest(text)
        try server.setReceipt(operationID: request.id, result: [
            "results": [["index": 0, "status": "applied", "revision": revision]],
            "sourceOfTruth": "mac", "preferredResolution": "review_mac"
        ])
        do {
            _ = try await client.dispatch(request)
            XCTFail("A truncated response cannot acknowledge the committed push")
        } catch { XCTAssertEqual(error as? NativeIdentityError, .transportUnavailable) }
        let reopened = try JSONDecoder().decode(NativeVaultSyncPreparedOperation.self, from: JSONEncoder().encode(request))
        guard case .batch(let recovered)? = try await client.receipt(for: reopened) else {
            return XCTFail("The committed batch must be recovered by receipt")
        }
        XCTAssertEqual(recovered.results.count, 1)
        XCTAssertEqual(recovered.results.first?.revision, revision)
        assertRequests(server, path: "/api/native/v1/vault-sync", operationID: request.id, body: request.body)
    }

    private func transport() -> CookieFreeNativeHTTPTransport {
        CookieFreeNativeHTTPTransport(requestTimeout: 3, resourceTimeout: 5)
    }

    private func grant(port: UInt16, scope: NativeHostedConsentScope) throws -> NativeSessionGrant {
        let issuer = try NativeIssuer("http://127.0.0.1:\(port)")
        let session = try NativeSession(issuer: issuer, sessionId: UUID(),
            account: NativeAccount(ownerId: "synthetic-loopback-owner", displayName: "Synthetic fixture",
                email: "fixture@example.invalid"), expiresAt: .now + 600,
            capabilities: NativeCapability.allCases, consentScope: scope)
        return try .init(session: session, accessToken: NativeAccessToken("fna1_" + String(repeating: "s", count: 43)))
    }

    private func assertRequests(_ server: SyncRecoveryLoopbackServer, path: String,
                                operationID: String, body: Data, file: StaticString = #filePath, line: UInt = #line) {
        let requests = server.requests
        XCTAssertEqual(requests.map(\.method), ["POST", "GET"], file: file, line: line)
        XCTAssertEqual(requests.first?.target, path, file: file, line: line)
        XCTAssertEqual(requests.first?.body, body, file: file, line: line)
        guard let target = requests.last?.target,
              let url = URLComponents(string: "http://127.0.0.1" + target) else {
            return XCTFail("Missing receipt request", file: file, line: line)
        }
        XCTAssertEqual(url.path, path, file: file, line: line)
        XCTAssertEqual(url.queryItems, [.init(name: "operationId", value: operationID)], file: file, line: line)
        XCTAssertEqual(requests.last?.body, Data(), file: file, line: line)
    }
}

/// Adapted from the repository's AdmissionLoopbackServer. The listener accepts
/// only 127.0.0.1, caps input, and retains request bodies/targets without headers.
private final class SyncRecoveryLoopbackServer: @unchecked Sendable {
    struct Request { let method: String; let target: String; let body: Data }
    private let listener: NWListener
    private let lock = NSLock()
    private var accepted: [NWConnection] = []
    private var captured: [Request] = []
    private var receipt = Data()
    private(set) var port: UInt16 = 0
    var requests: [Request] { lock.withLock { captured } }

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = SyncRecoveryLoopbackReady()
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.finish(true) }
            if case .failed = state { ready.finish(false) }
        }
        let queue = DispatchQueue(label: "fusion.tests.sync-recovery-loopback")
        listener.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 3) { ready.finish(false) }
        guard await ready.wait(), let port = listener.port?.rawValue else {
            listener.cancel()
            throw NativeIdentityError.transportUnavailable
        }
        self.port = port
    }

    func setReceipt(operationID: String, result: Any) throws {
        let data = try JSONSerialization.data(withJSONObject: ["operationId": operationID,
            "status": "completed", "httpStatus": 200, "result": result])
        lock.withLock { receipt = data }
    }

    func stop() {
        listener.cancel()
        let connections = lock.withLock { accepted }
        connections.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { accepted.append(connection) }
        connection.start(queue: DispatchQueue(label: "fusion.tests.sync-recovery-connection"))
        read(connection, accumulated: Data())
    }

    private func read(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var bytes = accumulated
            if let chunk { bytes.append(chunk) }
            guard bytes.count <= 65_536, error == nil else { connection.cancel(); return }
            guard let end = bytes.range(of: Data("\r\n\r\n".utf8)) else {
                if complete { connection.cancel() } else { self.read(connection, accumulated: bytes) }
                return
            }
            let head = String(decoding: bytes[..<end.lowerBound], as: UTF8.self)
            let lines = head.components(separatedBy: "\r\n")
            let length = lines.first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            guard length >= 0, length <= 32_768 else { connection.cancel(); return }
            guard bytes.count - end.upperBound >= length else {
                if complete { connection.cancel() } else { self.read(connection, accumulated: bytes) }
                return
            }
            let parts = (lines.first ?? "").split(separator: " ")
            guard parts.count == 3 else { connection.cancel(); return }
            let request = Request(method: String(parts[0]), target: String(parts[1]),
                body: Data(bytes[end.upperBound..<(end.upperBound + length)]))
            let (count, receipt) = self.lock.withLock {
                self.captured.append(request)
                return (self.captured.count, self.receipt)
            }
            let reply: Data
            if count == 1 {
                // Send success headers but terminate before the declared body.
                reply = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 100\r\nConnection: close\r\n\r\n{".utf8)
            } else {
                reply = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(receipt.count)\r\nConnection: close\r\n\r\n".utf8) + receipt
            }
            connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}

private final class SyncRecoveryLoopbackReady: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Bool?
    private var waiter: CheckedContinuation<Bool, Never>?
    func finish(_ value: Bool) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = value
        let waiter = self.waiter; self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: value)
    }
    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let result { lock.unlock(); continuation.resume(returning: result); return }
            waiter = continuation
            lock.unlock()
        }
    }
}
