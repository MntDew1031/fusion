#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import Foundation
import Network

/// A physical listener binds a current numeric address of exactly one selected
/// interface. Discovery cannot expand that scope or supply a host name.
@MainActor
enum NativeMacPeerSocketBinding {
#if DEBUG && !FUSION_RELEASE_BUILD
    case loopback
#endif
    case nearby(NWInterface)

    func parameters() throws -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        switch self {
#if DEBUG && !FUSION_RELEASE_BUILD
        case .loopback:
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
#endif
        case .nearby(let interface):
            guard interface.type == .wifi || interface.type == .wiredEthernet,
                  let address = Self.addresses(on: interface.name).sorted().first,
                  let ipv4 = IPv4Address(address) else { throw NativeMacPeerSocketError.invalidEndpoint }
            parameters.requiredInterface = interface
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(ipv4), port: .any)
        }
        return parameters
    }

    static func addresses(on interface: String) -> Set<String> {
        Set((NativeNetworkObservation.systemInterfaces()[interface] ?? []).filter { value in
            guard let ip = IPv4Address(value), let octet = ip.rawValue.first else { return false }
            return octet > 0 && octet < 224 && octet != 127
        })
    }

    func canDial(_ endpoint: NWEndpoint, nearbyService: String = NativeMacPeerNearbyDiscovery.serviceType) -> Bool {
        switch (self, endpoint) {
#if DEBUG && !FUSION_RELEASE_BUILD
        case (.loopback, .hostPort(let host, let port)):
            return host == "127.0.0.1" && port.rawValue != 0
#endif
        case (.nearby(let selected), .service(let name, let type, let domain, let interface)):
            return UUID(uuidString: name) != nil && type.lowercased() == nearbyService &&
                (domain.lowercased() == "local." || domain.lowercased() == "local") &&
                (interface == nil || interface == selected)
        default: return false
        }
    }

    func accepts(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch self {
#if DEBUG && !FUSION_RELEASE_BUILD
        case .loopback: return host == "127.0.0.1"
#endif
        case .nearby: return host != "127.0.0.1" && host != "::1"
        }
    }
}
#endif
