import CryptoKit
import Foundation
import Observation
import OSLog

/// A one-shot, revocable fence for a reserved Local Worker start, never a cleanup owner.
final class NativeModelLocalWorkerAdmission: @unchecked Sendable {
    private enum State { case pending, admitted, withdrawn }
    private let lock = NSLock()
    private var state = State.pending

    func claim() -> Bool {
        lock.withLock {
            guard state == .pending else { return false }
            state = .admitted
            return true
        }
    }

    fileprivate func withdraw() {
        lock.withLock { if state == .pending { state = .withdrawn } }
    }
}

/// An atomic, ephemeral capture of one selected connection and the credential
/// configuration that belongs to it. Its initializer is file-private, so only
/// `NativeModelConnectionStore` can mint this value; Local Worker preparation
/// cannot combine a stale advertised route with a separately captured API key.
struct NativeModelRunConfigurationSnapshot: Sendable {
    let revision: UUID
    let connection: NativeModelConnection
    let configuration: NativeModelConfiguration
    /// A marker-verified observation authenticated for this exact route and credential.
    let liveContextProof: NativeModelContextLiveProof?
    let localWorkerAdmission: NativeModelLocalWorkerAdmission?

    fileprivate init(
        revision: UUID,
        connection: NativeModelConnection,
        configuration: NativeModelConfiguration,
        liveContextProof: NativeModelContextLiveProof?,
        localWorkerAdmission: NativeModelLocalWorkerAdmission? = nil
    ) {
        self.revision = revision
        self.connection = connection
        self.configuration = configuration
        self.liveContextProof = liveContextProof
        self.localWorkerAdmission = localWorkerAdmission
    }
}

/// A short-lived, process-local admission fence for a Local Worker start.
///
/// The reservation keeps the exact snapshot stable only until the native
/// runtime has either started or declined it. It does not survive the run,
/// persist credentials, or grant any project/tool authority. Its purpose is
/// to prevent a capacity recheck or connection change from withdrawing the
/// live proof after the worker captured its model snapshot but before native
/// runtime admission finishes.
struct NativeModelLocalWorkerRunReservation: Sendable {
    let snapshot: NativeModelRunConfigurationSnapshot
    fileprivate let id: UUID

    fileprivate init(id: UUID, snapshot: NativeModelRunConfigurationSnapshot) {
        self.id = id
        self.snapshot = snapshot
    }
}

/// Process-local witness minted only from the latest successful catalog result for
/// one exact canonical route and row. Its fileprivate initializer prevents a raw
/// saved integer or unrelated module caller from manufacturing advertised authority.
struct NativeVerifiedModelContextAdvertisement: Equatable, Sendable {
    let kind: NativeLocalProviderKind
    let baseURL: String
    let modelID: String
    let limit: Int
    fileprivate let credentialFingerprint: Data

    fileprivate init(kind: NativeLocalProviderKind, baseURL: String, modelID: String,
                     limit: Int, credentialFingerprint: Data) {
        self.kind = kind
        self.baseURL = baseURL
        self.modelID = modelID
        self.limit = limit
        self.credentialFingerprint = credentialFingerprint
    }
}

@MainActor protocol NativeModelPreferences {
    func read() throws -> Data?
    func write(_ value: Data) throws
}
@MainActor struct UserDefaultsNativeModelPreferences: NativeModelPreferences {
    static let key = "nativeModelConnections.v1"
    let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    func read() throws -> Data? {
        guard let value = defaults.object(forKey: Self.key) else { return nil }
        guard let data = value as? Data else { throw NativeModelConnectionError.preferencesUnavailable }
        return data
    }
    func write(_ value: Data) { defaults.set(value, forKey: Self.key) }
}

