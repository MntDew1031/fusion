import CryptoKit
import Foundation
import FusionCore
import Observation

enum HomeBriefCard: String, CaseIterable, Identifiable {
    case goodNews, weather

    var id: Self { self }
    var title: String { self == .goodNews ? "Good news" : "Weather" }
    var source: String { self == .goodNews ? "Global Voices" : "National Weather Service" }
    var symbol: String { self == .goodNews ? "newspaper" : "cloud.sun" }
}

enum HomeBriefScenario: String, CaseIterable, Identifiable {
    case firstStart, ready, oneOff, allOff, homeOff, cached, offlineEmpty, expired
    case nodeWaiting, skipped, statusUnavailable, late, sourceUnavailable, staleForecast
    case quiet, checking, checkFailed, unavailable, noServer, signIn, noNode, saveFailed, pauseFailed, noResult

    var id: Self { self }

    var title: String {
        switch self {
        case .firstStart: "First start"
        case .ready: "Both cards on"
        case .oneOff: "One card off"
        case .allOff: "All cards off"
        case .homeOff: "Home off"
        case .cached: "Offline with saved updates"
        case .offlineEmpty: "Offline without saved updates"
        case .expired: "Update expired"
        case .nodeWaiting: "Waiting for your Node"
        case .skipped: "Skipped update"
        case .statusUnavailable: "Update status unavailable"
        case .late: "Late update"
        case .sourceUnavailable: "Sources unavailable"
        case .staleForecast: "Stale forecast"
        case .quiet: "No new picks"
        case .checking: "Checking for updates"
        case .checkFailed: "Couldn’t check for updates"
        case .unavailable: "Unsupported server"
        case .noServer: "No Fusion server"
        case .signIn: "Sign-in required"
        case .noNode: "No assigned Node"
        case .saveFailed: "Save fails"
        case .pauseFailed: "Pause partly fails"
        case .noResult: "No update yet"
        }
    }
}

/// Coordinates in integer hundredths of a degree, rounded to nearest with ties away from zero.
struct HomeBriefRoundedPoint: Equatable, Sendable {
    let latitude: Int
    let longitude: Int

    init(latitudeMicrodegrees: Int, longitudeMicrodegrees: Int) {
        latitude = Self.hundredths(latitudeMicrodegrees)
        longitude = Self.hundredths(longitudeMicrodegrees)
    }

    init?(latitude: String, longitude: String) {
        guard let lat = Self.coordinate(latitude, limit: 90),
              let lon = Self.coordinate(longitude, limit: 180) else { return nil }
        self.latitude = lat
        self.longitude = lon
    }

    private static func coordinate(_ input: String, limit: Int) -> Int? {
        guard input.utf8.count <= 64 else { return nil }
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.range(of: #"^[+-]?[0-9]{1,3}(\.[0-9]{1,12})?$"#, options: .regularExpression) == value.startIndex..<value.endIndex,
              var number = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")),
              (-Decimal(limit)...Decimal(limit)).contains(number) else { return nil }
        var rounded = Decimal()
        NSDecimalRound(&rounded, &number, 2, .plain)
        return NSDecimalNumber(decimal: rounded * 100).intValue
    }

    var label: String { String(format: "%.2f, %.2f", Double(latitude) / 100, Double(longitude) / 100) }

    private static func hundredths(_ microdegrees: Int) -> Int {
        (abs(microdegrees) + 5_000) / 10_000 * microdegrees.signum()
    }
}

struct HomeBriefPlace: Equatable, Identifiable {
    let name: String
    let region: String
    let country: String
    let point: HomeBriefRoundedPoint

    var provider: HomeBriefWeatherProvider { country == "United States" ? .nws : .metNo }
    var id: String { label }
    var label: String {
        name.isEmpty ? point.label : [name, region, country].filter { !$0.isEmpty }.joined(separator: ", ")
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    static let alderLantern = Self(
        name: "Alder Lantern", region: "Oregon", country: "United States",
        point: .init(latitudeMicrodegrees: 44_812_369, longitudeMicrodegrees: -120_716_589)
    )
    static let otherAlderLantern = Self(
        name: "Alder Lantern", region: "Idaho", country: "United States",
        point: .init(latitudeMicrodegrees: 44_517_428, longitudeMicrodegrees: -114_215_619)
    )
    static let copperfernReach = Self(
        name: "Copperfern Reach", region: "", country: "New Zealand",
        point: .init(latitudeMicrodegrees: -42_151_791, longitudeMicrodegrees: 172_443_391)
    )
#endif
}

enum HomeBriefLookup: Equatable {
    case idle, match(HomeBriefPlace), choices([HomeBriefPlace]), invalidZIP, unknownZIP, unknownCity

#if DEBUG && !FUSION_RELEASE_BUILD
    static func find(_ input: String) -> Self {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return .idle }
        if query.allSatisfy(\.isNumber) {
            guard query.utf8.count == 5, query.utf8.allSatisfy({ (48...57).contains($0) }) else {
                return .invalidZIP
            }
            let sampleZIPs: [String: HomeBriefPlace] = ["00000": .alderLantern, "00002": .otherAlderLantern]
            return sampleZIPs[query].map(Self.match) ?? .unknownZIP
        }

