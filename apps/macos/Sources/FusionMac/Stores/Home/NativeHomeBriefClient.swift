import Foundation
import FusionCore
#if DEBUG && !FUSION_RELEASE_BUILD
import Security
#endif

struct HomeBriefSchedule: Codable, Equatable, Sendable {
    let hour: Int
    let minute: Int
    let timeZone: String

    fileprivate var isValid: Bool {
        (0...23).contains(hour) && (0...59).contains(minute)
            && timeZone.hasWireMatch(#"^[A-Za-z][A-Za-z0-9_+/-]{0,63}$"#)
            && TimeZone(identifier: timeZone) != nil
    }
}

enum HomeBriefWeatherProvider: String, Codable, Sendable {
    case nws
    case metNo = "met-no"

    var title: String { self == .nws ? "National Weather Service" : "MET Norway" }
}

struct HomeBriefRemotePoint: Encodable, Sendable {
    let latitudeE2: Int
    let longitudeE2: Int
    let provider: HomeBriefWeatherProvider

    fileprivate var isValid: Bool {
        provider == .nws && (-9000...9000).contains(latitudeE2) && (-18000...18000).contains(longitudeE2)
    }
}

enum HomeBriefProtocol: String, Decodable, Sendable {
    case daily = "account-raven-morning-brief-v1"
    case live = "account-raven-morning-brief-v2"
}

enum HomeBriefWeatherDelivery: String, Sendable {
    case hourly, daily, unknown

    fileprivate init(wireValue: String?) {
        self = wireValue.flatMap(Self.init(rawValue:)) ?? .unknown
    }
}

enum HomeBriefMutation: Sendable {
    enum Action: String, Sendable { case pause, resume, remove }

    case configure(card: HomeBriefCard, revision: String, nodeId: UUID,
                   schedule: HomeBriefSchedule?, point: HomeBriefRemotePoint?)
    case reschedule(card: HomeBriefCard, revision: String, schedule: HomeBriefSchedule)
    case change(action: Action, card: HomeBriefCard, revision: String)

    private struct Body: Encodable {
        let action: String
        let card: String
        let revision: String
        let nodeId: String?
        let schedule: HomeBriefSchedule?
        let point: HomeBriefRemotePoint?
    }

    fileprivate func encoded(version: HomeBriefProtocol) throws -> Data {
        let body: Body
        switch self {
        case let .configure(card, revision, nodeId, schedule, point):
            guard (version == .daily || card == .weather), (version == .live || schedule != nil),
                  schedule?.isValid != false, (point != nil) == (card == .weather), point?.isValid != false else {
                throw HomeBriefClientError.invalidConfiguration
            }
            body = Body(action: "configure", card: card.wireName, revision: revision,
                        nodeId: nodeId.uuidString.lowercased(), schedule: schedule, point: point)
        case let .reschedule(card, revision, schedule):
            guard (version == .daily || card == .weather), schedule.isValid else {
                throw HomeBriefClientError.invalidConfiguration
            }
            body = Body(action: "reschedule", card: card.wireName, revision: revision,
                        nodeId: nil, schedule: schedule, point: nil)
        case let .change(action, card, revision):
            guard version == .daily || card == .weather else { throw HomeBriefClientError.invalidConfiguration }
            body = Body(action: action.rawValue, card: card.wireName, revision: revision,
                        nodeId: nil, schedule: nil, point: nil)
        }
        let data = try JSONEncoder().encode(body)
        guard !body.revision.isEmpty, data.count <= 1024 else { throw HomeBriefClientError.invalidConfiguration }
        return data
    }
}

private extension HomeBriefCard {
    var wireName: String { self == .goodNews ? "news" : "weather" }
}

struct HomeBriefSnapshot: Decodable, Sendable {
    struct Cards: Sendable {
        let news: HomeBriefRemoteCard
        let weather: HomeBriefRemoteCard
    }

    let version: HomeBriefProtocol
    let cards: Cards

