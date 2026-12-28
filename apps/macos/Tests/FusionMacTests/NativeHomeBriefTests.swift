import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeHomeBriefTests: XCTestCase {
    private static let node = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
    private static let instant = Date(timeIntervalSince1970: 1_798_358_400)

    @MainActor
    func testHostedConstructionRequiresDiscoveryAndSharesRevocation() async throws {
        let grant = try grant()
        let hosted = NativeHostedSession(grant: grant, client: BriefHandshake())
        let transport = BriefTransport(body: snapshot())
        XCTAssertNil(hosted.homeBriefClient(transport: transport))
        hosted.checkConnection(checkEvents: false)
        await hosted.waitForCurrentOperation()
        let brief = try XCTUnwrap(hosted.homeBriefClient(transport: transport))
        let before = await transport.requests
        XCTAssertTrue(before.isEmpty)
        hosted.invalidate()
        do { _ = try await brief.read(); XCTFail("Hosted invalidation must revoke Brief authority") }
        catch { XCTAssertEqual(error as? HomeBriefClientError, .unauthorized) }
        XCTAssertNil(hosted.homeBriefClient(transport: transport))
        let after = await transport.requests
        XCTAssertTrue(after.isEmpty)
    }

    func testOwnerRequestUsesRealBearerNegotiationAndBoundedTransport() async throws {
        let transport = BriefTransport(body: snapshot())
        let grant = try grant()
        let client = NativeHomeBriefClient(grant: grant, transport: transport)
        _ = try await client.read()
        let requests = await transport.requests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://brief.example/api/native/v1/account-raven/morning-brief")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + grant.accessToken.rawValue)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Fusion-Raven-Morning-Brief"), "account-raven-morning-brief-v1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Fusion-Native-Protocol"), "1")
        XCTAssertFalse(request.httpShouldHandleCookies)
        let limits = await transport.limits
        XCTAssertEqual(limits, [32_768])
    }

    func testWeatherScheduleEditSendsOnlyConfirmedScheduleAndRevision() async throws {
        let transport = BriefTransport(body: snapshot())
        let client = NativeHomeBriefClient(grant: try grant(), transport: transport)
        _ = try await client.write(.reschedule(card: .weather, revision: "weather-r1",
            schedule: .init(hour: 7, minute: 15, timeZone: "UTC")))
        let requests = await transport.requests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["action", "card", "revision", "schedule"])
        XCTAssertEqual(object["action"] as? String, "reschedule")
        XCTAssertEqual(object["card"] as? String, "weather")
        XCTAssertEqual(object["revision"] as? String, "weather-r1")
        XCTAssertEqual(object["schedule"] as? [String: AnyHashable], ["hour": 7, "minute": 15, "timeZone": "UTC"])
    }

    func testInvalidMutationNeverReachesTransport() async throws {
        let transport = BriefTransport(body: snapshot())
        let client = NativeHomeBriefClient(grant: try grant(), transport: transport)
        let mutations: [HomeBriefMutation] = [
            .configure(card: .weather, revision: "r", nodeId: Self.node,
                       schedule: .init(hour: 7, minute: 0, timeZone: "UTC"), point: nil),
            .configure(card: .goodNews, revision: "r", nodeId: Self.node,
                       schedule: .init(hour: 7, minute: 0, timeZone: "UTC"),
                       point: .init(latitudeE2: 4000, longitudeE2: -7000, provider: .nws)),
            .reschedule(card: .weather, revision: "r", schedule: .init(hour: 24, minute: 0, timeZone: "UTC")),
            .reschedule(card: .weather, revision: "r", schedule: .init(hour: 7, minute: 0, timeZone: "+07:00")),
            .change(action: .resume, card: .weather, revision: ""),
        ]
        for mutation in mutations {
            do { _ = try await client.write(mutation); XCTFail("Invalid settings must not be sent") }
            catch { XCTAssertEqual(error as? HomeBriefClientError, .invalidConfiguration) }
        }
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testTLSAndRevokedOrExpiredAuthorityRefuseBeforeSending() async throws {
        let transport = BriefTransport(body: snapshot())
        let lease = NativeMemoryVault.Lease()
        lease.revoke()
        let revoked = NativeHomeBriefClient(grant: try grant(), transport: transport,
            publication: .init(lease: lease, deadline: .distantFuture, now: { Self.instant }))
        let expired = NativeHomeBriefClient(grant: try grant(expiry: Self.instant), transport: transport,
            now: { Self.instant })
        for client in [revoked, expired] {
            do { _ = try await client.read(); XCTFail("Inactive authority must send nothing") }
            catch { XCTAssertEqual(error as? HomeBriefClientError, .unauthorized) }
        }
        let insecure = NativeHomeBriefClient(grant: try grant(issuer: "http://localhost:3000"), transport: transport)
        do { _ = try await insecure.read(); XCTFail("Owner Brief requires HTTPS") }
        catch { XCTAssertEqual(error as? HomeBriefClientError, .invalidConfiguration) }
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testRevocationDuringRequestDiscardsResponse() async throws {
        let transport = BriefTransport(body: snapshot(), suspended: true)
        let lease = NativeMemoryVault.Lease()
        let client = NativeHomeBriefClient(grant: try grant(), transport: transport,
            publication: .init(lease: lease, deadline: .distantFuture, now: { Self.instant }))
        let request = Task { try await client.read() }
        await transport.waitForRequest()
        lease.revoke()
        await transport.resume()
        do { _ = try await request.value; XCTFail("Revoked response must not be published") }
        catch { XCTAssertEqual(error as? HomeBriefClientError, .unauthorized) }
    }

    func testServerErrorsRemainDistinctAndNeverRetryAutomatically() async throws {
        let transport = BriefTransport(body: snapshot())
        let client = NativeHomeBriefClient(grant: try grant(), transport: transport)
        let cases: [(Int, String, HomeBriefClientError)] = [
            (404, "morning_brief_unavailable", .unavailable),
            (401, "unauthorized", .unauthorized),
            (403, "forbidden", .unauthorized),
            (409, "morning_brief_conflict", .conflict),
            (400, "invalid_request", .scheduleEditingUnavailable),
            (429, "rate_limit", .rejected(status: 429)),
        ]
        for (status, code, expected) in cases {
            await transport.respond(body: "{\"error\":{\"code\":\"\(code)\"}}", status: status)
            do {
                _ = try await client.write(.reschedule(card: .weather, revision: "r",
                    schedule: .init(hour: 7, minute: 15, timeZone: "UTC")))
                XCTFail("Expected closed failure")
            } catch { XCTAssertEqual(error as? HomeBriefClientError, expected) }
        }
        let requests = await transport.requests
        XCTAssertEqual(requests.count, cases.count)
    }

    @MainActor
    func testOversizedHTMLNotFoundStillShowsUnsupportedServer() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OldBriefRoute.self]
        let transport = CookieFreeNativeHTTPTransport(configuration: configuration, reportsHTTPStatus: true)
        let hosted = NativeHostedSession(grant: try grant(), client: BriefHandshake())
        hosted.checkConnection(checkEvents: false)
        await hosted.waitForCurrentOperation()
        let client = try XCTUnwrap(hosted.homeBriefClient(transport: transport))
        let model = NativeHomeBrief(client: client)
        await model.refresh()
        XCTAssertEqual(model.scenario, .unavailable)
    }

    @MainActor
    func testUnsupportedAndFailedChecksDoNotLookOffline() async throws {
        let grant = try grant()
        let transport = BriefTransport(body: "{}")
        await transport.respond(body: "{}", status: 503)
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: grant, transport: transport))
        await model.refresh()
        XCTAssertEqual(model.scenario, .checkFailed)
        model.rebind(client: nil, managedNodes: [], withoutClient: .unavailable)
        XCTAssertEqual(model.scenario, .unavailable)
        model.rebind(client: NativeHomeBriefClient(grant: grant, transport: OfflineBriefTransport()),
                     managedNodes: [])
        await model.refresh()
        XCTAssertEqual(model.scenario, .offlineEmpty)
    }

    func testForeignEndpointOversizeMalformedAndUnnegotiatedResponsesRejected() async throws {
        let transport = BriefTransport(body: snapshot())
        let client = NativeHomeBriefClient(grant: try grant(), transport: transport)
        await transport.respond(body: snapshot(), origin: URL(string: "https://other.example/"))
        do { _ = try await client.read(); XCTFail("Foreign endpoint") }
        catch { XCTAssertEqual(error as? HomeBriefClientError, .invalidResponse) }
        for body in [String(repeating: " ", count: 32_769), "{}",
                     snapshot().replacingOccurrences(of: "account-raven-morning-brief-v1", with: "future-protocol")] {
            await transport.respond(body: body)
            do { _ = try await client.read(); XCTFail("Unusable snapshot") }
            catch { XCTAssertEqual(error as? HomeBriefClientError, .invalidResponse) }
        }
    }

    @MainActor
    func testConstructionIsInertAndProductionWeatherHasNoFixtureLookup() async throws {
        let transport = BriefTransport(body: snapshot())
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport))
        XCTAssertTrue(model.isRemote)
        XCTAssertFalse(model.isPreview)
        XCTAssertFalse(model.canConfigureWeather)
        model.query = "00000"
        model.findPlace()
        model.startLocation()
        model.toggle(.weather, on: true)
        XCTAssertEqual(model.lookup, .idle)
        XCTAssertFalse(model.isEditingLocation)
        XCTAssertNil(model.confirmation)
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testManualCoordinatesUseDecimalRoundingAndRejectOutOfRangeOrAmbiguousInput() {
        let rounded = HomeBriefRoundedPoint(latitude: "12.345", longitude: "-12.345")
        XCTAssertEqual(rounded?.latitude, 1235)
        XCTAssertEqual(rounded?.longitude, -1235)
        XCTAssertEqual(rounded?.label, "12.35, -12.35")
        XCTAssertEqual(HomeBriefRoundedPoint(latitude: "89.999999999999", longitude: "-179.999999999999")?.latitude, 9000)
        XCTAssertEqual(HomeBriefRoundedPoint(latitude: "90", longitude: "-180")?.longitude, -18000)
        XCTAssertEqual(HomeBriefRoundedPoint(latitude: " -0.005 ", longitude: "+0.005")?.latitude, -1)
        for value in ["", " ", "NaN", "Infinity", "1e1", "1,5", ".5", "1.", "12.1234567890123", "1\n2", "90.000000000001", "-90.000000000001"] {
            XCTAssertNil(HomeBriefRoundedPoint(latitude: value, longitude: "0"), value)
        }
        XCTAssertNil(HomeBriefRoundedPoint(latitude: "0", longitude: "180.000000000001"))
        XCTAssertNil(HomeBriefRoundedPoint(latitude: "0", longitude: "-180.000000000001"))
    }

    @MainActor
    func testManualWeatherRequiresSourceAndTwoExplicitConfirmationsThenSendsOnlyRoundedPoint() async throws {
        let transport = BriefTransport(body: snapshot())
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport),
            managedNodes: [.init(id: Self.node, name: "Node")], clock: { Self.instant })
        await model.refresh()
        XCTAssertFalse(model.usesFixtureLocations)
        XCTAssertTrue(model.canConfigureWeather)
        model.toggle(.weather, on: true)
        XCTAssertTrue(model.isEditingLocation)
        XCTAssertEqual(model.latitude, "")
        XCTAssertEqual(model.longitude, "")
        XCTAssertNil(model.weatherProvider)
        XCTAssertFalse(model.canReviewPoint)
        model.latitude = "-42.155123"
        model.longitude = "172.445123"
        model.reviewPoint()
        XCTAssertNil(model.confirmation)
        model.weatherProvider = .metNo
        XCTAssertTrue(model.canReviewPoint)
        model.reviewPoint()
        XCTAssertEqual(model.confirmation, .location)
        guard case .match(let place) = model.lookup else { return XCTFail("Rounded review missing") }
        XCTAssertEqual(place.label, "-42.16, 172.45")
        XCTAssertEqual(place.provider, .metNo)
        var requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        model.confirm()
        XCTAssertEqual(model.confirmation, .enable(.weather))
        XCTAssertEqual(model.latitude, "")
        XCTAssertEqual(model.longitude, "")
        XCTAssertNil(model.weatherProvider)
        XCTAssertEqual(model.reviewedWeatherPlace?.point, place.point)
        requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        model.confirm()
        await model.waitForPendingWrite()
        requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
        let body = try XCTUnwrap(requests.last?.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["action", "card", "revision", "nodeId", "schedule", "point"])
        XCTAssertEqual(object["action"] as? String, "configure")
        XCTAssertEqual(object["card"] as? String, "weather")
        XCTAssertEqual(object["point"] as? [String: AnyHashable], ["latitudeE2": -4216, "longitudeE2": 17245, "provider": "met-no"])
        let wire = String(decoding: body, as: UTF8.self)
        XCTAssertFalse(wire.contains("-42.155123"))
        XCTAssertFalse(wire.contains("172.445123"))
        XCTAssertNil(model.reviewedWeatherPlace)
    }

    @MainActor
    func testCancellingManualWeatherClearsInputsAndNeverSends() async throws {
        let transport = BriefTransport(body: snapshot())
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport),
            managedNodes: [.init(id: Self.node, name: "Node")])
        await model.refresh()
        model.startLocation()
        model.latitude = "45.125"
        model.longitude = "-120.555"
        model.weatherProvider = .nws
        model.reviewPoint()
        model.cancelLocation()
        XCTAssertEqual(model.latitude, "")
        XCTAssertEqual(model.longitude, "")
        XCTAssertNil(model.weatherProvider)
        XCTAssertNil(model.confirmation)
        XCTAssertNil(model.reviewedWeatherPlace)
        model.startLocation()
        XCTAssertFalse(model.canReviewPoint)
        model.reviewPoint()
        model.confirm()
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
    }

    @MainActor
    func testExplicitWeatherLocationChangeReusesSavedScheduleAndRequiresConfigureConfirmation() async throws {
        let transport = BriefTransport(body: snapshot(savedWeather: true))
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport),
            managedNodes: [.init(id: Self.node, name: "Node")], clock: { Self.instant },
            localZone: { TimeZone(identifier: "Pacific/Auckland")! })
        await model.refresh()
        XCTAssertFalse(model.settings(.weather).isOn)
        model.startLocation()
        XCTAssertTrue(model.isEditingLocation)
        XCTAssertEqual(model.latitude, "")
        model.latitude = "45.125"
        model.longitude = "-120.555"
        model.weatherProvider = .nws
        model.reviewPoint()
        model.confirm()
        XCTAssertEqual(model.confirmation, .enable(.weather))
        XCTAssertEqual(model.proposedZone, "UTC")
        var requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        model.confirm()
        await model.waitForPendingWrite()
        requests = await transport.requests
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requests.last?.httpBody)) as? [String: Any])
        XCTAssertEqual(object["action"] as? String, "configure")
        XCTAssertEqual(object["revision"] as? String, "weather-r1")
        XCTAssertEqual(object["point"] as? [String: AnyHashable], ["latitudeE2": 4513, "longitudeE2": -12056, "provider": "nws"])
        XCTAssertEqual(object["schedule"] as? [String: AnyHashable], ["hour": 7, "minute": 0, "timeZone": "UTC"])
    }

    @MainActor
    func testModelUsesConfirmedManagedNodeAndLocalSevenAMWithoutDefaultLocation() async throws {
        let transport = BriefTransport(body: snapshot())
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport),
            managedNodes: [.init(id: Self.node, name: "My managed Node")],
            clock: { Self.instant }, localZone: { TimeZone(identifier: "Pacific/Auckland")! })
        await model.refresh()
        model.openCustomize()
        model.toggle(.goodNews, on: true)
        XCTAssertEqual(model.proposedZone, "Pacific/Auckland")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Pacific/Auckland")!
        XCTAssertEqual(calendar.component(.hour, from: model.proposedTime), 7)
        XCTAssertEqual(model.proposedNodeID, Self.node)
        model.confirm()
        await model.waitForPendingWrite()
        let requests = await transport.requests
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requests.last?.httpBody)) as? [String: Any])
        XCTAssertEqual(object["nodeId"] as? String, Self.node.uuidString.lowercased())
        XCTAssertEqual(object["revision"] as? String, "news-r1")
        XCTAssertNil(object["point"])
        XCTAssertNil(object["zip"])
    }

    @MainActor
    func testMissingOrRemovedManagedNodePreventsConfiguration() async throws {
        let transport = BriefTransport(body: snapshot())
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport))
        await model.refresh()
        model.toggle(.goodNews, on: true)
        model.confirm()
        XCTAssertFalse(model.isSaving)
        model.updateManagedNodes([.init(id: Self.node, name: "Node")])
        model.toggle(.goodNews, on: true)
        model.updateManagedNodes([])
        XCTAssertNil(model.confirmation)
        model.confirm()
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
    }

    @MainActor
    func testCachedResultSurvivesSameOwnerRebindAndOfflineButExpiresLocally() async throws {
        let clock = BriefClock(Self.instant)
        let transport = BriefTransport(body: snapshot(newsResult: true))
        let client = NativeHomeBriefClient(grant: try grant(), transport: transport)
        let model = NativeHomeBrief(client: client, clock: { clock.now })
        await model.refresh()
        XCTAssertNotNil(model.result(for: .goodNews))
        model.rebind(client: client, managedNodes: [])
        XCTAssertNotNil(model.result(for: .goodNews))
        XCTAssertFalse(model.canChangeSettings)
        await transport.respond(body: "{}", status: 503)
        await model.refresh()
        XCTAssertEqual(model.scenario, .cached)
        XCTAssertNotNil(model.result(for: .goodNews))
        clock.advance(3_600)
        model.expireResults()
        XCTAssertNil(model.result(for: .goodNews))
        XCTAssertTrue(model.expiredCards.contains(.goodNews))
    }

    @MainActor
    func testAuthorizationLossAndInvalidateClearCachedOwnerState() async throws {
        let transport = BriefTransport(body: snapshot(newsResult: true))
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport), clock: { Self.instant })
        await model.refresh()
        await transport.respond(body: "{}", status: 401)
        await model.refresh()
        XCTAssertEqual(model.scenario, .signIn)
        XCTAssertNil(model.result(for: .goodNews))
        XCTAssertFalse(model.canChangeSettings)
        await transport.respond(body: snapshot(newsResult: true))
        await model.refresh()
        model.invalidate()
        XCTAssertNil(model.result(for: .goodNews))
        XCTAssertFalse(model.settings(.goodNews).configured)
    }

    @MainActor
    func testOldReadCannotPublishAfterRebind() async throws {
        let old = BriefTransport(body: snapshot(newsResult: true), suspended: true)
        let fresh = BriefTransport(body: snapshot())
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: old), clock: { Self.instant })
        let read = Task { await model.refresh() }
        await old.waitForRequest()
        model.rebind(client: NativeHomeBriefClient(grant: try grant(), transport: fresh), managedNodes: [])
        await model.refresh()
        await old.resume()
        await read.value
        XCTAssertNil(model.result(for: .goodNews))
        XCTAssertTrue(model.isFirstStart)
    }

    @MainActor
    func testConflictRefreshesCurrentRevisionAndRequiresFreshConfirmation() async throws {
        let transport = BriefTransport(body: snapshot(newsResult: true))
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport), clock: { Self.instant })
        await model.refresh()
        model.openCustomize()
        model.toggle(.goodNews, on: false)
        await transport.enqueue(body: "{\"error\":{\"code\":\"morning_brief_conflict\"}}", status: 409)
        await transport.respond(body: snapshot(newsResult: true).replacingOccurrences(of: "news-r1", with: "news-r2"))
        model.confirm()
        await model.waitForPendingWrite()
        XCTAssertNil(model.confirmation)
        XCTAssertTrue(model.error?.contains("confirm again") == true)
        XCTAssertTrue(model.settings(.goodNews).isOn)
        model.confirm()
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "POST", "GET"])
    }

    @MainActor
    func testSavedWeatherScheduleCanBeEditedWhilePausedWithoutPointOrNodeCatalog() async throws {
        let transport = BriefTransport(body: snapshot(savedWeather: true))
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport), clock: { Self.instant })
        await model.refresh()
        model.openCustomize()
        model.edit(.weather)
        model.confirm()
        await model.waitForPendingWrite()
        XCTAssertFalse(model.settings(.weather).isOn)
        let requests = await transport.requests
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requests.last?.httpBody)) as? [String: Any])
        XCTAssertEqual(object["action"] as? String, "reschedule")
        XCTAssertEqual(Set(object.keys), ["action", "card", "revision", "schedule"])
    }

    private func grant(issuer: String = "https://brief.example", expiry: Date = .distantFuture) throws -> NativeSessionGrant {
        let session = try NativeSession(issuer: NativeIssuer(issuer), sessionId: UUID(),
            account: NativeAccount(ownerId: "brief-fixture", displayName: "Fixture", email: "fixture@example.test"),
            expiresAt: expiry, capabilities: NativeCapability.allCases)
        return NativeSessionGrant(session: session, accessToken: try NativeAccessToken("fna1_" + String(repeating: "B", count: 43)))
    }

    private func snapshot(newsResult: Bool = false, savedWeather: Bool = false) -> String {
        let schedule = "{\"hour\":7,\"minute\":0,\"timeZone\":\"UTC\"}"
        let node = "\"\(Self.node.uuidString.lowercased())\""
        let result = "{\"day\":\"2026-12-27\",\"publishedAt\":\"\(Self.instant.ISO8601Format())\",\"expiresAt\":\"\(Self.instant.addingTimeInterval(3_600).ISO8601Format())\",\"value\":{\"kind\":\"news\",\"items\":[]}}"
        return """
        {"protocol":"account-raven-morning-brief-v1","cards":{
          "news":{"enabled":\(newsResult),"revision":"news-r1","nodeId":\(newsResult ? node : "null"),"schedule":\(newsResult ? schedule : "null"),"result":\(newsResult ? result : "null")},
          "weather":{"enabled":false,"revision":"weather-r1","nodeId":\(savedWeather ? node : "null"),"schedule":\(savedWeather ? schedule : "null"),"result":null}
        }}
        """
    }
}

