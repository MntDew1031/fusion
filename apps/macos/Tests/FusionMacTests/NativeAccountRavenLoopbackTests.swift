import Darwin
import Foundation
import FusionCore
import Security
import XCTest
@testable import FusionMac

/// Opt-in, synthetic-account acceptance against the pinned web-r1 handlers.
/// Credentials stay inside this process and private fixture pipes.
final class NativeAccountRavenLoopbackTests: XCTestCase {
    func testPinnedWebDiscoveryStreamDecisionAndReplay() async throws {
        guard let root = ProcessInfo.processInfo.environment["FUSION_ACCOUNT_RAVEN_LOOPBACK"] else {
            throw XCTSkip("Set FUSION_ACCOUNT_RAVEN_LOOPBACK to the prepared 79E fixture directory")
        }
        let fixture = try RavenWebFixture(root: URL(fileURLWithPath: root))
        defer { fixture.close() }
        let ready = try fixture.next(type: "ready")
        guard let origin = ready["origin"] as? String, let url = URL(string: origin),
              url.scheme == "https", url.host == "127.0.0.1", url.port != nil,
              let bearer = ready["clientBearer"] as? String, let other = ready["otherBearer"] as? String,
              let agentID = ready["agentId"] as? String else { throw FixtureFailure.invalid }
        let certificate = try RavenAnchoredProtocol.certificate(at: URL(fileURLWithPath: root).appendingPathComponent("web-fixture-cert.pem"))
        RavenAnchoredProtocol.install(origin: url, certificate: certificate)
        defer { RavenAnchoredProtocol.clear() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RavenAnchoredProtocol.self]
        let transport = CookieFreeNativeHTTPTransport(configuration: configuration)
        let grant = try makeGrant(origin: origin, bearer: bearer)
        let owner = NativeAccountRavenClient(grant: grant, transport: transport, streamConfiguration: configuration)
        let stranger = NativeAccountRavenClient(grant: try makeGrant(origin: origin, bearer: other),
                                                transport: transport, streamConfiguration: configuration)
        for path in ["/api/native/v1/capabilities", "/api/native/v1/handshake"] {
            var request = URLRequest(url: grant.session.issuer.endpoint(path))
            request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
            let response = try await transport.send(request, maximumResponseBytes: 65_536)
            XCTAssertEqual(response.statusCode, 200)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: response.data) as? [String: Any])
            XCTAssertTrue((json["capabilities"] as? [String])?.contains("account-raven-v1") == true)
        }
        let agents = try await owner.agents()
        XCTAssertEqual(agents.map(\.id), [agentID])
        XCTAssertEqual(agents.first?.defaultModelID, "fixture-model")
        XCTAssertEqual(agents.first?.models.first?.name, "Fixture Model")
        let otherAgents = try await stranger.agents()
        XCTAssertTrue(otherAgents.isEmpty)

        let run = UUID()
        let stream = try await owner.start(.init(agentID: agentID, runID: run, chatID: UUID(),
            text: "Synthetic fixture prompt", modelID: "fixture-model", sentAt: Int64(Date().timeIntervalSince1970 * 1000)))
        var iterator = stream.makeAsyncIterator()
        let started = try await iterator.next()
        XCTAssertEqual(started?.kind, .started)
        XCTAssertEqual(started?.seq, 1)
        let accepted = try fixture.next(type: "command")
        XCTAssertEqual(accepted["accepted"] as? Bool, true)
        XCTAssertEqual(accepted["modelId"] as? String, "fixture-model")
        let approvalID = UUID().uuidString
        try fixture.event(run: run, type: "approval", fields: ["approvalId": approvalID, "summary": "Synthetic approval",
            "deadline": Int64(Date().addingTimeInterval(300).timeIntervalSince1970 * 1000)])
        let approval = try await iterator.next()
        guard case .approval(let id, _, _)? = approval?.kind else { throw FixtureFailure.invalid }
        XCTAssertEqual(id, approvalID)
        // Worker wins first. The client's later allow must return authoritative deny.
        try fixture.event(run: run, type: "decision", fields: ["approvalId": approvalID, "allow": false])
        let allow = try await owner.decide(runID: run, approvalID: approvalID, allow: true)
        XCTAssertFalse(allow)
        let decision = try await iterator.next()
        XCTAssertEqual(decision?.kind, .approvalResult(id: approvalID, allow: false))
        XCTAssertEqual(decision?.seq, 3)
        try fixture.event(run: run, type: "reply", fields: ["text": "Synthetic reply 🐦"])
        try fixture.event(run: run, type: "finished", fields: ["reason": "complete"])
        let reply = try await iterator.next()
        let finish = try await iterator.next()
        XCTAssertEqual(reply?.kind, .reply("Synthetic reply 🐦"))
        XCTAssertEqual(finish?.kind, .finished(.complete))
        let end = try await iterator.next()
        XCTAssertNil(end)
        var replayed: [NativeAccountRavenEvent] = []
        for try await event in try await owner.resume(runID: run, after: 3) { replayed.append(event) }
        XCTAssertEqual(replayed.map(\.seq), [4, 5])
        XCTAssertEqual(replayed.map(\.kind), [.reply("Synthetic reply 🐦"), .finished(.complete)])
        // Reverse the approval race on a fresh run, then verify an actual Stop terminal.
        let clientFirstRun = UUID()
        var clientFirst = try await start(owner, agentID: agentID, runID: clientFirstRun).makeAsyncIterator()
        let clientFirstStarted = try await clientFirst.next()
        XCTAssertEqual(clientFirstStarted?.kind, .started)
        _ = try fixture.next(type: "command")
        let clientFirstApproval = UUID().uuidString
        try fixture.event(run: clientFirstRun, type: "approval", fields: ["approvalId": clientFirstApproval,
            "summary": "Client-first synthetic approval",
            "deadline": Int64(Date().addingTimeInterval(300).timeIntervalSince1970 * 1000)])
        let pendingClientFirst = try await clientFirst.next()
        guard case .approval(let clientFirstID, _, _)? = pendingClientFirst?.kind else { throw FixtureFailure.invalid }
        XCTAssertEqual(clientFirstID, clientFirstApproval)
        let clientWinner = try await owner.decide(runID: clientFirstRun, approvalID: clientFirstApproval, allow: true)
        XCTAssertTrue(clientWinner)
        let lateWorker = try fixture.command(type: "event", fields: ["runId": clientFirstRun.uuidString,
            "event": "decision", "fields": ["approvalId": clientFirstApproval, "allow": false]])
        XCTAssertEqual(lateWorker["status"] as? Int, 200)
        XCTAssertEqual((lateWorker["body"] as? [String: Any])?["allow"] as? Bool, true)
        let clientDecision = try await clientFirst.next()
        XCTAssertEqual(clientDecision?.kind, .approvalResult(id: clientFirstApproval, allow: true))
        try await owner.stop(runID: clientFirstRun)
        let stopped = try await clientFirst.next()
        XCTAssertEqual(stopped?.kind, .finished(.stopped))
        let stoppedEnd = try await clientFirst.next()
        XCTAssertNil(stoppedEnd)

        // Raven Off must fence an already-open source socket, not only discovery.
        let offRun = UUID()
        var offStream = try await start(owner, agentID: agentID, runID: offRun).makeAsyncIterator()
        let beforeOff = try await offStream.next()
        XCTAssertEqual(beforeOff?.kind, .started)
        _ = try fixture.next(type: "command")
        _ = try fixture.command(type: "ravenOff")
        let removed = try await owner.agents()
        XCTAssertTrue(removed.isEmpty)
        let offTerminal = try await offStream.next()
        XCTAssertEqual(offTerminal?.kind, .error("agent_unavailable"))
        let offEnd = try await offStream.next()
        XCTAssertNil(offEnd)

        // Expiry changes the managed lease clock, never the Mac clock or production credentials.
        _ = try fixture.command(type: "ravenOn")
        _ = try fixture.command(type: "leaseExpire")
        let offline = try await owner.agents()
        XCTAssertEqual(offline.first?.status, .offline)
        do {
            for try await _ in try await start(owner, agentID: agentID, runID: UUID()) {}
            XCTFail("Offline Raven accepted a new run")
        } catch {
            XCTAssertEqual(error as? NativeAccountRavenError, .server(status: 503, code: "agent_offline"))
        }
        _ = try fixture.command(type: "setOnline")
        _ = try fixture.command(type: "signOut")
        do {
            _ = try await owner.agents()
            XCTFail("Revoked native bearer retained discovery access")
        } catch {
            XCTAssertEqual(error as? NativeAccountRavenError, .server(status: 401, code: "session_revoked"))
        }
        try fixture.finish()
    }

    private func start(_ client: NativeAccountRavenClient, agentID: String, runID: UUID) async throws
        -> AsyncThrowingStream<NativeAccountRavenEvent, Error> {
        try await client.start(.init(agentID: agentID, runID: runID, chatID: UUID(),
            text: "Synthetic fixture prompt", modelID: "fixture-model", sentAt: Int64(Date().timeIntervalSince1970 * 1000)))
    }

    private func makeGrant(origin: String, bearer: String) throws -> NativeSessionGrant {
        let session = try NativeSession(issuer: NativeIssuer(origin), sessionId: UUID(),
            account: NativeAccount(ownerId: "synthetic", displayName: "Fixture", email: "fixture@example.test"),
            expiresAt: Date().addingTimeInterval(600), capabilities: NativeCapability.allCases)
        return NativeSessionGrant(session: session, accessToken: try NativeAccessToken(bearer))
    }
}

