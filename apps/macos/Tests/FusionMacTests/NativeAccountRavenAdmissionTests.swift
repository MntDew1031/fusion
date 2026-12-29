import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeAccountRavenAdmissionTests: XCTestCase {
    private let submitted = " \nOriginal  draft e\u{301}\n "
    private let edited = " \nNewer  draft a\u{301}\n "

    func testMarkedPlain429RefusesWithoutReplay() async throws {
        try await assertRefusal("marked-plain-429", status: 429, body: .plain)
    }

    func testMarkedCoded429RefusesWithoutReplay() async throws {
        try await assertRefusal("marked-coded-429", status: 429, body: .coded)
    }

    func testMarkedTemporary503RefusesWithoutReplay() async throws {
        try await assertRefusal("marked-plain-503", status: 503, body: .plain)
    }

    func testNewerEditWinsOverMarkedRefusal() async throws {
        try await assertRefusal("marked-newer-edit", status: 429, body: .coded, newerDraft: edited)
    }

    func testNewerIntentionalEmptyDraftWinsOverMarkedRefusal() async throws {
        try await assertRefusal("marked-newer-empty", status: 429, body: .coded, newerDraft: "")
    }

    func testUnmarkedPlain429ChecksOriginalRunAfterDelay() async throws {
        try await assertAmbiguous429("unmarked-plain-429", body: .plain)
    }

    func testUnmarkedCoded429ChecksOriginalRunAfterDelay() async throws {
        try await assertAmbiguous429("unmarked-coded-429", body: .coded)
    }

    func testMarkedReplayAtCursorZeroRemainsTemporary() async throws {
        try await withController(.ambiguous(.coded, replayPressure: true)) { controller, fixture, backoff in
            submit(controller)
            try await wait("pressure on the original cursor-zero replay") { await backoff.hasDelay(.seconds(2)) }
            XCTAssertTrue(controller.isRunActive)
            XCTAssertEqual(controller.draft, "")
            try await wait("the original reply completed") { !controller.isRunActive }
            let trace = fixture.snapshot()
            assertRequests(trace, cursors: [0, 0])
            XCTAssertGreaterThanOrEqual(trace.firstReplayDelay, 1)
            XCTAssertGreaterThanOrEqual(trace.replayInterval, 2)
            XCTAssertEqual(controller.messages.map(\.text), [submitted, "Synthetic reply."])
            XCTAssertEqual(controller.draft, "")
            XCTAssertNil(controller.recoverableDraft)
            XCTAssertNil(controller.chatError)
            record("marked-replay-cursor-zero", trace: trace, draft: controller.draft, delays: await backoff.delays)
        }
    }

    func testMarkedAuthenticationFailuresKeepExistingAccountHandling() async throws {
        for status in [401, 403] {
            try await withController(.refused(status, .plain)) { controller, fixture, backoff in
                submit(controller)
                try await wait("marked authentication failure ends the run") { !controller.isRunActive }
                let trace = fixture.snapshot()
                let delays = await backoff.delays
                assertRequests(trace, cursors: [])
                XCTAssertTrue(delays.isEmpty)
                XCTAssertEqual(controller.availability, status == 401 ? .signedOut : .revoked)
                XCTAssertFalse(controller.canSend)
                XCTAssertEqual(controller.draft, "")
                XCTAssertNil(controller.recoverableDraft)
                record("marked-auth-\(status)", trace: trace, draft: controller.draft, delays: delays)
            }
        }
    }

    func testMarkedReplay429CannotUndoAdmissionAndResumesAtCursor() async throws {
        try await withController(.accepted(.recover)) { controller, fixture, backoff in
            submit(controller)
            try await wait("temporary replay pressure") { await backoff.hasDelay(.seconds(2)) }
            XCTAssertTrue(controller.isRunActive)
            XCTAssertNotNil(controller.connectionNotice)
            XCTAssertFalse(controller.canSend)
            XCTAssertEqual(controller.messages.map(\.text), [submitted, "Synthetic "])
            XCTAssertEqual(controller.draft, "")
            XCTAssertEqual(fixture.snapshot().replays.count, 1)
            try await wait("one completed reply") { !controller.isRunActive }
            let trace = fixture.snapshot()
            assertRequests(trace, cursors: [2, 2])
            let delays = await backoff.delays
            XCTAssertEqual(delays, [.milliseconds(500), .seconds(2)])
            XCTAssertGreaterThanOrEqual(trace.replayInterval, 2)
            XCTAssertEqual(controller.messages.map(\.text), [submitted, "Synthetic reply."])
            XCTAssertEqual(controller.draft, "")
            XCTAssertNil(controller.recoverableDraft)
            XCTAssertNil(controller.chatError)
            record("marked-replay-429", trace: trace, draft: controller.draft, delays: delays)
        }
    }

    func testStopUsesOriginalRunDuringMarkedReplayBackoff() async throws {
        try await withController(.accepted(.stop)) { controller, fixture, backoff in
            submit(controller)
            try await wait("temporary replay pressure") { await backoff.hasDelay(.seconds(2)) }
            XCTAssertTrue(controller.isRunActive)
            XCTAssertNotNil(controller.connectionNotice)
            controller.stop()
            try await wait("acknowledged Stop") { !controller.isRunActive }
            let trace = fixture.snapshot()
            assertRequests(trace, cursors: [2], stopped: true)
            XCTAssertEqual(controller.messages.map(\.text), [submitted])
            XCTAssertEqual(controller.draft, "")
            XCTAssertNil(controller.recoverableDraft)
            XCTAssertNil(controller.chatError)
            record("stop-during-replay-429", trace: trace, draft: controller.draft, delays: await backoff.delays)
        }
    }

    func testAcceptedExpiryAndClearKeepOnlyNewUnsentDraft() async throws {
        try await withController(.accepted(.expire)) { controller, fixture, backoff in
            submit(controller)
            controller.draft = edited
            try await wait("accepted run expired") { !controller.isRunActive }
            XCTAssertEqual(controller.lastFailedRun?.code, "run_expired")
            XCTAssertEqual(controller.lastFailedRun?.lastSequence, 2)
            XCTAssertNil(controller.lastStartExpiredPrompt)
            XCTAssertNil(controller.recoverableDraft)
            XCTAssertTrue(controller.draft.utf8.elementsEqual(edited.utf8))
            controller.clearConversation(generation: try XCTUnwrap(controller.transcriptGeneration))
            try await wait("Clear changed the generation") { controller.transcriptGeneration == "cleared" }
            let trace = fixture.snapshot()
            assertRequests(trace, cursors: [2], clears: 1)
            XCTAssertTrue(controller.messages.isEmpty)
            XCTAssertNil(controller.lastStartExpiredPrompt)
            XCTAssertNil(controller.recoverableDraft)
            XCTAssertTrue(controller.draft.utf8.elementsEqual(edited.utf8))
            record("accepted-expiry-clear", trace: trace, draft: controller.draft, delays: await backoff.delays)
        }
    }

    private func assertRefusal(_ name: String, status: Int, body: RavenAdmissionHTTPFixture.Body,
                               newerDraft: String? = nil) async throws {
        try await withController(.refused(status, body)) { controller, fixture, backoff in
            submit(controller)
            if let newerDraft {
                // The initial Start task cannot complete before these MainActor edits.
                controller.draft = edited
                controller.draft = newerDraft
            }
            try await wait("confirmed refusal ends the run") { !controller.isRunActive }
            let trace = fixture.snapshot()
            let delays = await backoff.delays
            record(name, trace: trace, draft: controller.draft, delays: delays)
            assertRequests(trace, cursors: [])
            XCTAssertTrue(delays.isEmpty)
            XCTAssertTrue(controller.draft.utf8.elementsEqual((newerDraft ?? submitted).utf8))
            XCTAssertNil(controller.recoverableDraft)
            XCTAssertEqual(controller.lastFailedRun?.httpStatus, status)
            XCTAssertEqual(controller.lastFailedRun?.code, status == 429 ? "rate_limited" : "start_refused")
            XCTAssertTrue(controller.chatError?.contains("wasn’t sent") == true)
            XCTAssertTrue(controller.messages.isEmpty)
            XCTAssertFalse(controller.isReconnecting)
            XCTAssertEqual(controller.privacyChoices, .init())
        }
    }

    private func assertAmbiguous429(_ name: String, body: RavenAdmissionHTTPFixture.Body) async throws {
        try await withController(.ambiguous(body)) { controller, fixture, backoff in
            submit(controller)
            try await wait("429 backoff before replay") { await backoff.hasDelay(.seconds(1)) }
            XCTAssertTrue(fixture.snapshot().replays.isEmpty)
            XCTAssertTrue(controller.isRunActive)
            XCTAssertNotNil(controller.connectionNotice)
            XCTAssertEqual(controller.draft, "")
            try await wait("recovery completed") { !controller.isRunActive }
            let trace = fixture.snapshot()
            assertRequests(trace, cursors: [0])
            XCTAssertGreaterThanOrEqual(trace.firstReplayDelay, 1)
            XCTAssertEqual(controller.messages.map(\.text), [submitted, "Synthetic reply."])
            XCTAssertEqual(controller.draft, "")
            XCTAssertNil(controller.recoverableDraft)
            XCTAssertNil(controller.chatError)
            record(name, trace: trace, draft: controller.draft, delays: await backoff.delays)
        }
    }

    private func submit(_ controller: NativeAccountRavenController) {
        controller.draft = submitted
        controller.choosePrivacy(\.priorLocal, include: true)
        XCTAssertTrue(controller.privacyChoices.priorLocal)
        controller.sendDraft()
        XCTAssertTrue(controller.isRunActive)
        XCTAssertEqual(controller.privacyChoices, .init())
    }

    private func assertRequests(_ trace: RavenAdmissionHTTPFixture.Trace, cursors: [Int],
                                stopped: Bool = false, clears: Int = 0,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(trace.valid, file: file, line: line)
        XCTAssertEqual(trace.starts.count, 1, file: file, line: line)
        guard let start = trace.starts.first else { return }
        XCTAssertTrue(start.text.utf8.elementsEqual(submitted.utf8), file: file, line: line)
        XCTAssertEqual(start.wireID, UUID(uuidString: start.wireID)?.uuidString.lowercased(), file: file, line: line)
        XCTAssertEqual(start.choices, ["syncedContext": false, "priorLocal": true, "priorOtherProviders": false],
                       file: file, line: line)
        XCTAssertEqual(trace.replays.map(\.cursor), cursors, file: file, line: line)
        XCTAssertEqual(trace.replays.map(\.wireID), cursors.map { _ in start.wireID }, file: file, line: line)
        XCTAssertEqual(trace.stops, stopped ? [start.wireID] : [], file: file, line: line)
        XCTAssertEqual(trace.clears, clears, file: file, line: line)
    }

    private func withController(_ scenario: RavenAdmissionHTTPFixture.Scenario,
                                work: (NativeAccountRavenController, RavenAdmissionHTTPFixture, RavenAdmissionBackoff) async throws -> Void) async throws {
        let fixture = RavenAdmissionHTTPFixture(scenario)
        RavenAdmissionURLProtocol.install(fixture)
        defer { RavenAdmissionURLProtocol.install(nil) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RavenAdmissionURLProtocol.self]
        let issuer = try NativeIssuer("https://\(fixture.host)")
        let session = try NativeSession(issuer: issuer, sessionId: UUID(),
            account: .init(ownerId: "fixture-owner", displayName: "Fixture", email: "fixture@example.test"),
            expiresAt: Date().addingTimeInterval(600), capabilities: NativeCapability.allCases)
        let grant = NativeSessionGrant(session: session,
            accessToken: try NativeAccessToken("fna1_" + String(repeating: "F", count: 43)))
        let client = NativeAccountRavenClient(grant: grant,
            transport: CookieFreeNativeHTTPTransport(configuration: configuration),
            streamConfiguration: configuration, supportsPrivacy: true)
        let backoff = RavenAdmissionBackoff()
        let controller = NativeAccountRavenController(ravenVisibilityEnabled: true, sleep: { try await backoff.sleep($0) })
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: .init(account: .init(issuer: issuer, ownerId: "fixture-owner"),
                                     sessionId: session.sessionId), grantID: UUID(), client: client)
        try await wait("synthetic catalog and history") {
            controller.isPeerOnline && controller.transcriptGeneration != nil
        }
        // External routes must be selected explicitly, even when listed as the default.
        controller.selectModel("fixture-model")
        try await wait("synthetic external model is ready") { controller.canSend }
        try await work(controller, fixture, backoff)
    }

    private func wait(_ label: String, until ready: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !(await ready()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for \(label)")
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func record(_ name: String, trace: RavenAdmissionHTTPFixture.Trace, draft: String, delays: [Duration]) {
        let draftState = draft.utf8.elementsEqual(submitted.utf8) ? "original-exact"
            : draft.utf8.elementsEqual(edited.utf8) ? "newer-exact" : draft.isEmpty ? "empty" : "unexpected"
        let waits = delays.map { String($0.components.seconds * 1000 + $0.components.attoseconds / 1_000_000_000_000_000) }
        let elapsed = trace.starts.first.map { Int((ProcessInfo.processInfo.systemUptime - $0.at) * 1000) } ?? -1
        print("RAVEN_ADMISSION \(name) starts=\(trace.starts.count) replays=\(trace.replays.count) " +
              "cursors=\(trace.replays.map { String($0.cursor) }.joined(separator: ",")) " +
              "stops=\(trace.stops.count) clears=\(trace.clears) wait_ms=\(waits.joined(separator: ",")) " +
              "first_replay_ms=\(Int(trace.firstReplayDelay * 1000)) " +
              "replay_interval_ms=\(Int(trace.replayInterval * 1000)) elapsed_ms=\(elapsed) draft=\(draftState)")
    }
}

private actor RavenAdmissionBackoff {
    private(set) var delays: [Duration] = []

    func hasDelay(_ delay: Duration) -> Bool { delays.contains(delay) }

    func sleep(_ duration: Duration) async throws {
        if duration != .seconds(12) { delays.append(duration) } // Exclude the directory refresh interval.
        try await Task.sleep(for: duration)
    }
}

private final class RavenAdmissionHTTPFixture: @unchecked Sendable {
    enum Body {
        case plain, coded

        var text: String {
            switch self {
            case .plain: "Cloud temporarily busy"
            case .coded: #"{"error":{"code":"rate_limited"}}"#
            }
        }
        var mime: String { self == .plain ? "text/plain" : "application/json" }
    }

    enum Accepted { case recover, stop, expire }
    enum Scenario {
        case refused(Int, Body), ambiguous(Body, replayPressure: Bool = false), accepted(Accepted)
    }
    struct Trace {
        struct Start { let wireID: String; let text: String; let choices: [String: Bool]; let at: TimeInterval }
        struct Replay { let wireID: String; let cursor: Int; let at: TimeInterval }
        var starts: [Start] = []
        var replays: [Replay] = []
        var stops: [String] = []
        var clears = 0
        var valid = true
        var firstReplayDelay: TimeInterval {
            guard let start = starts.first, let replay = replays.first else { return 0 }
            return replay.at - start.at
        }
        var replayInterval: TimeInterval {
            guard let first = replays.first, let last = replays.last else { return 0 }
            return last.at - first.at
        }
    }
    struct Response {
        let status: Int
        let headers: [String: String]
        let body: Data

        init(_ payload: String, status: Int = 200, mime: String = "application/json", headers: [String: String] = [:]) {
            self.status = status
            self.headers = headers.merging(["Content-Type": mime]) { original, _ in original }
            body = Data(payload.utf8)
        }
    }

    let host = "\(UUID().uuidString.lowercased()).raven-admission.example.test"
    private let scenario: Scenario
    private let chat = UUID().uuidString.lowercased()
    private let lock = NSLock()
    private var trace = Trace()
    private var generation = "original"

    init(_ scenario: Scenario) { self.scenario = scenario }
    func snapshot() -> Trace { lock.withLock { trace } }

    func respond(to request: URLRequest) -> Response {
        lock.withLock {
            guard let url = request.url, url.host == host,
                  url.path.hasPrefix("/api/native/v1/account-raven/") else { return badRequest() }
            return switch (request.httpMethod, url.lastPathComponent) {
            case ("GET", "privacy"): Response("""
                {"protocol":"account-raven-privacy-v1","sessionScope":"fixture-scope","thread":{"chatId":"\(chat)","generation":"\(generation)","headSequence":0},"context":{"enabled":true,"revision":1},"agents":[{"id":"fixture-node","name":"Fixture node","status":"online","models":[{"id":"fixture-model","label":"Fixture model","provider":"Fixture provider","locality":"remote","destinationId":"fixture-destination","routeRevision":"fixture-route"}],"defaultModelId":"fixture-model"}]}
                """)
            case ("GET", "thread"): thread()
            case ("POST", "thread"): clear(request)
            case ("POST", "private-start"): start(request)
            case ("GET", "runs"): replay(url)
            case ("POST", "actions"): stop(request)
            default: badRequest()
            }
        }
    }

    private func thread() -> Response {
        Response("""
            {"chatId":"\(chat)","generation":"\(generation)","messages":[],"headSequence":0,"hasOlder":false,"hasMore":false,"reset":false,"activeRunId":null}
            """)
    }

    private func clear(_ request: URLRequest) -> Response {
        guard body(request)?["generation"] as? String == generation else { return badRequest() }
        trace.clears += 1
        generation = "cleared"
        return thread()
    }

    private func start(_ request: URLRequest) -> Response {
        guard let values = body(request), let id = values["runId"] as? String,
              UUID(uuidString: id) != nil, let text = values["text"] as? String,
              let review = values["review"] as? [String: Any], let choices = review["choices"] as? [String: Bool] else {
            return badRequest()
        }
        trace.starts.append(.init(wireID: id, text: text, choices: choices, at: ProcessInfo.processInfo.systemUptime))
        switch scenario {
        case .refused(let status, let body):
            return .init(body.text, status: status, mime: body.mime,
                         headers: ["Retry-After": "1", "X-Fusion-Raven-Admission": "refused"])
        case .ambiguous(let body, _):
            return .init(body.text, status: 429, mime: body.mime, headers: ["Retry-After": "1"])
        case .accepted:
            return .init(frames(id, [
                (1, "started", ""), (2, "reply", #","text":"Synthetic ""#)
            ]), mime: "text/event-stream", headers: ["X-Fusion-Run-Id": id])
        }
    }

    private func replay(_ url: URL) -> Response {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard query.map(\.name) == ["runId", "after"], let id = query[0].value,
              let rawCursor = query[1].value, let cursor = Int(rawCursor) else { return badRequest() }
        trace.replays.append(.init(wireID: id, cursor: cursor, at: ProcessInfo.processInfo.systemUptime))
        switch scenario {
        case .refused:
            return .init(#"{"error":{"code":"run_not_found"}}"#, status: 404)
        case .ambiguous(_, let replayPressure):
            if replayPressure, trace.replays.count == 1 { return replayPressureResponse }
            return .init(frames(id, [
                (1, "started", ""), (2, "reply", #","text":"Synthetic reply.""#), (3, "finished", #","reason":"complete""#)
            ]), mime: "text/event-stream")
        case .accepted(.expire):
            return .init(#"{"error":{"code":"run_expired"}}"#, status: 410)
        case .accepted:
            if trace.replays.count == 1 { return replayPressureResponse }
            return .init(frames(id, [
                (3, "reply", #","text":"reply.""#), (4, "finished", #","reason":"complete""#)
            ]), mime: "text/event-stream")
        }
    }

    private var replayPressureResponse: Response {
        // A marker on a GET replay is outside the Start admission contract.
        .init(Body.coded.text, status: 429, headers: ["Retry-After": "2", "X-Fusion-Raven-Admission": "refused"])
    }

    private func stop(_ request: URLRequest) -> Response {
        guard let values = body(request), values["type"] as? String == "stop",
              let id = values["runId"] as? String else { return badRequest() }
        trace.stops.append(id)
        return .init(#"{"ok":true}"#)
    }

    private func badRequest() -> Response {
        trace.valid = false
        return .init(#"{"error":{"code":"invalid_request"}}"#, status: 400)
    }

    private func frames(_ id: String, _ events: [(Int, String, String)]) -> String {
        events.map { seq, type, fields in
            "data: {\"runId\":\"\(id)\",\"seq\":\(seq),\"type\":\"\(type)\"\(fields)}\n\n"
        }.joined()
    }

    private func body(_ request: URLRequest) -> [String: Any]? {
        let data: Data
        if let bytes = request.httpBody {
            data = bytes
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var bytes = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                bytes.append(contentsOf: buffer.prefix(count))
            }
            data = bytes
        } else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

private final class RavenAdmissionURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fixture: RavenAdmissionHTTPFixture?

    static func install(_ fixture: RavenAdmissionHTTPFixture?) { lock.withLock { Self.fixture = fixture } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let fixture = Self.lock.withLock({ Self.fixture }), let url = request.url, url.host == fixture.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let result = fixture.respond(to: request)
        guard let response = HTTPURLResponse(url: url, statusCode: result.status, httpVersion: "HTTP/1.1",
                                             headerFields: result.headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: result.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
