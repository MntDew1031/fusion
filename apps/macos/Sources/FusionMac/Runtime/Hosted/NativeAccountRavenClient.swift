import Foundation
import FusionCore

struct NativeAccountRavenAgent: Identifiable, Equatable, Sendable {
    enum Status: String, Sendable { case online, offline }
    let id: String
    let name: String
    let status: Status
    let models: [NativeDeviceLinkBody.Model]
    let defaultModelID: String?
    let localityByModelID: [String: String]

    init(id: String, name: String, status: Status, models: [NativeDeviceLinkBody.Model],
         defaultModelID: String?, localityByModelID: [String: String] = [:]) {
        self.id = id; self.name = name; self.status = status; self.models = models
        self.defaultModelID = defaultModelID; self.localityByModelID = localityByModelID
    }
}

struct NativeAccountRavenStart: Sendable {
    let agentID: String
    let runID: UUID
    let chatID: UUID
    let text: String
    let modelID: String?
    let sentAt: Int64
    let threadGeneration: String?
    let shareLocalHistory: Bool?
    let privacyReview: NativeAccountRavenPrivacyStartReview?
    var wireRunID: String { privacyReview == nil ? runID.uuidString : runID.uuidString.lowercased() }

    init(agentID: String, runID: UUID, chatID: UUID, text: String, modelID: String?, sentAt: Int64,
         threadGeneration: String? = nil, shareLocalHistory: Bool? = nil,
         privacyReview: NativeAccountRavenPrivacyStartReview? = nil) {
        self.agentID = agentID; self.runID = runID; self.chatID = chatID; self.text = text
        self.modelID = modelID; self.sentAt = sentAt; self.threadGeneration = threadGeneration
        self.shareLocalHistory = shareLocalHistory
        self.privacyReview = privacyReview
    }
}

struct NativeAccountRavenThread: Decodable, Equatable, Sendable {
    struct Message: Decodable, Equatable, Sendable {
        enum Role: String, Decodable, Sendable { case user, assistant }
        struct Model: Decodable, Equatable, Sendable {
            let id: String
            let label: String
            let provider: String
            let locality: String
            let nodeName: String
        }
        let sequence: Int
        let runId: UUID
        let createdAt: Int64
        let role: Role
        let text: String
        let model: Model?
    }
    let chatId: UUID
    let generation: String
    let messages: [Message]
    let headSequence: Int
    let hasOlder: Bool
    let hasMore: Bool
    let reset: Bool
    let activeRunWireID: String?
    var activeRunId: UUID? { activeRunWireID.flatMap(UUID.init(uuidString:)) }

    private enum CodingKeys: String, CodingKey {
        case chatId, generation, messages, headSequence, hasOlder, hasMore, reset
        case activeRunWireID = "activeRunId"
    }

    init(chatId: UUID, generation: String, messages: [Message], headSequence: Int,
         hasOlder: Bool, hasMore: Bool, reset: Bool, activeRunId: UUID?) {
        self.chatId = chatId; self.generation = generation; self.messages = messages
        self.headSequence = headSequence; self.hasOlder = hasOlder; self.hasMore = hasMore; self.reset = reset
        activeRunWireID = activeRunId?.uuidString.lowercased()
    }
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
    case startRefused(status: Int, code: String)
    case temporary(status: Int, retryAfter: TimeInterval?)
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
        case .startRefused: "Cloud didn’t accept the Raven message."
        case .temporary(let status, _): status == 429
            ? "Fusion Cloud is busy. Try again in a moment."
            : "Could not reach Fusion Cloud. Try again in a moment."
        case .invalidResponse: "The Cloud server returned an invalid Raven response."
        }
    }
}