    private enum CodingKeys: String, CodingKey { case version = "protocol", cards }
    private enum CardKeys: CodingKey { case news, weather }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        version = try fields.decode(HomeBriefProtocol.self, forKey: .version)
        let cards = try fields.nestedContainer(keyedBy: CardKeys.self, forKey: .cards)
        self.cards = try Cards(
            news: HomeBriefRemoteCard(from: cards.superDecoder(forKey: .news), version: .daily),
            weather: HomeBriefRemoteCard(from: cards.superDecoder(forKey: .weather), version: version)
        )
    }

    subscript(_ card: HomeBriefCard) -> HomeBriefRemoteCard {
        card == .goodNews ? cards.news : cards.weather
    }

    fileprivate var isValid: Bool {
        cards.news.isValid(for: .goodNews) && cards.weather.isValid(for: .weather)
    }
}

struct HomeBriefLiveWeather: Decodable, Sendable {
    enum Refresh: String, Decodable, Sendable { case idle, queued, fetching }
    enum Basis: String, Decodable, Sendable {
        case station
        case hourlyForecast = "hourly_forecast"
        case legacy
    }

    let refresh: Refresh
    let nextAttemptAt: Date?
    let basis: Basis?
    let forecastSummary: String?

    private enum Delivery: String, Decodable { case hourly }
    private enum CodingKeys: CodingKey { case delivery, refresh, nextAttemptAt, basis, forecastSummary }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        _ = try values.decode(Delivery.self, forKey: .delivery)
        refresh = try values.decode(Refresh.self, forKey: .refresh)
        nextAttemptAt = try values.decode(Date?.self, forKey: .nextAttemptAt)
        basis = try values.decode(Basis?.self, forKey: .basis)
        forecastSummary = try values.decode(String?.self, forKey: .forecastSummary)
        guard forecastSummary?.isBriefText(maximum: 160) != false else { throw HomeBriefClientError.invalidResponse }
    }
}

struct HomeBriefRemoteCard: Sendable {
    let enabled: Bool
    let revision: String
    let nodeId: UUID?
    let schedule: HomeBriefSchedule?
    let dailySchedule: HomeBriefSchedule?
    let weatherDelivery: HomeBriefWeatherDelivery
    let result: HomeBriefRemoteResult?
    let lastAttemptAt: Date?
    let noResultReason: String?
    let liveWeather: HomeBriefLiveWeather?

    var savedSchedule: HomeBriefSchedule? { schedule ?? dailySchedule }

    private enum CodingKeys: CodingKey {
        case enabled, revision, nodeId, schedule, result, lastAttemptAt, noResultReason
        case dailySchedule, weatherDelivery
    }

    fileprivate init(from decoder: any Decoder, version: HomeBriefProtocol) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decode(Bool.self, forKey: .enabled)
        revision = try values.decode(String.self, forKey: .revision)
        nodeId = try values.decode(UUID?.self, forKey: .nodeId)
        schedule = try values.decode(HomeBriefSchedule?.self, forKey: .schedule)
        result = try values.decode(HomeBriefRemoteResult?.self, forKey: .result)
        lastAttemptAt = try? values.decodeIfPresent(Date.self, forKey: .lastAttemptAt)
        if let reason = try? values.decodeIfPresent(String.self, forKey: .noResultReason),
           reason.isBriefText(maximum: 256) {
            noResultReason = reason
        } else {
            noResultReason = nil
        }
        if version == .live {
            liveWeather = try HomeBriefLiveWeather(from: decoder)
            dailySchedule = try values.decodeIfPresent(HomeBriefSchedule.self, forKey: .dailySchedule)
            weatherDelivery = .init(wireValue: try? values.decode(String.self, forKey: .weatherDelivery))
        } else {
            liveWeather = nil
            dailySchedule = nil
            weatherDelivery = .unknown
        }
    }

    fileprivate func isValid(for card: HomeBriefCard) -> Bool {
        guard !revision.isEmpty, revision.utf8.count <= 256,
              nodeId != nil || (!enabled && result == nil) else { return false }
        if liveWeather != nil {
            guard schedule == nil, dailySchedule?.isValid != false,
                  nodeId != nil || (dailySchedule == nil && weatherDelivery == .unknown) else { return false }
        } else {
            guard (nodeId != nil) == (schedule != nil), schedule?.isValid != false else { return false }
        }
        guard let result else { return true }
        let lifetime = result.expiresAt.timeIntervalSince(result.publishedAt)
        return lifetime > 0 && lifetime <= 48 * 60 * 60 && result.value.isValid(for: card)
    }
}