private final class BriefClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value.addTimeInterval(seconds) } }
}

private actor BriefTransport: NativeHTTPTransport {
    private struct Response { let body: String; let status: Int; let origin: URL? }
    private var response: Response
    private var queued: [Response] = []
    private let suspended: Bool
    private var continuation: CheckedContinuation<Void, Never>?
    private var requestWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var requests: [URLRequest] = []
    private(set) var limits: [Int] = []
    init(body: String, suspended: Bool = false) {
        response = .init(body: body, status: 200, origin: nil)
        self.suspended = suspended
    }
    func respond(body: String, status: Int = 200, origin: URL? = nil) {
        response = .init(body: body, status: status, origin: origin)
    }
    func enqueue(body: String, status: Int) { queued.append(.init(body: body, status: status, origin: nil)) }
    func waitForRequest() async {
        guard requests.isEmpty else { return }
        await withCheckedContinuation { requestWaiters.append($0) }
    }
    func resume() { continuation?.resume(); continuation = nil }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        requests.append(request)
        limits.append(maximumResponseBytes)
        let value = queued.isEmpty ? response : queued.removeFirst()
        if suspended {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                requestWaiters.forEach { $0.resume() }
                requestWaiters.removeAll()
            }
        } else {
            requestWaiters.forEach { $0.resume() }
            requestWaiters.removeAll()
        }
        return .init(statusCode: value.status, url: value.origin ?? request.url!, mimeType: "application/json", data: Data(value.body.utf8))
    }
}

private struct BriefHandshake: NativeHostedHandshaking {
    func handshake(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws -> NativeHostedHandshake {
        .init(serverVersion: "1.0.0", protocolVersion: 1, minClientProtocol: 1,
              maxClientProtocol: 1, capabilities: ["account-raven-v1"])
    }
}

private final class OldBriefRoute: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.host == "brief.example",
              url.path == "/api/native/v1/account-raven/morning-brief",
              let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "text/html", "Content-Length": "65536"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(repeating: 32, count: 65_536))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private struct OfflineBriefTransport: NativeHTTPTransport {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        throw NativeIdentityError.transportUnavailable
    }
}