protocol NativeAccountRavenServing: Sendable {
    var supportsPrivacy: Bool { get }
    func privacy() async throws -> NativeAccountRavenPrivacyReview
    func agents() async throws -> [NativeAccountRavenAgent]
    func thread(generation: String?, after: Int?, before: Int?) async throws -> NativeAccountRavenThread
    func clearThread(generation: String) async throws -> NativeAccountRavenThread
    func start(_ request: NativeAccountRavenStart) async throws -> AsyncThrowingStream<NativeAccountRavenEvent, Error>
    func resume(runID: UUID, after: Int, wireID: String?) async throws -> AsyncThrowingStream<NativeAccountRavenEvent, Error>
    func decide(runID: UUID, approvalID: String, allow: Bool, wireID: String?) async throws -> Bool
    func stop(runID: UUID, wireID: String?) async throws
}

extension NativeAccountRavenServing {
    var supportsPrivacy: Bool { false }

    func privacy() async throws -> NativeAccountRavenPrivacyReview {
        throw NativeAccountRavenError.server(status: 409, code: "privacy_upgrade_required")
    }
    func thread(generation: String? = nil, after: Int? = nil, before: Int? = nil) async throws -> NativeAccountRavenThread {
        throw NativeAccountRavenError.server(status: 404, code: "request_failed")
    }

    func clearThread(generation: String) async throws -> NativeAccountRavenThread {
        throw NativeAccountRavenError.server(status: 404, code: "request_failed")
    }
}

/// One grant and one issuer for its entire lifetime. Configuration injection permits
/// URLProtocol fixtures using HTTPS URLs; it never relaxes the production origin policy.
struct NativeAccountRavenClient: NativeAccountRavenServing {
    private let grant: NativeSessionGrant
    private let transport: any NativeHTTPTransport
    private let configuration: URLSessionConfiguration
    private let publication: NativeMemoryVault.ImportPublication
    let supportsPrivacy: Bool

    init(grant: NativeSessionGrant,
         transport: any NativeHTTPTransport = CookieFreeNativeHTTPTransport(),
         streamConfiguration: URLSessionConfiguration = .ephemeral,
         publication: NativeMemoryVault.ImportPublication? = nil,
         supportsPrivacy: Bool = false,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.grant = grant
        self.transport = transport
        configuration = CookieFreeNativeHTTPTransport.makeConfiguration(from: streamConfiguration,
            requestTimeout: 65, resourceTimeout: 70)
        self.publication = publication ?? .init(lease: .init(), deadline: grant.session.expiresAt, now: now)
        self.supportsPrivacy = supportsPrivacy
    }

    func privacy() async throws -> NativeAccountRavenPrivacyReview {
        guard supportsPrivacy else {
            throw NativeAccountRavenError.server(status: 409, code: "privacy_upgrade_required")
        }
        struct Discovery: Decodable {
            struct Thread: Decodable { let chatId: UUID; let generation: String; let headSequence: Int }
            struct Context: Decodable { let enabled: Bool; let revision: Int }
            struct Agent: Decodable {
                struct Model: Decodable {
                    let id: String; let label: String; let provider: String; let locality: String
                    let destinationId: String; let routeRevision: String
                }
                let id: String; let name: String; let status: String
                let models: [Model]; let defaultModelId: String?
            }
            let `protocol`: String; let sessionScope: String
            let thread: Thread; let context: Context; let agents: [Agent]
        }
        let data = try await json(path: "privacy")
        let decoded = try Self.decode(Discovery.self, data)
        guard decoded.protocol == "account-raven-privacy-v1", decoded.thread.headSequence >= 0,
              decoded.context.revision >= 0, decoded.agents.count <= 256,
              Set(decoded.agents.map(\.id)).count == decoded.agents.count else {
            throw NativeAccountRavenError.invalidResponse
        }
        try Self.text(decoded.sessionScope, limit: 256)
        try Self.text(decoded.thread.generation, limit: 256)
        let agents = try decoded.agents.map { agent in
            try Self.text(agent.id, limit: 256); try Self.text(agent.name, limit: 1024)
            guard let status = NativeAccountRavenAgent.Status(rawValue: agent.status),
                  agent.models.count <= 256, Set(agent.models.map(\.id)).count == agent.models.count,
                  agent.defaultModelId == nil || agent.models.contains(where: { $0.id == agent.defaultModelId }) else {
                throw NativeAccountRavenError.invalidResponse
            }
            let models = try agent.models.map { model in
                try Self.text(model.id, limit: 512); try Self.text(model.label, limit: 1024)
                try Self.text(model.provider, limit: 256)
                try Self.text(model.destinationId, limit: 256)
                try Self.text(model.routeRevision, limit: 256)
                guard let locality = NativeAccountRavenPrivacyLocality(rawValue: model.locality) else {
                    throw NativeAccountRavenError.invalidResponse
                }
                return NativeAccountRavenPrivacyRoute(agentID: agent.id, id: model.id, label: model.label,
                    provider: model.provider, locality: locality, destinationId: model.destinationId,
                    routeRevision: model.routeRevision)
            }
            return NativeAccountRavenPrivacyAgent(id: agent.id, name: agent.name, status: status,
                models: models, defaultModelId: agent.defaultModelId)
        }
        return .init(sessionScope: decoded.sessionScope,
            thread: .init(chatId: decoded.thread.chatId, generation: decoded.thread.generation,
                          headSequence: decoded.thread.headSequence),
            context: .init(enabled: decoded.context.enabled, revision: decoded.context.revision), agents: agents)
    }