struct HomeBriefRemoteResult: Decodable, Sendable {
    let day: String
    let publishedAt: Date
    let expiresAt: Date
    let value: HomeBriefRemoteValue
}

struct HomeBriefRemoteArticle: Decodable, Sendable {
    let title: String
    let author: String
    let translator: String?
    let country: String?
    let license: String
    let publishedAt: Date
    let url: URL

    private enum CodingKeys: CodingKey {
        case title, author, translator, country, license, publishedAt, url
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        title = try values.decode(String.self, forKey: .title)
        author = try values.decode(String.self, forKey: .author)
        translator = try values.decodeIfPresent(String.self, forKey: .translator)
        country = try values.decodeIfPresent(String.self, forKey: .country)
        license = try values.decode(String.self, forKey: .license)
        publishedAt = try values.decode(Date.self, forKey: .publishedAt)
        let address = try values.decode(String.self, forKey: .url)
        guard address.utf8.count <= 512,
              address.hasWireMatch(#"^https://globalvoices\.org/[0-9]{4}/[0-9]{2}/[0-9]{2}/[A-Za-z0-9%][A-Za-z0-9%._~-]*/$"#),
              let slug = address.split(separator: "/").last?.removingPercentEncoding,
              slug != ".", slug != "..",
              let destination = URL(string: address, encodingInvalidCharacters: false),
              destination.absoluteString == address else { throw HomeBriefClientError.invalidResponse }
        url = destination
    }

    fileprivate var isValid: Bool {
        license == "CC-BY-3.0" && title.isBriefText(maximum: 160) && author.isBriefText(maximum: 100)
            && translator?.isBriefText(maximum: 100) != false && country?.isBriefText(maximum: 80) != false
    }
}

struct HomeBriefRemoteWeather: Decodable, Sendable {
    let provider: HomeBriefWeatherProvider
    let temperatureC: Double
    let summary: String
    let observedAt: Date
    let highC: Double?
    let lowC: Double?
    let validAt: Date?

    fileprivate var isValid: Bool {
        let temperatures = [temperatureC, highC, lowC].compactMap { $0 }
        return temperatures.allSatisfy { (-100...80).contains($0) }
            && (highC ?? 80) >= (lowC ?? -100) && summary.isBriefText(maximum: 160)
    }
}

enum HomeBriefUnavailableReason: String, Decodable, Sendable {
    case sourceUnavailable = "source_unavailable"
    case invalidResponse = "invalid_response"
    case outsideCoverage = "outside_coverage"
}

enum HomeBriefRemoteValue: Decodable, Sendable {
    case news([HomeBriefRemoteArticle])
    case weather(HomeBriefRemoteWeather)
    case unavailable(HomeBriefUnavailableReason)

    private enum Field: String, CodingKey { case kind, items, reason }
    private enum Kind: String, Decodable { case news, weather, unavailable }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        switch try fields.decode(Kind.self, forKey: .kind) {
        case .news: self = try .news(fields.decode([HomeBriefRemoteArticle].self, forKey: .items))
        case .weather: self = try .weather(HomeBriefRemoteWeather(from: decoder))
        case .unavailable: self = try .unavailable(fields.decode(HomeBriefUnavailableReason.self, forKey: .reason))
        }
    }

