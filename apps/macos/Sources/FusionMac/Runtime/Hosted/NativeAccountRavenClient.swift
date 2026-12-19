import Foundation
import FusionCore

struct NativeAccountRavenAgent: Identifiable, Equatable, Sendable {
    enum Status: String, Sendable { case online, offline }
    let id: String
    let name: String
    let status: Status
    let models: [NativeDeviceLinkBody.Model]
    let defaultModelID: String?
}

struct NativeAccountRavenStart: Sendable {
    let agentID: String
    let runID: UUID
    let chatID: UUID
    let text: String
    let modelID: String?
    let sentAt: Int64
}

struct NativeAccountRavenEvent: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case started, reply(String)
        case approval(id: String, summary: String, deadline: Date)
        case approvalResult(id: String, allow: Bool)
        case finished(NativeDeviceLinkBody.FinishReason)
        case error(String)

        var frameType: String {
            switch self {
            case .started: "started"
            case .reply: "reply"
            case .approval: "approval"
            case .approvalResult: "approvalResult"
            case .finished: "finished"
            case .error: "error"
            }
        }
    }
    let runID: UUID
    let seq: Int
    let kind: Kind
}

enum NativeAccountRavenError: Error, Equatable, Sendable, LocalizedError {
    case server(status: Int, code: String)
    case invalidResponse

    static func safeCode(_ value: String) -> String {
        guard !value.isEmpty, value.utf8.count <= 128, value.utf8.allSatisfy({
            (97...122).contains($0) || (48...57).contains($0) || $0 == 95
        }), value.range(of: #"^(?:sk_|org_|acct_|proj_|gh[pousr]_|github_pat_|xox[baprs]_)"#,
                        options: .regularExpression) == nil else {
            return "request_failed"
        }
        return value
    }

    var errorDescription: String? {
        switch self {
        case .server: "The Cloud server could not complete this Raven request."
        case .invalidResponse: "The Cloud server returned an invalid Raven response."
        }
    }
}

protocol NativeAccountRavenServing: Sendable {
    func agents() async throws -> [NativeAccountRavenAgent]
    func start(_ request: NativeAccountRavenStart) async throws -> AsyncThrowingStream<NativeAccountRavenEvent, Error>
    func resume(runID: UUID, after: Int) async throws -> AsyncThrowingStream<NativeAccountRavenEvent, Error>
    func decide(runID: UUID, approvalID: String, allow: Bool) async throws -> Bool
    func stop(runID: UUID) async throws
}

/// One grant and one issuer for its entire lifetime. Configuration injection permits
/// URLProtocol fixtures using HTTPS URLs; it never relaxes the production origin policy.
struct NativeAccountRavenClient: NativeAccountRavenServing {
    private let grant: NativeSessionGrant
    private let transport: any NativeHTTPTransport
    private let configuration: URLSessionConfiguration
    private let publication: NativeMemoryVault.ImportPublication

    init(grant: NativeSessionGrant,
         transport: any NativeHTTPTransport = CookieFreeNativeHTTPTransport(),
         streamConfiguration: URLSessionConfiguration = .ephemeral,
         publication: NativeMemoryVault.ImportPublication? = nil,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.grant = grant
        self.transport = transport
        configuration = CookieFreeNativeHTTPTransport.makeConfiguration(from: streamConfiguration,
            requestTimeout: 65, resourceTimeout: 70)
        self.publication = publication ?? .init(lease: .init(), deadline: grant.session.expiresAt, now: now)
    }

    func agents() async throws -> [NativeAccountRavenAgent] {
        struct Catalog: Decodable {
            struct Agent: Decodable {
                struct Model: Decodable { let id: String; let label: String; let provider: String }
                let id: String; let name: String; let status: String
                let models: [Model]; let defaultModelId: String?
            }
            let agents: [Agent]
        }
        let data = try await json(path: "agents")
        let catalog = try Self.decode(Catalog.self, data)
        guard catalog.agents.count <= 256, Set(catalog.agents.map(\.id)).count == catalog.agents.count else {
            throw NativeAccountRavenError.invalidResponse
        }
        return try catalog.agents.map { row in
            try Self.text(row.id, limit: 256); try Self.text(row.name, limit: 1024)
            guard let status = NativeAccountRavenAgent.Status(rawValue: row.status), row.models.count <= 256,
                  Set(row.models.map(\.id)).count == row.models.count,
                  row.defaultModelId == nil || row.models.contains(where: { $0.id == row.defaultModelId }) else {
                throw NativeAccountRavenError.invalidResponse
            }
            let models = try row.models.map { model in
                try Self.text(model.id, limit: 512); try Self.text(model.label, limit: 1024)
                try Self.text(model.provider, limit: 256)
                return NativeDeviceLinkBody.Model(id: model.id, name: model.label, provider: model.provider)
            }
            return NativeAccountRavenAgent(id: row.id, name: row.name, status: status,
                                          models: models, defaultModelID: row.defaultModelId)
        }
    }

