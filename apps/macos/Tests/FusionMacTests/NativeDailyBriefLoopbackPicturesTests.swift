import AppKit
import Foundation
import FusionCore
import Security
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativeDailyBriefLoopbackPicturesTests: XCTestCase {
    func testProductionReaderOnLoopbackAndCaptureStates() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let fixture = environment["FUSION_BRIEF_PICTURE_FIXTURE"],
              let pictures = environment["FUSION_HOME_PICTURES"] else {
            throw XCTSkip("The guarded Daily Brief proof supplies a private HTTPS fixture.")
        }
        let root = URL(fileURLWithPath: fixture, isDirectory: true)
        let output = URL(fileURLWithPath: pictures, isDirectory: true)
        let certificate = try Data(contentsOf: root.appendingPathComponent("tls/ca.der"))
        let preferences = try XCTUnwrap(UserDefaults(suiteName: "FusionHomeProof-\(UUID())"))
        XCTAssertFalse(preferences.bool(forKey: "fusion.homeBrief.enabled"))
        var clients: [String: PictureTransport] = [:]
        var models: [String: NativeHomeBrief] = [:]
        let fixtureNode = HomeBriefManagedNode(id: try XCTUnwrap(UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")),
                                               name: "Sample Node")
        for name in ["ready", "waiting", "empty", "old-server"] {
            let (model, transport) = try fixtureModel(name, root: root, certificate: certificate, node: fixtureNode,
                                                      initialReadProtocol: .daily)
            clients[name] = transport
            models[name] = model
            let journal = root.appendingPathComponent(name + ".jsonl")
            let recorded = (try? Data(contentsOf: journal)) ?? Data()
            XCTAssertTrue(recorded.isEmpty, "The reader made a request before the opt-in.")
        }

        preferences.set(true, forKey: "fusion.homeBrief.enabled")
        for model in models.values { await model.refresh() }
        let ready = try XCTUnwrap(models["ready"])
        let waiting = try XCTUnwrap(models["waiting"])
        let oldServer = try XCTUnwrap(models["old-server"])
        XCTAssertNotNil(ready.result(for: .goodNews))
        XCTAssertNotNil(ready.result(for: .weather))
        XCTAssertNil(waiting.result(for: .weather))
        XCTAssertEqual(oldServer.scenario, .unavailable)
        XCTAssertTrue(ready.query.isEmpty)
        let empty = try XCTUnwrap(models["empty"])
        XCTAssertTrue(empty.isFirstStart)
        let noServer = NativeHomeBrief(client: nil, initialScenario: .noServer)
        let offline = NativeHomeBrief(client: nil, initialScenario: .offlineEmpty)

        _ = NSApplication.shared
        for (name, model) in [("ready", ready), ("no-brief-yet", waiting), ("first-home", empty), ("old-server", oldServer),
                              ("no-server", noServer), ("offline", offline)] {
            for dark in [false, true] {
                try await capture(model, dark: dark, at: output.appendingPathComponent(
                    name + (dark ? "-dark.png" : "-light.png")))
            }
        }
        await ready.refresh()
        ready.openCustomize()
        ready.startLocation()
        XCTAssertEqual(ready.confirmation, .enable(.weather))
        XCTAssertTrue(ready.weatherZIP.isEmpty)
        for _ in 0..<300 where ready.weatherZIPListState == .loading {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(ready.weatherZIPListState, .ready)
        for dark in [false, true] {
            try await capture(ready, dark: dark, at: output.appendingPathComponent(
                "weather-setup" + (dark ? "-dark.png" : "-light.png")))
        }
        for transport in clients.values { transport.session.finishTasksAndInvalidate() }
    }

    func testLiveWeatherOnLoopbackAndCaptureStates() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let fixture = environment["FUSION_BRIEF_LIVE_PICTURE_FIXTURE"],
              let pictures = environment["FUSION_HOME_PICTURES"] else {
            throw XCTSkip("The guarded live Weather proof supplies private HTTPS fixtures.")
        }
        let root = URL(fileURLWithPath: fixture, isDirectory: true)
        let output = URL(fileURLWithPath: pictures, isDirectory: true)
        let certificate = try Data(contentsOf: root.appendingPathComponent("tls/ca.der"))
        let suite = "FusionLiveWeatherProof-\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let node = HomeBriefManagedNode(id: try XCTUnwrap(UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")),
                                        name: "Sample Node", weatherDelivery: .unknown)
        var transports: [PictureTransport] = []
        defer { for transport in transports { transport.session.invalidateAndCancel() } }
        var models: [String: NativeHomeBrief] = [:]
        var scheduleCalendar = Calendar(identifier: .gregorian)
        scheduleCalendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let today = scheduleCalendar.startOfDay(for: .now)
        let tomorrow = try XCTUnwrap(scheduleCalendar.date(byAdding: .day, value: 1, to: today))
        let dailyWindow = try XCTUnwrap(scheduleCalendar.date(bySettingHour: 7, minute: 2, second: 0, of: tomorrow))
        for name in ["live-current", "live-aged", "live-setup", "live-fallback", "live-daily", "live-unknown"] {
            let (model, transport) = try fixtureModel(name, root: root, certificate: certificate, node: node,
                                                      clock: { name == "live-daily" ? dailyWindow : .now },
                                                      temperatureDefaults: preferences)
            transports.append(transport)
            models[name] = model
            await model.refresh()
        }

        let current = try XCTUnwrap(models["live-current"])
        XCTAssertTrue(current.usesLiveWeather)
        XCTAssertEqual(current.weatherDelivery, .hourly)
        XCTAssertNil(current.result(for: .goodNews))
        current.temperatureUnit = .fahrenheit
        let currentSample = try XCTUnwrap(current.weatherSample)
        let currentResult = try XCTUnwrap(current.result(for: .weather))
        XCTAssertEqual(currentSample.temperature, "46°F")
        XCTAssertEqual(currentSample.updateTime?.date, currentResult.publishedAt)
        XCTAssertFalse(currentSample.isHourlyForecast)
        XCTAssertNil(currentSample.previousUpdateAge)
        XCTAssertEqual(currentSample.forecastSummary, "Sample clouds clearing by evening")

        let aged = try XCTUnwrap(models["live-aged"])
        let agedSample = try XCTUnwrap(aged.weatherSample)
        XCTAssertTrue(agedSample.isHourlyForecast)
        XCTAssertNotNil(agedSample.previousUpdateAge)
        let fallback = try XCTUnwrap(models["live-fallback"])
        XCTAssertFalse(fallback.usesLiveWeather)
        XCTAssertNotNil(fallback.result(for: .weather))
        let ownerPath = "/api/native/v1/account-raven/morning-brief"
        let agentsPath = "/api/native/v1/account-raven/agents"
        let liveProtocol = HomeBriefProtocol.live.rawValue
        let fallbackJournal = try pictureRequests("live-fallback", root: root)
        XCTAssertEqual(fallbackJournal.map { $0["method"] as? String }, ["GET", "GET"])
        XCTAssertEqual(fallbackJournal.map { $0["status"] as? Int }, [404, 200])
        XCTAssertEqual(fallbackJournal.map { $0["path"] as? String }, [ownerPath, ownerPath])
        XCTAssertEqual(fallbackJournal.map { $0["protocol"] as? String },
                       [liveProtocol, HomeBriefProtocol.daily.rawValue])

        let setup = try XCTUnwrap(models["live-setup"])
        XCTAssertTrue(setup.isFirstStart)
        XCTAssertFalse(setup.usesLiveWeather(for: node.id))
        setup.openCustomize()
        setup.startLocation()
        XCTAssertEqual(setup.confirmation, .enable(.weather))
        await setup.waitForWeatherNodes()
        XCTAssertTrue(setup.usesLiveWeather(for: setup.proposedNodeID))
        for _ in 0..<300 where setup.weatherZIPListState == .loading {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(setup.weatherZIPListState, .ready)
        setup.weatherZIP = "20024"
        XCTAssertTrue(setup.weatherZIPMatches)

        let daily = try XCTUnwrap(models["live-daily"])
        let unknown = try XCTUnwrap(models["live-unknown"])
        XCTAssertEqual(daily.weatherDelivery, .daily)
        XCTAssertEqual(unknown.weatherDelivery, .unknown)
        for (model, name) in [(daily, "live-daily"), (unknown, "live-unknown")] {
            XCTAssertFalse(model.usesLiveWeather)
            XCTAssertTrue(model.canEdit(.weather))
            XCTAssertTrue(model.settings(.weather).hasSavedSchedule)
            XCTAssertEqual(model.settings(.weather).zone, "America/New_York")
            let retained = try XCTUnwrap(model.weatherSample)
            XCTAssertFalse(retained.isHourlyForecast)
            model.temperatureUnit = .fahrenheit
            model.openCustomize()
            await model.waitForWeatherNodes()
            let requests = try pictureRequests(name, root: root)
            XCTAssertEqual(requests.map { $0["method"] as? String }, ["GET", "GET"])
            XCTAssertEqual(requests.map { $0["status"] as? Int }, [200, 200])
            XCTAssertEqual(requests.map { $0["path"] as? String }, [ownerPath, agentsPath])
            XCTAssertEqual(requests.map { $0["protocol"] as? String }, [liveProtocol, liveProtocol])
        }

        let dailyTiming = try XCTUnwrap(daily.dailyWeatherTiming)
        XCTAssertEqual(dailyTiming.scheduled.date, dailyWindow.addingTimeInterval(-120))
        XCTAssertEqual(dailyTiming.deadline.date, dailyWindow.addingTimeInterval(180))
        XCTAssertEqual(daily.waitingForDailyWeatherUpdate, dailyTiming.scheduled)
        XCTAssertNil(unknown.dailyWeatherTiming)
        XCTAssertNil(current.dailyWeatherTiming)

        daily.startLocation()
        XCTAssertEqual(daily.confirmation, .enable(.weather))
        daily.weatherZIP = "20024"
        XCTAssertTrue(daily.goBackWithinHome())
        XCTAssertTrue(daily.isCustomizing)
        XCTAssertNil(daily.confirmation)
        XCTAssertTrue(daily.weatherZIP.isEmpty)

        _ = NSApplication.shared
        aged.temperatureUnit = .fahrenheit
        fallback.temperatureUnit = .fahrenheit
        fallback.openCustomize()
        for dark in [false, true] {
            let appearance = dark ? "dark" : "light"
            for (unit, name, expected) in [(HomeBriefTemperatureUnit.fahrenheit, "fahrenheit", "46°F"),
                                            (.celsius, "celsius", "8°C")] {
                current.temperatureUnit = unit
                XCTAssertEqual(current.weatherSample?.temperature, expected)
                try await capture(current, dark: dark, at: output.appendingPathComponent(
                    "live-weather-\(name)-\(appearance).png"), foreground: false)
            }
            for (model, name) in [(aged, "aged"), (setup, "setup"), (fallback, "fallback"),
                                  (daily, "daily"), (unknown, "unknown")] {
                try await capture(model, dark: dark, at: output.appendingPathComponent(
                    "live-weather-\(name)-\(appearance).png"), foreground: false)
            }
        }

        XCTAssertTrue(daily.goBackWithinHome())
        XCTAssertFalse(daily.isCustomizing)
        XCTAssertFalse(daily.goBackWithinHome())
        for dark in [false, true] {
            try await capture(daily, dark: dark, at: output.appendingPathComponent(
                dark ? "daily-weather-waiting-dark.png" : "daily-weather-waiting-light.png"), foreground: false)
        }

        setup.confirm()
        for _ in 0..<300 where setup.isSaving { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(setup.settings(.weather).isOn)
        let setupJournal = try pictureRequests("live-setup", root: root)
        XCTAssertEqual(setupJournal.map { $0["method"] as? String }, ["GET", "GET", "POST"])
        XCTAssertEqual(setupJournal.map { $0["status"] as? Int }, [200, 200, 200])
        XCTAssertEqual(setupJournal.map { $0["path"] as? String }, [ownerPath, agentsPath, ownerPath])
        XCTAssertEqual(setupJournal.map { $0["protocol"] as? String }, [liveProtocol, liveProtocol, liveProtocol])
        let configure = try XCTUnwrap(setupJournal.last?["body"] as? [String: Any])
        XCTAssertEqual(Set(configure.keys), ["action", "card", "nodeId", "point", "revision"])
        XCTAssertEqual(configure["action"] as? String, "configure")
        XCTAssertEqual(configure["card"] as? String, "weather")
        XCTAssertEqual(configure["nodeId"] as? String, node.id.uuidString.lowercased())
        XCTAssertNil(configure["schedule"])
        XCTAssertEqual(configure["point"] as? [String: AnyHashable], ["latitudeE2": 3887, "longitudeE2": -7703, "provider": "nws"])
    }

    private func fixtureModel(_ name: String, root: URL, certificate: Data, node: HomeBriefManagedNode,
                              clock: @escaping () -> Date = { .now },
                              temperatureDefaults: UserDefaults = .standard,
                              initialReadProtocol: HomeBriefProtocol = .live) throws -> (NativeHomeBrief, PictureTransport) {
        let text = try String(contentsOf: root.appendingPathComponent(name + ".port"), encoding: .utf8)
        let port = try XCTUnwrap(Int(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        let issuer = try NativeIssuer("https://127.0.0.1:\(port)")
        let session = try NativeSession(issuer: issuer, sessionId: UUID(),
            account: NativeAccount(ownerId: "daily-brief-proof", displayName: "Sample account",
                                   email: "daily-brief@example.invalid"),
            expiresAt: .distantFuture, capabilities: NativeCapability.allCases)
        let token = try NativeAccessToken("fna1_" + String(repeating: "A", count: 43))
        let transport = try PictureTransport(port: port, certificate: certificate)
        let client = NativeHomeBriefClient(grant: NativeSessionGrant(session: session, accessToken: token), transport: transport)
        let model = NativeHomeBrief(client: client, managedNodes: [node], clock: clock, temperatureDefaults: temperatureDefaults,
                                    initialReadProtocol: initialReadProtocol)
        return (model, transport)
    }

    private func pictureRequests(_ name: String, root: URL) throws -> [[String: Any]] {
        let text = try String(contentsOf: root.appendingPathComponent(name + ".jsonl"), encoding: .utf8)
        return try text.split(whereSeparator: \.isNewline).map { line in
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
    }

    private func capture(_ model: NativeHomeBrief, dark: Bool, at url: URL, foreground: Bool = true) async throws {
        let width: CGFloat = 920, height: CGFloat = 770
        let reader = NativeHomeBriefView(model: model, onBack: {})
        let content = Group {
            if foreground { reader }
            else { reader.environment(\.scenePhase, .background) }
        }
        .environment(\.colorScheme, dark ? .dark : .light)
        .frame(width: width, height: height)
        let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: content)
        window.contentView = host
        defer { window.close() }
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(110))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
    }
}

private final class PictureTransport: NSObject, NativeHTTPTransport, URLSessionTaskDelegate, @unchecked Sendable {
    private let port: Int
    private let certificate: SecCertificate
    private(set) lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 5
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    init(port: Int, certificate: Data) throws {
        self.port = port
        self.certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, certificate as CFData))
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        guard request.url?.host == "127.0.0.1", request.url?.port == port else {
            throw HomeBriefClientError.invalidConfiguration
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, let url = http.url, data.count <= maximumResponseBytes else {
            throw HomeBriefClientError.invalidResponse
        }
        return .init(statusCode: http.statusCode, url: url, mimeType: http.mimeType, data: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.host == "127.0.0.1", space.port == port,
              space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust,
              SecTrustSetAnchorCertificates(trust, [certificate] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}