    func agents() async throws -> [NativeAccountRavenAgent] {
        struct Catalog: Decodable {
            struct Agent: Decodable {
                struct Model: Decodable { let id: String; let label: String; let provider: String; let locality: String? }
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
                if let locality = model.locality, locality != "local" && locality != "remote" {
                    throw NativeAccountRavenError.invalidResponse
                }
                return NativeDeviceLinkBody.Model(id: model.id, name: model.label, provider: model.provider)
            }
            return NativeAccountRavenAgent(id: row.id, name: row.name, status: status,
                models: models, defaultModelID: row.defaultModelId,
                localityByModelID: Dictionary(uniqueKeysWithValues: row.models.compactMap { model in
                    model.locality.map { (model.id, $0) }
                }))
        }
    }

    func thread(generation: String? = nil, after: Int? = nil, before: Int? = nil) async throws -> NativeAccountRavenThread {
        guard (after == nil && before == nil) || (generation != nil && (after == nil || before == nil)),
              after.map({ $0 >= 0 }) ?? true, before.map({ $0 > 0 }) ?? true else {
            throw NativeAccountRavenError.invalidResponse
        }
        if let generation { try Self.text(generation, limit: 256) }
        var items: [String] = []
        if let generation {
            let unreserved = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
            guard let encoded = generation.addingPercentEncoding(withAllowedCharacters: unreserved) else {
                throw NativeAccountRavenError.invalidResponse
            }
            items.append("generation=" + encoded)
        }
        if let after { items.append("after=\(after)") }
        if let before { items.append("before=\(before)") }
        let data = try await json(path: "thread" + (items.isEmpty ? "" : "?" + items.joined(separator: "&")),
                                  maximumResponseBytes: 2_097_152)
        return try Self.decodeThread(data)
    }

    func clearThread(generation: String) async throws -> NativeAccountRavenThread {
        try Self.text(generation, limit: 256)
        let data = try await json(path: "thread", body: ["generation": generation],
                                  maximumResponseBytes: 2_097_152)
        return try Self.decodeThread(data)
    }

    private static func decodeThread(_ data: Data) throws -> NativeAccountRavenThread {
        let page = try decode(NativeAccountRavenThread.self, data)
        try text(page.generation, limit: 256)
        guard page.headSequence >= 0, page.messages.count <= 16,
              page.activeRunWireID == nil || page.activeRunId != nil else { throw NativeAccountRavenError.invalidResponse }
        var previous = 0
        for message in page.messages {
            guard message.sequence > previous, message.sequence <= page.headSequence,
                  message.createdAt > 0, message.createdAt <= 253_402_300_799_000,
                  message.text.utf8.count <= (message.role == .user ? 16_384 : 256 * 1024) else { throw NativeAccountRavenError.invalidResponse }
            if let model = message.model {
                guard message.role == .assistant,
                      model.locality == "local" || model.locality == "remote" else {
                    throw NativeAccountRavenError.invalidResponse
                }
                try text(model.id, limit: 512); try text(model.label, limit: 1024)
                try text(model.provider, limit: 256); try text(model.nodeName, limit: 1024)
            }
            previous = message.sequence
        }
        return page
    }