    func start(_ value: NativeAccountRavenStart) async throws -> AsyncThrowingStream<NativeAccountRavenEvent, Error> {
        try Self.text(value.agentID, limit: 256); try Self.text(value.text, limit: 16_384)
        if let model = value.modelID { try Self.text(model, limit: 512) }
        guard value.sentAt > 0 else { throw NativeAccountRavenError.invalidResponse }
        var body: [String: Any] = ["agentId": value.agentID, "runId": value.runID.uuidString,
            "chatId": value.chatID.uuidString, "text": value.text, "sentAt": value.sentAt]
        if let model = value.modelID { body["modelId"] = model }
        let request = try request(path: "runs", body: body, streaming: true)
        return stream(request, runID: value.runID, after: 0)
    }

    func resume(runID: UUID, after: Int) async throws -> AsyncThrowingStream<NativeAccountRavenEvent, Error> {
        guard (0...4_096).contains(after) else { throw NativeAccountRavenError.invalidResponse }
        let request = try request(path: "runs?runId=\(runID.uuidString)&after=\(after)", streaming: true)
        return stream(request, runID: runID, after: after)
    }

    func decide(runID: UUID, approvalID: String, allow: Bool) async throws -> Bool {
        try Self.text(approvalID, limit: 256)
        let data = try await json(path: "actions", body: ["runId": runID.uuidString,
            "type": "decision", "approvalId": approvalID, "allow": allow])
        struct Decision: Decodable { let ok: Bool; let allow: Bool }
        let result = try Self.decode(Decision.self, data)
        guard result.ok else { throw NativeAccountRavenError.invalidResponse }
        return result.allow
    }

    func stop(runID: UUID) async throws {
        let data = try await json(path: "actions", body: ["runId": runID.uuidString, "type": "stop"])
        struct Result: Decodable { let ok: Bool }
        guard try Self.decode(Result.self, data).ok else { throw NativeAccountRavenError.invalidResponse }
    }

    private func request(path: String, body: [String: Any]? = nil, streaming: Bool = false) throws -> URLRequest {
        try publication.active {}
        guard grant.session.issuer.url.scheme == "https" else { throw NativeIdentityError.invalidIssuer }
        var request = URLRequest(url: grant.session.issuer.endpoint("/api/native/v1/account-raven/" + path))
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer " + grant.accessToken.rawValue, forHTTPHeaderField: "Authorization")
        request.setValue(streaming ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    private func json(path: String, body: [String: Any]? = nil) async throws -> Data {
        let request = try request(path: path, body: body)
        try publication.active {}
        let result = try await transport.send(request, maximumResponseBytes: 262_144)
        return try publication.active {
            guard result.url == request.url else { throw NativeAccountRavenError.invalidResponse }
            try Self.status(result.statusCode, data: result.data)
            guard result.mimeType == "application/json" else { throw NativeAccountRavenError.invalidResponse }
            return result.data
        }
    }

    private func stream(_ request: URLRequest, runID: UUID, after: Int) -> AsyncThrowingStream<NativeAccountRavenEvent, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(64)) { continuation in
            let session = URLSession(configuration: configuration, delegate: AccountRavenRedirectDelegate(), delegateQueue: nil)
            let task = Task {
                // A silent socket must also close after logout/rotation/expiry.
                let watchdog = Task {
                    do {
                        while !Task.isCancelled {
                            try publication.active {}
                            try await Task.sleep(for: .milliseconds(100))
                        }
                    } catch { session.invalidateAndCancel() }
                }
                defer { watchdog.cancel(); session.invalidateAndCancel() }
                do {
                    try publication.active {}
                    let (bytes, response) = try await session.bytes(for: request)
                    defer { bytes.task.cancel() }
                    try publication.active {}
                    guard let response = response as? HTTPURLResponse, response.url == request.url else {
                        throw NativeAccountRavenError.invalidResponse
                    }
                    if response.statusCode != 200 {
                        var data = Data()
                        for try await byte in bytes {
                            try publication.active {}
                            guard data.count < 65_536 else { throw NativeAccountRavenError.invalidResponse }
                            data.append(byte)
                        }
                        try Self.status(response.statusCode, data: data)
                        throw NativeAccountRavenError.invalidResponse
                    }
                    guard response.mimeType == "text/event-stream" else { throw NativeAccountRavenError.invalidResponse }
                    if request.httpMethod == "POST" {
                        guard response.value(forHTTPHeaderField: "X-Fusion-Run-Id").flatMap(UUID.init(uuidString:)) == runID else {
                            throw NativeAccountRavenError.invalidResponse
                        }
                    }
                    var parser = NativeAccountRavenSSEParser(runID: runID, after: after)
                    for try await byte in bytes {
                        try publication.active {}
                        if let event = try parser.append(byte) {
                            try publication.active {
                                switch continuation.yield(event) {
                                case .enqueued: break
                                case .dropped: throw NativeAccountRavenError.invalidResponse
                                case .terminated: throw CancellationError()
                                @unknown default: throw NativeAccountRavenError.invalidResponse
                                }
                            }
                            switch event.kind {
                            case .finished, .error: continuation.finish(); return
                            default: break
                            }
                        }
                    }
                    try publication.active {}
                    try parser.finish()
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { @Sendable _ in task.cancel(); session.invalidateAndCancel() }
        }
    }

    private static func status(_ status: Int, data: Data) throws {
        guard status == 200 else {
            struct Refusal: Decodable { struct Detail: Decodable { let code: String }; let error: Detail }
            let code = (try? decode(Refusal.self, data))?.error.code ?? "request_failed"
            throw NativeAccountRavenError.server(status: status, code: NativeAccountRavenError.safeCode(code))
        }
    }

    fileprivate static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw NativeAccountRavenError.invalidResponse }
    }