        let matches = [HomeBriefPlace.alderLantern, .otherAlderLantern, .copperfernReach].filter {
            $0.name.compare(query, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame ||
                $0.label.compare(query, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
        if matches.isEmpty { return .unknownCity }
        if matches.count == 1 { return .match(matches[0]) }
        return .choices(matches)
    }
#endif
}

struct HomeBriefTimestamp: Equatable {
    let date: Date
    let timeZone: TimeZone

#if DEBUG && !FUSION_RELEASE_BUILD
    static func fixture(hour: Int, minute: Int = 0, timeZone: TimeZone = TimeZone(identifier: "America/Los_Angeles")!) -> Self {
        let components = DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: timeZone,
                                        year: 2026, month: 12, day: 27, hour: hour, minute: minute)
        return Self(date: components.date!, timeZone: timeZone)
    }

#endif

    func formatted(
        _ format: Date.FormatStyle = .dateTime.month(.abbreviated).day().hour().minute(),
        locale: Locale,
        localTimeZone: TimeZone
    ) -> String {
        var format = format.locale(locale)
        format.timeZone = timeZone
        let time = date.formatted(format)
        return timeZone.identifier == localTimeZone.identifier ? time : "\(time) (\(timeZone.identifier))"
    }
}

enum HomeBriefLastUpdate: Equatable {
    case never, unavailable, result(HomeBriefTimestamp)

    func formatted(locale: Locale, localTimeZone: TimeZone) -> String {
        switch self {
        case .never: "Never"
        case .unavailable: "unavailable"
        case .result(let timestamp): timestamp.formatted(locale: locale, localTimeZone: localTimeZone)
        }
    }
}

struct HomeBriefWeatherSample {
    let temperature: String
    let conditions: String
    let high: String?
    let low: String?
    let validTime: HomeBriefTimestamp?
    var observedTime: HomeBriefTimestamp? = nil
}

struct HomeBriefCardSettings {
    var isOn = false
    var configured = false
    var location: HomeBriefPlace?
    var time = Calendar.current.date(bySettingHour: 7, minute: 0, second: 0, of: .now) ?? .now
    var zone = TimeZone.current.identifier
    var node = "Assigned Node"
    var lastUpdate = HomeBriefLastUpdate.never
    var lastAttempt: HomeBriefTimestamp?
    var noResultReason: String?

    var scheduledTime: HomeBriefTimestamp {
        HomeBriefTimestamp(date: time, timeZone: TimeZone(identifier: zone) ?? .current)
    }
}

enum HomeBriefConfirmation: Equatable {
    case enable(HomeBriefCard), resume(HomeBriefCard), pause(HomeBriefCard), edit(HomeBriefCard), location
    case remove(HomeBriefCard), homeOff

    var card: HomeBriefCard? {
        switch self {
        case let .enable(card), let .resume(card), let .pause(card), let .edit(card), let .remove(card): card
        case .location: .weather
        case .homeOff: nil
        }
    }

    var title: String {
        switch self {
        case let .enable(card): "Turn on \(card.title)?"
        case let .resume(card): "Turn on \(card.title)?"
        case let .pause(card): "Turn off \(card.title)?"
        case let .edit(card): "Edit \(card.title)"
        case .location: "Save Weather location?"
        case let .remove(card): "Remove \(card.title)?"
        case .homeOff: "Turn off Home?"
        }
    }

    var submitTitle: String {
        switch self {
        case .enable, .resume: "Turn on"
        case .pause: "Turn off"
        case .edit: "Save changes"
        case .location: "Save location"
        case .remove: "Remove card"
        case .homeOff: "Turn off Home"
        }
    }
}

#if DEBUG && !FUSION_RELEASE_BUILD
enum NativeHomeBriefDeveloper {
    static let enabledKey = "fusion.developer.homeBrief.enabled"
    static let scenarioKey = "fusion.developer.homeBrief.scenario"
}

#endif

struct HomeBriefManagedNode: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
}

/// Stores a display name and its acknowledgment revision in this Mac's preferences.
struct HomeBriefWeatherPlacePreferences {
    let defaults: UserDefaults
    let key: String