private enum FixtureFailure: Error {
    case invalid, timeout
    case processFailed(waitingFor: String, exitStatus: Int32?, diagnostic: String?)
}

private final class RavenWebFixture {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private var closed = false
    init(root: URL) throws {
        process.executableURL = root.deletingLastPathComponent().appendingPathComponent("tools/node-v24.22.3-darwin-arm64/bin/node")
        // The pinned TypeScript loader resolves the web source aliases from its working directory.
        process.currentDirectoryURL = root.appendingPathComponent("web-fixture-src", isDirectory: true)
        process.arguments = ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types",
            "--import=" + root.appendingPathComponent("web-fixture-src/scripts/register-ts-test-loader.mjs").path,
            root.appendingPathComponent("web-fixture-server.mts").path]
        process.environment = ["PATH": "/usr/bin:/bin", "TMPDIR": root.appendingPathComponent("web-fixture-tmp").path,
            "NODE_EXTRA_CA_CERTS": root.appendingPathComponent("web-fixture-cert.pem").path]
        process.standardInput = input; process.standardOutput = output; process.standardError = errors
        try process.run()
    }
    func next(type: String, id: String? = nil, operation: String? = nil) throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            var data = Data()
            while true {
                var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
                let left = max(1, Int32(deadline.timeIntervalSinceNow * 1000))
                guard poll(&descriptor, 1, left) > 0 else { throw FixtureFailure.timeout }
                let byte = try output.fileHandleForReading.read(upToCount: 1) ?? Data()
                guard let first = byte.first else { throw failure(waitingFor: operation ?? type) }
                if first == 10 { break }
                data.append(first)
                guard data.count < 65_536 else { throw FixtureFailure.invalid }
            }
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw FixtureFailure.invalid }
            if object["type"] as? String == type && (id == nil || object["id"] as? String == id) { return object }
        }
        throw FixtureFailure.timeout
    }
    func command(type: String, fields: [String: Any] = [:]) throws -> [String: Any] {
        var object = fields
        let id = UUID().uuidString
        object["type"] = type; object["id"] = id
        try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: object) + Data([10]))
        let response = try next(type: "result", id: id, operation: fields["event"] as? String ?? type)
        guard response["error"] == nil, let result = response["result"] as? [String: Any] else { throw FixtureFailure.invalid }
        return result
    }
    func event(run: UUID, type: String, fields: [String: Any]) throws {
        let result = try command(type: "event", fields: ["runId": run.uuidString, "event": type, "fields": fields])
        guard result["status"] as? Int == 200 else { throw FixtureFailure.invalid }
    }
    func finish() throws {
        _ = try command(type: "close")
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning && Date() < deadline { usleep(10_000) }
        guard !process.isRunning, process.terminationStatus == 0 else { throw failure(waitingFor: "close") }
        closed = true
    }
    private func failure(waitingFor operation: String) -> FixtureFailure {
        guard !process.isRunning else {
            return .processFailed(waitingFor: operation, exitStatus: nil, diagnostic: nil)
        }
        let data = (try? errors.fileHandleForReading.read(upToCount: 8192)) ?? Data()
        let stderr = String(decoding: data, as: UTF8.self)
        let diagnostic = ["ENOENT", "EACCES", "ERR_INVALID_STATE", "ERR_MODULE_NOT_FOUND",
                          "ERR_DLOPEN_FAILED", "UNSETTLED_TOP_LEVEL_AWAIT", "RangeError",
                          "TypeError", "ReferenceError", "AssertionError", "registration failed"]
            .first { stderr.contains($0) }
        return .processFailed(waitingFor: operation, exitStatus: process.terminationStatus, diagnostic: diagnostic)
    }
    func close() {
        guard !closed else { return }
        try? input.fileHandleForWriting.close()
        let deadline = Date().addingTimeInterval(3)
        while process.isRunning && Date() < deadline { usleep(10_000) }
        if process.isRunning { process.terminate() }
        closed = true
    }
    deinit { close() }
}

