import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeHomeBriefTests: XCTestCase {
    private static let landmarkZIP = "20024"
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
            .configure(card: .weather, revision: "r", nodeId: Self.node,
                       schedule: .init(hour: 7, minute: 0, timeZone: "UTC"),
                       point: .init(latitudeE2: 3887, longitudeE2: -7703, provider: .metNo)),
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
    func testRetryShowsCheckingUntilARepeatedServerFailureReturns() async throws {
        let transport = BriefTransport(body: "{}", suspended: true)
        await transport.respond(body: "{}", status: 503)
        let hosted = NativeHostedSession(grant: try grant(), client: BriefHandshake())
        hosted.checkConnection(checkEvents: false)
        await hosted.waitForCurrentOperation()
        let model = NativeHomeBrief(client: try XCTUnwrap(hosted.homeBriefClient(transport: transport)))
        let firstRead = Task { await model.refresh() }
        await transport.waitForRequest()
        await transport.resume()
        await firstRead.value
        XCTAssertEqual(model.scenario, .checkFailed)
        XCTAssertEqual(model.readFailure, "Server answered 503.")
        XCTAssertTrue(model.canRetryRead)

        model.retry()
        await transport.waitForRequest(number: 2)
        XCTAssertEqual(model.scenario, .checking)
        XCTAssertTrue(model.isChecking)
        XCTAssertNil(model.readFailure)
        XCTAssertFalse(model.canRetryRead)
        await transport.resume()
        for _ in 0..<1000 where model.scenario != .checkFailed {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(model.scenario, .checkFailed)
        XCTAssertEqual(model.readFailure, "Server answered 503.")
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
    }

    @MainActor
    func testFirstReadAndReboundReadClassifyHTML404FromTheNativeEndpoint() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OldBriefRoute.self]
        let transport = CookieFreeNativeHTTPTransport(configuration: configuration, reportsHTTPStatus: true)
        let hosted = NativeHostedSession(grant: try grant(issuer: "https://brief-legacy.example"), client: BriefHandshake())
        let model = NativeHomeBrief(client: nil, initialScenario: .checkFailed)
        hosted.checkConnection(checkEvents: false)
        await hosted.waitForCurrentOperation()
        model.rebind(client: try XCTUnwrap(hosted.homeBriefClient(transport: transport)), managedNodes: [])
        XCTAssertEqual(model.scenario, .checking)
        await model.refresh()
        XCTAssertEqual(model.scenario, .unavailable)
        XCTAssertNil(model.readFailure)
        XCTAssertFalse(model.isFirstStart)
    }

    @MainActor
    func testNegotiatedClientDistinguishesHTML404And503OverLoopback() async throws {
        let hosted = NativeHostedSession(grant: try grant(), client: BriefHandshake())
        hosted.checkConnection(checkEvents: false)
        await hosted.waitForCurrentOperation()
        XCTAssertTrue(hosted.advertisesAccountRaven)
        let model = NativeHomeBrief(client: nil)
        let cases: [(String, HomeBriefScenario, String?)] = [
            ("404 Not Found", .unavailable, nil),
            ("503 Service Unavailable", .checkFailed, "Server answered 503.")
        ]
        for (status, scenario, reason) in cases {
            let server = try await AdmissionLoopbackServer(body: String(repeating: "x", count: 6_357),
                contentType: "text/html", statusLine: status)
            let client = try XCTUnwrap(hosted.homeBriefClient(transport: BriefLoopbackResponse(port: server.port)))
            model.rebind(client: client, managedNodes: [])
            await model.refresh()
            XCTAssertEqual(model.scenario, scenario)
            XCTAssertEqual(model.readFailure, reason)
            XCTAssertTrue(server.sawAuthorization)
            XCTAssertTrue(server.text.contains("GET /api/native/v1/account-raven/morning-brief "))
            XCTAssertEqual(server.requestCount, 1)
        }
    }

    @MainActor
    func testAuthorityExpiresDuringRetryFeedbackBeforePublication() async throws {
        let transport = BriefTransport(body: snapshot(newsResult: true))
        let clock = BriefClock(Date())
        let grant = try grant(expiry: clock.now.addingTimeInterval(5))
        let client = NativeHomeBriefClient(grant: grant, transport: transport, now: { clock.now })
        let model = NativeHomeBrief(client: client, initialReadProtocol: .daily)
        model.retry()
        await transport.waitForRequest()
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(model.scenario, .checking)
        clock.advance(6)
        for _ in 0..<1000 where model.isChecking {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(model.scenario, .signIn)
        XCTAssertEqual(model.readFailure, "Sign-in check failed.")
        XCTAssertNil(model.result(for: .goodNews))
    }

    @MainActor
    func testLeavingTheReaderCancelsAQueuedRetryBeforeItSends() async throws {
        let transport = BriefTransport(body: snapshot())
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport))
        model.retry()
        model.leaveReader()
        try await Task.sleep(for: .milliseconds(20))
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    @MainActor
    func testExpiredBriefAuthorityShowsSignInReasonWithoutSending() async throws {
        let transport = BriefTransport(body: snapshot())
        let clock = BriefClock(Date())
        let grant = try grant(expiry: clock.now.addingTimeInterval(5))
        let hosted = NativeHostedSession(grant: grant, client: BriefHandshake(), now: { clock.now })
        hosted.checkConnection(checkEvents: false)
        await hosted.waitForCurrentOperation()
        let client = try XCTUnwrap(hosted.homeBriefClient(transport: transport))
        let model = NativeHomeBrief(client: client)
        clock.advance(6)
        await model.refresh()
        XCTAssertEqual(model.scenario, .signIn)
        XCTAssertEqual(model.readFailure, "Sign-in check failed.")
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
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
        model.query = Self.landmarkZIP
        model.findPlace()
        model.startLocation()
        model.toggle(.weather, on: true)
        XCTAssertEqual(model.lookup, .idle)
        XCTAssertFalse(model.isEditingLocation)
        XCTAssertNil(model.confirmation)
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testCensusListAcceptsExactDataAndRejectsDamage() throws {
        let directory = try XCTUnwrap(HomeBriefZIPDirectory.loadBundled())
        XCTAssertEqual(directory.lookup(Self.landmarkZIP), .match(latitudeE2: 3887, longitudeE2: -7703))
        // Synthetic numeric input exercises preservation of a leading zero
        // without putting a second real ZIP or any personal location in the test.
        let padded = "0" + String(Self.landmarkZIP.dropFirst())
        XCTAssertTrue(HomeBriefZIPDirectory.isZIP(padded))
        let stripped = String(try XCTUnwrap(Int(padded)))
        XCTAssertEqual(directory.lookup(padded), .unknown)
        XCTAssertEqual(directory.lookup(stripped), .invalid)
        XCTAssertEqual(directory.lookup(String(Self.landmarkZIP.dropLast())), .invalid)
        XCTAssertEqual(directory.lookup("abcde"), .invalid)
        XCTAssertEqual(directory.lookup(String(repeating: "0", count: 5)), .unknown)

        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FusionMac/Resources/morning-brief-places.json")
        var bytes = try Data(contentsOf: source)
        XCTAssertNotNil(HomeBriefZIPDirectory(data: bytes))
        bytes[11] ^= 1
        XCTAssertNil(HomeBriefZIPDirectory(data: bytes))
        XCTAssertNil(HomeBriefZIPDirectory(data: bytes.dropLast()))
    }

    @MainActor
    func testWeatherZIPUsesOneExplicitConfirmationAndMatchesWebPayload() async throws {
        let transport = BriefTransport(body: snapshot())
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport),
            managedNodes: [.init(id: Self.node, name: "Node")],
            clock: { Self.instant }, localZone: { TimeZone(identifier: "UTC")! }, initialReadProtocol: .daily)
        await model.refresh()
        XCTAssertEqual(model.weatherZIPListState, .idle)
        model.toggle(.weather, on: true)
        XCTAssertEqual(model.confirmation, .enable(.weather))
        XCTAssertEqual(model.weatherZIP, "")
        try await waitForZIPList(model)
        XCTAssertEqual(model.weatherZIPListState, .ready)
        XCTAssertEqual(model.proposedNodeID, Self.node)
        XCTAssertEqual(model.proposedZone, TimeZone(identifier: "UTC")?.identifier)
        // Choose the same wire identifier as the Web form for this comparison.
        // Foundation's equivalent default is spelled GMT on macOS.
        model.proposedZone = "UTC"
        model.weatherZIP = Self.landmarkZIP
        XCTAssertTrue(model.weatherZIPMatches)
        let before = await transport.requests
        XCTAssertEqual(before.count, 1)
        model.confirm()
        await model.waitForPendingWrite()

        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "POST"])
        let body = try XCTUnwrap(requests.last?.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? NSDictionary)
        // Web rc.16 payload for the approved landmark row and the same owner settings.
        let web: NSDictionary = [
            "action": "configure", "card": "weather", "revision": "weather-r1",
            "nodeId": Self.node.uuidString.lowercased(),
            "schedule": ["hour": 7, "minute": 0, "timeZone": "UTC"],
            "point": ["latitudeE2": 3887, "longitudeE2": -7703, "provider": "nws"],
        ]
        XCTAssertEqual(object, web)
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains(Self.landmarkZIP))
        XCTAssertEqual(model.weatherZIP, "")
        XCTAssertEqual(model.weatherZIPListState, .idle)
    }

    @MainActor
    func testWeatherZIPValidationAndCancellationNeverSend() async throws {
        let transport = BriefTransport(body: snapshot())
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport),
            managedNodes: [.init(id: Self.node, name: "Node")], initialReadProtocol: .daily)
        await model.refresh()
        model.startLocation()
        try await waitForZIPList(model)
        let cases: [(String, String)] = [
            (String(Self.landmarkZIP.dropLast()), "Enter a five-digit ZIP code."),
            ("abcde", "Enter a five-digit ZIP code."),
            (String(repeating: "0", count: 5), "This ZIP code isn't in the local list."),
        ]
        for (input, expected) in cases {
            model.weatherZIP = input
            model.confirm()
            XCTAssertEqual(model.error, expected)
            XCTAssertEqual(model.confirmation, .enable(.weather))
        }
        model.weatherZIP = Self.landmarkZIP
        model.cancelConfirmation()
        XCTAssertEqual(model.weatherZIP, "")
        XCTAssertEqual(model.weatherZIPListState, .idle)
        XCTAssertNil(model.confirmation)
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }

    @MainActor
    func testBackClosesOneHomeLevelAndCancelsUnsubmittedZIPAndConfirmation() async throws {
        let transport = BriefTransport(body: snapshot(savedWeather: true, weatherEnabled: true))
        let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport),
            managedNodes: [.init(id: Self.node, name: "Sample Node")], initialReadProtocol: .daily)
        await model.refresh()

        XCTAssertFalse(model.goBackWithinHome())
        model.openCustomize()
        model.startLocation()
        try await waitForZIPList(model)
        model.weatherZIP = Self.landmarkZIP
        XCTAssertEqual(model.confirmation, .enable(.weather))
        XCTAssertTrue(model.goBackWithinHome())
        XCTAssertTrue(model.isCustomizing)
        XCTAssertNil(model.confirmation)
        XCTAssertEqual(model.weatherZIP, "")
        XCTAssertEqual(model.weatherZIPListState, .idle)

        model.toggle(.weather, on: false)
        XCTAssertEqual(model.confirmation, .pause(.weather))
        XCTAssertTrue(model.goBackWithinHome())
        XCTAssertTrue(model.isCustomizing)
        XCTAssertNil(model.confirmation)
        XCTAssertTrue(model.settings(.weather).isOn)
        XCTAssertTrue(model.goBackWithinHome())
        XCTAssertFalse(model.isCustomizing)
        XCTAssertFalse(model.goBackWithinHome())

        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    @MainActor
    func testBackClosesLocationEditorBeforeCustomize() {
        let model = NativeHomeBrief(scenario: .ready)
        model.openCustomize()
        model.startLocation()
        model.query = "Sample place"
        XCTAssertTrue(model.isEditingLocation)
        XCTAssertTrue(model.goBackWithinHome())
        XCTAssertFalse(model.isEditingLocation)
        XCTAssertTrue(model.query.isEmpty)
        XCTAssertTrue(model.isCustomizing)
        XCTAssertTrue(model.goBackWithinHome())
        XCTAssertFalse(model.goBackWithinHome())
    }