    init(issuer: String, ownerID: String, defaults: UserDefaults = .standard) {
        let scope = Data("\(issuer)\u{0}\(ownerID)".utf8)
        let digest = SHA256.hash(data: scope).map { String(format: "%02x", $0) }.joined()
        key = "fusion.homeBrief.weatherPlace.\(digest)"
        self.defaults = defaults
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    init(issuer: String, ownerID: String, port: UInt16, caCertificate: Data, defaults: UserDefaults = .standard) {
        let scope = Data("\(issuer)\u{0}\(ownerID)\u{0}\(port)\u{0}".utf8) + caCertificate
        let digest = SHA256.hash(data: scope).map { String(format: "%02x", $0) }.joined()
        key = "fusion.developer.homeBrief.weatherPlace.\(digest)"
        self.defaults = defaults
    }

#endif

    func name(for revision: String) -> String? {
        guard let entry = defaults.dictionary(forKey: key), entry["revision"] as? String == revision else { return nil }
        return entry["name"] as? String
    }

    func save(name: String, revision: String) {
        defaults.set(["name": name, "revision": revision], forKey: key)
    }

    func remove() {
        defaults.removeObject(forKey: key)
    }
}

@MainActor @Observable
final class NativeHomeBrief {
    private(set) var scenario: HomeBriefScenario
    private(set) var readerRevision = UUID()
    private(set) var isCustomizing = false
    private(set) var isFirstStart = true
    private(set) var isHomeOff = false
    private(set) var isNoticeDismissed = false
    private(set) var isEditingLocation = false
    private(set) var confirmation: HomeBriefConfirmation?
    private(set) var lookup = HomeBriefLookup.idle
    private(set) var isSaving = false
    private(set) var error: String?
    var query = "" {
        didSet {
            if oldValue != query { lookup = .idle }
        }
    }
    var proposedTime = HomeBriefCardSettings().time
    var proposedZone = HomeBriefCardSettings().zone {
        didSet {
            guard oldValue != proposedZone, let old = TimeZone(identifier: oldValue),
                  let new = TimeZone(identifier: proposedZone) else { return }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = old
            let local = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: proposedTime)
            calendar.timeZone = new
            proposedTime = calendar.date(from: local) ?? proposedTime
        }
    }
    var proposedNode = HomeBriefCardSettings().node
    var proposedNodeID: UUID?
    var latitude = ""
    var longitude = ""
    var weatherProvider: HomeBriefWeatherProvider?
    var canReviewPoint: Bool {
        !usesFixtureLocations && weatherProvider != nil &&
            HomeBriefRoundedPoint(latitude: latitude, longitude: longitude) != nil
    }
    private(set) var managedNodes: [HomeBriefManagedNode] = []
#if DEBUG && !FUSION_RELEASE_BUILD
    private var isFixture = false
#endif

    private var cards: [HomeBriefCard: HomeBriefCardSettings] = [:]
    private var activateAfterLocation = false
    private var saveID: UUID?
    private var client: NativeHomeBriefClient?
    private let previewMode: Bool
    private let clock: () -> Date
    private let localZone: () -> TimeZone
    private let weatherPlacePreferences: HomeBriefWeatherPlacePreferences?
    private var localWeatherPlaceName: String?
    private var revisions: [HomeBriefCard: String] = [:]
    private var remoteNodes: [HomeBriefCard: UUID] = [:]
    private var results: [HomeBriefCard: HomeBriefRemoteResult] = [:]
    private(set) var expiredCards: Set<HomeBriefCard> = []
    private var writeRevision: String?
    private var newWeatherPlace: HomeBriefPlace?
    private var readID: UUID?
    private var remoteSettingsCurrent = false
    private var expiryTask: Task<Void, Never>?
    private var writeTask: Task<Void, Never>?

    var isRemote: Bool { !previewMode }
    // Kept for existing debug reader integrations; this means a server-backed snapshot.
    var isLoopback: Bool { isRemote }
    var isPreview: Bool { previewMode }
    var usesHostedAuthority: Bool {
#if DEBUG && !FUSION_RELEASE_BUILD
        !previewMode && !isFixture
#else
        true
#endif
    }
    var usesFixtureLocations: Bool { !usesHostedAuthority }
    var canRetryRead: Bool { client != nil }
    var canConfigureWeather: Bool { canChangeSettings && (!isRemote || !managedNodes.isEmpty) }
    var canConfigureNews: Bool { canChangeSettings && (!isRemote || !managedNodes.isEmpty) }
    var canChangeSettings: Bool { !isRemote || (remoteSettingsCurrent && readID == nil) }
    func canEdit(_ card: HomeBriefCard) -> Bool {
        !isRemote || settings(card).configured
    }
    var reviewedWeatherPlace: HomeBriefPlace? { isRemote ? newWeatherPlace : settings(.weather).location }
    var weatherPlaceName: String? { isRemote ? localWeatherPlaceName : settings(.weather).location?.name }

