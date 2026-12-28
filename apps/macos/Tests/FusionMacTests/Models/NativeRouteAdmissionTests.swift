import AppKit
import Foundation
import Network
import SwiftUI
import XCTest
@testable import FusionMac

/// Build 305 admission tests. Every connection lands on a loopback fake server,
/// and every route, home and proof is synthetic. The RED cases use only
/// interfaces that build 304 already had.
@MainActor final class NativeRouteAdmissionTests: XCTestCase {
    /// Distinctive synthetic key for the end-to-end redaction search.
    nonisolated static let redactionKey = "fz305redact7Qx9Lm2Kp4Vn8Wb3"
    private let model = "example-legacy-qwen3.8:27b"
    private let home = "http://10.253.21.10:31031/v1"

    func testRED3DiscoveryGatewayChangeBetweenCheckAndWriteSendsNoKeyBytes() async throws {
        let server = try await AdmissionLoopbackServer()
        let calls = AdmissionCounter()
        let result: [NativeDiscoveredModel]?
        do {
            // The route is approved when checked, then the gateway changes before the write.
            result = try await NativeModelCatalogClient().discoveredModels(kind: .litellm,
                baseURL: "http://127.0.0.1:\(server.port)/v1", apiKey: Self.redactionKey,
                admit: { calls.next() == 1 })
        } catch { result = nil }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNil(result, "Discovery must fail once the gateway has changed")
        XCTAssertEqual(server.byteCount, 0, "No request bytes may reach the server after the gateway changed")
        XCTAssertFalse(server.sawAuthorization, "The key reached the server after the gateway changed")
    }

    func testRED4ContextCheckNeverHandsTheKeyToATransportOutsideTheAdmittedSocket() async throws {
        // A routed context check may only write on a socket it has checked. A transport
        // that cannot run the check on its open socket must never receive the request.
        let gateway = NativeGatewayMAC(rawValue: "02:00:00:00:00:01")
        let transport = AdmissionRecordingTransport()
        let fixture = try await makeStore(probe: NativeModelContextProbe(transport: transport), gateway: { gateway })
        defer { fixture.cleanup() }
        try fixture.store.saveCurrentHome(label: "Fixture")
        XCTAssertEqual(try fixture.store.chatConfiguration(for: .litellm).provider.networkRoute?.path, .home)
        do { _ = try await fixture.store.measureQwenWorkerContext(); XCTFail("The context check must not succeed") } catch {}
        let requests = await transport.count
        let keyed = await transport.keyed
        XCTAssertEqual(requests, 0, "A routed context check reached a transport that cannot check its open socket")
        XCTAssertEqual(keyed, 0, "The key left through a transport that cannot check its open socket")
    }