/// This test-only protocol preserves the real HTTPS request and forwards streamed
/// bytes. The only trust exception is the exact fixture certificate, evaluated
/// against the literal loopback host, on the fixture's ephemeral port.
private final class RavenAnchoredProtocol: URLProtocol {
    private struct Trust { let origin: URL; let certificate: SecCertificate }
    private static let lock = NSLock()
    private static var trust: Trust?
    private var session: URLSession?
    static func install(origin: URL, certificate: SecCertificate) { lock.withLock { trust = Trust(origin: origin, certificate: certificate) } }
    static func clear() { lock.withLock { trust = nil } }
    static func certificate(at url: URL) throws -> SecCertificate {
        let pem = try String(contentsOf: url, encoding: .utf8)
        let body = pem.components(separatedBy: .newlines).filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: body), let certificate = SecCertificateCreateWithData(nil, der as CFData) else {
            throw FixtureFailure.invalid
        }
        return certificate
    }
    override class func canInit(with request: URLRequest) -> Bool {
        lock.withLock {
            guard let trust, let url = request.url else { return false }
            return url.scheme == "https" && url.host == "127.0.0.1" && url.port == trust.origin.port
        }
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard Self.canInit(with: request), let trust = Self.lock.withLock({ Self.trust }) else {
            client?.urlProtocol(self, didFailWithError: FixtureFailure.invalid)
            return
        }
        let configuration = CookieFreeNativeHTTPTransport.makeConfiguration(from: .ephemeral, requestTimeout: 20, resourceTimeout: 25)
        configuration.protocolClasses = []
        let session = URLSession(configuration: configuration, delegate: Forwarder(self, trust: trust), delegateQueue: nil)
        self.session = session
        session.dataTask(with: request).resume()
    }
    override func stopLoading() { session?.invalidateAndCancel() }

    private final class Forwarder: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private weak var owner: RavenAnchoredProtocol?
        private let trust: Trust

        init(_ owner: RavenAnchoredProtocol, trust: Trust) {
            self.owner = owner
            self.trust = trust
        }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let space = challenge.protectionSpace
            guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
                  space.host == "127.0.0.1", space.port == trust.origin.port,
                  let serverTrust = space.serverTrust else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            let policy = SecPolicyCreateSSL(true, "127.0.0.1" as CFString)
            guard SecTrustSetPolicies(serverTrust, policy) == errSecSuccess,
                  SecTrustSetAnchorCertificates(serverTrust, [trust.certificate] as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(serverTrust, true) == errSecSuccess,
                  SecTrustEvaluateWithError(serverTrust, nil) else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let owner else { completionHandler(.cancel); return }
            owner.client?.urlProtocol(owner, didReceive: response, cacheStoragePolicy: .notAllowed)
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            if let owner { owner.client?.urlProtocol(owner, didLoad: data) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let owner {
                if let error { owner.client?.urlProtocol(owner, didFailWithError: error) }
                else { owner.client?.urlProtocolDidFinishLoading(owner) }
            }
            session.finishTasksAndInvalidate()
        }
    }
}

