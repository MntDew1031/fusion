import Darwin
import Foundation
import SystemConfiguration

struct NativeGatewayMAC: RawRepresentable, Codable, Hashable, Sendable {
    let rawValue: String

    init?(rawValue: String) {
        let parts = rawValue.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 6, parts.allSatisfy({ (1...2).contains($0.count) }),
              parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) } }) else { return nil }
        let bytes = parts.compactMap { UInt8($0, radix: 16) }
        guard bytes.count == 6, bytes[0] & 1 == 0, bytes.contains(where: { $0 != 0 }) else { return nil }
        self.rawValue = bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let value = Self(rawValue: try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid home network identifier")
        }
        self = value
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

struct NativeHomeNetwork: Codable, Equatable, Identifiable, Sendable {
    var id: UUID = UUID()
    var label: String
    let gatewayMAC: NativeGatewayMAC
}

enum NativeAwayMode: String, Codable, CaseIterable, Sendable { case off, ask, automatic }

enum NativeNetworkLocation: String, Codable, CaseIterable, Sendable { case automatic, home, away }

struct NativeAwaySettings: Codable, Equatable, Sendable {
    var tailscaleAddress: String?
    var mode: NativeAwayMode

    init(tailscaleAddress: String? = nil, mode: NativeAwayMode = .ask) {
        self.tailscaleAddress = tailscaleAddress
        self.mode = mode
    }

    private enum CodingKeys: String, CodingKey { case tailscaleAddress, mode }
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        tailscaleAddress = try values.decodeIfPresent(String.self, forKey: .tailscaleAddress)
        mode = try values.decodeIfPresent(NativeAwayMode.self, forKey: .mode) ?? .ask
    }
}

enum NativeAwayConsent: Sendable { case useTailscale, notNow }
enum NativeAwayRoute: String, Sendable { case home, tailscale, ask, unavailable, tailscaleDown }
struct NativeAwayRouteDecision: Equatable, Sendable {
    let route: NativeAwayRoute
    let baseURL: String?
}

enum NativeAwayAddressError: Error, LocalizedError {
    case invalid
    var errorDescription: String? {
        "Enter a Tailscale IP in 100.64.0.0/10 or a host ending in .ts.net. Use HTTP or HTTPS and remove credentials, queries and fragments."
    }
}

enum NativeAwayRouting {
    static func decision(
        homeAddress: String, settings: NativeAwaySettings, savedHomes: [NativeHomeNetwork],
        gatewayMAC: NativeGatewayMAC?, consent: NativeAwayConsent? = nil,
        kind: NativeLocalProviderKind = .custom, location: NativeNetworkLocation = .automatic
    ) -> NativeAwayRouteDecision {
        guard isHomeAddress(homeAddress) else { return .init(route: .home, baseURL: homeAddress) }
        if location == .away {
            guard let tailnet = tailscaleEndpoint(homeAddress: homeAddress, settings: settings, kind: kind) else {
                return .init(route: .unavailable, baseURL: nil)
            }
            return .init(route: .tailscale, baseURL: tailnet)
        }
        if location == .home || savedHomes.isEmpty {
            return .init(route: .home, baseURL: homeAddress)
        }
        if let gatewayMAC, savedHomes.contains(where: { $0.gatewayMAC == gatewayMAC }) {
            return .init(route: .home, baseURL: homeAddress)
        }
        guard settings.mode != .off,
              let tailscale = tailscaleEndpoint(homeAddress: homeAddress, settings: settings, kind: kind) else {
            return .init(route: .unavailable, baseURL: nil)
        }
        if settings.mode == .ask {
            switch consent {
            case nil: return .init(route: .ask, baseURL: nil)
            case .notNow: return .init(route: .unavailable, baseURL: nil)
            case .useTailscale: break
            }
        }
        return .init(route: .tailscale, baseURL: tailscale)
    }

