import AppKit
import Foundation
import Network
import Observation

/// Stores only network identifiers and route preferences. Existing model and proof
/// blobs, and their endpoint-bound Keychain records, remain independently owned.
@MainActor @Observable final class NativeAwayRouteState {
    private struct Alternate: Codable {
        let homeAddress: String
        let settings: NativeAwaySettings
    }

    private struct Saved: Codable {
        var location: NativeNetworkLocation?
        var homes: [NativeHomeNetwork] = []
        var providers: [String: Alternate] = [:]
    }

    private static let legacyKey = "nativeModelAwayRoutes.v1"
    private let storageKey: String
    private var saved = Saved()
    private var unreadable = false
    @ObservationIgnored private var observesHomeStatus = false
    private var consent: [NativeLocalProviderKind: NativeAwayConsent] = [:]
    private var namedConsent: [UUID: NamedConsent] = [:]
    private(set) var gateway: NativeGatewayMAC?
    private(set) var tailscaleConnected = true
    @ObservationIgnored private let readTailscale: @MainActor () -> Bool
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let readGateway: @MainActor () -> NativeGatewayMAC?
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var wake: NSObjectProtocol?
    @ObservationIgnored var onRouteChange: (() -> Void)?

    private struct NamedConsent {
        let home: String
        let settings: NativeAwaySettings
        let answer: NativeAwayConsent
    }