extension NativeAccountRavenLoopbackTests {
    @MainActor
    func testOlderCloudRetainsSharedHistoryPagingAndClearWithoutUnverifiedStarts() async throws {
        try await withSharedFixture { fixture, makeController in
            try await fixture.control("/__fixture/reset", [:])
            let first = makeController()
            defer { first.bind(scope: nil, grantID: nil, client: nil) }
            try await waitForSharedRaven("older Cloud remains readable") {
                first.transcriptGeneration != nil && first.isPeerOnline
            }
            for turn in 1...7 {
                try await fixture.control("/__fixture/turn", ["text": "From another device \(turn)", "reply": "Shared reply \(turn)"])
            }
            let reopened = makeController()
            defer { reopened.bind(scope: nil, grantID: nil, client: nil) }
            try await waitForSharedRaven("older Cloud latest page") { reopened.hasOlderMessages && reopened.messages.count == 12 }
            reopened.loadOlderMessages()
            try await waitForSharedRaven("older page prepended") { reopened.messages.count == 14 }
            XCTAssertEqual(reopened.messages.first?.text, "From another device 1")
            XCTAssertEqual(reopened.replyModelLabel(try XCTUnwrap(reopened.messages.last?.id)), "Fixture Local · Your server")

            reopened.draft = "Keep the exact  unsent draft\nwhen Cloud is too old."
            reopened.sendDraft()
            XCTAssertFalse(reopened.canSend)
            XCTAssertFalse(reopened.isRunActive)
            XCTAssertEqual(reopened.draft, "Keep the exact  unsent draft\nwhen Cloud is too old.")
            let original = try XCTUnwrap(reopened.transcriptGeneration)
            reopened.clearConversation(generation: original)
            try await waitForSharedRaven("shared Clear was acknowledged") {
                reopened.transcriptGeneration != original && reopened.messages.isEmpty
            }
            XCTAssertEqual(reopened.draft, "Keep the exact  unsent draft\nwhen Cloud is too old.")
            first.refreshThread()
            try await waitForSharedRaven("other client syncs Clear") {
                first.transcriptGeneration == reopened.transcriptGeneration && first.messages.isEmpty
            }
        }
    }

