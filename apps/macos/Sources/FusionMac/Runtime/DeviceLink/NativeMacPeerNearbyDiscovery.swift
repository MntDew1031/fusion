#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import Foundation
import Network

/// Finds only the ephemeral service for one already paired Mac. A result is an
/// untrusted address hint; the peer session must authenticate its saved binder
/// before any chat frame is sent or accepted.
@MainActor
enum NativeMacPeerNearbyDiscovery {
    static let serviceType = "_fusion-peer._tcp"
    static let firstPairServiceType = "_fusion-pair._tcp"
    private static let localDomain = "local."

    struct Match: Sendable {
        let id: UUID
        let endpoint: NWEndpoint
        let slot: String?

        init(id: UUID, endpoint: NWEndpoint, slot: String? = nil) {
            self.id = id
            self.endpoint = endpoint
            self.slot = slot
        }
    }

    // Advertisements are ephemeral, so this is only a hint for the current process.
    final class Preference {
        var linkID: String?
        var advertisement: UUID?
    }

    enum Failure: Error, Equatable {
        case unavailable
        case timedOut
    }

    static func service(for id: UUID, slot: String? = nil) -> NWListener.Service {
        let name = id.uuidString.lowercased()
        var service = if let slot {
            NWListener.Service(name: name, type: firstPairServiceType, domain: localDomain, txtRecord: NWTXTRecord(["slot": slot]))
        } else {
            NWListener.Service(name: name, type: serviceType, domain: localDomain)
        }
        service.noAutoRename = true
        return service
    }

    static func endpoint(for id: UUID, on interface: NWInterface) async throws -> NWEndpoint {
        guard let match = try await browse(id: id, on: interface).first else { throw Failure.unavailable }
        return match.endpoint
    }

    /// Discovery hints grant no access. The saved-pair handshake identifies the peer.
    static func candidates(on interface: NWInterface) async throws -> [Match] {
        try await browse(id: nil, on: interface)
    }

    static func orderedCandidates(_ matches: [Match], preferred: UUID? = nil) -> [Match] {
        var distinct = Set<UUID>()
        return matches.sorted { left, right in
            if left.id != right.id {
                if left.id == preferred { return true }
                if right.id == preferred { return false }
            }
            return left.id.uuidString < right.id.uuidString
        }.filter { distinct.insert($0.id).inserted }
    }

    static func trySavedOffers<T: Sendable>(_ matches: [Match], preferred: UUID? = nil,
        budget: Duration = .seconds(8), perOffer: Duration = .seconds(1),
        isCurrent: @MainActor () -> Bool,
        attempt: @escaping @MainActor @Sendable (Match) async throws -> T
    ) async throws -> (Match, T) {
        let deadline = ContinuousClock.now + budget
        for match in orderedCandidates(matches, preferred: preferred) {
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { throw Failure.timedOut }
            do {
                let value = try await withThrowingTaskGroup(of: T.self) { tasks in
                    tasks.addTask { try await attempt(match) }
                    tasks.addTask {
                        try await Task.sleep(for: min(perOffer, remaining))
                        throw Failure.timedOut
                    }
                    defer { tasks.cancelAll() }
                    guard let result = try await tasks.next() else { throw Failure.unavailable }
                    return result
                }
                return (match, value)
            } catch {
                try Task.checkCancellation()
                guard isCurrent() else { throw CancellationError() }
            }
        }
        throw Failure.unavailable
    }

    static func firstPairOffers(on interface: NWInterface, slot: String) async throws -> [Match] {
        try await browse(id: nil, on: interface, slot: slot)
    }

    private static func browse(id: UUID?, on interface: NWInterface, slot: String? = nil) async throws -> [Match] {
        try Task.checkCancellation()
        let browse = Browse(id: id, interface: interface, slot: slot)
        let results = try await browse.resolve()
        try Task.checkCancellation()
        return results
    }