    func updateManagedNodes(_ nodes: [HomeBriefManagedNode]) {
        managedNodes = nodes
        if let confirmation, case .enable = confirmation, let proposedNodeID,
           !nodes.contains(where: { $0.id == proposedNodeID }) {
            self.proposedNodeID = nil
            cancelConfirmation()
        }
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    // This Node belongs only to the disposable fixture.
    static let loopbackNode = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
    static func forDeveloper(scenario: HomeBriefScenario, issuer: String, ownerID: String,
                             environment: [String: String] = ProcessInfo.processInfo.environment) -> NativeHomeBrief {
        guard let value = environment["FUSION_HOME_BRIEF_TEST_PORT"],
              let port = UInt16(value),
              let encoded = environment["FUSION_HOME_BRIEF_TEST_CA"],
              let certificate = Data(base64Encoded: encoded),
              let client = try? NativeHomeBriefClient(port: port, caCertificate: certificate)
        else { return NativeHomeBrief(scenario: scenario) }
        let model = NativeHomeBrief(client: client,
            managedNodes: [.init(id: loopbackNode, name: "Sample Node")],
            weatherPlacePreferences: .init(issuer: issuer, ownerID: ownerID, port: port, caCertificate: certificate))
        model.isFixture = true
        return model
    }

    init(scenario: HomeBriefScenario = .firstStart) {
        client = nil
        previewMode = true
        clock = { .now }
        localZone = { .current }
        weatherPlacePreferences = nil
        self.scenario = scenario
        selectScenario(scenario)
    }

#endif

    init(client: NativeHomeBriefClient?, managedNodes: [HomeBriefManagedNode] = [],
         initialScenario: HomeBriefScenario = .checking, clock: @escaping () -> Date = { .now },
         localZone: @escaping () -> TimeZone = { .current },
         weatherPlacePreferences: HomeBriefWeatherPlacePreferences? = nil) {
        self.client = client
        previewMode = false
        self.managedNodes = managedNodes
        self.clock = clock
        self.localZone = localZone
        self.weatherPlacePreferences = weatherPlacePreferences
        scenario = initialScenario
        isFirstStart = false
    }

    /// Call only while the owner and issuer are unchanged. Account changes get a new model.
    /// Renewing authority cancels old work but keeps unexpired, same-owner display results.
    func rebind(client: NativeHomeBriefClient?, managedNodes: [HomeBriefManagedNode],
                withoutClient: HomeBriefScenario = .offlineEmpty) {
        leaveReader()
        self.client = client
        readerRevision = UUID()
        remoteSettingsCurrent = false
        updateManagedNodes(managedNodes)
        expireResults()
        if client == nil {
            scenario = results.isEmpty ? withoutClient : .cached
        }
    }

    func invalidate() {
        leaveReader()
        client = nil
        remoteSettingsCurrent = false
        clearRemoteState(.signIn)
    }

    func waitForPendingWrite() async { await writeTask?.value }

    isolated deinit { expiryTask?.cancel(); writeTask?.cancel() }

    var enabledCards: [HomeBriefCard] {
        HomeBriefCard.allCases.filter { settings($0).isOn }
    }

    func settings(_ card: HomeBriefCard) -> HomeBriefCardSettings {
        cards[card] ?? HomeBriefCardSettings()
    }

    func source(_ card: HomeBriefCard, place: HomeBriefPlace? = nil) -> String {
        guard card == .weather else { return card.source }
        if let forecastPlace = place ?? reviewedWeatherPlace {
            return forecastPlace.provider.title
        }
        if let result = result(for: .weather), case .weather(let weather) = result.value {
            return weather.provider == .nws ? card.source : "MET Norway"
        }
        return isRemote ? "National Weather Service or MET Norway" : card.source
    }

    var weatherSample: HomeBriefWeatherSample? {
        if isLoopback {
            guard let result = result(for: .weather), case .weather(let weather) = result.value else { return nil }
            let zone = TimeZone(identifier: settings(.weather).zone) ?? localZone()
            func fahrenheit(_ celsius: Double) -> String { "\(Int((celsius * 9 / 5 + 32).rounded()))°" }
            return .init(temperature: fahrenheit(weather.temperatureC) + "F", conditions: weather.summary,
                         high: weather.highC.map(fahrenheit), low: weather.lowC.map(fahrenheit),
                         validTime: weather.validAt.map { HomeBriefTimestamp(date: $0, timeZone: zone) },
                         observedTime: .init(date: weather.observedAt, timeZone: zone))
        }
#if DEBUG && !FUSION_RELEASE_BUILD
        let weather = settings(.weather)
        guard case .result = weather.lastUpdate,
              let point = weather.location?.point else { return nil }
        return Self.forecast(at: point)
#else
        return nil
#endif
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    private static func forecast(at point: HomeBriefRoundedPoint) -> HomeBriefWeatherSample {
        if point.latitude < 0 {
            let zone = TimeZone(identifier: "Pacific/Auckland")!
            return .init(temperature: "57°F", conditions: "Light cloud", high: "61°", low: "49°",
                         validTime: HomeBriefTimestamp.fixture(hour: 7, timeZone: zone))
        }
        return .init(temperature: "42°F", conditions: "Partly cloudy", high: "48°", low: "30°",
                     validTime: HomeBriefTimestamp.fixture(hour: 7))
    }

    private static func sampleResult(for card: HomeBriefCard) -> HomeBriefLastUpdate {
        .result(.fixture(hour: 7, minute: card == .goodNews ? 1 : 3))
    }

    func selectScenario(_ next: HomeBriefScenario) {
        guard !isLoopback else { return }
        scenario = next
        isFirstStart = next == .firstStart
        isHomeOff = next == .homeOff
        isNoticeDismissed = false
        isCustomizing = false
        isSaving = false
        saveID = nil
        confirmation = nil
        error = nil
        finishLocation()
        cards.removeAll()
        guard ![.firstStart, .checking, .checkFailed, .unavailable, .noServer, .signIn].contains(next) else { return }

        for card in HomeBriefCard.allCases {
            var entry = HomeBriefCardSettings()
            entry.configured = true
            entry.isOn = ![.allOff, .homeOff].contains(next) && !(next == .oneOff && card == .weather)
            entry.location = card == .weather ? .alderLantern : nil
            switch next {
            case .expired, .offlineEmpty, .sourceUnavailable, .statusUnavailable:
                entry.lastUpdate = .unavailable
            case .noResult, .noNode, .nodeWaiting, .skipped:
                break
            case .late:
                entry.lastUpdate = .result(.fixture(hour: 8, minute: 12))
            default:
                entry.lastUpdate = Self.sampleResult(for: card)
            }
            if next == .noNode { entry.node = "" }
            cards[card] = entry
        }
    }

#endif

    func openCustomize() { isCustomizing = true }

    func closeCustomize() {
        guard !isSaving else { return }
        leaveReader()
    }

    func leaveReader() {
        writeTask?.cancel()
        writeTask = nil
        saveID = nil
        readID = nil
        isSaving = false
        confirmation = nil
        writeRevision = nil
        newWeatherPlace = nil
        error = nil
        finishLocation()
        isCustomizing = false
    }

    func dismissNotice() { isNoticeDismissed = true }

    func retry() {
        if isRemote {
            guard canRetryRead else { return }
            Task { await refresh() }
            return
        }
#if DEBUG && !FUSION_RELEASE_BUILD
        if [.cached, .offlineEmpty, .expired, .checking, .sourceUnavailable, .staleForecast, .statusUnavailable].contains(scenario) {
            guard !enabledCards.isEmpty else { return }
            for card in enabledCards {
                cards[card]?.lastUpdate = Self.sampleResult(for: card)
            }
            isNoticeDismissed = false
            scenario = enabledCards.count == 1 ? .oneOff : .ready
        }
#endif
    }

    func toggle(_ card: HomeBriefCard, on: Bool) {
        guard !isSaving, canChangeSettings, settings(card).isOn != on else { return }
        if on, isLoopback, settings(card).configured {
            review(.resume(card))
        } else if on, card == .weather, settings(card).location == nil {
            guard canConfigureWeather else { return }
            startLocation()
            activateAfterLocation = true
        } else {
            review(on ? .enable(card) : .pause(card))
        }
    }

    func edit(_ card: HomeBriefCard) {
        guard canEdit(card) else { return }
        review(.edit(card))
    }
    func remove(_ card: HomeBriefCard) { review(.remove(card)) }
    func requestHomeOff() {
#if DEBUG && !FUSION_RELEASE_BUILD
        guard !isRemote else { return }
        review(.homeOff)
#endif
    }

    func startLocation() {
        guard !isSaving, canConfigureWeather else { return }
        error = nil
        confirmation = nil
        activateAfterLocation = false
        newWeatherPlace = nil
        query = ""
        latitude = ""
        longitude = ""
        weatherProvider = nil
        lookup = .idle
        isEditingLocation = true
    }

    func cancelLocation() {
        newWeatherPlace = nil
        confirmation = nil
        error = nil
        finishLocation()
    }

    func findPlace() {
#if DEBUG && !FUSION_RELEASE_BUILD
        guard usesFixtureLocations, canConfigureWeather else { return }
        lookup = .find(query)
#endif
    }

    /// Only an explicit source and valid coordinates can reach the consent sheet.
    /// The rounded point is frozen for review; unrounded input never enters a mutation.
    func reviewPoint() {
        guard isEditingLocation, !usesFixtureLocations, canConfigureWeather,
              let provider = weatherProvider,
              let point = HomeBriefRoundedPoint(latitude: latitude, longitude: longitude) else { return }
        lookup = .match(.init(name: "", region: "", country: provider == .nws ? "United States" : "", point: point))
        saveLocation()
    }

    func choosePlace(_ place: HomeBriefPlace) {
        guard case let .choices(matches) = lookup, matches.contains(place) else { return }
        lookup = .match(place)
    }

    func saveLocation() {
        guard case .match = lookup else { return }
        review(.location)
    }

    private func review(_ action: HomeBriefConfirmation) {
        guard !isSaving, canChangeSettings else { return }
        let entry = action.card.map(settings) ?? HomeBriefCardSettings()
        if isLoopback && !entry.configured {
            let zone = localZone()
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            proposedZone = zone.identifier
            proposedTime = calendar.date(bySettingHour: 7, minute: 0, second: 0, of: clock()) ?? clock()
        } else {
            proposedZone = entry.zone
            proposedTime = entry.time
        }
        proposedNode = entry.node
        proposedNodeID = remoteNodes[action.card ?? .goodNews]
        if proposedNodeID == nil, managedNodes.count == 1 { proposedNodeID = managedNodes.first?.id }
        writeRevision = action.card.flatMap { revisions[$0] }
        error = nil
        confirmation = action
    }

    func cancelConfirmation() {
        guard !isSaving else { return }
        confirmation = nil
        writeRevision = nil
        newWeatherPlace = nil
        error = nil
    }

    func confirm() {
        guard let action = confirmation, !isSaving else { return }
        if let client {
            confirmRemote(action, client: client)
            return
        }
#if DEBUG && !FUSION_RELEASE_BUILD
        let id = UUID()
        saveID = id
        isSaving = true
        error = nil
        writeTask = Task { @MainActor [weak self] in
            // One local, cancellable acknowledgment step. No transport exists.
            try? await Task.sleep(for: .milliseconds(220))
            guard let self, self.saveID == id else { return }
            self.saveID = nil
            self.isSaving = false
            if self.scenario == .saveFailed {
                self.error = "Couldn’t save changes. Try again."
                return
            }
            self.apply(action)
        }
#endif
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    private func apply(_ action: HomeBriefConfirmation) {
        confirmation = nil
        switch action {
        case let .enable(card), let .edit(card):
            var entry = settings(card)
            if case .enable = action { entry.isOn = true }
            entry.configured = true
            entry.time = proposedTime
            entry.zone = proposedZone
            entry.node = proposedNode
            cards[card] = entry
            isFirstStart = false
            isHomeOff = false
            updateReaderState()
        case let .resume(card):
            cards[card]?.isOn = true
            updateReaderState()
        case let .pause(card):
            cards[card]?.isOn = false
            isFirstStart = false
            updateReaderState()
        case .location:
            guard case let .match(place) = lookup else { return }
            var entry = settings(.weather)
            if entry.location != place { entry.lastUpdate = .never }
            entry.location = place
            cards[.weather] = entry
            let shouldEnable = activateAfterLocation
            finishLocation()
            if shouldEnable { review(.enable(.weather)) }
        case let .remove(card):
            cards.removeValue(forKey: card)
            if card == .weather { finishLocation() }
            isFirstStart = false
            updateReaderState()
        case .homeOff:
            if scenario == .pauseFailed {
                cards[.goodNews]?.isOn = false
                error = "Some cards couldn’t be turned off. Try again."
                return
            }
            for card in HomeBriefCard.allCases { cards[card]?.isOn = false }
            isFirstStart = false
            isHomeOff = true
            scenario = .homeOff
            closeCustomize()
        }
    }

#endif

    private func finishLocation() {
        query = ""
        latitude = ""
        longitude = ""
        weatherProvider = nil
        lookup = .idle
        isEditingLocation = false
        activateAfterLocation = false
    }

    private func updateReaderState() {
        guard [.firstStart, .ready, .oneOff, .allOff, .homeOff, .noResult].contains(scenario) else { return }
        if enabledCards.isEmpty {
            scenario = .allOff
        } else if enabledCards.contains(where: { settings($0).lastUpdate == .never }) {
            scenario = .noResult
        } else {
            scenario = enabledCards.count == 1 ? .oneOff : .ready
        }
    }
}

extension NativeHomeBrief {
    private static let attemptLifetime: TimeInterval = 48 * 60 * 60

    func result(for card: HomeBriefCard) -> HomeBriefRemoteResult? {
        guard let result = results[card], result.expiresAt > clock() else { return nil }
        return result
    }

    func noResultReason(for card: HomeBriefCard) -> String? {
        switch result(for: card)?.value {
        case .none, .unavailable:
            settings(card).noResultReason
        default:
            nil
        }
    }

    func refresh() async {
        guard let client, readID == nil, !isSaving, confirmation == nil else { return }
        let id = UUID()
        readID = id
        expireResults()
        defer { if readID == id { readID = nil } }
        do {
            let snapshot = try await client.read()
            guard readID == id, !Task.isCancelled else { return }
            accept(snapshot)
        } catch {
            guard readID == id, !Task.isCancelled else { return }
            showReadError(error)
        }
    }

    func expireResults() {
        let now = clock()
        let expired = results.filter { $0.value.expiresAt <= now }.keys
        for card in expired {
            results.removeValue(forKey: card)
            expiredCards.insert(card)
            cards[card]?.lastUpdate = .unavailable
        }
        for card in HomeBriefCard.allCases {
            if let attempt = cards[card]?.lastAttempt, attempt.date.addingTimeInterval(Self.attemptLifetime) <= now {
                cards[card]?.lastAttempt = nil
            }
        }
        scheduleExpiry()
    }

    private func scheduleExpiry() {
        expiryTask?.cancel()
        let attemptDeadlines = cards.values.compactMap {
            $0.lastAttempt?.date.addingTimeInterval(Self.attemptLifetime)
        }
        guard let next = (results.values.map(\.expiresAt) + attemptDeadlines).min() else {
            expiryTask = nil
            return
        }
        let delay = max(0, next.timeIntervalSince(clock()))
        expiryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
                self?.expireResults()
            } catch {}
        }
    }

    private func accept(_ snapshot: HomeBriefSnapshot) {
        remoteSettingsCurrent = true
        let previousRevisions = revisions
        let now = clock()
        let weather = snapshot.cards.weather
        localWeatherPlaceName = weather.schedule.flatMap { _ in weatherPlacePreferences?.name(for: weather.revision) }
        if localWeatherPlaceName == nil { weatherPlacePreferences?.remove() }
        isHomeOff = false
        for card in HomeBriefCard.allCases {
            let remote = card == .weather ? snapshot.cards.weather : snapshot.cards.news
            revisions[card] = remote.revision
            remoteNodes[card] = remote.nodeId
            var entry = HomeBriefCardSettings()
            entry.isOn = remote.enabled
            if let schedule = remote.schedule, let zone = TimeZone(identifier: schedule.timeZone) {
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = zone
                // Use a date without a DST cut-over to represent the confirmed wall-clock fields.
                entry.time = calendar.date(from: DateComponents(year: 2020, month: 1, day: 15,
                                                                 hour: schedule.hour, minute: schedule.minute)) ?? clock()
                entry.zone = schedule.timeZone
                entry.configured = true
                entry.node = managedNodes.first(where: { $0.id == remote.nodeId })?.name ?? "Assigned Node"
            }
            let zone = TimeZone(identifier: entry.zone) ?? localZone()
            entry.noResultReason = remote.noResultReason
            if let attempt = remote.lastAttemptAt, attempt.addingTimeInterval(Self.attemptLifetime) > now {
                entry.lastAttempt = .init(date: attempt, timeZone: zone)
            }
            if previousRevisions[card] != remote.revision {
                expiredCards.remove(card)
            }
            if let result = remote.result {
                if result.expiresAt > now {
                    if case .unavailable = result.value {
                        entry.lastUpdate = .unavailable
                    } else {
                        entry.lastUpdate = .result(.init(date: result.publishedAt, timeZone: zone))
                    }
                    results[card] = result
                    expiredCards.remove(card)
                } else {
                    expiredCards.insert(card)
                    results.removeValue(forKey: card)
                    entry.lastUpdate = .unavailable
                }
            } else {
                if let previous = results[card], previous.expiresAt <= now {
                    expiredCards.insert(card)
                }
                results.removeValue(forKey: card)
                // A null result does not distinguish initial setup from expiration or removal.
                entry.lastUpdate = .unavailable
            }
            cards[card] = entry
        }
        isFirstStart = cards.values.allSatisfy { !$0.configured }
        scenario = isFirstStart ? .firstStart : enabledCards.isEmpty ? .allOff : .ready
        isNoticeDismissed = false
        scheduleExpiry()
    }

    private func showReadError(_ problem: Error) {
        remoteSettingsCurrent = false
        switch problem {
        case HomeBriefClientError.unavailable:
            clearRemoteState(.unavailable)
        case HomeBriefClientError.unauthorized:
            clearRemoteState(.signIn)
        case NativeIdentityError.transportUnavailable:
            isFirstStart = false
            scenario = results.isEmpty ? .offlineEmpty : .cached
        default:
            isFirstStart = false
            scenario = results.isEmpty ? .checkFailed : .cached
        }
    }

    private func clearRemoteState(_ state: HomeBriefScenario) {
        isFirstStart = false
        isCustomizing = false
        cards.removeAll()
        localWeatherPlaceName = nil
        revisions.removeAll()
        remoteNodes.removeAll()
        results.removeAll()
        expiredCards.removeAll()
        scheduleExpiry()
        scenario = state
    }

    private func confirmRemote(_ action: HomeBriefConfirmation, client: NativeHomeBriefClient) {
        if action == .location {
            guard case let .match(place) = lookup else { return }
            newWeatherPlace = place
            finishLocation()
            review(.enable(.weather))
            return
        }
        guard canChangeSettings, let card = action.card, let revision = writeRevision else { return }
        let mutation: HomeBriefMutation
        switch action {
        case .enable:
            guard let nodeID = proposedNodeID, managedNodes.contains(where: { $0.id == nodeID }),
                  let schedule = Self.remoteSchedule(time: proposedTime, zone: proposedZone) else { return }
            var point: HomeBriefRemotePoint?
            if card == .weather {
                guard canConfigureWeather, let place = newWeatherPlace else { return }
                point = .init(latitudeE2: place.point.latitude, longitudeE2: place.point.longitude,
                              provider: place.provider)
            }
            mutation = .configure(card: card, revision: revision, nodeId: nodeID,
                                  schedule: schedule, point: point)
        case .edit:
            guard let schedule = Self.remoteSchedule(time: proposedTime, zone: proposedZone) else { return }
            mutation = .reschedule(card: card, revision: revision, schedule: schedule)
        case .pause:
            mutation = .change(action: .pause, card: card, revision: revision)
        case .resume:
            mutation = .change(action: .resume, card: card, revision: revision)
        case .remove:
            mutation = .change(action: .remove, card: card, revision: revision)
        case .location, .homeOff:
            return
        }
        let id = UUID()
        saveID = id
        isSaving = true
        error = nil
        writeTask = Task { @MainActor [weak self] in
            do {
                let snapshot = try await client.write(mutation)
                guard let self, self.saveID == id else { return }
                self.updateLocalWeatherPlace(for: mutation, acknowledged: snapshot.cards.weather)
                self.finishRemoteReview()
                self.accept(snapshot)
            } catch {
                guard let self, self.saveID == id else { return }
                self.finishRemoteReview()
                switch error {
                case HomeBriefClientError.unauthorized, HomeBriefClientError.unavailable:
                    self.showReadError(error)
                case HomeBriefClientError.scheduleEditingUnavailable:
                    self.error = "Update the server to edit a saved schedule."
                default:
                    await self.refresh()
                    guard self.isCustomizing else { return }
                    self.error = (error as? HomeBriefClientError) == .conflict
                        ? "The card changed. Review the current settings and confirm again."
                        : "Couldn’t confirm the change. Review the current settings before trying again."
                }
            }
        }
    }

    private static func remoteSchedule(time: Date, zone: String) -> HomeBriefSchedule? {
        guard let timeZone = TimeZone(identifier: zone) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.hour, .minute], from: time)
        guard let hour = components.hour, let minute = components.minute else { return nil }
        return HomeBriefSchedule(hour: hour, minute: minute, timeZone: zone)
    }