    func testRED6SyntheticKeyStaysOutOfMetadataErrorsAndAccessibility() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let key = Self.redactionKey
        var observed: [String] = []
        // Discovery: a success, a refusal and a retry against loopback fakes.
        let server = try await AdmissionLoopbackServer()
        let calls = AdmissionCounter()
        let client = NativeModelCatalogClient()
        let base = "http://127.0.0.1:\(server.port)/v1"
        for attempt in 0..<3 {
            do {
                let models = try await client.discoveredModels(kind: .litellm, baseURL: base, apiKey: key,
                                                               admit: { attempt != 1 || calls.next() > 9 })
                observed.append(String(describing: models))
            } catch { observed.append(String(describing: error) + error.localizedDescription) }
        }
        // The context check: a rejected attempt and a retry through the store.
        let transport = AdmissionRecordingTransport()
        let fixture = try await makeStore(probe: NativeModelContextProbe(transport: transport),
                                          gateway: { NativeGatewayMAC(rawValue: "02:00:00:00:00:01") }, key: key)
        defer { fixture.cleanup() }
        try fixture.store.saveCurrentHome(label: "Fixture")
        for _ in 0..<2 {
            do { _ = try await fixture.store.measureQwenWorkerContext() }
            catch { observed.append(String(describing: error) + error.localizedDescription) }
        }
        let chat = try fixture.store.chatConfiguration(for: .litellm)
        observed.append(String(decoding: try JSONEncoder().encode(chat.provider), as: UTF8.self))
        observed.append(fixture.store.errorMessage ?? "")
        observed.append(String(decoding: fixture.preferences.data ?? Data(), as: UTF8.self))
        observed.append(String(decoding: fixture.proofPreferences.data ?? Data(), as: UTF8.self))
        observed.append(String(describing: fixture.defaults.dictionaryRepresentation()))
        // The accessibility tree of the provider settings with that key saved.
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        _ = NSApplication.shared
        let host = NSHostingView(rootView: ModelsSettingsView(showsSubscriptionAccounts: false)
            .environment(fixture.store).environment(codex).environment(claude)
            .defaultAppStorage(fixture.defaults).frame(width: 680, height: 900))
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 900), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Route admission AX \(UUID())"
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        let application = AXUIElementCreateApplication(getpid())
        _ = AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        defer { window.orderOut(nil); window.close() }
        host.layoutSubtreeIfNeeded()
        _ = window.accessibilityChildren()
        // The route detail is under Advanced routing. Check the visible provider
        // fields, including the secure key field, before searching for the key.
        let providerControls = ["Home address", "API key (optional)", "Advanced routing"]
        var tree: (nodes: Int, text: [String]) = (0, [])
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            tree = Self.accessibilityText(windowTitle: window.title)
            if providerControls.allSatisfy(tree.text.contains) { break }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now < deadline
        XCTAssertGreaterThan(tree.nodes, 20, "The accessibility tree must actually be searched")
        XCTAssertEqual(providerControls.filter { !tree.text.contains($0) }, [],
            "The provider fields must be in the searched tree")
        observed.append(contentsOf: tree.text)
        XCTAssertGreaterThan(server.byteCount, 0, "The key-carrying discovery must actually run")
        XCTAssertTrue(server.sawAuthorization)
        for (index, text) in observed.enumerated() {
            XCTAssertFalse(text.contains(key), "Synthetic key appeared in observed surface \(index)")
        }
    }

    private static func accessibilityText(windowTitle: String) -> (nodes: Int, text: [String]) {
        func read(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
            AXUIElementSetMessagingTimeout(element, 0.25)
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
        }
        let application = AXUIElementCreateApplication(getpid())
        guard let windows = read(application, kAXWindowsAttribute) as? [AXUIElement],
              let target = windows.first(where: { read($0, kAXTitleAttribute) as? String == windowTitle }) else { return (0, []) }
        var queue = [target], nodes = 0, text: [String] = []
        while let element = queue.popLast(), nodes < 2_000 {
            nodes += 1
            for attribute in [kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute, kAXValueAttribute,
                              kAXHelpAttribute, kAXPlaceholderValueAttribute, kAXRoleDescriptionAttribute] {
                if let value = read(element, attribute) { text.append(String(describing: value)) }
            }
            queue.append(contentsOf: read(element, kAXChildrenAttribute) as? [AXUIElement] ?? [])
        }
        return (nodes, text)
    }

    // MARK: Build 305 behaviour (needs the 305 seams)

    private let lo = NativeNetworkObservation(
        gateway: { .init(mac: NativeGatewayMAC(rawValue: "02:00:00:00:00:01")!, interface: "lo0") },
        interfaces: { ["lo0": ["127.0.0.1"], "en0": ["10.168.50.7"], "utun4": ["100.101.102.103", "fd7a:115c:a1e0::7"]] })
    private let homeRoute = NativeModelNetworkRoute(path: .home, gatewayMAC: "02:00:00:00:00:01")

    func testHomeGateAdmitsOnlyASocketOnTheSavedGatewaysInterface() {
        let gate = NativeRouteAdmission.gate(homeRoute, network: lo)
        XCTAssertTrue(gate(nil))
        XCTAssertTrue(gate(.init(local: "127.0.0.1", remote: "127.0.0.1")))
        XCTAssertFalse(gate(.init(local: "10.168.50.7", remote: "10.0.0.2")), "Another interface than the gateway's")
        XCTAssertFalse(gate(.init(local: "100.101.102.103", remote: "10.0.0.2")), "A VPN interface is not the home network")
        var other = lo
        other.gateway = { .init(mac: NativeGatewayMAC(rawValue: "02:00:00:00:00:02")!, interface: "lo0") }
        XCTAssertFalse(NativeRouteAdmission.gate(homeRoute, network: other)(nil), "A different router is away")
        other.gateway = { nil }
        XCTAssertFalse(NativeRouteAdmission.gate(homeRoute, network: other)(.init(local: "127.0.0.1", remote: "127.0.0.1")))
        XCTAssertFalse(NativeRouteAdmission.gate(.init(path: .home), network: lo)(nil), "A home lease without a gateway is refused")
    }

    func testTailscaleGateNeedsAUtunTailscaleLocalAddressAndATailscaleRemote() {
        let gate = NativeRouteAdmission.gate(.init(path: .tailscale), network: lo)
        XCTAssertTrue(gate(nil))
        XCTAssertTrue(gate(.init(local: "100.101.102.103", remote: "192.0.2.40")))
        XCTAssertTrue(gate(.init(local: "100.101.102.103", remote: "fd7a:115c:a1e0::1")))
        XCTAssertFalse(gate(.init(local: "10.168.50.7", remote: "192.0.2.40")), "The route leaves through another interface")
        XCTAssertFalse(gate(.init(local: "100.101.102.103", remote: "10.168.1.146")))
        XCTAssertFalse(gate(.init(local: "100.101.102.103", remote: "fd7a:115c:a1e1::1")))
        var down = lo
        down.interfaces = { ["en0": ["100.64.0.9"], "utun0": ["fe80::1"], "utunx": ["100.64.0.8"]] }
        XCTAssertFalse(NativeRouteAdmission.gate(.init(path: .tailscale), network: down)(nil), "No utun interface has a Tailscale address")
    }

    func testAdmittedDiscoveryWritesTheKeyOnlyAfterTheOpenSocketPassesTheGate() async throws {
        let server = try await AdmissionLoopbackServer()
        let base = "http://127.0.0.1:\(server.port)/v1"
        let models = try await NativeModelCatalogClient().discoveredModels(kind: .litellm, baseURL: base,
            apiKey: Self.redactionKey, gate: NativeRouteAdmission.gate(homeRoute, network: lo))
        XCTAssertEqual(models.map(\.id), ["fixture-model"])
        XCTAssertTrue(server.sawAuthorization)
        // The socket is open on lo0, but the gateway's interface is now en0: nothing is written.
        let bytes = server.byteCount
        var elsewhere = lo
        elsewhere.gateway = { .init(mac: NativeGatewayMAC(rawValue: "02:00:00:00:00:01")!, interface: "en0") }
        do {
            _ = try await NativeModelCatalogClient().discoveredModels(kind: .litellm, baseURL: base,
                apiKey: Self.redactionKey, gate: NativeRouteAdmission.gate(homeRoute, network: elsewhere))
            XCTFail("The request must be refused")
        } catch { XCTAssertEqual(error as? NativeAwayStateError, .unavailable) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.byteCount, bytes)
    }

    func testRoutedContextCheckUsesTheAdmittedSocketAndStopsWhenTheGatewayChanges() async throws {
        let server = try await AdmissionLoopbackServer(body: "{}")
        let port = server.port
        let reads = AdmissionCounter()
        // Home when the request is prepared and before connecting; a different router once the socket is open.
        let flipping = NativeNetworkObservation(
            gateway: { .init(mac: NativeGatewayMAC(rawValue: reads.next() <= 1 ? "02:00:00:00:00:01" : "02:00:00:00:00:02")!, interface: "lo0") },
            interfaces: { ["lo0": ["127.0.0.1"]] })
        let seam = NativeAdmittedHTTPTransport.Seam(endpoint: { _, _ in ("127.0.0.1", port) })
        let probe = NativeModelContextProbe(transport: NativeAdmittedHTTPTransport(timeout: 5, seam: seam), network: flipping)
        let fixture = try await makeStore(probe: probe, gateway: { NativeGatewayMAC(rawValue: "02:00:00:00:00:01") })
        defer { fixture.cleanup() }
        try fixture.store.saveCurrentHome(label: "Fixture")
        do { _ = try await fixture.store.measureQwenWorkerContext(); XCTFail("The context check must stop") }
        catch { XCTAssertEqual(error as? NativeAwayStateError, .unavailable) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.byteCount, 0, "The gateway changed between the check and the write")

        // With a stable home gateway the same path does write, on the admitted socket only.
        let steady = NativeModelContextProbe(transport: NativeAdmittedHTTPTransport(timeout: 5, seam: seam), network: lo)
        let second = try await makeStore(probe: steady, gateway: { NativeGatewayMAC(rawValue: "02:00:00:00:00:01") })
        defer { second.cleanup() }
        try second.store.saveCurrentHome(label: "Fixture")
        do { _ = try await second.store.measureQwenWorkerContext(); XCTFail("The fake is not a model server") } catch {}
        XCTAssertTrue(server.sawAuthorization)
        XCTAssertTrue(server.text.hasPrefix("POST /v1/chat/completions HTTP/1.1\r\n"))
    }

    func testAutomaticAwayCatalogUsesSameEndpointAsChat() async throws {
        let server = try await AdmissionLoopbackServer()
        let port = server.port
        let name = "qwen-fixture.example.ts.net"
        let active = "http://\(name):31031/v1"
        let seam = NativeAdmittedHTTPTransport.Seam(
            endpoint: { _, _ in ("127.0.0.1", port) },
            facts: { _ in .init(local: "100.101.102.103", remote: "100.100.100.101") })
        let catalog = NativeModelCatalogClient(admitted: .init(timeout: 5, seam: seam))
        var gateway = NativeGatewayMAC(rawValue: "02:00:00:00:00:01")
        let state = NativeAwayRouteState(readGateway: { gateway }, readTailscale: { true })
        let store = NativeModelConnectionStore(preferences: AdmissionPreferences(), vault: AdmissionVault(),
            catalog: catalog, away: state, network: lo)
        await store.load()
        try await store.save(kind: .litellm, baseURL: home, modelID: model, apiKeyUpdate: .replace(Self.redactionKey))
        try store.saveCurrentHome(label: "Fixture")
        try store.saveAwaySettings(for: .litellm, address: name, mode: .automatic)
        let homeRevision = try XCTUnwrap(store.catalogRouteID(for: .litellm))

        gateway = NativeGatewayMAC(rawValue: "02:00:00:00:00:02")
        state.refresh(networkChanged: true)
        let chat = try store.chatConfiguration(for: .litellm)
        XCTAssertEqual(chat.provider.baseUrl, active)
        XCTAssertNotEqual(store.catalogRouteID(for: .litellm), homeRevision)
        do {
            let models = try await store.discoveredModels(kind: .litellm, baseURL: home, apiKeyUpdate: .unchanged)
            XCTAssertEqual(models.map(\.id), ["fixture-model"])
        } catch {
            XCTFail("The active away route refused model discovery: \(error)")
        }
        XCTAssertEqual(server.requestCount, 2, "One catalog refresh makes one models GET and one optional metadata GET")
        XCTAssertEqual(server.text.components(separatedBy: "GET /v1/models HTTP/1.1\r\n").count - 1, 1)
        XCTAssertTrue(server.text.contains("Host: \(name):31031\r\n"))
        XCTAssertTrue(server.sawAuthorization)
    }

    func testChooserCanFormatTheActiveTailnetEndpoint() async throws {
        var gateway = NativeGatewayMAC(rawValue: "02:00:00:00:00:01")
        let state = NativeAwayRouteState(readGateway: { gateway }, readTailscale: { true })
        let store = NativeModelConnectionStore(preferences: AdmissionPreferences(), vault: AdmissionVault(),
            catalog: AdmissionCatalog(), away: state)
        await store.load()
        try await store.save(kind: .litellm, baseURL: home, modelID: model, apiKeyUpdate: .unchanged)
        try store.saveCurrentHome(label: "Fixture")
        try store.saveAwaySettings(for: .litellm, address: "qwen-fixture.example.ts.net", mode: .automatic)
        gateway = nil
        state.refresh(networkChanged: true)

        let chat = try store.chatConfiguration(for: .litellm).provider
        let projected = NativeModelConnection(kind: chat.kind, baseURL: chat.baseUrl, modelID: chat.modelId)
        let displayed = ChatModelChooserPresentation.destination(provider: .litellm, connection: projected)
        XCTAssertEqual(displayed, "http://qwen-fixture.example.ts.net:31031")
    }

    func testAwayContextProbeUsesTheChatEndpoint() async throws {
        let server = try await AdmissionLoopbackServer()
        let port = server.port
        let name = "probe-fixture.example.ts.net"
        let seam = NativeAdmittedHTTPTransport.Seam(
            endpoint: { _, _ in ("127.0.0.1", port) },
            facts: { _ in .init(local: "100.101.102.103", remote: "100.100.100.101") })
        let probe = NativeModelContextProbe(transport: NativeAdmittedHTTPTransport(timeout: 5, seam: seam), network: lo)
        var gateway = NativeGatewayMAC(rawValue: "02:00:00:00:00:01")
        let state = NativeAwayRouteState(readGateway: { gateway }, readTailscale: { true })
        let store = NativeModelConnectionStore(preferences: AdmissionPreferences(), vault: AdmissionVault(),
            catalog: AdmissionCatalog(), contextProbe: probe, away: state, network: lo)
        await store.load()
        try await store.save(kind: .litellm, baseURL: home, modelID: model, customContextLimit: 32_768,
                             advertisedContextLimit: nil, apiKeyUpdate: .replace(Self.redactionKey))
        try store.saveCurrentHome(label: "Fixture")
        try store.saveAwaySettings(for: .litellm, address: name, mode: .automatic)
        gateway = nil
        state.refresh(networkChanged: true)

        let chat = try store.chatConfiguration(for: .litellm)
        XCTAssertEqual(chat.provider.baseUrl, "http://\(name):31031/v1")
        do {
            _ = try await store.measureQwenWorkerContext()
            XCTFail("A catalog fixture cannot return marker-verified context proof")
        } catch {
            XCTAssertEqual(error as? NativeModelContextProbeError, .malformedResponse)
        }
        XCTAssertEqual(server.requestCount, 1)
        XCTAssertTrue(server.text.hasPrefix("POST /v1/chat/completions HTTP/1.1\r\n"))
        XCTAssertTrue(server.text.contains("Host: \(name):31031\r\n"))
        XCTAssertTrue(server.sawAuthorization)
    }

    func testSavedNetworkLocationOverridesAutomaticRouting() async throws {
        let suite = "FusionNetworkLocation." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let homeGateway = NativeGatewayMAC(rawValue: "02:00:00:00:00:01")
        let awayGateway = NativeGatewayMAC(rawValue: "02:00:00:00:00:02")
        let preferences = AdmissionPreferences()
        let vault = AdmissionVault()
        let homeState = NativeAwayRouteState(defaults: defaults, readGateway: { homeGateway }, readTailscale: { true })
        let original = NativeModelConnectionStore(preferences: preferences, vault: vault,
            catalog: AdmissionCatalog(), away: homeState)
        await original.load()
        try await original.save(kind: .litellm, baseURL: home, modelID: model, apiKeyUpdate: .unchanged)
        try original.saveCurrentHome(label: "Fixture")
        try original.saveAwaySettings(for: .litellm, address: "100.64.0.42", mode: .automatic)
        let savedKey = "nativeModelAwayRoutes.v1"
        let saved = try XCTUnwrap(defaults.data(forKey: savedKey))
        let legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])

        func reopen(location: String?, gateway: NativeGatewayMAC?) async throws -> NativeModelConnectionStore {
            var updated = legacy
            if let location { updated["location"] = location }
            defaults.set(try JSONSerialization.data(withJSONObject: updated), forKey: savedKey)
            let state = NativeAwayRouteState(defaults: defaults, readGateway: { gateway }, readTailscale: { true })
            let store = NativeModelConnectionStore(preferences: preferences, vault: vault,
                catalog: AdmissionCatalog(), away: state)
            await store.load()
            return store
        }

        let automatic = try await reopen(location: nil, gateway: awayGateway)
        XCTAssertEqual(try automatic.chatConfiguration(for: .litellm).provider.networkRoute?.path, .tailscale)
        let forceHome = try await reopen(location: "home", gateway: awayGateway)
        let homeProvider = try forceHome.chatConfiguration(for: .litellm).provider
        XCTAssertEqual(homeProvider.baseUrl, home)
        XCTAssertEqual(homeProvider.networkRoute?.path, .home)
        XCTAssertEqual(homeProvider.networkRoute?.gatewayMAC, homeGateway?.rawValue)
        XCTAssertNil(homeProvider.networkRoute?.fallbackBaseURL)
        var otherNetwork = lo
        otherNetwork.gateway = { .init(mac: awayGateway!, interface: "lo0") }
        let lease = try XCTUnwrap(homeProvider.networkRoute)
        XCTAssertFalse(NativeRouteAdmission.gate(lease, network: otherNetwork)(nil))

        let forceAway = try await reopen(location: "away", gateway: homeGateway)
        let awayProvider = try forceAway.chatConfiguration(for: .litellm).provider
        XCTAssertEqual(awayProvider.baseUrl, "http://100.64.0.42:31031/v1")
        XCTAssertEqual(awayProvider.networkRoute?.path, .tailscale)
    }

    func testNetworkLocationDoesNotPersistAnUnavailableAwayOverride() async throws {
        let suite = "FusionNetworkLocation." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gateway = NativeGatewayMAC(rawValue: "02:00:00:00:00:01")
        let state = NativeAwayRouteState(defaults: defaults, readGateway: { gateway }, readTailscale: { true })
        let store = NativeModelConnectionStore(preferences: AdmissionPreferences(), vault: AdmissionVault(),
            catalog: AdmissionCatalog(), away: state)
        await store.load()
        try await store.save(kind: .litellm, baseURL: home, modelID: model, apiKeyUpdate: .unchanged)
        try store.saveCurrentHome(label: "Fixture")

        XCTAssertEqual(store.networkLocation, .automatic)
        XCTAssertFalse(store.canForceAway)
        XCTAssertThrowsError(try store.selectNetworkLocation(.away)) {
            XCTAssertEqual($0 as? NativeAwayStateError, .missingTailscaleAddress)
        }
        XCTAssertEqual(store.networkLocation, .automatic)

        try store.saveAwaySettings(for: .litellm, address: "100.64.0.42", mode: .off)
        try await store.save(kind: .llamacpp, baseURL: "http://10.253.21.11:11434",
                             modelID: "fixture-model", apiKeyUpdate: .unchanged)
        XCTAssertTrue(store.canForceAway)
        try store.selectNetworkLocation(.away)
        XCTAssertEqual(try store.chatConfiguration(for: .litellm).provider.networkRoute?.path, .tailscale)
        XCTAssertThrowsError(try store.chatConfiguration(for: .llamacpp)) {
            XCTAssertEqual($0 as? NativeAwayStateError, .unavailable)
        }
        XCTAssertEqual(NativeAwayRouteState(defaults: defaults).location, .away)

        try store.selectNetworkLocation(.home)
        XCTAssertEqual(try store.chatConfiguration(for: .litellm).provider.networkRoute?.path, .home)
        try store.selectNetworkLocation(.automatic)
        XCTAssertEqual(NativeAwayRouteState(defaults: defaults).location, .automatic)
    }

    func testChangingNetworkRetiresCatalogFailureAndRefreshesExactlyOnce() async throws {
        let suite = "FusionRouteCatalog." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = try await AdmissionLoopbackServer(body: #"{"data":[{"id":"fixture-model","meta":{"n_ctx":32768}}]}"#)
        let port = server.port
        let seam = NativeAdmittedHTTPTransport.Seam(
            endpoint: { _, _ in ("127.0.0.1", port) },
            facts: { _ in .init(local: "100.101.102.103", remote: "100.100.100.101") })
        let catalog = NativeModelCatalogClient(admitted: .init(timeout: 5, seam: seam))
        var gateway = NativeGatewayMAC(rawValue: "02:00:00:00:00:01")
        let state = NativeAwayRouteState(readGateway: { gateway }, readTailscale: { true })
        let store = NativeModelConnectionStore(preferences: AdmissionPreferences(), vault: AdmissionVault(),
            catalog: catalog, away: state, network: lo)
        await store.load()
        try await store.save(kind: .llamacpp, baseURL: home, modelID: "fixture-model", apiKeyUpdate: .unchanged)
        try store.saveCurrentHome(label: "Fixture")
        try store.saveAwaySettings(for: .llamacpp, address: "catalog-fixture.example.ts.net", mode: .automatic)
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: store)
        await selection.refreshLocalCatalog(for: .llamacpp, local: store, onlyIfUnchecked: true)
        XCTAssertNotNil(selection.currentCatalogError(for: .llamacpp, local: store))
        XCTAssertEqual(server.byteCount, 0, "The Home socket failed its admission check")

        gateway = nil
        state.refresh(networkChanged: true)
        XCTAssertNil(selection.currentCatalogError(for: .llamacpp, local: store))
        let awayRoute = store.catalogRouteID(for: .llamacpp)
        await selection.refreshLocalCatalog(for: .llamacpp, local: store, onlyIfUnchecked: true)
        state.refresh(networkChanged: true)
        XCTAssertEqual(store.catalogRouteID(for: .llamacpp), awayRoute)
        await selection.refreshLocalCatalog(for: .llamacpp, local: store, onlyIfUnchecked: true)
        XCTAssertEqual(selection.currentCatalog(for: .llamacpp, local: store)?.map(\.id), ["fixture-model"])
        XCTAssertEqual(server.text.components(separatedBy: "GET /v1/models HTTP/1.1\r\n").count - 1, 1)
        XCTAssertNil(selection.currentCatalogError(for: .llamacpp, local: store))
    }

    func testTailnetHostnameNeverSendsCredentialsOnAnOrdinarySocket() async throws {
        let server = try await AdmissionLoopbackServer()
        let port = server.port
        let seam = NativeAdmittedHTTPTransport.Seam(
            endpoint: { _, _ in ("127.0.0.1", port) },
            facts: { _ in .init(local: "100.101.102.103", remote: "10.253.21.10") })
        let client = NativeModelCatalogClient(admitted: .init(timeout: 5, seam: seam))
        let gate = NativeRouteAdmission.gate(.init(path: .tailscale), network: lo)
        do {
            _ = try await client.discoveredModels(kind: .litellm,
                baseURL: "http://catalog-fixture.example.ts.net:31031/v1", apiKey: Self.redactionKey,
                gate: gate, viaTailscale: true)
            XCTFail("A named Tailscale route cannot write to an ordinary LAN socket")
        } catch {
            XCTAssertEqual(error as? NativeAwayStateError, .unavailable)
        }
        let deadline = ContinuousClock.now + .seconds(1)
        while server.requestCount == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(server.requestCount, 1)
        XCTAssertEqual(server.byteCount, 0)
        XCTAssertFalse(server.sawAuthorization)
    }

    func testTailnetIPv6AdmissionIsBoundToThisMacsTailnetInterface() {
        let gate = NativeRouteAdmission.gate(.init(path: .tailscale), network: lo)
        XCTAssertTrue(gate(.init(local: "fd7a:115c:a1e0::7", remote: "fd7a:115c:a1e0::99")))
        XCTAssertFalse(gate(.init(local: "fd7a:115c:a1e0::8", remote: "fd7a:115c:a1e0::99")))
        XCTAssertFalse(gate(.init(local: "fd7a:115c:a1e0::7", remote: "fd01:115c:a1e0::99")))
    }

    func testContextProofAppliesOnlyToTheVerifiedRoute() async throws {
        let persistence = AdmissionPreferences()
        let vault = AdmissionVault()
        let awayState = NativeAwayRouteState(
            readGateway: { NativeGatewayMAC(rawValue: "02:00:00:00:00:01") },
            readTailscale: { true })
        let store = NativeModelConnectionStore(preferences: persistence, vault: vault,
            catalog: AdmissionCatalog(), contextProbe: AdmissionProofFixture(), away: awayState)
        await store.load()
        try await store.save(kind: .litellm, baseURL: home, modelID: model, customContextLimit: 32_768,
                             advertisedContextLimit: nil, apiKeyUpdate: .replace(Self.redactionKey))
        try store.saveCurrentHome(label: "Fixture")
        try store.saveAwaySettings(for: .litellm, address: "proof-fixture.example.ts.net", mode: .automatic)

        let homeProof = try await store.measureQwenWorkerContext()
        XCTAssertEqual(homeProof.canonicalBaseURL, home)
        XCTAssertEqual(try store.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)

        try store.selectNetworkLocation(.away)
        XCTAssertNil(try store.chatConfiguration(for: .litellm).contextCapacity)
        let awayProof = try await store.measureQwenWorkerContext()
        let awayChat = try store.chatConfiguration(for: .litellm)
        XCTAssertEqual(awayProof.canonicalBaseURL, awayChat.provider.baseUrl)
        XCTAssertEqual(awayChat.contextCapacity?.source, .liveProven)
        XCTAssertTrue(awayProof.viaTailscale)
        let rejection = try await store.invalidateContextProof(for: awayChat)
        XCTAssertTrue(rejection)
        XCTAssertNil(try store.chatConfiguration(for: .litellm).contextCapacity)

        try store.selectNetworkLocation(.home)
        let homeChat = try store.chatConfiguration(for: .litellm)
        XCTAssertEqual(homeChat.provider.baseUrl, home)
        XCTAssertEqual(homeChat.contextCapacity?.source, .liveProven)
    }

    func testTailscaleDownIsShownAndNothingIsRouted() async throws {
        let suite = "FusionRouteAdmissionTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var gateway = NativeGatewayMAC(rawValue: "02:00:00:00:00:01")
        var tailscale = true
        let state = NativeAwayRouteState(defaults: defaults, readGateway: { gateway }, readTailscale: { tailscale })
        let store = NativeModelConnectionStore(preferences: AdmissionPreferences(), vault: AdmissionVault(),
            catalog: AdmissionCatalog(), away: state)
        await store.load()
        try await store.save(kind: .litellm, baseURL: home, modelID: model, apiKeyUpdate: .replace(Self.redactionKey))
        try store.saveCurrentHome(label: "Fixture")
        try store.saveAwaySettings(for: .litellm, address: "100.64.0.21", mode: .automatic)
        gateway = nil
        state.refresh(networkChanged: true)
        XCTAssertEqual(try store.chatConfiguration(for: .litellm).provider.networkRoute?.path, .tailscale)
        tailscale = false
        XCTAssertThrowsError(try store.chatConfiguration(for: .litellm)) { error in
            XCTAssertEqual(error as? NativeAwayStateError, .tailscaleDisconnected)
            XCTAssertTrue(error.localizedDescription.hasPrefix("Tailscale isn't connected"))
        }
        XCTAssertEqual(store.awayDecision(for: .litellm), .init(route: .tailscaleDown, baseURL: nil))
        tailscale = true
        XCTAssertEqual(try store.chatConfiguration(for: .litellm).provider.baseUrl, "http://100.64.0.21:31031/v1")
    }

    func testAnotherVPNInTheCGNATRangeIsNotTailscale() {
        var warp = lo
        warp.interfaces = { ["utun3": ["100.96.0.4", "fd01:5ca1:ab1e::4"], "en0": ["10.168.50.7"]] }
        let gate = NativeRouteAdmission.gate(.init(path: .tailscale), network: warp)
        XCTAssertFalse(gate(nil))
        XCTAssertFalse(gate(.init(local: "100.96.0.4", remote: "192.0.2.40")))
        XCTAssertEqual(NativeNetworkObservation.tailscaleAddresses(["utun4": ["100.101.102.103", "fd7a:115c:a1e0::7"],
                                                                    "utun3": ["100.96.0.4"]]), ["100.101.102.103"])
    }

    func testLocalNameWithoutASavedHomeIsUnavailable() async throws {
        let suite = "FusionRouteAdmissionTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = NativeModelConnectionStore(preferences: AdmissionPreferences(), vault: AdmissionVault(),
            catalog: AdmissionCatalog(), away: NativeAwayRouteState(defaults: defaults, readGateway: { nil }, readTailscale: { false }))
        await store.load()
        try await store.save(kind: .litellm, baseURL: "http://node.local:4000/v1", modelID: model, apiKeyUpdate: .replace(Self.redactionKey))
        XCTAssertThrowsError(try store.chatConfiguration(for: .litellm)) {
            XCTAssertEqual($0 as? NativeAwayStateError, .localNameNeedsHome)
        }
    }

    func testResponseParserIsStrictAboutFramingAndSize() throws {
        func parse(_ text: String, ended: Bool = true, limit: Int = 64) throws -> NativeHTTPResponseParser.Response? {
            try NativeHTTPResponseParser.parse(Data(text.utf8), ended: ended, limit: limit)
        }
        XCTAssertEqual(try parse("HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: 2\r\n\r\n{}extra"),
                       .init(status: 200, mimeType: "application/json", body: Data("{}".utf8)))
        XCTAssertEqual(try parse("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\n{\r\n1;x=y\r\n}\r\n0\r\n\r\n")?.body, Data("{}".utf8))
        XCTAssertEqual(try parse("HTTP/1.0 401 Unauthorized\r\n\r\nno")?.status, 401)
        XCTAssertNil(try parse("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n{}", ended: false))
        XCTAssertNil(try parse("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{", ended: false))
        XCTAssertNil(try parse("HTTP/1.1 200 OK\r\n\r\npartial", ended: false))
        for malformed in ["HTTP/2 200 OK\r\n\r\n", "HTTP/1.1 99 X\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 3\r\n\r\n{}",
                          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
                          "HTTP/1.1 200 OK\r\nContent-Length: 65\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n",
                          "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\n", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n",
                          "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n41\r\n", "HTTP/1.1 200 OK\r\n folded\r\n\r\n",
                          "HTTP/1.1 200 OK\r\nBad\u{01}: x\r\n\r\n",
                          // A signed chunk size once formed an invalid range and stopped the app.
                          "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n-2\r\n",
                          "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n+2\r\n{}\r\n0\r\n\r\n"] {
            XCTAssertThrowsError(try parse(malformed), malformed.debugDescription)
        }
        XCTAssertThrowsError(try parse(String(repeating: "x", count: 70_000), ended: false))
    }

    private struct StoreFixture {
        let store: NativeModelConnectionStore
        let preferences: AdmissionPreferences
        let proofPreferences: AdmissionPreferences
        let defaults: UserDefaults
        let suite: String
        func cleanup() { defaults.removePersistentDomain(forName: suite) }
    }

    private func makeStore(probe: any NativeModelContextProbing, gateway: @escaping @MainActor () -> NativeGatewayMAC?,
                           key: String = NativeRouteAdmissionTests.redactionKey) async throws -> StoreFixture {
        let suite = "FusionRouteAdmissionTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let preferences = AdmissionPreferences(), proofPreferences = AdmissionPreferences()
        let store = NativeModelConnectionStore(preferences: preferences, vault: AdmissionVault(),
            catalog: AdmissionCatalog(), contextProbe: probe, proofPreferences: proofPreferences,
            proofBindings: EphemeralNativeContextProofBindingVault(),
            away: NativeAwayRouteState(defaults: defaults, readGateway: gateway))
        await store.load()
        try await store.save(kind: .litellm, baseURL: home, modelID: model, customContextLimit: 131_072,
                             advertisedContextLimit: nil, apiKeyUpdate: .replace(key))
        return .init(store: store, preferences: preferences, proofPreferences: proofPreferences, defaults: defaults, suite: suite)
    }
}