    fileprivate func isValid(for card: HomeBriefCard) -> Bool {
        switch self {
        case .news(let articles):
            return card == .goodNews && articles.count <= 3 && articles.allSatisfy(\.isValid)
                && Set(articles.map(\.url)).count == articles.count
        case .weather(let forecast): return card == .weather && forecast.isValid
        case .unavailable: return true
        }
    }
}

private extension String {
    func hasWireMatch(_ pattern: String) -> Bool {
        range(of: pattern, options: .regularExpression) == startIndex..<endIndex
    }

    func isBriefText(maximum: Int) -> Bool {
        !isEmpty && utf16.count <= maximum && self == trimmingCharacters(in: .whitespacesAndNewlines)
            && unicodeScalars.allSatisfy { scalar in
                switch scalar.properties.generalCategory {
                case .control, .format, .lineSeparator, .paragraphSeparator: false
                default: true
                }
            }
    }
}

enum HomeBriefClientError: Error, Equatable, Sendable {
    case invalidConfiguration
    case unavailable
    case legacyProtocolRequired
    case conflict
    case scheduleEditingUnavailable
    case unauthorized
    case invalidResponse
    case rejected(status: Int)
}

#if DEBUG && !FUSION_RELEASE_BUILD
private final class HomeBriefLoopbackTrust: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let host = "127.0.0.1"
    private let anchor: SecCertificate
    private let port: Int

    init(anchor: SecCertificate, port: Int) {
        self.anchor = anchor
        self.port = port
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard challenge.previousFailureCount == 0, space.host == Self.host, space.port == port,
              space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust,
              SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, Self.host as CFString)) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private final class HomeBriefLoopbackTransport: NativeHTTPTransport, @unchecked Sendable {
    let endpoint: URL
    private let session: URLSession
    private let delegate: HomeBriefLoopbackTrust

    /// Only the disposable fixture anchor and bearer are accepted in this Debug preview.
    init(port: UInt16, caCertificate: Data) throws {
        guard port > 0, let anchor = SecCertificateCreateWithData(nil, caCertificate as CFData),
              let endpoint = URL(string: "https://\(HomeBriefLoopbackTrust.host):\(port)/api/native/v1/account-raven/morning-brief")
        else { throw HomeBriefClientError.invalidConfiguration }
        self.endpoint = endpoint
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.proxyConfigurations = []
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0,
        ]
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 8
        delegate = HomeBriefLoopbackTrust(anchor: anchor, port: Int(port))
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
        defer { bytes.task.cancel() }
        guard let response = response as? HTTPURLResponse, let url = response.url,
              response.expectedContentLength <= maximumResponseBytes else {
            throw HomeBriefClientError.invalidResponse
        }
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < maximumResponseBytes else { throw HomeBriefClientError.invalidResponse }
            data.append(byte)
        }
        return .init(statusCode: response.statusCode, url: url, mimeType: response.mimeType, data: data)
    }
}
#endif

final class NativeHomeBriefClient: Sendable {
    private static let maximumResponseBytes = 32_768
    private static let maximumRosterResponseBytes = 262_144
    private let endpoint: URL
    private let bearer: String
    private let transport: any NativeHTTPTransport
    private let publication: NativeMemoryVault.ImportPublication
    private let onAuthorizationDenied: @Sendable () -> Void