    @MainActor
    private final class Browse {
        private let id: UUID?
        private let interface: NWInterface
        private let browser: NWBrowser
        private let serviceType: String
        private let matchingSlot: String?
        private let queue = DispatchQueue(label: "fusion.mac-peer.nearby-discovery", qos: .utility)
        private var continuation: CheckedContinuation<[Match], Error>?
        private var collection: Task<Void, Never>?
        private var matches: [Match] = []
        private var deadline: Task<Void, Never>?

        init(id: UUID?, interface: NWInterface, slot: String?) {
            self.id = id
            self.interface = interface
            matchingSlot = slot
            let type = slot != nil ? NativeMacPeerNearbyDiscovery.firstPairServiceType : NativeMacPeerNearbyDiscovery.serviceType
            serviceType = type
            let parameters = NWParameters.tcp
            parameters.requiredInterface = interface
            let domain = NativeMacPeerNearbyDiscovery.localDomain
            browser = NWBrowser(for: slot != nil ? .bonjourWithTXTRecord(type: type, domain: domain)
                                : .bonjour(type: type, domain: domain), using: parameters)
        }

        func resolve() async throws -> [Match] {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    self.continuation = continuation
                    browser.stateUpdateHandler = { [weak self] state in
                        Task { @MainActor [weak self] in self?.stateChanged(state) }
                    }
                    browser.browseResultsChangedHandler = { [weak self] results, _ in
                        Task { @MainActor [weak self] in self?.resultsChanged(results) }
                    }
                    deadline = Task { @MainActor [weak self] in
                        do { try await Task.sleep(for: .seconds(4)) }
                        catch { return }
                        self?.finish(.failure(NativeMacPeerNearbyDiscovery.Failure.timedOut))
                    }
                    browser.start(queue: queue)
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.finish(.failure(CancellationError())) }
            }
        }

        private func stateChanged(_ state: NWBrowser.State) {
            switch state {
            case .failed:
                finish(.failure(NativeMacPeerNearbyDiscovery.Failure.unavailable))
            case .cancelled:
                finish(.failure(NativeMacPeerNearbyDiscovery.Failure.unavailable))
            case .setup, .ready, .waiting:
                break
            @unknown default:
                finish(.failure(NativeMacPeerNearbyDiscovery.Failure.unavailable))
            }
        }

        private func resultsChanged(_ results: Set<NWBrowser.Result>) {
            matches = results.compactMap { result in
                guard result.interfaces.contains(interface),
                      case .service(let name, let type, let domain, let endpointInterface) = result.endpoint,
                      let found = UUID(uuidString: name), id == nil || id == found,
                      type.lowercased() == serviceType,
                      Self.isLocalDomain(domain),
                      endpointInterface == nil || endpointInterface == interface else { return nil }
                let slot: String?
                if case .bonjour(let record) = result.metadata { slot = record["slot"] } else { slot = nil }
                guard matchingSlot == nil || slot == matchingSlot else { return nil }
                return Match(id: found, endpoint: result.endpoint, slot: slot)
            }
            guard !matches.isEmpty else { return }
            if id != nil { finish(.success(Array(matches.prefix(1)))); return }
            guard collection == nil else { return }
            collection = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
                guard let self else { return }
                self.collection = nil
                let candidates = NativeMacPeerNearbyDiscovery.orderedCandidates(self.matches)
                if !candidates.isEmpty { self.finish(.success(candidates)) }
            }
        }

        private static func isLocalDomain(_ domain: String) -> Bool {
            let value = domain.lowercased()
            return value == "local" || value == NativeMacPeerNearbyDiscovery.localDomain
        }

        private func finish(_ result: Result<[Match], Error>) {
            guard let continuation else { return }
            self.continuation = nil
            deadline?.cancel()
            deadline = nil
            collection?.cancel()
            collection = nil
            browser.stateUpdateHandler = nil
            browser.browseResultsChangedHandler = nil
            browser.cancel()
            continuation.resume(with: result)
        }
    }
}
#endif