#endif

    @MainActor
    func testBackDuringSaveKeepsConfirmationAndLetsTheWriteFinish() async throws {
        let saved = snapshot(savedWeather: true).replacingOccurrences(of: "weather-r1", with: "weather-r2")
        let transport = BriefTransport(body: saved)
        await transport.enqueue(body: snapshot(savedWeather: true, weatherEnabled: true), status: 200)
        let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport), initialReadProtocol: .daily)
        await model.refresh()
        model.openCustomize()
        model.toggle(.weather, on: false)
        model.confirm()

        XCTAssertTrue(model.isSaving)
        XCTAssertTrue(model.goBackWithinHome())
        XCTAssertTrue(model.isSaving)
        XCTAssertTrue(model.isCustomizing)
        XCTAssertEqual(model.confirmation, .pause(.weather))
        await model.waitForPendingWrite()
        XCTAssertFalse(model.settings(.weather).isOn)
        XCTAssertNil(model.confirmation)
        XCTAssertTrue(model.goBackWithinHome())
        XCTAssertFalse(model.goBackWithinHome())
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "POST"])
    }

    @MainActor
    func testWeatherZIPListLoadsOnlyForSetupAndFailsClosed() async throws {
        let transport = BriefTransport(body: snapshot(savedWeather: true))
        let attempts = ZIPLoadAttempts()
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport),
            managedNodes: [.init(id: Self.node, name: "Node")], loadWeatherZIPDirectory: {
                attempts.record()
                return nil
            }, initialReadProtocol: .daily)
        await model.refresh()
        model.openCustomize()
        model.edit(.weather)
        XCTAssertEqual(attempts.count, 0)
        model.cancelConfirmation()
        model.startLocation()
        try await waitForZIPList(model)
        XCTAssertEqual(attempts.count, 1)
        XCTAssertEqual(model.weatherZIPListState, .unavailable)
        model.weatherZIP = Self.landmarkZIP
        model.confirm()
        XCTAssertFalse(model.isSaving)
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }

    @MainActor
    func testChangingWeatherLocationKeepsExistingSchedule() async throws {
        let transport = BriefTransport(body: snapshot(savedWeather: true))
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport),
            managedNodes: [.init(id: Self.node, name: "Node")], clock: { Self.instant },
            localZone: { TimeZone(identifier: "Pacific/Auckland")! }, initialReadProtocol: .daily)
        await model.refresh()
        model.startLocation()
        try await waitForZIPList(model)
        XCTAssertEqual(model.confirmation, .enable(.weather))
        XCTAssertEqual(model.proposedZone, "UTC")
        model.weatherZIP = Self.landmarkZIP
        model.confirm()
        await model.waitForPendingWrite()
        let requests = await transport.requests
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requests.last?.httpBody)) as? [String: Any])
        XCTAssertEqual(object["action"] as? String, "configure")
        XCTAssertEqual(object["revision"] as? String, "weather-r1")
        XCTAssertEqual(object["schedule"] as? [String: AnyHashable], ["hour": 7, "minute": 0, "timeZone": "UTC"])
    }

    @MainActor
    func testGoodNewsStaysPausedAndCannotMutateOnTheServer() async throws {
        let transport = BriefTransport(body: snapshot(newsResult: true))
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport),
            managedNodes: [.init(id: Self.node, name: "Node")], clock: { Self.instant }, initialReadProtocol: .daily)
        await model.refresh()
        XCTAssertFalse(model.settings(.goodNews).isOn)
        XCTAssertFalse(model.canConfigureNews)
        XCTAssertFalse(model.canEdit(.goodNews))
        model.toggle(.goodNews, on: true)
        model.remove(.goodNews)
        model.confirm()
        XCTAssertNil(model.confirmation)
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }

    @MainActor
    func testMissingOrRemovedManagedNodePreventsConfiguration() async throws {
        let transport = BriefTransport(body: snapshot())
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport),
                                    initialReadProtocol: .daily)
        await model.refresh()
        model.toggle(.weather, on: true)
        model.confirm()
        XCTAssertFalse(model.isSaving)
        model.updateManagedNodes([.init(id: Self.node, name: "Node")])
        model.toggle(.weather, on: true)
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
        let model = NativeHomeBrief(client: client, clock: { clock.now }, initialReadProtocol: .daily)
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
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport),
                                    clock: { Self.instant }, initialReadProtocol: .daily)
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
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: old),
                                    clock: { Self.instant }, initialReadProtocol: .daily)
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
        let transport = BriefTransport(body: snapshot(savedWeather: true, weatherEnabled: true))
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport),
                                    clock: { Self.instant }, initialReadProtocol: .daily)
        await model.refresh()
        model.openCustomize()
        model.toggle(.weather, on: false)
        await transport.enqueue(body: "{\"error\":{\"code\":\"morning_brief_conflict\"}}", status: 409)
        await transport.respond(body: snapshot(savedWeather: true, weatherEnabled: true).replacingOccurrences(of: "weather-r1", with: "weather-r2"))
        model.confirm()
        await model.waitForPendingWrite()
        XCTAssertNil(model.confirmation)
        XCTAssertTrue(model.error?.contains("confirm again") == true)
        XCTAssertTrue(model.settings(.weather).isOn)
        model.confirm()
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "POST", "GET"])
    }

    @MainActor
    func testOlderWeatherResultKeepsItsActualSource() async throws {
        let instant = Self.instant.ISO8601Format()
        let limit = Self.instant.addingTimeInterval(3_600).ISO8601Format()
        let result = """
        {"day":"2026-12-27","publishedAt":"\(instant)","expiresAt":"\(limit)",
         "value":{"kind":"weather","provider":"met-no","temperatureC":12,"summary":"Cloudy","observedAt":"\(instant)"}}
        """
        let transport = BriefTransport(body: snapshot(savedWeather: true, weatherEnabled: true, weatherResult: result))
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport),
                                    clock: { Self.instant }, initialReadProtocol: .daily)
        await model.refresh()
        XCTAssertEqual(model.weatherSample?.conditions, "Cloudy")
        XCTAssertEqual(model.source(.weather), "MET Norway")
        XCTAssertEqual(model.weatherZIPListState, .idle)
    }

    @MainActor
    func testSavedWeatherScheduleCanBeEditedWhilePausedWithoutPointOrNodeCatalog() async throws {
        let transport = BriefTransport(body: snapshot(savedWeather: true))
        let model = NativeHomeBrief(client: NativeHomeBriefClient(grant: try grant(), transport: transport),
                                    clock: { Self.instant }, initialReadProtocol: .daily)
        await model.refresh()
        model.openCustomize()
        model.edit(.weather)
        XCTAssertEqual(model.weatherZIPListState, .idle)
        XCTAssertEqual(model.weatherZIP, "")
        model.proposedTime = model.proposedTime.addingTimeInterval(4_500)
        model.confirm()
        await model.waitForPendingWrite()
        XCTAssertFalse(model.settings(.weather).isOn)
        let requests = await transport.requests
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requests.last?.httpBody)) as? [String: Any])
        XCTAssertEqual(object["action"] as? String, "reschedule")
        XCTAssertEqual(Set(object.keys), ["action", "card", "revision", "schedule"])
        XCTAssertEqual(object["schedule"] as? [String: AnyHashable], ["hour": 8, "minute": 15, "timeZone": "UTC"])
    }

    @MainActor
    func testLiveNodeOnOldServerProbesDailyExactlyOnce() async throws {
        let daily = snapshot(savedWeather: true, weatherEnabled: true)
        let transport = BriefTransport(body: daily)
        await transport.enqueue(body: #"{"error":{"code":"morning_brief_unavailable"}}"#, status: 404)
        let sleeps = BriefPollSleeps(allowed: 0)
        let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport),
            sleepBetweenWeatherReads: { try await sleeps.sleep(for: $0) })

        await model.runReaderForeground()
        await model.refresh()

        let requests = await transport.requests
        XCTAssertEqual(protocols(requests), [.live, .daily, .daily])
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "GET"])
        XCTAssertFalse(model.usesLiveWeather)
        XCTAssertTrue(model.canEdit(.weather))
        XCTAssertTrue(model.settings(.weather).configured)
    }

    @MainActor
    func testDailyTimingShowsWaitingThroughFiveMinuteDeadlineAndStopsAfterward() async throws {
        let scheduled = try Date.ISO8601FormatStyle().parse("2026-12-28T07:00:00Z")
        let deadline = scheduled.addingTimeInterval(5 * 60)
        let clock = BriefClock(scheduled.addingTimeInterval(-60))
        let transport = BriefTransport(body: snapshot(savedWeather: true, weatherEnabled: true))
        let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport), clock: { clock.now },
                                    initialReadProtocol: .daily)
        await model.refresh()

        XCTAssertEqual(model.dailyWeatherTiming?.scheduled.date, scheduled)
        XCTAssertEqual(model.dailyWeatherTiming?.deadline.date, deadline)
        XCTAssertEqual(model.waitingForDailyWeatherUpdate?.date, scheduled)
        clock.advance(60)
        XCTAssertEqual(model.waitingForDailyWeatherUpdate?.date, scheduled)
        clock.advance(5 * 60)
        XCTAssertEqual(model.waitingForDailyWeatherUpdate?.date, scheduled)
        clock.advance(1)
        XCTAssertNil(model.waitingForDailyWeatherUpdate)
        XCTAssertEqual(model.dailyWeatherTiming?.deadline.date, deadline)
    }

    @MainActor
    func testDailyTimingKeepsOneWindowAcrossMidnightInTheSavedZone() async throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let scheduled = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 23, minute: 58)))
        let deadline = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 29, minute: 3)))
        let nextScheduled = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: scheduled))
        let clock = BriefClock(scheduled.addingTimeInterval(-60))
        let transport = BriefTransport(body: liveSnapshot(weatherDelivery: "daily", dailyHour: 23, dailyMinute: 58,
                                                         dailyZone: zone.identifier))
        let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport), clock: { clock.now })
        await model.refresh()

        XCTAssertEqual(model.dailyWeatherTiming?.scheduled.timeZone, zone)
        XCTAssertEqual(model.dailyWeatherTiming?.deadline.timeZone, zone)
        XCTAssertEqual(model.dailyWeatherTiming?.deadline.date, deadline)
        clock.advance(4 * 60)
        XCTAssertEqual(model.dailyWeatherTiming?.scheduled.date, scheduled)
        XCTAssertEqual(model.waitingForDailyWeatherUpdate?.date, scheduled)
        clock.advance(2 * 60)
        XCTAssertEqual(model.waitingForDailyWeatherUpdate?.date, scheduled)
        clock.advance(1)
        XCTAssertEqual(model.dailyWeatherTiming?.scheduled.date, nextScheduled)
        XCTAssertEqual(model.waitingForDailyWeatherUpdate?.date, nextScheduled)
    }

    @MainActor
    func testKnownDailyWaitingStopsAfterAnAttemptAndExcludesPausedUnknownAndHourly() async throws {
        let scheduled = try Date.ISO8601FormatStyle().parse("2026-12-28T07:00:00Z")
        let now = scheduled.addingTimeInterval(60)
        let transport = BriefTransport(body: liveSnapshot(weatherDelivery: "daily"))
        let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport), clock: { now })
        await model.refresh()
        XCTAssertEqual(model.waitingForDailyWeatherUpdate?.date, scheduled)

        await transport.respond(body: liveSnapshot(weatherDelivery: "daily", lastAttemptAt: scheduled))
        await model.refresh()
        XCTAssertEqual(model.dailyWeatherTiming?.scheduled.date, scheduled)
        XCTAssertNil(model.waitingForDailyWeatherUpdate)

        await transport.respond(body: liveSnapshot(enabled: false, weatherDelivery: "daily"))
        await model.refresh()
        XCTAssertNil(model.waitingForDailyWeatherUpdate)

        for delivery in ["unknown", "hourly"] {
            await transport.respond(body: liveSnapshot(weatherDelivery: delivery))
            await model.refresh()
            XCTAssertNil(model.dailyWeatherTiming)
            XCTAssertNil(model.waitingForDailyWeatherUpdate)
        }
    }

    @MainActor
    func testOpenV1ReaderShowsTheNextPublicationFromOnePollWithoutWriting() async throws {
        let updatedAt = Self.instant.addingTimeInterval(60)
        let previous = currentWeather(observedAt: Self.instant)
        let next = currentWeather(observedAt: updatedAt, publishedAt: updatedAt)
        let transport = BriefTransport(body: snapshot(savedWeather: true, weatherEnabled: true, weatherResult: next), suspended: true)
        await transport.enqueue(body: snapshot(savedWeather: true, weatherEnabled: true, weatherResult: previous), status: 200)
        let sleeps = BriefPollSleeps(allowed: 1)
        let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport), clock: { updatedAt },
            sleepBetweenWeatherReads: { try await sleeps.sleep(for: $0) }, initialReadProtocol: .daily)

        let reader = Task { await model.runReaderForeground() }
        await transport.waitForRequest()
        await transport.resume()
        for _ in 0..<200 {
            if await transport.requests.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let reachedPoll = await transport.requests.count >= 2
        XCTAssertTrue(reachedPoll)
        XCTAssertEqual(model.result(for: .weather)?.publishedAt, Self.instant)
        if !reachedPoll { reader.cancel() }
        await transport.resume()
        await reader.value

        XCTAssertEqual(model.result(for: .weather)?.publishedAt, updatedAt)
        let requests = await transport.requests
        XCTAssertEqual(protocols(requests), [.daily, .daily])
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET"])
        let intervals = await sleeps.intervals
        XCTAssertEqual(intervals, [.seconds(60), .seconds(60)])
    }

    @MainActor
    func testNonHourlyV2DeliveryKeepsSavedScheduleWithoutRefresh() async throws {
        let reading = currentWeather(observedAt: Self.instant)
        let zone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        for delivery in ["daily", "unknown", nil, "future-delivery"] {
            let transport = BriefTransport(body: liveSnapshot(result: reading, basis: "station", weatherDelivery: delivery))
            let sleeps = BriefPollSleeps(allowed: 0)
            let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport),
                managedNodes: [.init(id: Self.node, name: "Sample Node", weatherDelivery: .hourly)],
                clock: { Self.instant.addingTimeInterval(4 * 3_600) },
                sleepBetweenWeatherReads: { try await sleeps.sleep(for: $0) })

            await model.runReaderForeground()

            let requests = await transport.requests
            XCTAssertEqual(protocols(requests), [.live])
            XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
            XCTAssertFalse(model.usesLiveWeather)
            XCTAssertTrue(model.canEdit(.weather))
            let weather = model.settings(.weather)
            XCTAssertTrue(weather.configured)
            XCTAssertTrue(weather.isOn)
            XCTAssertEqual(weather.zone, "UTC")
            XCTAssertEqual(calendar.component(.hour, from: weather.time), 7)
            XCTAssertEqual(calendar.component(.minute, from: weather.time), 0)
            XCTAssertNotNil(model.result(for: .weather))
        }
    }

    @MainActor
    func testHourlyToDailySwitchKeepsTheSameV2SessionAndStopsRefreshWrites() async throws {
        let clock = BriefClock(Self.instant)
        let reading = currentWeather(observedAt: Self.instant)
        let transport = BriefTransport(body: liveSnapshot(result: reading, basis: "station", weatherDelivery: "daily"))
        await transport.enqueue(body: liveSnapshot(result: reading, basis: "station"), status: 200)
        let sleeps = BriefPollSleeps(allowed: 1)
        let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport),
            clock: { clock.now }, sleepBetweenWeatherReads: { interval in
                try await sleeps.sleep(for: interval)
                clock.advance(15 * 60)
            })

        await model.runReaderForeground()

        let requests = await transport.requests
        XCTAssertEqual(protocols(requests), [.live, .live])
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET"])
        XCTAssertFalse(model.usesLiveWeather)
        XCTAssertTrue(model.canEdit(.weather))
        XCTAssertEqual(model.result(for: .weather)?.publishedAt, Self.instant)
        XCTAssertEqual(model.weatherSample?.updateTime?.date, Self.instant)
    }

    @MainActor
    func testLiveProbeDoesNotDowngradeOnAnotherRefusalOrOnAnUnreadableReply() async throws {
        for (code, body) in [
            (404, #"{"error":{"code":"wrong_route"}}"#), (401, "{}"), (403, "{}"), (409, "{}"),
            (429, "{}"), (503, "{}"), (200, snapshot()), (200, #"{"protocol":"account-raven-morning-brief-v2"}"#),
        ] {
            let transport = BriefTransport(body: snapshot())
            await transport.enqueue(body: body, status: code)
            let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport))

            await model.refresh()

            let requests = await transport.requests
            XCTAssertEqual(protocols(requests), [.live], "unexpected downgrade for \(code)")
            XCTAssertFalse(model.canChangeSettings)
        }
    }

    @MainActor
    func testAcceptedLiveSessionDoesNotDowngradeOnLaterRefusal() async throws {
        let transport = BriefTransport(body: liveSnapshot())
        let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport))
        await model.refresh()
        await transport.respond(body: #"{"error":{"code":"morning_brief_unavailable"}}"#, status: 404)
        await model.refresh()

        let requests = await transport.requests
        XCTAssertEqual(protocols(requests), [.live, .live])
    }

    @MainActor
    func testLiveConfigureUsesTheExactZIPPointWithoutSchedule() async throws {
        let transport = BriefTransport(body: liveSnapshot())
        await transport.enqueue(body: liveSnapshot(configured: false), status: 200)
        let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport),
            managedNodes: [.init(id: Self.node, name: "Sample Node", weatherDelivery: .hourly)])
        await model.refresh()
        model.toggle(.weather, on: true)
        try await waitForZIPList(model)
        XCTAssertTrue(model.usesLiveWeather(for: model.proposedNodeID))
        model.weatherZIP = Self.landmarkZIP
        model.confirm()
        await model.waitForPendingWrite()

        let requests = await transport.requests
        XCTAssertEqual(protocols(requests), [.live, .live])
        let body = try XCTUnwrap(requests.last?.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? NSDictionary)
        XCTAssertEqual(object, [
            "action": "configure", "card": "weather", "revision": "weather-r1",
            "nodeId": Self.node.uuidString.lowercased(),
            "point": ["latitudeE2": 3887, "longitudeE2": -7703, "provider": "nws"],
        ] as NSDictionary)
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains(Self.landmarkZIP))
        XCTAssertTrue(model.settings(.weather).configured)
        XCTAssertFalse(model.canEdit(.weather))
    }

    @MainActor
    func testPausedDailyV2ScheduleEditKeepsTheNodeAndSendsNoPoint() async throws {
        let transport = BriefTransport(body: liveSnapshot(enabled: false, weatherDelivery: "daily",
                                                          dailyHour: 8, dailyMinute: 15))
        await transport.enqueue(body: liveSnapshot(enabled: false, weatherDelivery: "daily"), status: 200)
        let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport), clock: { Self.instant })
        await model.refresh()
        model.edit(.weather)
        let zone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        model.proposedTime = try XCTUnwrap(calendar.date(bySettingHour: 8, minute: 15, second: 0, of: Self.instant))
        model.confirm()
        await model.waitForPendingWrite()

        let requests = await transport.requests
        XCTAssertEqual(protocols(requests), [.live, .live])
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "POST"])
        let body = try XCTUnwrap(requests.last?.httpBody)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: body) as? NSDictionary,
                       ["action": "reschedule", "card": "weather", "revision": "weather-r1",
                        "schedule": ["hour": 8, "minute": 15, "timeZone": "UTC"]] as NSDictionary)
        XCTAssertFalse(model.settings(.weather).isOn)
        XCTAssertTrue(model.settings(.weather).hasSavedSchedule)
    }

    @MainActor
    func testV2RosterUnknownReplacesAFormerHourlyChoiceAndUsesTheFallbackSchedule() async throws {
        let transport = BriefTransport(body: liveSnapshot(weatherDelivery: "unknown"))
        await transport.enqueue(body: liveSnapshot(configured: false), status: 200)
        let nodeID = Self.node.uuidString.lowercased()
        await transport.enqueue(body: """
            {"agents":[{"id":"\(nodeID)","weatherDelivery":"unknown"}]}
            """, status: 200)
        let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport),
            managedNodes: [.init(id: Self.node, name: "Sample Node", weatherDelivery: .hourly)],
            clock: { Self.instant }, localZone: { TimeZone(identifier: "UTC")! })

        await model.refresh()
        model.openCustomize()
        model.toggle(.weather, on: true)
        await model.waitForWeatherNodes()
        try await waitForZIPList(model)
        XCTAssertFalse(model.usesLiveWeather(for: model.proposedNodeID))
        model.proposedZone = "UTC"
        model.weatherZIP = Self.landmarkZIP
        model.confirm()
        await model.waitForPendingWrite()

        let requests = await transport.requests
        XCTAssertEqual(protocols(requests), [.live, .live, .live])
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "POST"])
        XCTAssertEqual(requests[1].url?.path, "/api/native/v1/account-raven/agents")
        let body = try XCTUnwrap(requests.last?.httpBody)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: body) as? NSDictionary,
            ["action": "configure", "card": "weather", "revision": "weather-r1", "nodeId": nodeID,
             "point": ["latitudeE2": 3887, "longitudeE2": -7703, "provider": "nws"],
             "schedule": ["hour": 7, "minute": 0, "timeZone": "UTC"]] as NSDictionary)
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains(Self.landmarkZIP))
        XCTAssertTrue(model.settings(.weather).isOn)
        XCTAssertFalse(model.usesLiveWeather)
    }

    @MainActor
    func testForegroundReopensAnUnsubmittedSetupWithFreshNodeDelivery() async throws {
        let nodeID = Self.node.uuidString.lowercased()
        let transport = BriefTransport(body: """
            {"agents":[{"id":"\(nodeID)","weatherDelivery":"daily"}]}
            """)
        await transport.enqueue(body: liveSnapshot(configured: false), status: 200)
        await transport.enqueue(body: """
            {"agents":[{"id":"\(nodeID)","weatherDelivery":"hourly"}]}
            """, status: 200)
        await transport.enqueue(body: "{}", status: 503)
        await transport.enqueue(body: liveSnapshot(configured: false), status: 200)
        let sleeps = BriefPollSleeps(allowed: 1)
        let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport),
            managedNodes: [.init(id: Self.node, name: "Sample Node")], sleepBetweenWeatherReads: { interval in
                do { try await sleeps.sleep(for: interval) }
                catch { try await Task.sleep(for: .seconds(120)) }
            })

        await model.refresh()
        model.openCustomize()
        await model.waitForWeatherNodes()
        model.toggle(.weather, on: true)
        try await waitForZIPList(model)
        model.weatherZIP = Self.landmarkZIP
        XCTAssertTrue(model.usesLiveWeather(for: model.proposedNodeID))

        let reader = Task { await model.runReaderForeground() }
        for _ in 0..<200 {
            if await transport.requests.count >= 5 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await model.waitForWeatherNodes()
        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.url?.lastPathComponent }, ["morning-brief", "agents", "morning-brief", "morning-brief", "agents"])
        XCTAssertEqual(protocols(requests), [.live, .live, .live, .live, .live])
        XCTAssertEqual(model.confirmation, .enable(.weather))
        XCTAssertEqual(model.weatherZIP, Self.landmarkZIP)
        XCTAssertFalse(model.usesLiveWeather(for: model.proposedNodeID))
        reader.cancel()
        await reader.value
    }

    @MainActor
    func testForegroundRequestsOneRefreshThenPollsQueuedWeatherWithoutReposting() async throws {
        let transport = BriefTransport(body: liveSnapshot(refresh: "fetching"))
        await transport.enqueue(body: liveSnapshot(), status: 200)
        await transport.enqueue(body: liveSnapshot(refresh: "queued"), status: 200)
        let sleeps = BriefPollSleeps(allowed: 1)
        let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport),
            clock: { Self.instant }, sleepBetweenWeatherReads: { try await sleeps.sleep(for: $0) })

        await model.runReaderForeground()

        let requests = await transport.requests
        XCTAssertEqual(protocols(requests), [.live, .live, .live])
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "POST", "GET"])
        XCTAssertEqual(requests[1].url?.path, "/api/native/v1/account-raven/morning-brief-refresh")
        let body = try XCTUnwrap(requests[1].httpBody)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: body) as? [String: String], ["revision": "weather-r1"])
        let intervals = await sleeps.intervals
        XCTAssertEqual(intervals, [.seconds(15), .seconds(15)])
    }

    @MainActor
    func testFreshWeatherUsesOneMinutePollAndKeepsEarlierResultWhenReadFails() async throws {
        let original = currentWeather(observedAt: Self.instant.addingTimeInterval(-4 * 3600))
        let transport = BriefTransport(body: "{}")
        await transport.enqueue(body: liveSnapshot(result: original, basis: "hourly_forecast"), status: 200)
        await transport.enqueue(body: "{}", status: 503)
        let sleeps = BriefPollSleeps(allowed: 1)
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport),
            clock: { Self.instant }, localZone: { zone }, sleepBetweenWeatherReads: { try await sleeps.sleep(for: $0) })

        await model.runReaderForeground()

        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET"])
        let intervals = await sleeps.intervals
        XCTAssertEqual(intervals, [.seconds(60), .seconds(60)])
        let reading = try XCTUnwrap(model.weatherSample)
        XCTAssertEqual(reading.updateTime?.date, Self.instant)
        XCTAssertEqual(reading.updateTime?.timeZone, zone)
        XCTAssertNotNil(reading.previousUpdateAge)
        XCTAssertTrue(reading.isHourlyForecast)
        XCTAssertEqual(model.scenario, .ready)
    }

    @MainActor
    func testLiveRefreshFailureDoesNotReplaceTheLastReading() async throws {
        let clock = BriefClock(Self.instant.addingTimeInterval(15 * 60))
        let original = currentWeather(observedAt: Self.instant)
        let transport = BriefTransport(body: "{}")
        await transport.enqueue(body: liveSnapshot(result: original, basis: "station"), status: 200)
        await transport.enqueue(body: "{}", status: 503)
        let sleeps = BriefPollSleeps(allowed: 0)
        let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport),
            clock: { clock.now }, sleepBetweenWeatherReads: { try await sleeps.sleep(for: $0) })

        await model.runReaderForeground()
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "POST"])
        XCTAssertEqual(model.weatherSample?.updateTime?.date, Self.instant)
        XCTAssertEqual(model.scenario, .ready)
        clock.advance(48 * 3600)
        model.expireResults()
        XCTAssertNil(model.weatherSample)
    }

    @MainActor
    func testLiveAuthorizationRefusalClearsWeatherAndStopsForegroundPolling() async throws {
        let original = currentWeather(observedAt: Self.instant)
        let transport = BriefTransport(body: "{}")
        await transport.enqueue(body: liveSnapshot(result: original, basis: "station"), status: 200)
        await transport.enqueue(body: "{}", status: 401)
        let sleeps = BriefPollSleeps(allowed: 1)
        let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport),
            clock: { Self.instant }, sleepBetweenWeatherReads: { try await sleeps.sleep(for: $0) })

        await model.runReaderForeground()
        let requests = await transport.requests
        let intervals = await sleeps.intervals
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET"])
        XCTAssertEqual(intervals, [.seconds(60)])
        XCTAssertNil(model.weatherSample)
        XCTAssertEqual(model.scenario, .signIn)
    }

    @MainActor
    func testClosingHomeDuringLiveReadDiscardsReplyAndSendsNoRefresh() async throws {
        let transport = BriefTransport(body: liveSnapshot(), suspended: true)
        let model = NativeHomeBrief(client: .init(grant: try grant(), transport: transport))
        let reader = Task { await model.runReaderForeground() }
        await transport.waitForRequest()
        model.leaveReader()
        reader.cancel()
        await transport.resume()
        await reader.value

        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
        XCTAssertFalse(model.settings(.weather).configured)
    }

    @MainActor
    func testTemperatureUsesRegionAndRemembersDeviceChoiceWithoutARequest() throws {
        let suite = "FusionHomeTemperature-\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let us = NativeHomeBrief(client: nil, temperatureDefaults: preferences, temperatureLocale: Locale(identifier: "en_US"))
        let uk = NativeHomeBrief(client: nil, temperatureDefaults: preferences, temperatureLocale: Locale(identifier: "en_GB"))
        XCTAssertEqual(us.temperatureUnit, .fahrenheit)
        XCTAssertEqual(uk.temperatureUnit, .celsius)
        us.temperatureUnit = .celsius
        let reopened = NativeHomeBrief(client: nil, temperatureDefaults: preferences, temperatureLocale: Locale(identifier: "en_US"))
        XCTAssertEqual(reopened.temperatureUnit, .celsius)
        XCTAssertEqual(HomeBriefTemperatureUnit.celsius.degrees(10), "10°")
        XCTAssertEqual(HomeBriefTemperatureUnit.fahrenheit.degrees(10), "50°")
    }

    private func protocols(_ requests: [URLRequest]) -> [HomeBriefProtocol] {
        requests.compactMap { $0.value(forHTTPHeaderField: "X-Fusion-Raven-Morning-Brief") }
            .compactMap(HomeBriefProtocol.init(rawValue:))
    }

    private func liveSnapshot(configured: Bool = true, enabled: Bool? = nil, refresh: String = "idle",
                              result: String = "null", basis: String? = nil,
                              weatherDelivery: String? = "hourly", dailyHour: Int = 7, dailyMinute: Int = 0,
                              dailyZone: String = "UTC", lastAttemptAt: Date? = nil) -> String {
        let node = "\"\(Self.node.uuidString.lowercased())\""
        let basisJSON = basis.map { "\"\($0)\"" } ?? "null"
        let fallback = "{\"hour\":\(dailyHour),\"minute\":\(dailyMinute),\"timeZone\":\"\(dailyZone)\"}"
        let assignedDelivery = configured ? weatherDelivery : "unknown"
        let deliveryField = assignedDelivery.map { "\"weatherDelivery\":\"\($0)\"," } ?? ""
        let attempt = lastAttemptAt.map { "\"\($0.ISO8601Format())\"" } ?? "null"
        return """
        {"protocol":"account-raven-morning-brief-v2","cards":{
          "news":{"enabled":false,"revision":"news-r1","nodeId":null,"schedule":null,"result":null},
          "weather":{"enabled":\(enabled ?? configured),"revision":"weather-r1","nodeId":\(configured ? node : "null"),
          "schedule":null,"dailySchedule":\(configured ? fallback : "null"),\(deliveryField)
          "result":\(result),"delivery":"hourly","refresh":"\(refresh)","lastAttemptAt":\(attempt),
          "nextAttemptAt":null,"basis":\(basisJSON),"forecastSummary":null}
        }}
        """
    }

    private func currentWeather(observedAt: Date, publishedAt: Date? = nil) -> String {
        let time = publishedAt ?? Self.instant
        return """
        {"day":"2026-12-27","publishedAt":"\(time.ISO8601Format())",
         "expiresAt":"\(time.addingTimeInterval(48 * 3600).ISO8601Format())",
         "value":{"kind":"weather","provider":"nws","temperatureC":8,"summary":"Cloudy",
                  "observedAt":"\(observedAt.ISO8601Format())"}}
        """
    }

    @MainActor
    private func waitForZIPList(_ model: NativeHomeBrief) async throws {
        for _ in 0..<300 where model.weatherZIPListState == .loading {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotEqual(model.weatherZIPListState, .loading)
    }

    private func grant(issuer: String = "https://brief.example", expiry: Date = .distantFuture) throws -> NativeSessionGrant {
        let session = try NativeSession(issuer: NativeIssuer(issuer), sessionId: UUID(),
            account: NativeAccount(ownerId: "brief-fixture", displayName: "Fixture", email: "fixture@example.test"),
            expiresAt: expiry, capabilities: NativeCapability.allCases)
        return NativeSessionGrant(session: session, accessToken: try NativeAccessToken("fna1_" + String(repeating: "B", count: 43)))
    }

    private func snapshot(newsResult: Bool = false, savedWeather: Bool = false, weatherEnabled: Bool = false,
                          weatherResult: String = "null") -> String {
        let schedule = "{\"hour\":7,\"minute\":0,\"timeZone\":\"UTC\"}"
        let node = "\"\(Self.node.uuidString.lowercased())\""
        let result = "{\"day\":\"2026-12-27\",\"publishedAt\":\"\(Self.instant.ISO8601Format())\",\"expiresAt\":\"\(Self.instant.addingTimeInterval(3_600).ISO8601Format())\",\"value\":{\"kind\":\"news\",\"items\":[]}}"
        return """
        {"protocol":"account-raven-morning-brief-v1","cards":{
          "news":{"enabled":\(newsResult),"revision":"news-r1","nodeId":\(newsResult ? node : "null"),"schedule":\(newsResult ? schedule : "null"),"result":\(newsResult ? result : "null")},
          "weather":{"enabled":\(weatherEnabled),"revision":"weather-r1","nodeId":\(savedWeather ? node : "null"),"schedule":\(savedWeather ? schedule : "null"),"result":\(weatherResult)}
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

private actor BriefPollSleeps {
    private let allowed: Int
    private(set) var intervals: [Duration] = []
    init(allowed: Int) { self.allowed = allowed }
    func sleep(for interval: Duration) throws {
        intervals.append(interval)
        if intervals.count > allowed { throw CancellationError() }
    }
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
    func waitForRequest(number: Int = 1) async {
        guard requests.count < number else { return }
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
        guard let url = request.url, ["brief.example", "brief-legacy.example"].contains(url.host ?? ""),
              url.path == "/api/native/v1/account-raven/morning-brief",
              let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "text/html", "Content-Length": url.host == "brief.example" ? "65536" : "6357"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(repeating: 32, count: url.host == "brief.example" ? 65_536 : 6_357))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private struct OfflineBriefTransport: NativeHTTPTransport {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        throw NativeIdentityError.transportUnavailable
    }
}


// Route the logical HTTPS request to a disposable HTTP listener in this test.
// Keep the production HTTPS issuer check in the Brief client.
private struct BriefLoopbackResponse: NativeHTTPTransport {
    let port: UInt16

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        let origin = try XCTUnwrap(request.url)
        var routed = request
        routed.url = URL(string: "http://127.0.0.1:\(port)\(origin.path)")
        let reply = try await CookieFreeNativeHTTPTransport(reportsHTTPStatus: true)
            .send(routed, maximumResponseBytes: maximumResponseBytes)
        guard reply.url == routed.url else { throw HomeBriefClientError.invalidResponse }
        return .init(statusCode: reply.statusCode, url: origin, mimeType: reply.mimeType, data: reply.data)
    }
}


private final class ZIPLoadAttempts: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    var count: Int { lock.withLock { calls } }
    func record() { lock.withLock { calls += 1 } }
}