    static func tailscaleEndpoint(homeAddress: String, settings: NativeAwaySettings, kind: NativeLocalProviderKind) -> String? {
        guard let address = settings.tailscaleAddress else { return nil }
        return try? canonicalTailscaleAddress(address, homeAddress: homeAddress, kind: kind)
    }

    static func canonicalTailscaleAddress(_ input: String, homeAddress: String, kind: NativeLocalProviderKind) throws -> String {
        guard input.utf16.count <= 500, !input.unicodeScalars.contains(where: {
            $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
        }), let home = URLComponents(string: homeAddress), let homeScheme = home.scheme else { throw NativeAwayAddressError.invalid }
        let trimmed = input.trimmingCharacters(in: .whitespaces)
        let raw = trimmed.contains("://") ? trimmed : "\(homeScheme)://\(trimmed)"
        guard !raw.contains("%"), !raw.contains("\\"), !raw.contains("?"), !raw.contains("#"),
              let schemeEnd = raw.range(of: "://"),
              let authority = raw[schemeEnd.upperBound...].split(separator: "/", omittingEmptySubsequences: false).first,
              !authority.hasSuffix(":"), var components = URLComponents(string: raw),
              let host = components.host?.lowercased(), isTailscaleHost(host),
              components.user == nil, components.password == nil else { throw NativeAwayAddressError.invalid }
        components.host = host.hasSuffix(".") ? String(host.dropLast()) : host
        if components.port == nil { components.port = home.port }
        if components.path.isEmpty || components.path == "/" { components.path = home.path }
        guard let inherited = components.string,
              let canonical = try? NativeModelEndpoint.canonicalBaseURL(inherited, kind: kind, allowTailscaleName: true) else { throw NativeAwayAddressError.invalid }
        return canonical
    }

    static func isTailscaleHost(_ host: String) -> Bool {
        let host = host.lowercased()
        if let octets = ipv4(host) { return octets[0] == 100 && (64...127).contains(octets[1]) }
        return validDNSHost(host, suffix: ".ts.net")
    }

    static func isLocalDNSHost(_ host: String) -> Bool { validDNSHost(host.lowercased(), suffix: ".local") }

    /// A numeric address in Tailscale's 100.64.0.0/10, or with `allowIPv6` its fd7a:115c:a1e0::/48.
    static func isTailscaleAddress(_ address: String, allowIPv6: Bool = false) -> Bool {
        if let octets = ipv4(address) { return octets[0] == 100 && (64...127).contains(octets[1]) }
        var bytes = in6_addr()
        guard allowIPv6, address.withCString({ inet_pton(AF_INET6, $0, &bytes) }) == 1 else { return false }
        return withUnsafeBytes(of: bytes) { Array($0.prefix(6)) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0] }
    }

    static func isHomeAddress(_ address: String) -> Bool {
        guard let rawHost = URLComponents(string: address)?.host?.lowercased() else { return false }
        let host = rawHost.replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "")
        if isLocalDNSHost(host) { return true }
        if let octets = ipv4(host) {
            return octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1])) ||
                (octets[0] == 192 && octets[1] == 168) || (octets[0] == 169 && octets[1] == 254)
        }
        var address = in6_addr()
        guard host.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else { return false }
        return withUnsafeBytes(of: address) { ($0[0] & 0xfe) == 0xfc || ($0[0] == 0xfe && ($0[1] & 0xc0) == 0x80) }
    }

    private static func ipv4(_ host: String) -> [Int]? {
        var address = in_addr()
        guard host.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else { return nil }
        let bytes = host.split(separator: ".").compactMap { Int($0) }
        return bytes.count == 4 ? bytes : nil
    }

    private static func validDNSHost(_ value: String, suffix: String) -> Bool {
        let host = value.hasSuffix(".") ? String(value.dropLast()) : value
        guard host.count <= 253, host.hasSuffix(suffix) else { return false }
        return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            let bytes = Array(label.utf8)
            let alphanumeric: (UInt8) -> Bool = { (97...122).contains($0) || (48...57).contains($0) }
            guard let first = bytes.first, let last = bytes.last, bytes.count <= 63,
                  alphanumeric(first), alphanumeric(last) else { return false }
            return bytes.allSatisfy { alphanumeric($0) || $0 == 45 }
        }
    }
}