    fileprivate static func text(_ value: String, limit: Int) throws {
        guard !value.isEmpty, value.utf8.count <= limit, !value.contains("\0") else {
            throw NativeAccountRavenError.invalidResponse
        }
    }
}

private final class AccountRavenRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Decode UTF8 only at complete line boundaries, preserving split multibyte scalars.
/// Frames and stream bytes are bounded, and gaps/foreign runs never reach the consumer.
struct NativeAccountRavenSSEParser {
    let runID: UUID
    private var sequence: Int
    private var line = Data()
    private var record = Data()
    private var total = 0
    init(runID: UUID, after: Int) { self.runID = runID; sequence = after }

    mutating func append(_ byte: UInt8) throws -> NativeAccountRavenEvent? {
        total += 1
        guard total <= 8_388_608, line.count < 32_768 else { throw NativeAccountRavenError.invalidResponse }
        if byte != 10 { line.append(byte); return nil }
        if line.last == 13 { line.removeLast() }
        guard let value = String(data: line, encoding: .utf8) else { throw NativeAccountRavenError.invalidResponse }
        line.removeAll(keepingCapacity: true)
        if value.isEmpty {
            guard !record.isEmpty else { return nil }
            defer { record.removeAll(keepingCapacity: true) }
            let event = try decode(record)
            sequence = event.seq
            return event
        }
        if value.hasPrefix("data:") {
            var part = value.dropFirst(5)
            if part.first == " " { part = part.dropFirst() }
            if !record.isEmpty { record.append(10) }
            record.append(contentsOf: part.utf8)
            guard record.count <= 32_768 else { throw NativeAccountRavenError.invalidResponse }
        } else if !value.hasPrefix(":") && !value.hasPrefix("event:") && !value.hasPrefix("id:") && !value.hasPrefix("retry:") {
            throw NativeAccountRavenError.invalidResponse
        }
        return nil
    }

    func finish() throws {
        // A clean TCP close can still cut an SSE record mid-frame. The caller
        // resumes from the last whole sequence, so the partial frame is ignored.
        guard line.isEmpty, record.isEmpty else { throw NativeHostedStreamError.interrupted }
    }

    private func decode(_ data: Data) throws -> NativeAccountRavenEvent {
        struct Frame: Decodable {
            let type: String; let runId: UUID; let seq: Int
            let text: String?; let approvalId: String?; let summary: String?; let deadline: Int64?
            let allow: Bool?; let reason: String?; let code: String?
        }
        let frame = try NativeAccountRavenClient.decode(Frame.self, data)
        guard sequence < Int.max, frame.seq == sequence + 1, frame.runId == runID else {
            throw NativeAccountRavenError.invalidResponse
        }
        func string(_ value: String?, limit: Int) throws -> String {
            guard let value else { throw NativeAccountRavenError.invalidResponse }
            try NativeAccountRavenClient.text(value, limit: limit)
            return value
        }
        let kind: NativeAccountRavenEvent.Kind
        switch frame.type {
        case "started": kind = .started
        case "reply": kind = .reply(try string(frame.text, limit: 4096))
        case "approval":
            guard let deadline = frame.deadline, deadline > 0, deadline <= 253_402_300_799_000 else {
                throw NativeAccountRavenError.invalidResponse
            }
            kind = .approval(id: try string(frame.approvalId, limit: 256), summary: try string(frame.summary, limit: 4096),
                             deadline: Date(timeIntervalSince1970: Double(deadline) / 1000))
        case "approvalResult":
            guard let allow = frame.allow else { throw NativeAccountRavenError.invalidResponse }
            kind = .approvalResult(id: try string(frame.approvalId, limit: 256), allow: allow)
        case "finished":
            guard let value = frame.reason, let reason = NativeDeviceLinkBody.FinishReason(rawValue: value) else {
                throw NativeAccountRavenError.invalidResponse
            }
            kind = .finished(reason)
        case "error": kind = .error(try string(frame.code, limit: 128))
        default: throw NativeAccountRavenError.invalidResponse
        }
        return .init(runID: runID, seq: frame.seq, kind: kind)
    }
}
