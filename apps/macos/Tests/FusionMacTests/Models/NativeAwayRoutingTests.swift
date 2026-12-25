import Darwin
import XCTest
@testable import FusionMac

final class NativeAwayRoutingTests: XCTestCase {
    private let home = "http://10.168.1.20:4000/v1"
    private let tail = "http://100.64.0.40:4000/v1"
    private let router = NativeGatewayMAC(rawValue: "02:11:22:33:44:55")!

    func testRealReaderFindsDefaultGatewayOnThisMac() throws {
        let route = Process()
        let output = Pipe()
        route.executableURL = URL(fileURLWithPath: "/sbin/route")
        route.arguments = ["-n", "get", "default"]
        route.standardOutput = output
        route.standardError = output
        try route.run()
        route.waitUntilExit()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        if route.terminationStatus != 0 && text.contains("not in table") {
            throw XCTSkip("No default IPv4 route is present on this machine.")
        }
        XCTAssertEqual(route.terminationStatus, 0, "The default route lookup must succeed")
        let interface = try XCTUnwrap(text.split(separator: "\n").compactMap { line -> String? in
            let parts = line.split(whereSeparator: \.isWhitespace)
            return parts.count == 2 && parts[0] == "interface:" ? String(parts[1]) : nil
        }.first, "The default route must name an interface")
        var list: UnsafeMutablePointer<ifaddrs>?
        XCTAssertEqual(getifaddrs(&list), 0)
        defer { if let list { freeifaddrs(list) } }
        var item = list
        var broadcast = false
        while let entry = item {
            if String(cString: entry.pointee.ifa_name) == interface {
                broadcast = entry.pointee.ifa_flags & UInt32(IFF_BROADCAST) != 0
                if broadcast { break }
            }
            item = entry.pointee.ifa_next
        }
        XCTAssertTrue(broadcast, "The default IPv4 route must be on a broadcast interface")
        XCTAssertNotNil(NativeGatewayMACSource.currentRecord(), "The production reader must find the default gateway's cached link address")
        XCTAssertEqual(NativeGatewayMACSource.currentRecord()?.interface, interface)
    }

    @MainActor func testHomeStatusDistinguishesUnreadableUnregisteredAndRecognised() throws {
        let gateway = router
        var observation: NativeGatewayMAC?
        let state = NativeAwayRouteState(readGateway: { observation })
        state.refreshHomeStatus()
        XCTAssertEqual(state.homeStatus, "Current network: Fusion can't read this router")
        observation = gateway
        state.refreshHomeStatus()
        XCTAssertEqual(state.homeStatus, "Current network: not a saved home")
        try state.saveHome(label: "Fixture home")
        XCTAssertEqual(state.homeStatus, "Current network: recognised as Fixture home")
        observation = nil
        state.refreshHomeStatus()
        XCTAssertEqual(state.homeStatus, "Current network: Fusion can't read this router")
    }

    func testSameSubnetDifferentRouterIsAway() {
        let result = decide(.off, current: NativeGatewayMAC(rawValue: "02:aa:bb:cc:dd:ee"))
        XCTAssertEqual(result.route, .unavailable)
        XCTAssertNil(result.baseURL)
    }

    func testSavedHomeRouterUsesUnchangedHomeAddress() {
        let result = decide(.automatic, current: router)
        XCTAssertEqual(result.route, .home)
        XCTAssertEqual(result.baseURL, home)
    }

    func testAwayAutomaticSelectsOnlyTailscale() {
        let result = decide(.automatic, current: nil)
        XCTAssertEqual(result.route, .tailscale)
        XCTAssertEqual(result.baseURL, tail)
    }

    func testAwayAskRequiresConsentAndNotNowIsUnavailable() {
        XCTAssertEqual(decide(.ask, current: nil).route, .ask)
        XCTAssertNil(decide(.ask, current: nil).baseURL)
        XCTAssertEqual(decide(.ask, current: nil, consent: .useTailscale).baseURL, tail)
        XCTAssertEqual(decide(.ask, current: nil, consent: .notNow).route, .unavailable)
        XCTAssertNil(decide(.ask, current: nil, consent: .notNow).baseURL)
    }

    func testNoHomesPreservesLegacyRouteAndEmptyTailscaleCannotFallBack() {
        let legacy = NativeAwayRouting.decision(homeAddress: home, settings: .init(), savedHomes: [], gatewayMAC: nil)
        XCTAssertEqual(legacy.baseURL, home)
        let blocked = NativeAwayRouting.decision(homeAddress: home, settings: .init(mode: .automatic), savedHomes: homes, gatewayMAC: nil)
        XCTAssertEqual(blocked.route, .unavailable)
        XCTAssertNil(blocked.baseURL)
    }