    func start(_ value: NativeAccountRavenStart) async throws -> AsyncThrowingStream<NativeAccountRavenEvent, Error> {
        try Self.text(value.agentID, limit: 256); try Self.text(value.text, limit: 16_384)
        if let model = value.modelID { try Self.text(model, limit: 512) }
        guard value.sentAt > 0 else { throw NativeAccountRavenError.invalidResponse }
        if let reviewed = value.privacyReview {
            guard supportsPrivacy else {
                throw NativeAccountRavenError.server(status: 409, code: "privacy_upgrade_required")
            }
            let review = reviewed.review, route = reviewed.route, choices = reviewed.choices
            guard value.chatID == review.thread.chatId,
                  value.threadGeneration == review.thread.generation,
                  value.agentID == route.agentID, value.modelID == route.id,
                  review.agents.contains(where: { $0.id == route.agentID && $0.models.contains(route) }),
                  !choices.syncedContext || review.context.enabled,
                  route.locality == .remote || (!choices.priorLocal && !choices.priorOtherProviders) else {
                throw NativeAccountRavenError.invalidResponse
            }
            let body: [String: Any] = [
                "agentId": value.agentID, "runId": value.wireRunID,
                "chatId": value.chatID.uuidString.lowercased(),
                "threadGeneration": review.thread.generation,
                "text": value.text, "modelId": route.id, "sentAt": value.sentAt,
                "review": [
                    "sessionScope": review.sessionScope,
                    "headSequence": review.thread.headSequence,
                    "contextRevision": review.context.revision,
                    "destinationId": route.destinationId,
                    "routeRevision": route.routeRevision,
                    "locality": route.locality.rawValue,
                    "choices": ["syncedContext": choices.syncedContext,
                                "priorLocal": choices.priorLocal,
                                "priorOtherProviders": choices.priorOtherProviders]
                ]
            ]
            let request = try request(path: "private-start", body: body, streaming: true)
            return stream(request, runID: value.runID, after: 0, acceptsStartRefusal: true)
        }
        guard !supportsPrivacy else {
            throw NativeAccountRavenError.server(status: 409, code: "privacy_upgrade_required")
        }
        var body: [String: Any] = ["agentId": value.agentID, "runId": value.wireRunID,
            "chatId": value.chatID.uuidString, "text": value.text, "sentAt": value.sentAt]
        if let model = value.modelID { body["modelId"] = model }
        if let generation = value.threadGeneration {
            try Self.text(generation, limit: 256)
            // Cloud compares the canonical lowercase UUID assigned to the shared thread.
            body["chatId"] = value.chatID.uuidString.lowercased()
            body["threadGeneration"] = generation
        }
        if let share = value.shareLocalHistory { body["shareLocalHistory"] = share }
        let request = try request(path: "runs", body: body, streaming: true)
        return stream(request, runID: value.runID, after: 0)
    }

    func resume(runID: UUID, after: Int, wireID: String? = nil) async throws -> AsyncThrowingStream<NativeAccountRavenEvent, Error> {
        guard (0...4_096).contains(after) else { throw NativeAccountRavenError.invalidResponse }
        let literal = try runIdentifier(runID, wireID: wireID)
        let request = try request(path: "runs?runId=\(literal)&after=\(after)", streaming: true)
        return stream(request, runID: runID, after: after)
    }

    func decide(runID: UUID, approvalID: String, allow: Bool, wireID: String? = nil) async throws -> Bool {
        try Self.text(approvalID, limit: 256)
        let data = try await json(path: "actions", body: ["runId": try runIdentifier(runID, wireID: wireID),
            "type": "decision", "approvalId": approvalID, "allow": allow])
        struct Decision: Decodable { let ok: Bool; let allow: Bool }
        let result = try Self.decode(Decision.self, data)
        guard result.ok else { throw NativeAccountRavenError.invalidResponse }
        return result.allow
    }