final class AdmissionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}

actor AdmissionRecordingTransport: NativeHTTPTransport {
    private(set) var count = 0
    private(set) var keyed = 0
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        count += 1
        if request.value(forHTTPHeaderField: "Authorization") != nil { keyed += 1 }
        return NativeHTTPResult(statusCode: 400, url: request.url!, mimeType: "application/json", data: Data("{}".utf8))
    }
}

private struct AdmissionProofFixture: NativeModelContextProbing {
    func prove(_ snapshot: NativeModelRunConfigurationSnapshot) async throws -> NativeModelContextLiveProof {
        let provider = snapshot.configuration.provider
        return try .init(kind: provider.kind, baseURL: provider.baseUrl, modelID: provider.modelId,
                         serverObservedInputTokens: 24_576, requestedOutputTokens: 8_192,
                         preservedBoundaryMarkers: true, viaTailscale: provider.networkRoute?.path == .tailscale)
    }
}

@MainActor final class AdmissionPreferences: NativeModelPreferences {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}

actor AdmissionVault: NativeModelCredentialVault {
    private var keys: [String: String] = [:]
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { keys[kind.rawValue + endpoint] }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws { keys[kind.rawValue + endpoint] = value }
}

struct AdmissionCatalog: NativeModelCatalog {
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] {
        ["example-legacy-qwen3.8:27b"]
    }
}