    init(grant: NativeSessionGrant,
         transport: any NativeHTTPTransport = CookieFreeNativeHTTPTransport(reportsHTTPStatus: true),
         publication: NativeMemoryVault.ImportPublication? = nil,
         now: @escaping @Sendable () -> Date = { Date() },
         onAuthorizationDenied: @escaping @Sendable () -> Void = {}) {
        endpoint = grant.session.issuer.endpoint("/api/native/v1/account-raven/morning-brief")
        bearer = grant.accessToken.rawValue
        self.transport = transport
        self.publication = publication ?? .init(lease: .init(), deadline: grant.session.expiresAt, now: now)
        self.onAuthorizationDenied = onAuthorizationDenied
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    /// Disposable local fixture trust is never compiled into a release.
    init(port: UInt16, caCertificate: Data) throws {
        let fixture = try HomeBriefLoopbackTransport(port: port, caCertificate: caCertificate)
        endpoint = fixture.endpoint
        bearer = "fusion-morning-brief-loopback"
        transport = fixture
        publication = .init(lease: .init(), deadline: .distantFuture, now: { Date() })
        onAuthorizationDenied = {}
    }
#endif

    /// The session lease fences both request admission and response publication.
    private func authorized<T>(_ body: () throws -> T) throws -> T {
        try Task.checkCancellation()
        do { return try publication.active(body) }
        catch is CancellationError {
            try Task.checkCancellation()
            throw HomeBriefClientError.unauthorized
        }
    }

    func checkReadAuthority() throws { try authorized {} }

    func read(version: HomeBriefProtocol = .daily) async throws -> HomeBriefSnapshot {
        try await send(to: endpoint, version: version, body: nil)
    }

    func write(_ mutation: HomeBriefMutation, version: HomeBriefProtocol = .daily) async throws -> HomeBriefSnapshot {
        let isReschedule = switch mutation {
        case .reschedule: true
        default: false
        }
        return try await send(to: endpoint, version: version, body: mutation.encoded(version: version),
                              isReschedule: isReschedule)
    }

    private struct RefreshBody: Encodable { let revision: String }

    func requestRefresh(revision: String) async throws -> HomeBriefSnapshot {
        guard !revision.isEmpty else { throw HomeBriefClientError.invalidConfiguration }
        let body = try JSONEncoder().encode(RefreshBody(revision: revision))
        guard body.count <= 256 else { throw HomeBriefClientError.invalidConfiguration }
        let refreshEndpoint = endpoint.deletingLastPathComponent()
            .appendingPathComponent("morning-brief-refresh", isDirectory: false)
        return try await send(to: refreshEndpoint, version: .live, body: body)
    }

    private struct WeatherRoster: Decodable {
        struct Agent: Decodable {
            let id: String
            let weatherDelivery: HomeBriefWeatherDelivery

            private enum CodingKeys: CodingKey { case id, weatherDelivery }

            init(from decoder: any Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                id = try fields.decode(String.self, forKey: .id)
                weatherDelivery = .init(wireValue: try? fields.decode(String.self, forKey: .weatherDelivery))
            }
        }

        let agents: [Agent]
    }

    func readWeatherNodeDelivery() async throws -> [UUID: HomeBriefWeatherDelivery] {
        let rosterEndpoint = endpoint.deletingLastPathComponent().appendingPathComponent("agents", isDirectory: false)
        let limit = Self.maximumRosterResponseBytes
        return try await receive(from: rosterEndpoint, version: .live, body: nil, maximumResponseBytes: limit) { response in
            switch response.statusCode {
            case 200: break
            case 404: throw HomeBriefClientError.unavailable
            default: throw HomeBriefClientError.rejected(status: response.statusCode)
            }
            guard response.mimeType == "application/json", response.data.count <= limit,
                  let roster = try? JSONDecoder().decode(WeatherRoster.self, from: response.data),
                  roster.agents.count <= 256, Set(roster.agents.map(\.id)).count == roster.agents.count else {
                throw HomeBriefClientError.invalidResponse
            }
            var delivery: [UUID: HomeBriefWeatherDelivery] = [:]
            for agent in roster.agents {
                guard let id = UUID(uuidString: agent.id) else { continue }
                guard delivery.updateValue(agent.weatherDelivery, forKey: id) == nil else {
                    throw HomeBriefClientError.invalidResponse
                }
            }
            return delivery
        }
    }

    private struct ErrorEnvelope: Decodable {
        struct Code: Decodable { let code: String }
        let error: Code
    }

    private func send(to endpoint: URL, version: HomeBriefProtocol, body: Data?,
                      isReschedule: Bool = false) async throws -> HomeBriefSnapshot {
        try await receive(from: endpoint, version: version, body: body,
                          maximumResponseBytes: Self.maximumResponseBytes) { response in
            try decode(response, version: version, allowsLegacySignal: endpoint == self.endpoint && body == nil,
                       isReschedule: isReschedule)
        }
    }

    private func receive<T: Sendable>(from endpoint: URL, version: HomeBriefProtocol, body: Data?,
                                      maximumResponseBytes: Int,
                                      decode: (NativeHTTPResult) throws -> T) async throws -> T {
        try authorized {}
        guard endpoint.scheme == "https" else { throw HomeBriefClientError.invalidConfiguration }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        request.httpShouldHandleCookies = false
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        request.setValue("1", forHTTPHeaderField: "X-Fusion-Native-Protocol")
        request.setValue(version.rawValue, forHTTPHeaderField: "X-Fusion-Raven-Morning-Brief")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }

        try authorized {}
        do {
            let response = try await transport.send(request, maximumResponseBytes: maximumResponseBytes)
            return try authorized {
                guard response.url == endpoint else { throw HomeBriefClientError.invalidResponse }
                if response.statusCode == 401 || response.statusCode == 403 {
                    onAuthorizationDenied()
                    throw HomeBriefClientError.unauthorized
                }
                return try decode(response)
            }
        } catch let rejection as NativeHTTPResponseFailure {
            try authorized {}
            // A bounded or redirected response still carries its HTTP status.
            switch rejection.status {
            case 404: throw HomeBriefClientError.unavailable
            case 401, 403:
                onAuthorizationDenied()
                throw HomeBriefClientError.unauthorized
            case 300...599: throw HomeBriefClientError.rejected(status: rejection.status)
            default: throw HomeBriefClientError.invalidResponse
            }
        }
    }