@MainActor @Observable final class NativeModelConnectionStore {
    private static let routeLog = Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "ModelRoute")
    private let away: NativeAwayRouteState
    private let network: NativeNetworkObservation
    private(set) var isLoaded = false
    /// A configured default is available for development, but does not mean
    /// this profile has saved a model during onboarding.
    private(set) var hasSavedModelConnection = false
    private(set) var selectedKind: NativeLocalProviderKind = .ollama
    private(set) var connections: [NativeModelConnection] = [.developerDefault]
    private(set) var errorMessage: String?
    private var configurationRevision = UUID()
    /// Presentation freshness only; no credential or request-budget authority.
    private var catalogRouteRevisions: [NativeLocalProviderKind: UUID] = [:]
    @ObservationIgnored private var catalogProviders: [NativeLocalProviderKind: NativeLocalModelProvider] = [:]
    func catalogRouteID(for kind: NativeLocalProviderKind) -> UUID? { catalogRouteRevisions[kind] }

    private func refreshCatalogRoutes() {
        for connection in connections where catalogRouteRevisions[connection.kind] != nil {
            let kind = connection.kind
            let active = catalogProvider(connection)
            guard catalogProviders[kind] != active else { continue }
            catalogProviders[kind] = active
            catalogRouteRevisions[kind] = UUID()
            discoveryRevisions[kind] = nil
            verifiedAdvertisements = verifiedAdvertisements.filter { $0.key.kind != kind }
            verifiedLiveProofs = verifiedLiveProofs.filter { !($0.key.kind == kind && $0.key.viaTailscale) }
            liveProofAttempts = liveProofAttempts.filter { !($0.key.kind == kind && $0.key.viaTailscale) }
            liveProofStateRevision = UUID()
        }
    }

    private func catalogProvider(_ connection: NativeModelConnection) -> NativeLocalModelProvider? {
        let catalog = NativeModelConnection(kind: connection.kind, baseURL: connection.baseURL, modelID: "catalog")
        guard let provider = try? networkProvider(catalog, permitsFallback: false, refreshNetwork: false) else { return nil }
        if provider.networkRoute?.path == .home, provider.networkRoute?.gatewayMAC != away.gateway?.rawValue { return nil }
        return provider
    }

    func activeProvider(for connection: NativeModelConnection) -> NativeLocalModelProvider? {
        guard connections.contains(where: { $0.kind == connection.kind && $0.baseURL == connection.baseURL }) else { return nil }
        return try? networkProvider(connection, permitsFallback: false, refreshNetwork: false)
    }
    @ObservationIgnored private var keys: [NativeLocalProviderKind: String] = [:]
    private(set) var pendingCredentials: Set<NativeLocalProviderKind> = []
    private(set) var keyFailures: Set<NativeLocalProviderKind> = []
    @ObservationIgnored private var changing = false
    @ObservationIgnored private var preferencesFailed = false
    var hasUnavailablePreferences: Bool { preferencesFailed }
    @ObservationIgnored private let preferences: any NativeModelPreferences
    @ObservationIgnored private let vault: any NativeModelCredentialVault
    @ObservationIgnored private let admitConnection: @Sendable (NativeLocalProviderKind, String) throws -> Void
    @ObservationIgnored private let catalog: any NativeModelCatalog
    @ObservationIgnored private let contextProbe: any NativeModelContextProbing
    @ObservationIgnored private let proofPreferences: any NativeModelPreferences
    @ObservationIgnored private let proofBindings: any NativeContextProofBindingVault
    @ObservationIgnored private var persistedContextProof: NativePersistedContextProof?
    @ObservationIgnored private var discoveryRevisions: [NativeLocalProviderKind: UUID] = [:]
    @ObservationIgnored private var verifiedAdvertisements: [AdvertisementScope: NativeVerifiedModelContextAdvertisement] = [:]
    @ObservationIgnored private var verifiedLiveProofs: [LiveProofScope: NativeModelContextLiveProof] = [:]
    /// An opaque invalidation token for presentation that derives the current
    /// Qwen budget. The proof's credential binding remains ignored by
    /// Observation; this token only causes a view to ask for the safe derived
    /// budget again after a proof is added, withdrawn, or invalidated.
    private var liveProofStateRevision = UUID()
    /// A fresh capacity check immediately withdraws any earlier proof for its
    /// exact scope. The attempt identifier prevents an older in-flight success
    /// from restoring authority after a newer check failed or was superseded.
    @ObservationIgnored private var liveProofAttempts: [LiveProofScope: UUID] = [:]
    /// One worker-start admission temporarily fences changes that could alter
    /// its route, credential, or live context proof. The reservation is always
    /// released before the model stream is allowed to outlive `prepareAndStart`.
    @ObservationIgnored private var localWorkerReservations: [UUID: (scope: LiveProofScope, admission: NativeModelLocalWorkerAdmission)] = [:]

    private struct AdvertisementScope: Hashable {
        let kind: NativeLocalProviderKind
        let baseURL: String
        let modelID: String
    }

    /// Credential fingerprints are strictly ephemeral; durable records use a Keychain binding.
    private typealias LiveProofScope = NativeModelContextProofScope

    private struct Saved: Codable {
        let version: Int
        let selectedKind: NativeLocalProviderKind
        let connections: [NativeModelConnection]
    }
    init(preferences: (any NativeModelPreferences)? = nil,
         vault: (any NativeModelCredentialVault)? = nil,
         catalog: any NativeModelCatalog = NativeModelCatalogClient(),
         contextProbe: any NativeModelContextProbing = NativeModelContextProbe(),
         proofPreferences: (any NativeModelPreferences)? = nil,
         proofBindings: (any NativeContextProofBindingVault)? = nil,
         away: NativeAwayRouteState? = nil,
         network: NativeNetworkObservation = .system,
         initialConnections: [NativeModelConnection] = [.developerDefault],
         admitConnection: @escaping @Sendable (NativeLocalProviderKind, String) throws -> Void = { _, _ in }) {
        self.admitConnection = admitConnection
        self.connections = initialConnections
        self.selectedKind = initialConnections.first?.kind ?? .custom
        self.network = network
        self.preferences = preferences ?? UserDefaultsNativeModelPreferences()
        self.vault = vault ?? KeychainNativeModelCredentialVault()
        self.catalog = catalog; self.contextProbe = contextProbe
        // Injected stores remain isolated unless their proof dependencies are explicitly shared.
        let systemPersistence = preferences == nil && vault == nil
        self.away = away ?? NativeAwayRouteState(defaults: systemPersistence ? .standard : nil, observeNetwork: systemPersistence)
        if let proofPreferences { self.proofPreferences = proofPreferences }
        else if systemPersistence { self.proofPreferences = UserDefaultsNativeContextProofPreferences() }
        else { self.proofPreferences = EphemeralNativeContextProofPreferences() }
        if let proofBindings { self.proofBindings = proofBindings }
        else if systemPersistence { self.proofBindings = KeychainNativeContextProofBindingVault() }
        else { self.proofBindings = EphemeralNativeContextProofBindingVault() }
        self.away.onRouteChange = { [weak self] in self?.refreshCatalogRoutes() }
    }
    var networkLocation: NativeNetworkLocation { away.location }
    var canForceAway: Bool {
        connections.contains { connection in
            NativeAwayRouting.isHomeAddress(connection.baseURL) &&
                NativeAwayRouting.tailscaleEndpoint(homeAddress: connection.baseURL,
                    settings: away.settings(connection), kind: connection.kind) != nil
        }
    }

    func selectNetworkLocation(_ location: NativeNetworkLocation) throws {
        guard location != .away || canForceAway else { throw NativeAwayStateError.missingTailscaleAddress }
        try away.selectLocation(location)
    }
    var isOnSavedHomeNetwork: Bool { away.homes.contains { $0.gatewayMAC == away.gateway } }
    var homeNetworks: [NativeHomeNetwork] { away.homes }
    var homeNetworkStatus: String { away.homeStatus }

    func refreshHomeNetworkStatus() { away.refreshHomeStatus() }

    func awaySettings(for kind: NativeLocalProviderKind) -> NativeAwaySettings {
        connections.first(where: { $0.kind == kind }).map(away.settings) ?? .init()
    }

    func saveAwaySettings(for kind: NativeLocalProviderKind, address: String, mode: NativeAwayMode) throws {
        guard let connection = connections.first(where: { $0.kind == kind }),
              NativeAwayRouting.isHomeAddress(connection.baseURL) else { throw NativeModelConnectionError.notConfigured }
        let canonical = address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil
            : try NativeAwayRouting.canonicalTailscaleAddress(address, homeAddress: connection.baseURL, kind: kind)
        try away.saveSettings(connection, settings: .init(tailscaleAddress: canonical, mode: mode))
    }

    func saveCurrentHome(label: String) throws { try away.saveHome(label: label) }

    func removeHome(id: UUID) {
        do { try away.removeHome(id) } catch { errorMessage = error.localizedDescription }
    }

    func awayDecision(for kind: NativeLocalProviderKind) -> NativeAwayRouteDecision {
        guard let connection = connections.first(where: { $0.kind == kind }) else {
            return .init(route: .unavailable, baseURL: nil)
        }
        return away.decision(connection)
    }

    func answerAwayPrompt(for kind: NativeLocalProviderKind, consent: NativeAwayConsent) {
        guard let connection = connections.first(where: { $0.kind == kind }) else { return }
        away.answer(connection, with: consent)
    }

    private func networkProvider(_ connection: NativeModelConnection, permitsFallback: Bool,
                                 refreshNetwork: Bool = true) throws -> NativeLocalModelProvider {
        try admitConnection(connection.kind, connection.baseURL)
        // A .local name is resolved by multicast DNS, which anyone on the network can answer,
        // so it is usable only on a checked home route.
        if !away.isManaged, let host = URLComponents(string: connection.baseURL)?.host,
           NativeAwayRouting.isLocalDNSHost(host) { throw NativeAwayStateError.localNameNeedsHome }
        guard away.isManaged, NativeAwayRouting.isHomeAddress(connection.baseURL) else { return connection.provider }
        if refreshNetwork { away.refresh() }
        let decision = away.decision(connection)
        guard let baseURL = decision.baseURL else {
            if refreshNetwork { Self.routeLog.info("Local provider path: unavailable") }
            throw decision.route == .tailscaleDown ? NativeAwayStateError.tailscaleDisconnected : .unavailable
        }
        let policy: NativeModelNetworkRoute
        switch decision.route {
        case .home:
            let gateway: NativeGatewayMAC
            if away.location == .home {
                // Selecting a destination does not authorise the current LAN. The
                // socket still has to match a saved home before sending any bytes.
                guard let savedHome = away.homes.first(where: { $0.gatewayMAC == away.gateway }) ?? away.homes.first else {
                    throw NativeAwayStateError.homeNetworkRequired
                }
                gateway = savedHome.gatewayMAC
            } else {
                guard let current = away.gateway else { throw NativeAwayStateError.unavailable }
                gateway = current
            }
            let settings = away.settings(connection)
            let fallback = permitsFallback && away.location == .automatic && settings.mode == .automatic
                ? NativeAwayRouting.tailscaleEndpoint(homeAddress: connection.baseURL, settings: settings,
                                                      kind: connection.kind) : nil
            policy = .init(path: .home, gatewayMAC: gateway.rawValue, fallbackBaseURL: fallback)
        case .tailscale:
            policy = .init(path: .tailscale)
        case .ask, .unavailable, .tailscaleDown:
            throw NativeAwayStateError.unavailable
        }
        if refreshNetwork { Self.routeLog.info("Local provider path: \(policy.path.rawValue, privacy: .public)") }
        return .init(kind: connection.kind, providerId: connection.kind.rawValue, modelId: connection.modelID,
                     baseUrl: baseURL, networkRoute: policy)
    }

    func load() async {
        guard !isLoaded, !changing else { return }
        do {
            if let data = try preferences.read() {
                guard data.count <= 16_384 else { throw NativeModelConnectionError.preferencesUnavailable }
                let saved = try JSONDecoder().decode(Saved.self, from: data)
                guard saved.version == 1, (1...NativeLocalProviderKind.localCases.count).contains(saved.connections.count),
                      Set(saved.connections.map(\.kind)).count == saved.connections.count,
                      saved.connections.contains(where: { $0.kind == saved.selectedKind }) else {
                    throw NativeModelConnectionError.preferencesUnavailable
                }
                for c in saved.connections {
                    try admitConnection(c.kind, c.baseURL)
                    guard NativeModelEndpoint.validModelID(c.modelID),
                          try NativeModelEndpoint.canonicalBaseURL(c.baseURL, kind: c.kind) == c.baseURL else {
                        throw NativeModelConnectionError.preferencesUnavailable
                    }
                }
                connections = saved.connections; selectedKind = saved.selectedKind
                hasSavedModelConnection = true
            }
        } catch { preferencesFailed = true; errorMessage = NativeModelConnectionError.preferencesUnavailable.localizedDescription }
        if !preferencesFailed {
            do {
                if let data = try proofPreferences.read() {
                    guard data.count <= 8_192 else { throw NativeModelConnectionError.preferencesUnavailable }
                    let saved = try JSONDecoder().decode(NativeSavedContextProof.self, from: data)
                    guard saved.version == 1 else { throw NativeModelConnectionError.preferencesUnavailable }
                    persistedContextProof = saved.proof
                }
            } catch { errorMessage = "Saved context verification could not be loaded. Chat uses its conservative budget." }
        }
        // Metadata and subscription selection never wait for an OS credential prompt.
        // Mark every captured partition unknown before publishing readiness; nil is
        // only a confirmed absent key after its read finishes.
        let hydration = preferencesFailed ? [] : connections
        for connection in hydration {
            catalogRouteRevisions[connection.kind] = UUID()
            catalogProviders[connection.kind] = catalogProvider(connection)
        }
        pendingCredentials = Set(hydration.map(\.kind))
        isLoaded = true
        for c in hydration {
            do {
                keys[c.kind] = try await vault.load(kind: c.kind, endpoint: c.baseURL)
                await restoreContextProof(for: c.kind)
            }
            catch { keyFailures.insert(c.kind); errorMessage = NativeModelConnectionError.keychainUnavailable.localizedDescription }
            pendingCredentials.remove(c.kind)
        }
    }
    func configuration(for kind: NativeLocalProviderKind? = nil) throws -> NativeModelConfiguration {
        _ = configurationRevision
        guard !changing else { throw NativeModelConnectionError.busy }
        let kind = kind ?? selectedKind
        guard isLoaded else { throw NativeModelConnectionError.notLoaded }
        guard !preferencesFailed else { throw NativeModelConnectionError.preferencesUnavailable }
        guard let c = connections.first(where: { $0.kind == kind }) else { throw NativeModelConnectionError.notConfigured }
        try admitConnection(c.kind, c.baseURL)
        guard !pendingCredentials.contains(c.kind) else { throw NativeModelConnectionError.credentialPending }
        guard !keyFailures.contains(c.kind) else { throw NativeModelConnectionError.keychainUnavailable }
        guard c.kind != .anthropic || keys[c.kind] != nil else { throw NativeModelConnectionError.authentication }
        return .init(provider: c.provider, apiKey: keys[c.kind], contextCapacity: c.contextCapacity)
    }
    /// Captures the route, model, verified-advertisement state and matching
    /// credential at one model-store revision. Callers must obtain this just
    /// before Local Worker admission and must not rebuild it from decoded data.
    func runConfigurationSnapshot(
        for kind: NativeLocalProviderKind? = nil
    ) throws -> NativeModelRunConfigurationSnapshot {
        _ = configurationRevision
        let selected = kind ?? selectedKind
        let configuration = try configuration(for: selected)
        guard let connection = connections.first(where: { $0.kind == selected }),
              configuration.provider == connection.provider,
              configuration.contextCapacity == connection.contextCapacity else {
            throw NativeModelConnectionError.notConfigured
        }
        let scope = proofScope(connection, apiKey: configuration.apiKey)
        observeLiveProof(for: scope)
        return .init(
            revision: configurationRevision,
            connection: connection,
            configuration: .init(provider: configuration.provider, apiKey: configuration.apiKey,
                contextCapacity: configuration.contextCapacity,
                contextProofScope: scope.targetLimit != nil ? scope : nil),
            liveContextProof: verifiedLiveProofs[scope]
        )
    }

    /// Captures one local Chat request configuration and applies only the
    /// authenticated proof bound to that exact route, model, manual target,
    /// and credential. Saved/manual or advertised capacities remain
    /// conservative when the proof is absent or no longer current.
    func chatConfiguration(
        for kind: NativeLocalProviderKind? = nil
    ) throws -> NativeModelConfiguration {
        let snapshot = try runConfigurationSnapshot(for: kind)
        guard !snapshot.connection.kind.isSubscription else {
            throw NativeModelConnectionError.notConfigured
        }
        let capacity: NativeModelContextCapacity
        if snapshot.connection.kind == .litellm,
           NativeQwenContextNegotiation.supportsModel(snapshot.connection.modelID) {
            let worker = try NativeQwenContextNegotiation.workerBudget(
                for: snapshot.connection,
                liveProof: snapshot.liveContextProof
            )
            capacity = worker.evidence == .liveConfirmed
                ? worker.resolution.capacity
                : snapshot.connection.contextCapacity
        } else {
            capacity = snapshot.connection.contextCapacity
        }
        let provider = try networkProvider(snapshot.connection, permitsFallback: snapshot.liveContextProof == nil)
        let key = snapshot.configuration.apiKey
        let awayContext = try awayChatContext(provider, manualLimit: snapshot.connection.customContextLimit, apiKey: key)
        return .init(provider: provider, apiKey: key,
                     contextCapacity: provider.networkRoute?.path == .tailscale ? awayContext.capacity : capacity,
                     contextProofScope: provider.networkRoute?.path == .tailscale ? awayContext.scope : snapshot.configuration.contextProofScope)
    }

    /// Resolve a chat's reference against the saved route before attaching its key.
    func chatConfiguration(choice: NativeChatModelChoice, refreshNetwork: Bool = true,
                           supportsFunctionCalling: Bool? = nil, supportsVision: Bool? = nil,
                           providerMaximumOutputTokens: Int? = nil,
                           settingsContextLimit: Int? = nil,
                           requestedOutputOverrideTokens: Int? = nil) throws -> NativeModelConfiguration {
        try choice.validate()
        let current = try configuration(for: choice.provider)
        guard !choice.provider.isSubscription, let endpoint = choice.endpoint, let model = choice.modelID,
              current.provider.baseUrl == endpoint else { throw NativeModelConnectionError.notConfigured }
        let fingerprint = Self.credentialFingerprint(current.apiKey)
        let scope = AdvertisementScope(kind: choice.provider, baseURL: endpoint, modelID: model)
        let connection: NativeModelConnection
        if let evidence = verifiedAdvertisements[scope], evidence.modelID.utf8.elementsEqual(model.utf8),
           evidence.credentialFingerprint == fingerprint {
            connection = .verifiedAdvertised(customContextLimit: choice.manualContextLimit ?? settingsContextLimit, evidence: evidence)
        } else {
            connection = .init(kind: choice.provider, baseURL: endpoint, modelID: model,
                               customContextLimit: choice.manualContextLimit ?? settingsContextLimit)
        }
        let proofScope = proofScope(connection, apiKey: current.apiKey)
        observeLiveProof(for: proofScope)
        let proof = verifiedLiveProofs[proofScope]
        var capacity = connection.contextCapacity
        if choice.provider == .litellm, NativeQwenContextNegotiation.supportsModel(model) {
            let budget = try NativeQwenContextNegotiation.workerBudget(for: connection, liveProof: proof)
            if budget.evidence == .liveConfirmed { capacity = budget.resolution.capacity }
        }
        let provider = try networkProvider(connection, permitsFallback: proof == nil, refreshNetwork: refreshNetwork)
        let viaTailscale = provider.networkRoute?.path == .tailscale
        let awayContext = try awayChatContext(provider, manualLimit: connection.customContextLimit, apiKey: current.apiKey)
        return .init(provider: provider, apiKey: current.apiKey,
                     contextCapacity: viaTailscale ? awayContext.capacity : capacity,
                     maximumTurnOutputTokens: choice.maximumTurnOutputTokens,
                     contextProofScope: viaTailscale ? awayContext.scope : (proofScope.targetLimit != nil ? proofScope : nil),
                     supportsFunctionCalling: supportsFunctionCalling, supportsVision: supportsVision,
                     providerMaximumOutputTokens: providerMaximumOutputTokens,
                     requestedOutputOverrideTokens: requestedOutputOverrideTokens)
    }

    private func awayContextConnection(_ provider: NativeLocalModelProvider, manualLimit: Int?,
                                       apiKey: String?) -> NativeModelConnection {
        let scope = AdvertisementScope(kind: provider.kind, baseURL: provider.baseUrl, modelID: provider.modelId)
        if let evidence = verifiedAdvertisements[scope], evidence.modelID.utf8.elementsEqual(provider.modelId.utf8),
           evidence.credentialFingerprint == Self.credentialFingerprint(apiKey) {
            return .verifiedAdvertised(customContextLimit: manualLimit, evidence: evidence, viaTailscale: true)
        }
        return .init(kind: provider.kind, baseURL: provider.baseUrl, modelID: provider.modelId,
                     customContextLimit: manualLimit)
    }

    private func awayChatContext(_ provider: NativeLocalModelProvider, manualLimit: Int?, apiKey: String?)
        throws -> (capacity: NativeModelContextCapacity?, scope: LiveProofScope?) {
        guard provider.networkRoute?.path == .tailscale else { return (nil, nil) }
        let connection = awayContextConnection(provider, manualLimit: manualLimit, apiKey: apiKey)
        let scope = proofScope(connection, apiKey: apiKey, viaTailscale: true)
        _ = liveProofStateRevision
        guard scope.targetLimit != nil,
              let proof = verifiedLiveProofs[scope] else {
            // Do not borrow a Home advertisement or live proof on the away route.
            let reported = connection.advertisedContextLimit.map {
                NativeModelContextCapacity.resolve(manual: nil, advertised: $0)
            }
            return (reported, nil)
        }
        let budget = try NativeQwenContextNegotiation.workerBudget(for: connection, liveProof: proof, viaTailscale: true)
        return (budget.resolution.capacity, scope)
    }

    func contextVerificationConnection(_ saved: NativeModelConnection) -> NativeModelConnection {
        guard let provider = activeProvider(for: saved), provider.networkRoute?.path == .tailscale else { return saved }
        return awayContextConnection(provider, manualLimit: saved.customContextLimit, apiKey: keys[saved.kind])
    }

    /// Returns the current Local Worker budget without exposing a provider
    /// configuration or credential to presentation code. A proof is applied
    /// only when it exactly matches this route and its authenticated binding.
    func qwenWorkerBudget() throws -> NativeQwenContextNegotiation.WorkerBudget {
        _ = liveProofStateRevision
        let snapshot = try runConfigurationSnapshot(for: .litellm)
        return try NativeQwenContextNegotiation.workerBudget(
            for: snapshot.connection,
            liveProof: snapshot.liveContextProof
        )
    }

    /// Atomically captures the exact Qwen configuration for a pending Local
    /// Worker start and fences context rechecks/connection changes until the
    /// native runtime has accepted or rejected that snapshot. A reservation is
    /// intentionally much shorter lived than a worker run: once the prepared
    /// runtime starts, it retains its own immutable provider configuration.
    func reserveLocalWorkerRunConfiguration(
        for kind: NativeLocalProviderKind = .litellm
    ) throws -> NativeModelLocalWorkerRunReservation {
        guard localWorkerReservations.isEmpty else { throw NativeModelConnectionError.busy }
        let snapshot = try runConfigurationSnapshot(for: kind)
        let provider = try networkProvider(snapshot.connection, permitsFallback: false)
        guard provider.networkRoute?.path != .tailscale else { throw NativeAwayStateError.verifyAtHome }
        let routed = NativeModelConfiguration(provider: provider, apiKey: snapshot.configuration.apiKey,
            contextCapacity: snapshot.configuration.contextCapacity, contextProofScope: snapshot.configuration.contextProofScope)
        let admission = NativeModelLocalWorkerAdmission()
        let reservation = NativeModelLocalWorkerRunReservation(id: UUID(), snapshot: .init(
            revision: snapshot.revision, connection: snapshot.connection, configuration: routed,
            liveContextProof: snapshot.liveContextProof, localWorkerAdmission: admission))
        localWorkerReservations[reservation.id] = (proofScope(snapshot.connection, apiKey: snapshot.configuration.apiKey), admission)
        return reservation
    }

    /// Releases only the exact transient Local Worker start reservation. A
    /// stale/double release is inert, so an error path cannot unlock another
    /// window's model admission.
    func releaseLocalWorkerRunConfiguration(_ reservation: NativeModelLocalWorkerRunReservation) {
        localWorkerReservations.removeValue(forKey: reservation.id)?.admission.withdraw()
    }

    /// Runs one explicit, non-project context probe for the canonical local
    /// Qwen route. The request contains no chat, workspace, browser or
    /// subscription authority. Only a proof returned for the still-current
    /// atomic configuration snapshot is retained.
    @discardableResult
    func measureQwenWorkerContext() async throws -> NativeModelContextLiveProof {
        guard localWorkerReservations.isEmpty else { throw NativeModelConnectionError.busy }
        let snapshot = try runConfigurationSnapshot(for: .litellm)
        let provider = try networkProvider(snapshot.connection, permitsFallback: false)
        let key = snapshot.configuration.apiKey
        let viaTailscale = provider.networkRoute?.path == .tailscale
        let connection = viaTailscale
            ? awayContextConnection(provider, manualLimit: snapshot.connection.customContextLimit, apiKey: key)
            : snapshot.connection
        let scope = proofScope(connection, apiKey: key, viaTailscale: viaTailscale)
        let routed = NativeModelRunConfigurationSnapshot(revision: snapshot.revision, connection: connection,
            configuration: .init(provider: provider, apiKey: key,
                                 contextCapacity: connection.contextCapacity(viaTailscale: viaTailscale),
                                 contextProofScope: scope),
            liveContextProof: nil)
        let routeID = catalogRouteID(for: .litellm)
        let attempt = UUID()
        verifiedLiveProofs.removeValue(forKey: scope)
        liveProofAttempts[scope] = attempt
        liveProofStateRevision = UUID()
        defer {
            if liveProofAttempts[scope] == attempt { liveProofAttempts.removeValue(forKey: scope) }
        }
        let proof: NativeModelContextLiveProof
        do {
            if !viaTailscale { try await retireContextProof(for: .litellm, invalidatingAttempts: false) }
            try Task.checkCancellation()
            guard configurationRevision == snapshot.revision, liveProofAttempts[scope] == attempt,
                  catalogRouteID(for: .litellm) == routeID else {
                throw NativeModelConnectionError.busy
            }
            proof = try await contextProbe.prove(routed)
        } catch {
            if liveProofAttempts[scope] == attempt {
                liveProofAttempts.removeValue(forKey: scope)
                verifiedLiveProofs.removeValue(forKey: scope)
                liveProofStateRevision = UUID()
            }
            throw error
        }
        try Task.checkCancellation()
        guard configurationRevision == snapshot.revision,
              liveProofAttempts[scope] == attempt,
              let current = try? runConfigurationSnapshot(for: .litellm),
              current.revision == snapshot.revision,
              current.connection == snapshot.connection,
              current.configuration.provider == snapshot.configuration.provider,
              current.configuration.apiKey == key,
              try networkProvider(current.connection, permitsFallback: false) == provider,
              catalogRouteID(for: .litellm) == routeID,
              proof.viaTailscale == viaTailscale,
              proof.matches(kind: connection.kind, baseURL: connection.baseURL, modelID: connection.modelID) else {
            if liveProofAttempts[scope] == attempt {
                liveProofAttempts.removeValue(forKey: scope)
                verifiedLiveProofs.removeValue(forKey: scope)
                liveProofStateRevision = UUID()
            }
            throw NativeModelConnectionError.busy
        }
        // The durable binding belongs to the saved Home connection. Away proof
        // stays in memory with its own exact endpoint, model and key fingerprint.
        if viaTailscale {
            verifiedLiveProofs[scope] = proof
            liveProofStateRevision = UUID()
            return proof
        }
        let record = try NativePersistedContextProof(connection: connection, proof: proof)
        do {
            try await proofBindings.save(record, credentialFingerprint: scope.credentialFingerprint)
            try Task.checkCancellation()
            guard configurationRevision == snapshot.revision, liveProofAttempts[scope] == attempt,
                  let current = try? runConfigurationSnapshot(for: .litellm),
                  current.connection == snapshot.connection,
                  current.configuration.apiKey == snapshot.configuration.apiKey,
                  try networkProvider(current.connection, permitsFallback: false) == provider,
                  catalogRouteID(for: .litellm) == routeID else {
                throw NativeModelConnectionError.busy
            }
            try persistContextProof(record)
        } catch {
            // An obsolete attempt may retire only its own newly minted binding.
            try? await proofBindings.remove(id: record.id)
            if liveProofAttempts[scope] == attempt { liveProofAttempts.removeValue(forKey: scope) }
            throw error
        }
        persistedContextProof = record
        verifiedLiveProofs[scope] = proof
        liveProofAttempts.removeValue(forKey: scope)
        liveProofStateRevision = UUID()
        return proof
    }
    func selectModel(_ modelID: String, for kind: NativeLocalProviderKind) async throws {
        guard isLoaded, !preferencesFailed, !changing, localWorkerReservations.isEmpty else {
            throw NativeModelConnectionError.busy
        }
        guard !kind.isSubscription, NativeModelEndpoint.validModelID(modelID),
              let current = connections.first(where: { $0.kind == kind }) else { throw NativeModelConnectionError.notConfigured }
        try admitConnection(kind, current.baseURL)
        guard !current.modelID.utf8.elementsEqual(modelID.utf8) else { return }
        changing = true
        defer { changing = false }
        configurationRevision = UUID()
        try await retireContextProof(for: kind)
        let sameModel = current.modelID == modelID
        let updated = connections.map { c in
            c.kind == kind && !sameModel
                ? NativeModelConnection(
                    kind: kind,
                    baseURL: current.baseURL,
                    modelID: modelID,
                    customContextLimit: nil,
                    advertisedContextLimit: nil
                  )
                : c
        }
        try persist(updated, selected: selectedKind)
        configurationRevision = UUID()
        connections = updated
    }
    func select(_ kind: NativeLocalProviderKind) throws {
        guard !preferencesFailed else { throw NativeModelConnectionError.preferencesUnavailable }
        guard isLoaded else { throw NativeModelConnectionError.notLoaded }
        guard !changing, localWorkerReservations.isEmpty else { throw NativeModelConnectionError.busy }
        guard let connection = connections.first(where: { $0.kind == kind }) else { throw NativeModelConnectionError.notConfigured }
        try admitConnection(kind, connection.baseURL)
        do { try persist(connections, selected: kind) }
        catch { throw NativeModelConnectionError.preferencesUnavailable }
        configurationRevision = UUID()
        liveProofAttempts.removeAll()
        liveProofStateRevision = UUID()
        selectedKind = kind; errorMessage = nil
    }
    func hasSavedKey(for kind: NativeLocalProviderKind, baseURL: String) -> Bool {
        guard let canonical = try? NativeModelEndpoint.canonicalBaseURL(baseURL, kind: kind),
              connections.contains(where: { $0.kind == kind && $0.baseURL == canonical }) else { return false }
        return keys[kind] != nil
    }
    func save(kind: NativeLocalProviderKind,
              baseURL: String,
              modelID: String,
              customContextLimit: Int? = nil,
              advertisedContextLimit: Int? = nil,
              apiKeyUpdate: NativeModelAPIKeyUpdate) async throws {
        try admitConnection(kind, baseURL)
        guard isLoaded else { throw NativeModelConnectionError.notLoaded }
        guard !changing, localWorkerReservations.isEmpty else { throw NativeModelConnectionError.busy }
        // A startup read must finish before this kind can change endpoints/keys.
        // This prevents its late result from replacing a successfully saved key.
        guard !pendingCredentials.contains(kind) else { throw NativeModelConnectionError.credentialPending }
        let endpoint = try NativeModelEndpoint.canonicalBaseURL(baseURL, kind: kind)
        let model = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard NativeModelEndpoint.validModelID(model) else { throw NativeModelConnectionError.invalidModel }
        if let custom = customContextLimit {
            guard NativeModelEndpoint.validContextLimit(custom) else {
                throw NativeModelConnectionError.invalidContextLimit
            }
        }
        if let advertised = advertisedContextLimit {
            guard NativeModelEndpoint.validContextLimit(advertised) else {
                throw NativeModelConnectionError.invalidContextLimit
            }
        }
        configurationRevision = UUID()
        changing = true
        catalogRouteRevisions[kind] = UUID()
        defer {
            changing = false
            catalogRouteRevisions[kind] = UUID()
            catalogProviders[kind] = connections.first { $0.kind == kind }.flatMap(catalogProvider)
            configurationRevision = UUID()
            liveProofAttempts.removeAll()
            liveProofStateRevision = UUID()
        }
        do {
            let current = connections.first(where: { $0.kind == kind })
            let replacesKey: Bool
            switch apiKeyUpdate {
            case .unchanged: replacesKey = false
            case .replace, .remove: replacesKey = true
            }
            if replacesKey || current?.baseURL != endpoint ||
                current?.modelID.utf8.elementsEqual(model.utf8) != true ||
                current?.customContextLimit != customContextLimit ||
                (customContextLimit == nil && advertisedContextLimit != nil &&
                    persistedContextProof?.kind == kind && persistedContextProof?.targetLimit != advertisedContextLimit) {
                try await retireContextProof(for: kind)
            }
            let oldKey: String?
            // Explicit removal remains available when a malformed old payload
            // cannot be decoded. The separate endpoint partition still applies.
            if case .remove = apiKeyUpdate { oldKey = try? await vault.load(kind: kind, endpoint: endpoint) }
            else { oldKey = try await vault.load(kind: kind, endpoint: endpoint) }
            let key = try resolvedKey(update: apiKeyUpdate, previous: oldKey)
            if key != keys[kind] { try await retireContextProof(for: kind) }
            switch apiKeyUpdate {
            case .unchanged: break
            case .replace, .remove: try await vault.save(key, kind: kind, endpoint: endpoint)
            }
            let scope = AdvertisementScope(kind: kind, baseURL: endpoint, modelID: model)
            let connection: NativeModelConnection
            let retainedAutomaticTarget = customContextLimit == nil &&
                current.map({ verifiedLiveProofs[proofScope($0, apiKey: key)] != nil }) == true
                ? persistedContextProof?.targetLimit : nil
            if let advertisedContextLimit = advertisedContextLimit ?? retainedAutomaticTarget,
               let evidence = verifiedAdvertisements[scope],
               evidence.modelID.utf8.elementsEqual(model.utf8),
               evidence.limit == advertisedContextLimit,
               evidence.credentialFingerprint == Self.credentialFingerprint(key) {
                connection = .verifiedAdvertised(
                    customContextLimit: customContextLimit,
                    evidence: evidence
                )
            } else {
                connection = .init(
                    kind: kind,
                    baseURL: endpoint,
                    modelID: model,
                    customContextLimit: customContextLimit,
                    advertisedContextLimit: advertisedContextLimit
                )
            }
            var updated = connections.filter { $0.kind != kind }
            updated.append(connection)
            updated.sort { $0.kind.rawValue < $1.kind.rawValue }
            do { try persist(updated, selected: kind) }
            catch {
                if case .unchanged = apiKeyUpdate {} else {
                    do { try await vault.save(oldKey, kind: kind, endpoint: endpoint) }
                    catch { keyFailures.insert(kind) }
                }
                throw NativeModelConnectionError.preferencesUnavailable
            }
            connections = updated; selectedKind = kind; keys[kind] = key; keyFailures.remove(kind); preferencesFailed = false; errorMessage = nil
            hasSavedModelConnection = true
        } catch {
            let safe = (error as? NativeModelConnectionError) ?? .keychainUnavailable
            errorMessage = safe.localizedDescription; throw safe
        }
    }

    func save(kind: NativeLocalProviderKind, baseURL: String, modelID: String, apiKeyUpdate: NativeModelAPIKeyUpdate) async throws {
        try await save(kind: kind, baseURL: baseURL, modelID: modelID, customContextLimit: nil, advertisedContextLimit: nil, apiKeyUpdate: apiKeyUpdate)
    }
    func discoveredModels(kind: NativeLocalProviderKind, baseURL: String, apiKeyUpdate: NativeModelAPIKeyUpdate,
                          detailModelID: String? = nil) async throws -> [NativeDiscoveredModel] {
        try admitConnection(kind, baseURL)
        guard isLoaded else { throw NativeModelConnectionError.notLoaded }
        let endpoint = try NativeModelEndpoint.canonicalBaseURL(baseURL, kind: kind)
        let discoveryConnection = NativeModelConnection(kind: kind, baseURL: endpoint, modelID: "catalog")
        let provider = try networkProvider(discoveryConnection, permitsFallback: false)
        let activeEndpoint = provider.baseUrl
        let viaTailscale = provider.networkRoute?.path == .tailscale
        guard let host = URLComponents(string: activeEndpoint)?.host,
              !NativeAwayRouting.isLocalDNSHost(host) else {
            throw NativeAwayStateError.catalogUnavailable
        }
        // Snapshot the endpoint partition and key before any network await.
        let previous: String?
        if case .unchanged = apiKeyUpdate {
            if connections.contains(where: { $0.kind == kind && $0.baseURL == endpoint }) {
                previous = try configuration(for: kind).apiKey
            } else {
                guard !pendingCredentials.contains(kind) else { throw NativeModelConnectionError.credentialPending }
                previous = try await vault.load(kind: kind, endpoint: endpoint)
            }
        } else { previous = nil }
        let key = try resolvedKey(update: apiKeyUpdate, previous: previous)
        try Task.checkCancellation()
        guard try networkProvider(discoveryConnection, permitsFallback: false) == provider else {
            throw NativeModelConnectionError.cancelled
        }
        let revision = UUID()
        discoveryRevisions[kind] = revision
        verifiedAdvertisements = verifiedAdvertisements.filter { $0.key.kind != kind }
        do {
            var discovered: [NativeDiscoveredModel]
            let gate = provider.networkRoute.map { NativeRouteAdmission.gate($0, network: network) }
            if let gate {
                guard let client = catalog as? NativeModelCatalogClient else { throw NativeAwayStateError.catalogUnavailable }
                discovered = try await client.discoveredModels(kind: kind, baseURL: activeEndpoint, apiKey: key,
                    gate: gate, viaTailscale: viaTailscale)
            } else {
                discovered = try await catalog.discoveredModels(kind: kind, baseURL: activeEndpoint, apiKey: key)
            }
            try Task.checkCancellation()
            if kind == .ollama, discoveryRevisions[kind] == revision, let detailModelID,
               let index = discovered.firstIndex(where: { $0.id.utf8.elementsEqual(detailModelID.utf8) }) {
                let details: NativeDiscoveredModel?
                if let client = catalog as? NativeModelCatalogClient {
                    details = try? await client.modelDetails(kind: kind, baseURL: activeEndpoint, apiKey: key,
                        modelID: detailModelID, gate: gate, viaTailscale: viaTailscale)
                } else {
                    details = try? await catalog.modelDetails(kind: kind, baseURL: activeEndpoint, apiKey: key, modelID: detailModelID)
                }
                try Task.checkCancellation()
                if let details, details.id.utf8.elementsEqual(detailModelID.utf8) { discovered[index] = details }
            }
            guard try networkProvider(discoveryConnection, permitsFallback: false) == provider else {
                throw NativeModelConnectionError.cancelled
            }
            // A newer lookup on the same route owns the advertised evidence.
            // Each caller still receives its own catalog result.
            guard discoveryRevisions[kind] == revision else { return discovered }
            for model in discovered {
                guard case .advertised(let limit) = model.contextAdvertisement else { continue }
                let scope = AdvertisementScope(kind: kind, baseURL: activeEndpoint, modelID: model.id)
                verifiedAdvertisements[scope] = .init(
                    kind: kind,
                    baseURL: activeEndpoint,
                    modelID: model.id,
                    limit: limit,
                    credentialFingerprint: Self.credentialFingerprint(key)
                )
            }
            return discovered
        } catch {
            if discoveryRevisions[kind] == revision {
                verifiedAdvertisements = verifiedAdvertisements.filter { $0.key.kind != kind }
            }
            throw error
        }
    }

    func models(kind: NativeLocalProviderKind, baseURL: String, apiKeyUpdate: NativeModelAPIKeyUpdate) async throws -> [String] {
        try await discoveredModels(kind: kind, baseURL: baseURL, apiKeyUpdate: apiKeyUpdate).map(\.id)
    }

    /// A provider rejection applies to the captured request, never whichever route the UI now selects.
    @discardableResult
    func invalidateContextProof(for configuration: NativeModelConfiguration) async throws -> Bool {
        guard let scope = configuration.contextProofScope,
              let saved = connections.first(where: { $0.kind == scope.kind }),
              Self.credentialFingerprint(keys[scope.kind]) == scope.credentialFingerprint,
              Self.credentialFingerprint(configuration.apiKey) == scope.credentialFingerprint,
              (configuration.provider.networkRoute?.path == .tailscale) == scope.viaTailscale,
              configuration.provider.baseUrl == scope.baseURL,
              configuration.provider.modelId.utf8.elementsEqual(scope.modelID.utf8),
              verifiedLiveProofs[scope] != nil || liveProofAttempts[scope] != nil ||
                localWorkerReservations.values.contains(where: { $0.scope == scope }) else { return false }
        if !scope.viaTailscale {
            guard configuration.provider.withoutNetworkRoute == saved.provider,
                  proofScope(saved, apiKey: keys[scope.kind]) == scope else { return false }
        }
        // Withdraw an overlapping probe before the first await so its later success cannot restore authority.
        verifiedLiveProofs.removeValue(forKey: scope)
        liveProofAttempts.removeValue(forKey: scope)
        for reservation in localWorkerReservations.values where reservation.scope == scope {
            reservation.admission.withdraw()
        }
        liveProofStateRevision = UUID()
        errorMessage = "The request hit a context limit. Fusion withdrew this route's verification and is using its conservative budget. Verify Context Capacity again before sending larger requests."
        if !scope.viaTailscale { try await retireContextProof(for: scope.kind) }
        return true
    }

    private func proofScope(_ connection: NativeModelConnection, apiKey: String?, viaTailscale: Bool = false) -> LiveProofScope {
        let output = try? NativeChatContextBudgetPolicy.resolve(connection.contextCapacity(viaTailscale: viaTailscale), purpose: .localWorker)
        return .init(kind: connection.kind, baseURL: connection.baseURL, modelID: connection.modelID,
            manualTarget: connection.customContextLimit,
            targetLimit: NativeQwenContextNegotiation.localWorkerTargetLimit(for: connection, viaTailscale: viaTailscale),
            requestedOutputTokens: output?.maximumOutputTokens ?? 0,
            credentialFingerprint: Self.credentialFingerprint(apiKey), viaTailscale: viaTailscale)
    }

    private func observeLiveProof(for scope: LiveProofScope) {
        guard scope.targetLimit != nil,
              let saved = connections.first(where: { $0.kind == scope.kind }),
              proofScope(saved, apiKey: keys[scope.kind]) == scope else { return }
        _ = liveProofStateRevision
    }

    private func persistContextProof(_ proof: NativePersistedContextProof?) throws {
        do { try proofPreferences.write(JSONEncoder().encode(NativeSavedContextProof(proof: proof))) }
        catch { throw NativeModelConnectionError.preferencesUnavailable }
    }

    private func retireContextProof(for kind: NativeLocalProviderKind, invalidatingAttempts: Bool = true) async throws {
        verifiedLiveProofs = verifiedLiveProofs.filter { $0.key.kind != kind }
        if invalidatingAttempts { liveProofAttempts = liveProofAttempts.filter { $0.key.kind != kind } }
        liveProofStateRevision = UUID()
        guard let record = persistedContextProof, record.kind == kind else { return }
        var preferenceFailure: Error?
        do { try persistContextProof(nil) }
        catch { preferenceFailure = error }
        // Deleting the binding makes a stale preference copy powerless, including after a crash.
        do { try await proofBindings.remove(id: record.id) }
        catch {
            errorMessage = "Context verification was withdrawn, but its Keychain binding could not be retired. The connection was not changed."
            throw NativeModelConnectionError.keychainUnavailable
        }
        guard persistedContextProof?.id == record.id else { return }
        persistedContextProof = nil
        if let preferenceFailure { throw preferenceFailure }
    }

    private func restoreContextProof(for kind: NativeLocalProviderKind) async {
        guard let record = persistedContextProof, record.kind == kind,
              let connection = connections.first(where: { $0.kind == kind }), record.matches(connection) else { return }
        let fingerprint = Self.credentialFingerprint(keys[kind])
        do {
            guard try await proofBindings.contains(record, credentialFingerprint: fingerprint),
                  persistedContextProof?.id == record.id,
                  connections.first(where: { $0.kind == kind }) == connection,
                  Self.credentialFingerprint(keys[kind]) == fingerprint else { return }
            let proof = try record.proof()
            var restored = connection
            // An authenticated proof also preserves the automatic target used by its original probe.
            // A raw saved advertisement alone still cannot mint this witness.
            if record.manualTarget == nil {
                let evidence = NativeVerifiedModelContextAdvertisement(kind: kind, baseURL: record.canonicalBaseURL,
                    modelID: record.modelID, limit: record.targetLimit, credentialFingerprint: fingerprint)
                restored = .verifiedAdvertised(customContextLimit: nil, evidence: evidence)
            }
            guard try NativeQwenContextNegotiation.workerBudget(for: restored, liveProof: proof).evidence == .liveConfirmed else { return }
            if record.manualTarget == nil {
                verifiedAdvertisements[.init(kind: kind, baseURL: record.canonicalBaseURL, modelID: record.modelID)] =
                    NativeVerifiedModelContextAdvertisement(kind: kind, baseURL: record.canonicalBaseURL,
                        modelID: record.modelID, limit: record.targetLimit, credentialFingerprint: fingerprint)
                connections = connections.map { $0.kind == kind ? restored : $0 }
            }
            verifiedLiveProofs[proofScope(restored, apiKey: keys[kind])] = proof
            liveProofStateRevision = UUID()
        } catch {
            errorMessage = "Saved context verification could not be authenticated. Chat uses its conservative budget."
        }
    }

    private func resolvedKey(update: NativeModelAPIKeyUpdate, previous: String?) throws -> String? {
        switch update {
        case .unchanged: return previous
        case .remove: return nil
        case .replace(let value):
            guard NativeModelEndpoint.validAPIKey(value) else { throw NativeModelConnectionError.invalidKey }
            return value
        }
    }
    private static func credentialFingerprint(_ value: String?) -> Data {
        guard let value else { return Data([0]) }
        return Data(SHA256.hash(data: Data(value.utf8)))
    }
    private func persist(_ connections: [NativeModelConnection], selected: NativeLocalProviderKind) throws {
        try preferences.write(JSONEncoder().encode(Saved(version: 1, selectedKind: selected, connections: connections)))
    }
}
