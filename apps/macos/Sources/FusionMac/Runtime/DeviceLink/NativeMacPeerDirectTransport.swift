#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import Foundation
import Network

/// Selects how a consent attempt opens its disposable socket. No interface is
/// selected implicitly, and a fixture still binds only the literal loopback.
@MainActor
struct NativeMacPeerDirectTransport {
    let binding: NativeMacPeerSocketBinding
    private let resolve: @MainActor (UUID, NWInterface) async throws -> NWEndpoint
#if DEBUG && !FUSION_RELEASE_BUILD
    private var fixtureDirectAvailable: @MainActor () -> Bool = { true }
    private var fixtureOffers: (@MainActor () -> [NativeMacPeerNearbyDiscovery.Match])?
    private var publishFixtureOffer: (@MainActor (NativeMacPeerNearbyDiscovery.Match) -> Void)?

    static let loopback = Self(binding: .loopback, resolve: { _, _ in
        throw NativeMacPeerSocketError.invalidEndpoint
    })

#endif
    static func nearby(on interface: NWInterface) -> Self {
        Self(binding: .nearby(interface), resolve: { id, interface in
            try await NativeMacPeerNearbyDiscovery.endpoint(for: id, on: interface)
        })
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    static func loopbackFirstPair(offers: @escaping @MainActor () -> [NativeMacPeerNearbyDiscovery.Match],
                                  publish: @escaping @MainActor (NativeMacPeerNearbyDiscovery.Match) -> Void,
                                  directAvailable: @escaping @MainActor () -> Bool = { true }) -> Self {
        var transport = Self.loopback
        transport.fixtureOffers = offers
        transport.publishFixtureOffer = publish
        transport.fixtureDirectAvailable = directAvailable
        return transport
    }

#endif
    func firstPairOffers(matching slot: String) async throws -> [NativeMacPeerNearbyDiscovery.Match] {
        switch binding {
#if DEBUG && !FUSION_RELEASE_BUILD
        case .loopback: return fixtureOffers?() ?? []
#endif
        case .nearby(let interface): return try await NativeMacPeerNearbyDiscovery.firstPairOffers(on: interface, slot: slot)
        }
    }

    func connect(to offer: NativeMacPeerNearbyDiscovery.Match) async throws -> NativeMacPeerSocket {
        try await NativeMacPeerSocket.connect(to: offer.endpoint, using: binding,
                                              nearbyService: NativeMacPeerNearbyDiscovery.firstPairServiceType)
    }

    func listen(advertisement id: UUID = UUID(), slot: String? = nil) async throws -> (listener: NativeMacPeerListener, address: NativeMacPeerDirectSignal.Address) {
        switch binding {
#if DEBUG && !FUSION_RELEASE_BUILD
        case .loopback:
            guard slot != nil || fixtureDirectAvailable() else { throw NativeMacPeerSocketError.invalidEndpoint }
            let listener = try await NativeMacPeerListener.start()
            if let slot, let port = NWEndpoint.Port(rawValue: listener.port) {
                publishFixtureOffer?(.init(id: id, endpoint: .hostPort(host: "127.0.0.1", port: port), slot: slot))
            }
            return (listener, .init(port: listener.port))
#endif
        case .nearby:
            let listener = try await NativeMacPeerListener.start(using: binding,
                advertising: NativeMacPeerNearbyDiscovery.service(for: id, slot: slot))
            return (listener, .init(advertisement: id, port: listener.port))
        }
    }

    func connect(to address: NativeMacPeerDirectSignal.Address) async throws -> NativeMacPeerSocket {
        switch binding {
#if DEBUG && !FUSION_RELEASE_BUILD
        case .loopback:
            guard address.isLoopback, fixtureDirectAvailable() else { throw NativeMacPeerSocketError.invalidEndpoint }
            return try await NativeMacPeerSocket.connect(port: address.port)
#endif
        case .nearby(let interface):
            guard address.isNearby, let id = address.advertisement else { throw NativeMacPeerSocketError.invalidEndpoint }
            let endpoint = try await resolve(id, interface)
            try Task.checkCancellation()
            return try await NativeMacPeerSocket.connect(to: endpoint, using: binding)
        }
    }

    func accepts(_ address: NativeMacPeerDirectSignal.Address) -> Bool {
        switch binding {
#if DEBUG && !FUSION_RELEASE_BUILD
        case .loopback: return address.isLoopback
#endif
        case .nearby: return address.isNearby
        }
    }
}
#endif