    @MainActor
    func testOlderCatalogAndMissingThreadNeverAuthorizeFallback() async throws {
        try await withSharedFixture { fixture, makeController in
            try await fixture.control("/__fixture/reset", [:])
            let controller = makeController()
            defer { controller.bind(scope: nil, grantID: nil, client: nil) }
            try await waitForSharedRaven("older catalog visible") { controller.models.count >= 2 }
            controller.draft = "Unsent  on an older server"
            for model in controller.models {
                controller.selectModel(model.id)
                XCTAssertFalse(controller.canSend)
                controller.sendDraft()
                XCTAssertEqual(controller.draft, "Unsent  on an older server")
                XCTAssertFalse(controller.isRunActive)
            }
            for status in [400, 404] {
                try await fixture.control("/__fixture/old-cloud", ["enabled": true, "status": status])
                let legacy = makeController()
                defer { legacy.bind(scope: nil, grantID: nil, client: nil) }
                try await waitForSharedRaven("older thread fallback keeps the surface") { legacy.showsLegacyChat }
                legacy.draft = "Legacy draft without a disclosed destination"
                legacy.sendDraft()
                XCTAssertEqual(legacy.draft, "Legacy draft without a disclosed destination")
                XCTAssertFalse(legacy.isRunActive)
            }
            try await fixture.control("/__fixture/old-cloud", ["enabled": false])
        }
    }