/// A loopback-only HTTP fake that counts every byte it receives.
final class AdmissionLoopbackServer: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var received = Data()
    private let body: String
    let port: UInt16

    init(body: String = #"{"data":[{"id":"fixture-model"}]}"#,
         redirect: URL? = nil, responseHeaders: [String: String] = [:], bodyBytes: Data? = nil,
         contentType: String = "application/json", declaredContentLength: Int? = nil,
         statusLine: String = "200 OK") async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        self.listener = listener
        self.body = body
        let received = AdmissionReceived()
        let headers = redirect.map { "302 Found\r\nLocation: \($0.absoluteString)" } ?? statusLine
        let extraHeaders = responseHeaders.map { "\($0.key): \($0.value)\r\n" }.joined()
        let payload = bodyBytes ?? Data(body.utf8)
        let reply = Data("HTTP/1.1 \(headers)\r\n\(extraHeaders)Content-Type: \(contentType)\r\nContent-Length: \(declaredContentLength ?? payload.count)\r\nConnection: close\r\n\r\n".utf8) + payload
        listener.newConnectionHandler = { connection in received.accept(connection, reply: reply) }
        let ready = AdmissionReady()
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.finish(true) }
            if case .failed = state { ready.finish(false) }
        }
        listener.start(queue: DispatchQueue(label: "fusion.tests.admission-loopback"))
        guard await ready.wait(), let port = listener.port?.rawValue else { throw NativeModelConnectionError.unreachable }
        self.port = port
        self.store = received
    }

    private var store: AdmissionReceived!
    deinit { listener.cancel() }
    var byteCount: Int { store.snapshot().count }
    var requestCount: Int { store.connections }
    var sawAuthorization: Bool {
        String(decoding: store.snapshot(), as: UTF8.self).lowercased().contains("authorization:")
    }
    var text: String { String(decoding: store.snapshot(), as: UTF8.self) }
}

private final class AdmissionReady: @unchecked Sendable {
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

private final class AdmissionReceived: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var accepted = 0
    var connections: Int { lock.withLock { accepted } }
    func snapshot() -> Data { lock.withLock { data } }

    func accept(_ connection: NWConnection, reply: Data) {
        lock.withLock { accepted += 1 }
        connection.start(queue: DispatchQueue(label: "fusion.tests.admission-connection"))
        read(connection, reply: reply, seen: Data())
    }

    private func read(_ connection: NWConnection, reply: Data, seen: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, complete, error in
            guard let self else { return }
            var seen = seen
            if let chunk { self.lock.withLock { self.data.append(chunk) }; seen.append(chunk) }
            if complete || error != nil { connection.cancel(); return }
            guard let end = seen.range(of: Data("\r\n\r\n".utf8)) else { self.read(connection, reply: reply, seen: seen); return }
            let head = String(decoding: seen[..<end.lowerBound], as: UTF8.self).lowercased()
            let length = head.split(separator: "\r\n").first { $0.hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            guard seen.count - end.upperBound >= length else { self.read(connection, reply: reply, seen: seen); return }
            connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