    func stop(runID: UUID, wireID: String? = nil) async throws {
        let data = try await json(path: "actions", body: ["runId": try runIdentifier(runID, wireID: wireID), "type": "stop"])
        struct Result: Decodable { let ok: Bool }
        guard try Self.decode(Result.self, data).ok else { throw NativeAccountRavenError.invalidResponse }
    }

    private func runIdentifier(_ id: UUID, wireID: String?) throws -> String {
        guard let wireID else { return supportsPrivacy ? id.uuidString.lowercased() : id.uuidString }
        guard wireID.utf8.count == 36, UUID(uuidString: wireID) == id else {
            throw NativeAccountRavenError.invalidResponse
        }
        return wireID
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

    private func json(path: String, body: [String: Any]? = nil,
                      maximumResponseBytes: Int = 262_144) async throws -> Data {
        let request = try request(path: path, body: body)
        try publication.active {}
        let result = try await transport.send(request, maximumResponseBytes: maximumResponseBytes)
        return try publication.active {
            guard result.url == request.url else { throw NativeAccountRavenError.invalidResponse }
            try Self.status(result.statusCode, data: result.data, retryAfter: result.retryAfter)
            guard result.mimeType == "application/json" else { throw NativeAccountRavenError.invalidResponse }
            return result.data
        }
    }

    private func stream(_ request: URLRequest, runID: UUID, after: Int,
                        acceptsStartRefusal: Bool = false) -> AsyncThrowingStream<NativeAccountRavenEvent, Error> {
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
                        let status = response.statusCode
                        // Only private Start can certify non-admission. Authentication
                        // failures still follow the existing account revocation path.
                        if acceptsStartRefusal, (400...599).contains(status), status != 401, status != 403,
                           response.value(forHTTPHeaderField: "X-Fusion-Raven-Admission") == "refused" {
                            let code = Self.refusalCode(in: data) ?? (status == 429 ? "rate_limited" : "start_refused")
                            throw NativeAccountRavenError.startRefused(status: status,
                                code: NativeAccountRavenError.safeCode(code))
                        }
                        try Self.status(status, data: data,
                                        retryAfter: response.value(forHTTPHeaderField: "Retry-After"))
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

    private static func refusalCode(in data: Data) -> String? {
        struct Refusal: Decodable { struct Detail: Decodable { let code: String }; let error: Detail }
        return (try? decode(Refusal.self, data))?.error.code
    }

    private static func status(_ status: Int, data: Data, retryAfter: String? = nil) throws {
        guard status == 200 else {
            let code = refusalCode(in: data)
            let recognized = code.map(recognizedRefusals.contains) ?? false
            // A replay of an accepted run can encounter Cloud stream pressure.
            // Its coded 429 must follow the same bounded retry path as a plain 429.
            if (status == 429 && (code == nil || code == "rate_limited")) ||
                ([502, 503, 504].contains(status) && !recognized) {
                throw NativeAccountRavenError.temporary(status: status, retryAfter: retryDelay(retryAfter))
            }
            throw NativeAccountRavenError.server(status: status,
                                                 code: NativeAccountRavenError.safeCode(code ?? "request_failed"))
        }
    }

    private static let recognizedRefusals: Set<String> = [
        "agent_unavailable", "agent_offline", "run_busy", "thread_changed", "thread_limit",
        "session_revoked", "session_expired", "invalid_session", "invalid_request",
        "model_unavailable", "start_expired", "rate_limited", "forbidden", "unauthorized",
        "run_not_found", "run_conflict", "run_expired", "run_failed", "reply_too_large", "account_raven_disabled",
        "route_changed", "context_changed", "privacy_upgrade_required"
    ]

    private static func retryDelay(_ header: String?) -> TimeInterval? {
        guard let header else { return nil }
        if let seconds = TimeInterval(header), seconds.isFinite, (0...3600).contains(seconds) { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let date = formatter.date(from: header) else { return nil }
        return min(3600, max(0, date.timeIntervalSinceNow))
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