    func testTailscaleValidationRejectsPublicPrivateAmbiguousAndAuthenticatedAddresses() {
        for input in ["8.8.8.8", "10.168.1.2", "10.0.0.1", "100.63.255.255", "100.128.0.0", "node.example.com", "node.ts.net.evil.com", "ts.net", "node..ts.net", "-node.ts.net", "node_.ts.net", "http://user@node.ts.net", "http://node.ts.net?key=value", "http://node.ts.net#fragment", "http://node.ts.net/%2e%2e", "http://node.ts.net:0", "http://node.ts.net:", "http://node.ts.net\n", "http://node.ts.net/../v1"] {
            XCTAssertThrowsError(try NativeAwayRouting.canonicalTailscaleAddress(input, homeAddress: home, kind: .litellm), input)
        }
    }

    func testTailscaleDefaultsPortAndPathAndAcceptsExactTailnetLabels() throws {
        XCTAssertEqual(try NativeAwayRouting.canonicalTailscaleAddress("100.64.0.0", homeAddress: home, kind: .litellm), "http://100.64.0.0:4000/v1")
        XCTAssertEqual(try NativeAwayRouting.canonicalTailscaleAddress("node.tail-net.ts.net", homeAddress: home, kind: .litellm), "http://node.tail-net.ts.net:4000/v1")
        XCTAssertEqual(try NativeAwayRouting.canonicalTailscaleAddress("https://NODE.TS.NET:8443/proxy/v1", homeAddress: home, kind: .litellm), "https://node.ts.net:8443/proxy/v1")
        XCTAssertEqual(try NativeAwayRouting.canonicalTailscaleAddress("100.127.255.255", homeAddress: "http://10.168.1.20:11434", kind: .ollama), "http://100.127.255.255:11434")
    }

    func testPrivateHomeEligibilityRequiresNoDNSAndExcludesLoopbackAndTailscale() {
        for address in [home, "http://10.1.2.3", "http://172.31.1.1", "http://169.254.2.3", "http://node.local", "http://node.local.", "http://[fd00::1]", "http://[fe80::1]"] {
            XCTAssertTrue(NativeAwayRouting.isHomeAddress(address), address)
        }
        for address in ["http://localhost", "http://127.0.0.1", "http://[::1]", tail, "http://node.ts.net", "http://example.com", "http://node.local.evil.com"] {
            XCTAssertFalse(NativeAwayRouting.isHomeAddress(address), address)
        }
    }

    func testMACCanonicalizationAndDecodingRejectInvalidSavedValues() throws {
        XCTAssertEqual(NativeGatewayMAC(rawValue: "2:AA:b:CC:0:12")?.rawValue, "02:aa:0b:cc:00:12")
        for value in ["", "00:00:00:00:00:00", "ff:ff:ff:ff:ff:ff", "01:11:22:33:44:55", "02:11:22:33:44", "02:11:22:33:44:555", "02:11:22:33:44:gg"] {
            XCTAssertNil(NativeGatewayMAC(rawValue: value), value)
        }
        let encoded = try JSONEncoder().encode(router)
        XCTAssertEqual(try JSONDecoder().decode(NativeGatewayMAC.self, from: encoded), router)
        XCTAssertThrowsError(try JSONDecoder().decode(NativeGatewayMAC.self, from: Data("\"bad\"".utf8)))
        XCTAssertEqual(try JSONDecoder().decode(NativeAwaySettings.self, from: Data("{}".utf8)), .init())
    }

    func testInvalidPersistedTailscaleIsUnavailableAtAdmission() {
        let result = NativeAwayRouting.decision(homeAddress: home, settings: .init(tailscaleAddress: "http://10.168.1.99:4000/v1", mode: .automatic), savedHomes: homes, gatewayMAC: nil)
        XCTAssertEqual(result.route, .unavailable)
        XCTAssertNil(result.baseURL)
    }

    func testConfigdRequiresMatchingRouterInterfaceAndValidLinkAddress() {
        let baseline = configdService()
        XCTAssertTrue(readConfigd([baseline, baseline])?.mac == router)
        for (key, value) in [("Router", "192.0.2.2"), ("ARPResolvedIPAddress", "192.0.2.2"),
                             ("InterfaceName", "en1"), ("ARPResolvedHardwareAddress", "malformed")] {
            let entry = baseline.merging([key: value]) { _, new in new }
            XCTAssertNil(readConfigd([entry, entry]))
        }
        var missing = baseline
        missing.removeValue(forKey: "ARPResolvedHardwareAddress")
        XCTAssertNil(readConfigd([missing, missing]))
    }