    private func updateLocalWeatherPlace(for mutation: HomeBriefMutation, acknowledged weather: HomeBriefRemoteCard) {
        guard let weatherPlacePreferences else { return }
        switch mutation {
        case let .configure(.weather, revision, node, schedule, _):
            guard weather.revision != revision, weather.enabled, weather.nodeId == node,
                  weather.schedule == schedule, let name = newWeatherPlace?.name, !name.isEmpty else { return }
            weatherPlacePreferences.save(name: name, revision: weather.revision)
        case let .reschedule(.weather, revision, schedule):
            // The schedule edit preserves the assignment and point.
            guard weather.revision != revision, weather.enabled == settings(.weather).isOn,
                  weather.nodeId == remoteNodes[.weather], weather.schedule == schedule,
                  let name = weatherPlacePreferences.name(for: revision) else { return }
            weatherPlacePreferences.save(name: name, revision: weather.revision)
        case let .change(action, .weather, revision) where action != .remove:
            // An acknowledged pause or resume keeps the saved place even though the revision changes.
            let saved = settings(.weather)
            guard weather.revision != revision, weather.enabled == (action == .resume),
                  weather.nodeId == remoteNodes[.weather],
                  weather.schedule == Self.remoteSchedule(time: saved.time, zone: saved.zone),
                  let name = weatherPlacePreferences.name(for: revision) else { return }
            weatherPlacePreferences.save(name: name, revision: weather.revision)
        default:
            break
        }
    }

    private func finishRemoteReview() {
        saveID = nil
        isSaving = false
        confirmation = nil
        writeRevision = nil
        newWeatherPlace = nil
        finishLocation()
    }
}