    private func decode(_ response: NativeHTTPResult, version: HomeBriefProtocol, allowsLegacySignal: Bool,
                        isReschedule: Bool) throws -> HomeBriefSnapshot {
        switch response.statusCode {
        case 404:
            if version == .live, allowsLegacySignal, response.mimeType == "application/json",
               response.data.count <= Self.maximumResponseBytes,
               let envelope = try? JSONDecoder().decode(ErrorEnvelope.self, from: response.data),
               envelope.error.code == "morning_brief_unavailable" {
                throw HomeBriefClientError.legacyProtocolRequired
            }
            throw HomeBriefClientError.unavailable
        case 200, 409: break
        case 400 where isReschedule: break
        default: throw HomeBriefClientError.rejected(status: response.statusCode)
        }
        let invalidBody: HomeBriefClientError = response.statusCode == 400 ? .rejected(status: 400) : .invalidResponse
        guard response.mimeType == "application/json", response.data.count <= Self.maximumResponseBytes else {
            throw invalidBody
        }
        let data = response.data
        if response.statusCode != 200 {
            let code = (try? JSONDecoder().decode(ErrorEnvelope.self, from: data))?.error.code
            switch (response.statusCode, code) {
            case (400, "invalid_request"): throw HomeBriefClientError.scheduleEditingUnavailable
            case (409, "morning_brief_conflict"): throw HomeBriefClientError.conflict
            default: throw HomeBriefClientError.rejected(status: response.statusCode)
            }
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            guard value.hasWireMatch(#"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?Z$"#),
                  let parsed = try? Date.ISO8601FormatStyle(includingFractionalSeconds: value.contains(".")).parse(value)
            else { throw HomeBriefClientError.invalidResponse }
            return parsed
        }
        guard let snapshot = try? decoder.decode(HomeBriefSnapshot.self, from: data),
              snapshot.version == version, snapshot.isValid else {
            throw HomeBriefClientError.invalidResponse
        }
        return snapshot
    }
}