    func testConfigdRequiresBothReadsToAgree() {
        let baseline = configdService()
        let changed = baseline.merging(["ARPResolvedHardwareAddress": "02:aa:bb:cc:dd:ee"]) { _, new in new }
        XCTAssertNil(readConfigd([baseline, changed]))
        XCTAssertNil(readConfigd([baseline, baseline], changePrimary: true))
        let changedRoute = route(destination: [0, 0, 0, 0], gateway: ipv4([192, 0, 2, 2]),
                                 index: 4, flags: RTF_UP | RTF_GATEWAY, mask: [0, 0, 0, 0])
        XCTAssertNil(readConfigd([baseline, baseline], secondRoute: changedRoute))
    }

    func testConfigdReadsOnlyTheCurrentPrimaryService() {
        let second = "00000000-0000-0000-0000-000000000002"
        let baseline = configdService()
        var queried: [String] = []
        XCTAssertTrue(readConfigd([baseline, baseline], primary: second) { queried.append($0) }?.mac == router)
        XCTAssertEqual(queried, Array(repeating: "State:/Network/Service/\(second)/IPv4", count: 2))
    }

    func testGatewaySnapshotRejectsAmbiguousOrNonDefaultRoutes() {
        let baseline = configdService()
        let scoped = route(destination: [0, 0, 0, 0], gateway: ipv4([192, 0, 2, 1]), index: 4, flags: RTF_UP | RTF_GATEWAY | RTF_IFSCOPE, mask: [0, 0, 0, 0])
        let halfRoute = route(destination: [0, 0, 0, 0], gateway: ipv4([192, 0, 2, 1]), index: 4, flags: RTF_UP | RTF_GATEWAY, mask: [128, 0, 0, 0])
        for invalid in [scoped, halfRoute, defaultRoute + defaultRoute, Data(defaultRoute.dropLast()), Data()] {
            XCTAssertNil(readConfigd([baseline, baseline], firstRoute: invalid))
        }
    }

    private var defaultRoute: Data {
        route(destination: [0, 0, 0, 0], gateway: ipv4([192, 0, 2, 1]), index: 4, flags: RTF_UP | RTF_GATEWAY, mask: [0, 0, 0, 0])
    }

    private func configdService() -> [String: Any] {
        ["Router": "192.0.2.1", "ARPResolvedIPAddress": "192.0.2.1",
         "InterfaceName": "en0", "ARPResolvedHardwareAddress": router.rawValue]
    }

    private func readConfigd(_ entries: [[String: Any]],
                             primary: String = "00000000-0000-0000-0000-000000000001",
                             changePrimary: Bool = false, firstRoute: Data? = nil, secondRoute: Data? = nil,
                             queried: (String) -> Void = { _ in }) -> NativeGatewayRecord? {
        var reads = entries.makeIterator()
        var routes = [firstRoute ?? defaultRoute, secondRoute ?? defaultRoute].makeIterator()
        var service = primary
        return NativeGatewayMACSource.currentRecord(routes: { routes.next() }, interface: { $0 == 4 ? "en0" : nil }) { key in
            if key == "State:/Network/Global/IPv4" {
                return ["Router": "192.0.2.1", "PrimaryService": service]
            }
            queried(key)
            guard key == "State:/Network/Service/\(service)/IPv4" else { return nil }
            if changePrimary { service = "00000000-0000-0000-0000-000000000003" }
            return reads.next()
        }
    }

    private func ipv4(_ bytes: [UInt8]) -> Data {
        Data([16, UInt8(AF_INET), 0, 0] + bytes + [UInt8](repeating: 0, count: 8))
    }

    private func route(destination: [UInt8], gateway: Data, index: UInt16, flags: Int32, mask: [UInt8]? = nil) -> Data {
        var header = rt_msghdr()
        let payload = ipv4(destination) + gateway + (mask.map(ipv4) ?? Data())
        header.rtm_msglen = UInt16(MemoryLayout<rt_msghdr>.size + payload.count)
        header.rtm_version = UInt8(RTM_VERSION)
        header.rtm_index = index
        header.rtm_flags = flags
        header.rtm_addrs = RTA_DST | RTA_GATEWAY | (mask == nil ? 0 : RTA_NETMASK)
        return withUnsafeBytes(of: header) { Data($0) } + payload
    }

    private var homes: [NativeHomeNetwork] { [.init(label: "Home 1", gatewayMAC: router)] }

    private func decide(_ mode: NativeAwayMode, current: NativeGatewayMAC?, consent: NativeAwayConsent? = nil) -> NativeAwayRouteDecision {
        NativeAwayRouting.decision(homeAddress: home, settings: .init(tailscaleAddress: tail, mode: mode), savedHomes: homes, gatewayMAC: current, consent: consent)
    }
}