    @MainActor
    func testColdSharedStopUsesOriginalRunOnOlderCloud() async throws {
        try await withSharedFixture { fixture, makeController in
            try await fixture.control("/__fixture/reset", [:])
            try await fixture.control("/__fixture/busy", ["text": "Other device started this reply"])
            let controller = makeController()
            defer { controller.bind(scope: nil, grantID: nil, client: nil) }
            try await waitForSharedRaven("cold client sees the active run") { controller.hasSharedRun }
            XCTAssertFalse(controller.hasPendingApproval)
            controller.stop()
            try await waitForSharedRaven("Cloud confirms that the active run ended") { !controller.isRunActive }
            XCTAssertEqual(controller.messages.map(\.text), ["Other device started this reply"])
            XCTAssertNil(controller.chatError)
        }
    }

    @MainActor
    private func withSharedFixture(
        _ work: (SharedRavenFixture, () -> NativeAccountRavenController) async throws -> Void
    ) async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let fixturePath = environment["FUSION_ACCOUNT_RAVEN_SHARED_FIXTURE"] else {
            throw XCTSkip("Set FUSION_ACCOUNT_RAVEN_SHARED_FIXTURE to the pinned synthetic web-r3 fixture directory")
        }
        let fixture = try SharedRavenFixture(path: fixturePath)
        defer { RavenAnchoredProtocol.clear() }
        let identity = try await fixture.control("/__fixture/session")
        guard let bearer = identity["accessToken"] as? String,
              let ownerID = identity["ownerId"] as? String else { throw FixtureFailure.invalid }
        let grant = try makeGrant(origin: fixture.origin.absoluteString, bearer: bearer)
        let scope = NativeCredentialKey(account: .init(issuer: grant.session.issuer, ownerId: ownerID), sessionId: UUID())
        let client = NativeAccountRavenClient(grant: grant, transport: fixture.transport, streamConfiguration: fixture.configuration)
        try await work(fixture) {
            let controller = NativeAccountRavenController(ravenVisibilityEnabled: true)
            controller.bind(scope: scope, grantID: UUID(), client: client)
            return controller
        }
    }

    @MainActor
    private func waitForSharedRaven(_ condition: String, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        if !ready() {
            XCTFail("Timed out waiting for \(condition)")
            throw FixtureFailure.timeout
        }
    }
}

private struct SharedRavenFixture {
    let origin = URL(string: "https://127.0.0.1:4412")!
    let configuration: URLSessionConfiguration
    let transport: CookieFreeNativeHTTPTransport

    init(path: String) throws {
        let file = URL(fileURLWithPath: path).appendingPathComponent("synthetic-cert.pem")
        RavenAnchoredProtocol.install(origin: origin, certificate: try RavenAnchoredProtocol.certificate(at: file))
        configuration = .ephemeral
        configuration.protocolClasses = [RavenAnchoredProtocol.self]
        transport = CookieFreeNativeHTTPTransport(configuration: configuration)
    }

    @discardableResult
    func control(_ path: String, _ body: [String: Any]? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: path, relativeTo: origin)!)
        request.setValue("synthetic-79l-control", forHTTPHeaderField: "x-fixture-control")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let response = try await transport.send(request, maximumResponseBytes: 65_536)
        guard response.statusCode == 200, let value = try JSONSerialization.jsonObject(with: response.data) as? [String: Any]
        else { throw FixtureFailure.invalid }
        return value
    }
}