    init(defaults: UserDefaults? = nil, observeNetwork: Bool = false, namedStorage: Bool = false,
         readGateway: @escaping @MainActor () -> NativeGatewayMAC? = { NativeGatewayMACSource.current() },
         readTailscale: @escaping @MainActor () -> Bool = {
             !NativeNetworkObservation.tailscaleAddresses(NativeNetworkObservation.systemInterfaces()).isEmpty
         }) {
        self.defaults = defaults
        storageKey = namedStorage ? "nativeModelAwayRoutes.v2" : Self.legacyKey
        self.readGateway = readGateway
        self.readTailscale = readTailscale
        if let raw = defaults?.object(forKey: storageKey) ?? defaults?.object(forKey: Self.legacyKey) {
            if let data = raw as? Data, data.count <= 16_384,
               let decoded = try? JSONDecoder().decode(Saved.self, from: data),
               decoded.homes.count <= 16, decoded.providers.count <= 4 {
                saved = decoded
            } else { unreadable = true }
        }
        refresh()
        if observeNetwork {
            let monitor = NWPathMonitor()
            self.monitor = monitor
            monitor.pathUpdateHandler = { [weak self] _ in
                Task { @MainActor [weak self] in self?.refresh(networkChanged: true) }
            }
            monitor.start(queue: DispatchQueue(label: "com.obsidian-raven.fusion.model-network"))
            wake = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.refresh(networkChanged: true) }
            }
        }
    }

    deinit {
        monitor?.cancel()
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
    }

    var homes: [NativeHomeNetwork] { saved.homes }
    var location: NativeNetworkLocation { saved.location ?? .automatic }
    var isManaged: Bool { unreadable || location != .automatic || !saved.homes.isEmpty }

    func selectLocation(_ location: NativeNetworkLocation) throws {
        guard self.location != location else { return }
        var next = saved
        next.location = location
        try commit(next)
        refresh(networkChanged: true)
        onRouteChange?()
    }

    func settings(_ connection: NativeModelConnection) -> NativeAwaySettings {
        guard let alternate = saved.providers[connection.kind.rawValue],
              alternate.homeAddress == connection.baseURL else { return .init() }
        return alternate.settings
    }

    var homeStatus: String {
        guard let gateway else { return "Current network: Fusion can't read this router" }
        guard let home = homes.first(where: { $0.gatewayMAC == gateway }) else {
            return "Current network: not a saved home"
        }
        return "Current network: recognised as \(home.label)"
    }

    func refreshHomeStatus() {
        observesHomeStatus = true
        refresh()
    }

    func refresh(networkChanged: Bool = false) {
        let current = isManaged || observesHomeStatus ? readGateway() : nil
        let tailscale = isManaged ? readTailscale() : true
        let changed = current != gateway || tailscale != tailscaleConnected
        let dropsConsent = (networkChanged || current != gateway) && (!consent.isEmpty || !namedConsent.isEmpty)
        if dropsConsent {
            consent.removeAll()
            namedConsent.removeAll()
        }
        if current != gateway { gateway = current }
        if tailscale != tailscaleConnected { tailscaleConnected = tailscale }
        if changed || dropsConsent { onRouteChange?() }
    }

    func decision(_ connection: NativeModelConnection) -> NativeAwayRouteDecision {
        if unreadable && NativeAwayRouting.isHomeAddress(connection.baseURL) {
            return .init(route: .unavailable, baseURL: nil)
        }
        let decision = NativeAwayRouting.decision(homeAddress: connection.baseURL,
            settings: settings(connection), savedHomes: homes, gatewayMAC: gateway,
            consent: consent[connection.kind], kind: connection.kind, location: location)
        // Tailscale off: no utun interface carries a 100.64.0.0/10 address, so nothing may be sent.
        return decision.route == .tailscale && !tailscaleConnected ? .init(route: .tailscaleDown, baseURL: nil) : decision
    }

    func decision(_ record: NativeNamedModelConnection) -> NativeAwayRouteDecision {
        if unreadable && NativeAwayRouting.isHomeAddress(record.baseURL) {
            return .init(route: .unavailable, baseURL: nil)
        }
        let settings = record.awaySettings ?? .init()
        let checked = namedConsent[record.id]
        let approved = checked?.home == record.baseURL && checked?.settings == settings ? checked?.answer : nil
        let kind = record.exactLegacyKind ?? (record.type == .ollama ? .ollama : .custom)
        let decision = NativeAwayRouting.decision(homeAddress: record.baseURL, settings: settings, savedHomes: homes,
            gatewayMAC: gateway, consent: approved, kind: kind, location: location)
        return decision.route == .tailscale && !tailscaleConnected ? .init(route: .tailscaleDown, baseURL: nil) : decision
    }

    func answer(_ record: NativeNamedModelConnection, with answer: NativeAwayConsent) {
        refresh()
        guard decision(record).route == .ask else { return }
        namedConsent[record.id] = .init(home: record.baseURL, settings: record.awaySettings ?? .init(), answer: answer)
        onRouteChange?()
    }

    func saveSettings(_ connection: NativeModelConnection, settings: NativeAwaySettings) throws {
        var next = saved
        next.providers[connection.kind.rawValue] = .init(homeAddress: connection.baseURL, settings: settings)
        try commit(next)
        consent.removeValue(forKey: connection.kind)
        onRouteChange?()
    }

    func answer(_ connection: NativeModelConnection, with answer: NativeAwayConsent) {
        refresh()
        guard decision(connection).route == .ask else { return }
        consent[connection.kind] = answer
        onRouteChange?()
    }

    func saveHome(label: String) throws {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...32).contains(name.count), name.utf8.count <= 128,
              !name.unicodeScalars.contains(where: { [.control, .format].contains($0.properties.generalCategory) })
        else { throw NativeAwayStateError.invalidLabel }
        refreshHomeStatus()
        guard let gateway else { throw NativeAwayStateError.missingGateway }
        var next = saved
        if let index = next.homes.firstIndex(where: { $0.gatewayMAC == gateway }) {
            next.homes[index].label = name
        } else {
            guard next.homes.count < 16 else { throw NativeAwayStateError.tooManyHomes }
            next.homes.append(.init(label: name, gatewayMAC: gateway))
        }
        try commit(next)
        refresh(networkChanged: true)
        onRouteChange?()
    }

    func removeHome(_ id: UUID) throws {
        var next = saved
        next.homes.removeAll { $0.id == id }
        try commit(next)
        refresh(networkChanged: true)
        onRouteChange?()
    }

    private func commit(_ next: Saved) throws {
        guard !unreadable else { throw NativeModelConnectionError.preferencesUnavailable }
        let bytes = try JSONEncoder().encode(next)
        guard bytes.count <= 16_384 else { throw NativeModelConnectionError.preferencesUnavailable }
        defaults?.set(bytes, forKey: storageKey)
        saved = next
    }
}

enum NativeAwayStateError: Error, LocalizedError {
    case invalidLabel, missingGateway, tooManyHomes, missingTailscaleAddress, homeNetworkRequired, unavailable, verifyAtHome, catalogUnavailable, tailscaleDisconnected, localNameNeedsHome
    var errorDescription: String? {
        switch self {
        case .invalidLabel: "Enter a home network label of up to 32 characters."
        case .missingGateway: "Fusion can't read this router. Connect at home and try again."
        case .tooManyHomes: "Remove a saved home before adding another."
        case .missingTailscaleAddress: "Save a Tailscale address before choosing Away."
        case .homeNetworkRequired: "Save your home network before using the Home override."
        case .unavailable: "The selected network path is unavailable for this connection."
        case .localNameNeedsHome: "Press This is my home network in Providers and models before using a .local address."
        case .tailscaleDisconnected: "Tailscale isn't connected. Turn on Tailscale on this Mac, then try again."
        case .catalogUnavailable: "Model discovery is unavailable on this route. Enter the model name manually."
        case .verifyAtHome: "Verify this home address while connected to a saved home network."
        }
    }
}