struct NativeGatewayRecord: Equatable, Sendable {
    let mac: NativeGatewayMAC
    let interface: String
}

/// What the admission check reads about this Mac's network. Local tables only:
/// nothing here sends a packet, and Tailscale itself is never called or changed.
struct NativeNetworkObservation: Sendable {
    var gateway: @Sendable () -> NativeGatewayRecord?
    /// Interface name to its numeric addresses.
    var interfaces: @Sendable () -> [String: [String]]

    static let system = NativeNetworkObservation(gateway: { NativeGatewayMACSource.currentRecord() },
                                                 interfaces: { systemInterfaces() })

    /// This Mac's Tailscale addresses: 100.64.0.0/10 on a utun interface that also carries
    /// Tailscale's fd7a:115c:a1e0::/48 address. Other VPNs also use utun and may use 100.64.0.0/10,
    /// but not Tailscale's IPv6 prefix.
    static func tailscaleAddresses(_ interfaces: [String: [String]], allowIPv6: Bool = false) -> [String] {
        interfaces.filter { name, addresses in
            name.hasPrefix("utun") && name.count > 4 && name.dropFirst(4).allSatisfy { $0.isASCII && $0.isNumber } &&
                addresses.contains { NativeAwayRouting.isTailscaleAddress($0, allowIPv6: true) && $0.contains(":") }
        }
        .flatMap(\.value).filter { NativeAwayRouting.isTailscaleAddress($0, allowIPv6: allowIPv6) }
    }

    static func systemInterfaces() -> [String: [String]] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [:] }
        defer { freeifaddrs(list) }
        var result: [String: [String]] = [:]
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = entry.pointee.ifa_addr, entry.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let numeric = String(cString: host).split(separator: "%").first.map(String.init) ?? ""
            result[String(cString: entry.pointee.ifa_name), default: []].append(numeric)
        }
        return result
    }
}

/// The single admission rule for the native path. The bundled runtime applies the
/// same rule to chat in `src/mastra/native-away-transport.ts`.
enum NativeRouteAdmission {
    static func gate(_ route: NativeModelNetworkRoute, network: NativeNetworkObservation = .system) -> NativeRouteGate {
        { facts in
            let interfaces = network.interfaces()
            switch route.path {
            case .home:
                // The gateway is read again on every call, so a network change since the first check rejects.
                guard let saved = route.gatewayMAC, let gateway = network.gateway(),
                      gateway.mac.rawValue == saved else { return false }
                guard let facts else { return true }
                return interfaces[gateway.interface]?.contains(facts.local) == true
            case .tailscale:
                let mine = NativeNetworkObservation.tailscaleAddresses(interfaces, allowIPv6: true)
                guard !mine.isEmpty else { return false }
                guard let facts else { return true }
                return mine.contains(facts.local) && NativeAwayRouting.isTailscaleAddress(facts.remote, allowIPv6: true)
            }
        }
    }
}

/// Read the cached router identity and confirm it against the kernel's default route.
enum NativeGatewayMACSource {
    private struct Gateway: Equatable { let address: Data; let index: UInt16 }
    private struct Route { let flags: Int32; let index: UInt16; let addresses: [Int32: Data] }

    static func current() -> NativeGatewayMAC? { currentRecord()?.mac }

    static func currentRecord() -> NativeGatewayRecord? {
        guard let store = SCDynamicStoreCreate(nil, "Fusion gateway reader" as CFString, nil, nil) else { return nil }
        return currentRecord(routes: snapshot, interface: interfaceName) { key in
            SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any]
        }
    }

    static func currentRecord(routes: () -> Data?, interface: (UInt16) -> String?,
                              read: (String) -> [String: Any]?) -> NativeGatewayRecord? {
        guard let first = routes().flatMap(defaultGateway), let name = interface(first.index) else { return nil }
        let address = first.address.map(String.init).joined(separator: ".")
        func configdRecord() -> (service: UUID, mac: NativeGatewayMAC)? {
            guard let global = read("State:/Network/Global/IPv4"),
                  let service = global["PrimaryService"] as? String, let id = UUID(uuidString: service),
                  global["Router"] as? String == address,
                  let entry = read("State:/Network/Service/\(service)/IPv4"),
                  entry["Router"] as? String == address,
                  entry["ARPResolvedIPAddress"] as? String == address,
                  entry["InterfaceName"] as? String == name,
                  let value = entry["ARPResolvedHardwareAddress"] as? String,
                  let mac = NativeGatewayMAC(rawValue: value) else { return nil }
            return (id, mac)
        }
        guard let observed = configdRecord(), let repeated = configdRecord(),
              observed.service == repeated.service, observed.mac == repeated.mac,
              routes().flatMap(defaultGateway) == first, interface(first.index) == name else { return nil }
        return .init(mac: observed.mac, interface: name)
    }

    private static func interfaceName(_ index: UInt16) -> String? {
        var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE) + 1)
        guard if_indextoname(UInt32(index), &name) != nil else { return nil }
        return String(cString: name)
    }

    private static func defaultGateway(_ data: Data) -> Gateway? {
        guard let entries = parse(data) else { return nil }
        let defaults = entries.filter {
            $0.flags & (RTF_UP | RTF_GATEWAY) == (RTF_UP | RTF_GATEWAY) &&
                $0.flags & (RTF_IFSCOPE | RTF_REJECT | RTF_BLACKHOLE | RTF_HOST) == 0 &&
                ipv4Address($0.addresses[RTA_DST]) == Data(repeating: 0, count: 4) &&
                $0.addresses[RTA_NETMASK].map { $0.dropFirst(2).allSatisfy { $0 == 0 } } == true
        }
        guard defaults.count == 1, let address = ipv4Address(defaults[0].addresses[RTA_GATEWAY]) else { return nil }
        return Gateway(address: address, index: defaults[0].index)
    }

    private static func ipv4Address(_ data: Data?) -> Data? {
        guard let data, data.count >= 8, data[1] == UInt8(AF_INET) else { return nil }
        return data.subdata(in: 4..<8)
    }

    private static func snapshot() -> Data? {
        var mib = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_DUMP, 0]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0, size <= 1_048_576 else { return nil }
        var data = Data(count: size)
        let result = data.withUnsafeMutableBytes { sysctl(&mib, UInt32(mib.count), $0.baseAddress, &size, nil, 0) }
        guard result == 0, size <= data.count else { return nil }
        return Data(data.prefix(size))
    }

    private static func parse(_ data: Data) -> [Route]? {
        var routes: [Route] = []
        var offset = 0
        while offset < data.count {
            let headerSize = MemoryLayout<rt_msghdr>.size
            guard offset + headerSize <= data.count else { return nil }
            let header = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: rt_msghdr.self) }
            let end = offset + Int(header.rtm_msglen)
            guard header.rtm_version == RTM_VERSION, header.rtm_errno == 0,
                  Int(header.rtm_msglen) >= headerSize, end <= data.count else { return nil }
            var cursor = offset + headerSize
            var addresses: [Int32: Data] = [:]
            for bit in 0..<Int(RTAX_MAX) where header.rtm_addrs & (1 << bit) != 0 {
                guard cursor + 2 <= end else { return nil }
                let length = Int(data[cursor])
                let rounded = length == 0 ? 4 : (length + 3) & ~3
                guard cursor + rounded <= end else { return nil }
                addresses[1 << bit] = data.subdata(in: cursor..<(cursor + length))
                cursor += rounded
            }
            routes.append(Route(flags: header.rtm_flags, index: header.rtm_index, addresses: addresses))
            offset = end
        }
        return routes
    }
}
