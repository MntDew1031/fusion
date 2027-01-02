import Foundation
import FusionCore
import Observation

struct NativeChatModelOption: Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    var wireID: Data { Data(id.utf8) }
    var contextAdvertisement: NativeModelContextAdvertisement = .absent
    var providerMaximumOutputTokens: Int? = nil
    var supportsFunctionCalling: Bool? = nil
    var supportsVision: Bool? = nil
    var supportsReasoning: Bool? = nil
    var capabilityBadges: [String] {
        nativeModelCapabilityBadges(tools: supportsFunctionCalling, images: supportsVision, reasoning: supportsReasoning)
    }
    var reasoningEfforts: [NativeModelReasoningEffort]? = nil
    var defaultReasoningEffort: String? = nil
    var isHidden = false
    var reportedResolvedModelID: String? = nil
    var reportedResolvedLabel: String? { reportedResolvedModelID.map { "Catalog reports: \($0)" } }
    static func codexOptions(_ models: [NativeCodexModel]) -> [Self] {
        models.map {
            .init(id: $0.id, displayName: $0.displayName, supportsVision: $0.supportsImageInput,
                  reasoningEfforts: $0.reasoningEfforts, defaultReasoningEffort: $0.defaultReasoningEffort,
                  isHidden: $0.isHidden)
        }
    }

    static func claudeOptions(_ models: [NativeClaudeModel]) -> [Self] {
        models.map {
            .init(id: $0.id, displayName: $0.displayName, supportsVision: $0.supportsImageInput,
                  reasoningEfforts: $0.reasoningEfforts, reportedResolvedModelID: $0.resolvedModel)
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.wireID == rhs.wireID && lhs.displayName == rhs.displayName &&
            lhs.contextAdvertisement == rhs.contextAdvertisement &&
            lhs.providerMaximumOutputTokens == rhs.providerMaximumOutputTokens &&
            lhs.supportsFunctionCalling == rhs.supportsFunctionCalling &&
            lhs.supportsVision == rhs.supportsVision && lhs.supportsReasoning == rhs.supportsReasoning &&
            lhs.reasoningEfforts == rhs.reasoningEfforts &&
            lhs.defaultReasoningEffort.map { Data($0.utf8) } == rhs.defaultReasoningEffort.map { Data($0.utf8) } &&
            lhs.isHidden == rhs.isHidden &&
            lhs.reportedResolvedModelID.map { Data($0.utf8) } == rhs.reportedResolvedModelID.map { Data($0.utf8) }
    }
}

/// A non-secret Settings fallback for a single exact local route and model.
struct NativeModelLimitOverride: Codable, Equatable, Sendable {
    let kind: NativeLocalProviderKind
    let endpoint: String
    let modelID: String
    let contextLimit: Int?
    let requestedReplyLimitTokens: Int?
}

/// Non-secret route references only. Credentials remain in the existing vault.
@MainActor @Observable final class NativeChatModelSelectionStore {
    static let preferencesKey = "nativeChatModelSelection.v1"
    static let chatPreferencesKey = "nativeChatModelSelection.v2"
    static let namedChatPreferencesKey = "nativeChatModelSelection.v3"
    private(set) var isLoaded = false
    private(set) var errorMessage: String?
    private(set) var catalogs: [NativeLocalProviderKind: [NativeChatModelOption]] = [:]
    private(set) var loadingProviders: Set<NativeLocalProviderKind> = []
    private(set) var catalogErrors: [NativeLocalProviderKind: String] = [:]
    private var catalogRoutes: [NativeLocalProviderKind: UUID] = [:]
    private var catalogRequests: [NativeLocalProviderKind: UUID] = [:]
    private(set) var chatGPTCatalogs: [UUID: [NativeChatModelOption]] = [:]
    private(set) var chatGPTCatalogErrors: [UUID: String] = [:]
    private(set) var loadingChatGPTRegistrations: Set<UUID> = []
    private var chatGPTCatalogGenerations: [UUID: UUID] = [:]
    private var chatGPTErrorGenerations: [UUID: UUID] = [:]
    private var chatGPTLoadingGenerations: [UUID: UUID] = [:]
    @ObservationIgnored private var chatGPTRegistrationExists: @MainActor (UUID) -> Bool = { _ in false }
    @ObservationIgnored private var chatGPTGeneration: @MainActor (UUID) -> UUID? = { _ in nil }
    @ObservationIgnored private var mergedChatGPTRegistration: (@MainActor () -> UUID?)?
    @ObservationIgnored private var cells: [NativeChatModelSelectionKey: NativeChatModelChoiceCell] = [:]
    private var volatileCells: [NativeChatModelSelectionKey: NativeChatModelChoiceCell] = [:]
    private let defaultCell = NativeChatModelChoiceCell(nil)
    private var modelLimitsRevision = UUID()
    @ObservationIgnored private var saved: SavedChoices?
    @ObservationIgnored private weak var localStore: NativeModelConnectionStore?
    @ObservationIgnored private var preferencesFailed = false
    @ObservationIgnored private var invalidChatPreferences = false
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let synchronize: () -> Bool
    private struct Saved: Codable {
        let version: Int
        let provider: NativeLocalProviderKind
        let models: [String: String]
    }
    private struct SavedChoices: Codable, Equatable {
        var version = 4
        var defaults: NativeChatModelChoices
        var owners: [String: [String: NativeChatModelChoices]] = [:]
        var customCatalogMemory: [String: CustomCatalogMemory]? = nil
        var modelLimitOverrides: [NativeModelLimitOverride]? = nil
    }
    private struct CustomCatalogMemory: Codable, Equatable {
        var seen: [Data]
        var lastListed: [Data]
    }
    init(defaults: UserDefaults = .standard, synchronize: (() -> Bool)? = nil) {
        self.defaults = defaults
        self.synchronize = synchronize ?? { defaults.synchronize() }
    }

    /// The owner supplies non-secret registration membership and its current catalog generation.
    func bindChatGPTConnections(registered: @escaping @MainActor (UUID) -> Bool,
                                generation: @escaping @MainActor (UUID) -> UUID?,
                                mergedRegistration: (@MainActor () -> UUID?)? = nil) {
        chatGPTRegistrationExists = registered
        chatGPTGeneration = generation
        mergedChatGPTRegistration = mergedRegistration
    }

    /// Compatibility accessor for the new-chat default, never an existing chat.
    var selectedProvider: NativeLocalProviderKind { provider(for: nil) }
    func provider(for key: NativeChatModelSelectionKey?) -> NativeLocalProviderKind {
        choices(for: key)?.provider ?? .ollama
    }
    func choices(for key: NativeChatModelSelectionKey?) -> NativeChatModelChoices? {
        guard let key else { return defaultCell.value }
        if key.isVolatile { return volatileCells[key]?.value }
        if let cell = cells[key] { return cell.value }
        let cell = NativeChatModelChoiceCell(saved?.owners[key.owner]?[key.thread])
        cells[key] = cell
        return cell.value
    }
    func choice(for key: NativeChatModelSelectionKey?) -> NativeChatModelChoice? { choices(for: key)?.selected }

    func beginVolatileSelection(_ key: NativeChatModelSelectionKey, copying parent: NativeChatModelSelectionKey?) {
        precondition(key.isVolatile)
        volatileCells[key] = NativeChatModelChoiceCell(choices(for: parent))
    }

    func endVolatileSelection(_ key: NativeChatModelSelectionKey) {
        volatileCells.removeValue(forKey: key)
    }
    func codexConnection(for key: NativeChatModelSelectionKey? = nil) -> NativeCodexConnectionReference? {
        choices(for: key)?.choices[NativeLocalProviderKind.codex.rawValue]?.codexConnection
    }
    /// A merged owner never falls through to the Codex program's separate sign-in.
    func effectiveCodexConnection(for key: NativeChatModelSelectionKey? = nil) -> NativeCodexConnectionReference? {
        let saved = codexConnection(for: key)
        if mergedChatGPTRegistration != nil, saved == .managedCodex { return nil }
        return saved
    }

    /// Replace legacy references once, after the host has admitted this exact registration.
    func promoteManagedCodexChoices(to id: UUID) throws {
        guard isLoaded, !preferencesFailed, !invalidChatPreferences,
              mergedChatGPTRegistration?() == id, chatGPTRegistrationExists(id), chatGPTGeneration(id) != nil,
              var next = saved else { throw NativeModelConnectionError.notConfigured }
        func promoted(_ value: NativeChatModelChoices) -> NativeChatModelChoices {
            var copy = value
            if var route = copy.choices[NativeLocalProviderKind.codex.rawValue], route.codexConnection == .managedCodex {
                route.codexConnection = .chatGPTRegistration(id)
                copy.choices[NativeLocalProviderKind.codex.rawValue] = route
                copy.revision = UUID()
            }
            return copy
        }
        let previous = next
        next.defaults = promoted(next.defaults)
        next.owners = next.owners.mapValues { $0.mapValues(promoted) }
        guard next != previous else { return }
        try persist(next)
        defaultCell.value = next.defaults
        for (key, cell) in cells { cell.value = next.owners[key.owner]?[key.thread] }
    }

    func load(local: NativeModelConnectionStore) {
        guard !isLoaded, local.isLoaded else { return }
        localStore = local
        defer { isLoaded = true }
        do {
            let active = defaults.object(forKey: activeChatPreferencesKey)
            let prior = local.named?.document.legacy?.chatChoices
            if let value = active ?? prior {
                invalidChatPreferences = true
                guard let data = value as? Data, data.count <= 16_777_216 else { throw NativeModelConnectionError.preferencesUnavailable }
                var restored = try JSONDecoder().decode(SavedChoices.self, from: data)
                let storedVersion = restored.version
                if restored.version == 2 || restored.version == 3 {
                    // An older envelope cannot truthfully own the new allowance.
                    guard restored.defaults.choices.values.allSatisfy({ $0.maximumTurnOutputTokens == nil }),
                          restored.owners.values.allSatisfy({ chats in chats.values.allSatisfy {
                              $0.choices.values.allSatisfy { $0.maximumTurnOutputTokens == nil }
                          } }) else { throw NativeModelConnectionError.preferencesUnavailable }
                    if restored.version == 2 {
                        restored.defaults = try Self.migrated(restored.defaults)
                        restored.owners = try restored.owners.mapValues { try $0.mapValues(Self.migrated) }
                    }
                    restored.version = 4
                }
                if active == nil, let named = local.named {
                    restored.defaults = Self.bindLegacyChoices(restored.defaults, to: named.records)
                    restored.owners = restored.owners.mapValues { chats in
                        chats.mapValues { Self.bindLegacyChoices($0, to: named.records) }
                    }
                    try persistMigration(restored)
                } else if storedVersion != 4 {
                    try persistMigration(restored)
                } else { try validate(restored) }
                saved = restored; defaultCell.value = restored.defaults
                // The first restored pane can observe its cell before preferences load.
                for (key, cell) in cells { cell.value = restored.owners[key.owner]?[key.thread] }
                invalidChatPreferences = false
                return
            }
            var legacyProvider = local.selectedKind
            var models: [String: String] = [:]
            let oldSelection: Any? = if let named = local.named { named.document.legacy?.selection }
                else { defaults.object(forKey: Self.preferencesKey) }
            if let value = oldSelection {
                guard let data = value as? Data, data.count <= 4096 else { throw NativeModelConnectionError.preferencesUnavailable }
                let legacy = try JSONDecoder().decode(Saved.self, from: data)
                guard legacy.version == 1, legacy.models.count <= 2,
                      legacy.models.allSatisfy({ NativeLocalProviderKind(rawValue: $0.key)?.isSubscription == true && NativeModelEndpoint.validModelID($0.value) }) else {
                    throw NativeModelConnectionError.preferencesUnavailable
                }
                legacyProvider = legacy.provider; models = legacy.models
            }
            let routes = NativeLocalProviderKind.allCases.map { kind in
                (kind.rawValue, configuredChoice(kind, local: local, model: models[kind.rawValue]))
            }
            var initial = NativeChatModelChoices(provider: legacyProvider, choices: Dictionary(uniqueKeysWithValues: routes))
            if let named = local.named { initial = Self.bindLegacyChoices(initial, to: named.records) }
            saved = SavedChoices(defaults: initial); defaultCell.value = initial
        } catch {
            preferencesFailed = true
            errorMessage = "Saved chat model choices are unavailable. Review Models settings; existing chats will not use a fallback."
        }
    }

    private var activeChatPreferencesKey: String {
        localStore?.named == nil ? Self.chatPreferencesKey : Self.namedChatPreferencesKey
    }

    private static func bindLegacyChoices(_ choices: NativeChatModelChoices,
                                          to records: [NativeNamedModelConnection]) -> NativeChatModelChoices {
        var bound = choices
        bound.choices = choices.choices.mapValues { choice in
            guard !choice.provider.isSubscription, choice.connectionID == nil, let endpoint = choice.endpoint,
                  let match = records.first(where: { $0.legacyKind == choice.provider && $0.legacyEndpoint == endpoint })
            else { return choice }
            var route = choice
            route.connectionID = match.id
            return route
        }
        return bound
    }

    func selectNamedConnection(_ connectionID: UUID, local: NativeModelConnectionStore,
                               chat key: NativeChatModelSelectionKey? = nil) throws {
        try updateNamedChoice(connectionID: connectionID, modelID: nil, local: local, chat: key)
    }

    func selectNamedModel(connectionID: UUID, modelID: String, local: NativeModelConnectionStore,
                          chat key: NativeChatModelSelectionKey? = nil) throws {
        try updateNamedChoice(connectionID: connectionID, modelID: modelID, local: local, chat: key)
    }

    private func updateNamedChoice(connectionID: UUID, modelID: String?, local: NativeModelConnectionStore,
                                   chat key: NativeChatModelSelectionKey?) throws {
        guard isLoaded, !preferencesFailed,
              let named = local.named, let connection = named.connection(connectionID), connection.isEnabled,
              modelID.map({ connection.option($0) != nil }) ?? true else {
            throw NativeModelConnectionError.notConfigured
        }
        let kind = connection.runtimeKind
        var next = choices(for: key) ?? NativeChatModelChoices(provider: kind, choices: [:])
        var history = next.lastNamedChoices?.filter { named.connection($0.key) != nil } ?? [:]
        if let previous = next.choices[kind.rawValue], let id = previous.connectionID,
           previous.modelID != nil, named.connection(id) != nil {
            history[id] = previous
        }
        let remembered = history[connectionID].flatMap { previous -> NativeChatModelChoice? in
            guard previous.provider == kind, previous.endpoint?.utf8.elementsEqual(connection.baseURL.utf8) == true,
                  let id = previous.modelID, connection.option(id) != nil,
                  modelID.map({ $0.utf8.elementsEqual(id.utf8) }) ?? true else { return nil }
            return previous
        }
        next.provider = kind
        next.choices[kind.rawValue] = remembered ?? .init(provider: kind, endpoint: connection.baseURL,
            modelID: modelID, connectionID: connectionID)
        next.lastNamedChoices = history.isEmpty ? nil : history
        try saveChoice(next, for: key)
    }

    /// Freeze legacy choices once, only from the authoritative ready library.
    func initializeLibrary(_ library: NativeChatLibraryService) throws {
        guard isLoaded, library.isReady, !preferencesFailed, var next = saved else { throw NativeModelConnectionError.preferencesUnavailable }
        let owner = library.ownerID.rawValue.uuidString
        guard next.owners[owner] == nil else { return }
        next.owners[owner] = Dictionary(uniqueKeysWithValues: library.threads.map { ($0.id.uuidString, next.defaults) })
        try persist(next)
        for thread in library.threads {
            let key = NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: thread.id)
            cells[key]?.value = next.defaults
        }
    }

    private static func strippingChatLimitOverrides(_ choices: NativeChatModelChoices) -> NativeChatModelChoices {
        var copy = choices
        func withoutLimits(_ route: NativeChatModelChoice) -> NativeChatModelChoice {
            var route = route
            route.manualContextLimit = nil
            route.maximumTurnOutputTokens = nil
            return route
        }
        copy.choices = copy.choices.mapValues(withoutLimits)
        copy.lastNamedChoices = copy.lastNamedChoices?.mapValues(withoutLimits)
        return copy
    }

    func prepareNewChat(ownerID: LocalProfileID, copying source: NativeChatModelSelectionKey? = nil)
        throws -> @MainActor (UUID) throws -> Void {
        guard !preferencesFailed, let defaultChoice = defaultCell.value else {
            throw NativeModelConnectionError.preferencesUnavailable
        }
        let admittedSource: (key: NativeChatModelSelectionKey, choices: NativeChatModelChoices)?
        if let source, source.ownerID == ownerID, !source.isVolatile,
           let routeLocal = localStore, let choices = choices(for: source),
           routeAvailable(for: source, local: routeLocal) {
            admittedSource = (source, choices)
        } else { admittedSource = nil }
        return { [weak self] id in
            guard let self else { throw NativeModelConnectionError.preferencesUnavailable }
            try Task.checkCancellation()
            let value: NativeChatModelChoices
            if let admittedSource, let routeLocal = self.localStore,
               self.choices(for: admittedSource.key) == admittedSource.choices,
               self.routeAvailable(for: admittedSource.key, local: routeLocal) {
                value = Self.strippingChatLimitOverrides(admittedSource.choices)
            } else if self.localStore?.named != nil {
                value = Self.strippingChatLimitOverrides(defaultChoice)
            } else { value = defaultChoice }
            try self.insert(value, for: .init(ownerID: ownerID, threadID: id))
        }
    }
    func prepareBranch(from key: NativeChatModelSelectionKey, allowDefault: Bool = false)
        throws -> @MainActor (UUID) throws -> Void {
        guard !preferencesFailed else { throw NativeModelConnectionError.preferencesUnavailable }
        guard let captured = choices(for: key) else {
            guard allowDefault else { throw NativeModelConnectionError.preferencesUnavailable }
            let initialize = try prepareNewChat(ownerID: key.ownerID)
            return { [weak self] id in
                guard let self, self.choices(for: key) == nil else { throw NativeModelConnectionError.busy }
                try initialize(id)
            }
        }
        return { [weak self] id in
            guard let self, self.choices(for: key) == captured else { throw NativeModelConnectionError.busy }
            try Task.checkCancellation()
            try self.insert(captured, for: .init(ownerID: key.ownerID, threadID: id))
        }
    }
    private func insert(_ value: NativeChatModelChoices, for key: NativeChatModelSelectionKey) throws {
        guard !key.isVolatile, var next = saved, next.owners[key.owner] != nil, next.owners[key.owner]?[key.thread] == nil else {
            throw NativeModelConnectionError.preferencesUnavailable
        }
        next.owners[key.owner]?[key.thread] = value
        try persist(next)
        cells[key]?.value = value
        // Never remove an orphan: an ambiguous history commit may still publish it.
    }

    func selectProvider(_ provider: NativeLocalProviderKind, for key: NativeChatModelSelectionKey? = nil) throws {
        #if FUSION_CUSTOM_CATALOG_QA_PROFILE
        guard provider == .custom else { throw NativeModelConnectionError.notConfigured }
        #endif
        guard isLoaded, !invalidChatPreferences, let local = localStore else { throw NativeModelConnectionError.preferencesUnavailable }
        var next = choices(for: key) ?? NativeChatModelChoices(provider: provider, choices: [:])
        let previous = next.choices[provider.rawValue]
        var current = configuredChoice(provider, local: local)
        if !provider.isSubscription { current.maximumTurnOutputTokens = previous?.maximumTurnOutputTokens }
        if previous == nil || previous?.endpoint != current.endpoint { next.choices[provider.rawValue] = current }
        next.provider = provider
        try saveChoice(next, for: key)
        preferencesFailed = false; errorMessage = nil
    }
    /// An explicit owner change invalidates the old model, effort and selection revision.
    func selectCodexConnection(_ connection: NativeCodexConnectionReference,
                               for key: NativeChatModelSelectionKey? = nil) throws {
        let current = choices(for: key)
        let canInitialize = key.map { !$0.isVolatile || volatileCells[$0] != nil } ?? false
        // An imported chat may have no row yet. An explicit connection pick
        // creates that chat's choice, without changing the new-chat default.
        guard isLoaded, !preferencesFailed, !invalidChatPreferences,
              var next = current ?? (canInitialize ? defaultCell.value : nil) else {
            throw NativeModelConnectionError.preferencesUnavailable
        }
        if case .chatGPTRegistration(let id) = connection, !chatGPTRegistrationExists(id) {
            throw NativeModelConnectionError.notConfigured
        }
        guard current == nil || next.choices[NativeLocalProviderKind.codex.rawValue]?.codexConnection != connection ||
              next.provider != .codex else { return }
        if next.choices[NativeLocalProviderKind.codex.rawValue]?.codexConnection != connection {
            next.choices[NativeLocalProviderKind.codex.rawValue] = .init(provider: .codex, endpoint: nil, modelID: nil,
                                                                         codexConnection: connection)
        }
        next.provider = .codex
        try saveChoice(next, for: key)
    }
    func modelID(for provider: NativeLocalProviderKind, local: NativeModelConnectionStore,
                 chat key: NativeChatModelSelectionKey? = nil) -> String? {
        choices(for: key)?.choices[provider.rawValue]?.modelID
    }
    enum CustomModelState { case manual, listed, unavailable }

    func customModelState(for key: NativeChatModelSelectionKey?, local: NativeModelConnectionStore,
                          typedID: String? = nil) -> CustomModelState? {
        guard let choice = choices(for: key)?.choices[NativeLocalProviderKind.custom.rawValue],
              let endpoint = choice.endpoint, let model = typedID ?? choice.modelID,
              NativeModelEndpoint.validModelID(model),
              let connection = local.connections.first(where: { $0.kind == .custom && $0.baseURL.utf8.elementsEqual(endpoint.utf8) }),
              let active = local.activeProvider(for: connection) else { return nil }
        let id = Data(model.utf8)
        let memory = saved?.customCatalogMemory?[Data(active.baseUrl.utf8).base64EncodedString()]
        let seen = memory?.seen.contains(id) == true
        let listed = currentCatalog(for: .custom, local: local).map { catalog in
            catalog.contains { $0.wireID == id }
        } ?? (memory?.lastListed.contains(id) == true)
        return listed ? .listed : seen ? .unavailable : .manual
    }
    func isManualModel(for key: NativeChatModelSelectionKey?, local: NativeModelConnectionStore) -> Bool {
        guard provider(for: key) == .custom else { return false }
        return customModelState(for: key, local: local) == .manual
    }
    func isUnavailableModel(for key: NativeChatModelSelectionKey?, local: NativeModelConnectionStore) -> Bool {
        guard provider(for: key) == .custom else { return false }
        return customModelState(for: key, local: local) == .unavailable
    }
    func reasoningEffort(for key: NativeChatModelSelectionKey? = nil) -> String? {
        choice(for: key)?.reasoningEffort
    }
    func options(for provider: NativeLocalProviderKind, local: NativeModelConnectionStore,
                 chat key: NativeChatModelSelectionKey? = nil) -> [NativeChatModelOption] {
        let connection = provider == .codex ? effectiveCodexConnection(for: key) : nil
        var result = routeAvailable(for: key, provider: provider, local: local)
            ? currentCatalog(for: provider, local: local, codexConnection: connection ?? .managedCodex) ?? [] : []
        if let id = modelID(for: provider, local: local, chat: key), !result.contains(where: { $0.id.utf8.elementsEqual(id.utf8) }) {
            result.insert(.init(id: id, displayName: id), at: 0)
        }
        return result
    }
    func routeAvailable(for key: NativeChatModelSelectionKey?, provider: NativeLocalProviderKind? = nil,
                        local: NativeModelConnectionStore) -> Bool {
        let kind = provider ?? self.provider(for: key)
        guard let route = choices(for: key)?.choices[kind.rawValue] else { return false }
        if kind == .codex {
            guard let connection = effectiveCodexConnection(for: key) else { return false }
            switch connection {
            case .managedCodex: return true
            case .chatGPTRegistration(let id): return chatGPTRegistrationExists(id) && chatGPTGeneration(id) != nil
            }
        }
        if !kind.isSubscription, let named = local.named, let id = route.connectionID {
            guard let record = named.connection(id), record.isEnabled, route.provider == record.runtimeKind,
                  route.endpoint?.utf8.elementsEqual(record.baseURL.utf8) == true,
                  let model = route.modelID else { return false }
            return record.option(model) != nil
        }
        if !kind.isSubscription, local.named != nil { return false }
        return kind.isSubscription || (route.endpoint != nil && !local.hasUnavailablePreferences &&
            local.connections.contains { $0.kind == kind && $0.baseURL == route.endpoint })
    }
    func selectModel(_ id: String, local: NativeModelConnectionStore, chat key: NativeChatModelSelectionKey? = nil) throws {
        let provider = self.provider(for: key)
        guard isLoaded, !preferencesFailed, routeAvailable(for: key, local: local),
              var next = choices(for: key), let old = next.selected,
              options(for: provider, local: local, chat: key).contains(where: { $0.id.utf8.elementsEqual(id.utf8) }) else { throw NativeModelConnectionError.invalidModel }
        guard old.modelID.map({ !$0.utf8.elementsEqual(id.utf8) }) ?? true else { return }
        next.choices[provider.rawValue] = .init(provider: provider, endpoint: old.endpoint, modelID: id,
            manualContextLimit: nil, lastReportedContextLimit: currentCatalog(for: provider, local: local,
                codexConnection: effectiveCodexConnection(for: key) ?? .managedCodex)?.first { $0.id.utf8.elementsEqual(id.utf8) }?.contextAdvertisement.limit,
            maximumTurnOutputTokens: old.maximumTurnOutputTokens, codexConnection: old.codexConnection)
        try saveChoice(next, for: key)
    }
    /// Repairs only this chat after both catalogs commit under the same account admission.
    /// A failed or pending refresh is not evidence that a saved model disappeared.
    func replaceUnavailableCodexModel(local: NativeModelConnectionStore, chat key: NativeChatModelSelectionKey,
                                     connection: NativeCodexConnectionReference,
                                     subscription: NativeCodexSubscriptionStore,
                                     hasProjectReadAccess: Bool) throws -> String? {
        guard isLoaded, !preferencesFailed, !invalidChatPreferences, !key.isVolatile,
              provider(for: key) == .codex, effectiveCodexConnection(for: key) == connection,
              case .chatGPTRegistration(let registration) = connection,
              chatGPTRegistrationExists(registration), let generation = chatGPTGeneration(registration),
              subscription.chatAdmissionID == generation.uuidString,
              subscription.isConnected, subscription.hasLoadedModels, !subscription.loadingModels,
              subscription.activeChatRequestID == nil, subscription.modelStatus == nil,
              subscription.projectModelStatus == nil, let project = subscription.projectModels, !project.isEmpty,
              !isCatalogLoading(for: .codex, codexConnection: connection),
              currentCatalogError(for: .codex, local: local, codexConnection: connection) == nil,
              let cached = currentCatalog(for: .codex, local: local, codexConnection: connection), !cached.isEmpty,
              cached.map(\.wireID) == subscription.models.map({ Data($0.id.utf8) }),
              let savedID = choice(for: key)?.modelID, !savedID.isEmpty else { return nil }
        let admitted = subscription.models.filter { model in
            !model.isHidden && (!hasProjectReadAccess || subscription.projectModelProblem(for: model.id) == nil)
        }
        guard !admitted.contains(where: { $0.id.utf8.elementsEqual(savedID.utf8) }) else { return nil }
        let defaults = project.filter { model in
            model.isDefault && !model.isHidden && admitted.contains {
                $0.id.utf8.elementsEqual(model.id.utf8) && $0.model.utf8.elementsEqual(model.model.utf8)
            }
        }
        guard defaults.count == 1, let replacement = defaults.first else { return nil }
        try selectModel(replacement.id, local: local, chat: key)
        return "Using \(replacement.displayName) because the saved model is no longer available."
    }

    func selectManualModel(_ id: String, local: NativeModelConnectionStore, chat key: NativeChatModelSelectionKey? = nil) throws {
        guard provider(for: key) == .custom, isLoaded, !preferencesFailed,
              NativeModelEndpoint.validModelID(id), routeAvailable(for: key, local: local),
              var next = choices(for: key), let old = next.selected else {
            throw NativeModelConnectionError.invalidModel
        }
        let state = customModelState(for: key, local: local, typedID: id)
        if state == .unavailable { throw NativeModelConnectionError.modelNoLongerListed }
        guard state == .manual else { throw NativeModelConnectionError.invalidModel }
        guard old.modelID.map({ !$0.utf8.elementsEqual(id.utf8) }) ?? true else { return }
        next.choices[NativeLocalProviderKind.custom.rawValue] = .init(provider: .custom, endpoint: old.endpoint, modelID: id,
            manualContextLimit: nil, lastReportedContextLimit: nil, maximumTurnOutputTokens: old.maximumTurnOutputTokens)
        try saveChoice(next, for: key)
    }
    func setContextLimit(_ text: String, for key: NativeChatModelSelectionKey?) throws {
        guard !preferencesFailed, var next = choices(for: key), var route = next.selected, !route.provider.isSubscription else {
            throw NativeModelConnectionError.notConfigured
        }
        route.manualContextLimit = try NativeModelEndpoint.parseUserContextLimit(text).get()
        next.choices[route.provider.rawValue] = route
        try saveChoice(next, for: key)
    }
    func setOutputAllowance(_ text: String, for key: NativeChatModelSelectionKey?) throws {
        guard isLoaded, !preferencesFailed, var next = choices(for: key), var route = next.selected,
              !route.provider.isSubscription else { throw NativeModelConnectionError.notConfigured }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { route.maximumTurnOutputTokens = nil }
        else {
            guard trimmed.utf8.allSatisfy({ (48...57).contains($0) }),
                  let value = Int(trimmed), (64...65_536).contains(value) else {
                throw NativeModelConnectionError.invalidOutputAllowance
            }
            route.maximumTurnOutputTokens = value
        }
        next.choices[route.provider.rawValue] = route
        try saveChoice(next, for: key)
    }
    func modelLimitOverride(kind: NativeLocalProviderKind, endpoint: String,
                            modelID: String) -> NativeModelLimitOverride? {
        _ = modelLimitsRevision
        return saved?.modelLimitOverrides?.first {
            $0.kind == kind && $0.endpoint == endpoint && $0.modelID.utf8.elementsEqual(modelID.utf8)
        }
    }

    func namedModelLimits(for connection: NativeNamedModelConnection, modelID: String) -> NativeNamedModelLimits? {
        if let limits = connection.option(modelID)?.limits { return limits }
        guard let kind = connection.exactLegacyKind,
              let legacy = modelLimitOverride(kind: kind, endpoint: connection.baseURL, modelID: modelID) else { return nil }
        return .init(context: legacy.contextLimit, reply: legacy.requestedReplyLimitTokens)
    }

    func setModelLimitOverride(kind: NativeLocalProviderKind, endpoint: String, modelID: String,
                               contextLimitText: String, requestedReplyLimitText: String) throws {
        guard isLoaded, !preferencesFailed, !invalidChatPreferences, !kind.isSubscription,
              let local = localStore, !local.hasUnavailablePreferences,
              local.connections.contains(where: { $0.kind == kind && $0.baseURL == endpoint }),
              (try? NativeModelEndpoint.canonicalBaseURL(endpoint, kind: kind)) == endpoint,
              NativeModelEndpoint.validModelID(modelID), var next = saved else {
            throw NativeModelConnectionError.notConfigured
        }
        func parse(_ text: String, range: ClosedRange<Int>) throws -> Int? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return nil }
            guard trimmed.utf8.allSatisfy({ (48...57).contains($0) }),
                  let value = Int(trimmed), range.contains(value) else {
                throw NativeModelConnectionError.invalidContextLimit
            }
            return value
        }
        let context = try parse(contextLimitText, range: NativeModelContextCapacity.minimumLimit...NativeModelContextCapacity.maximumLimit)
        let reply = try parse(requestedReplyLimitText, range: 64...32_768)
        var entries = next.modelLimitOverrides ?? []
        entries.removeAll { $0.kind == kind && $0.endpoint == endpoint && $0.modelID.utf8.elementsEqual(modelID.utf8) }
        if context != nil || reply != nil {
            entries.append(.init(kind: kind, endpoint: endpoint, modelID: modelID,
                                 contextLimit: context, requestedReplyLimitTokens: reply))
        }
        next.modelLimitOverrides = entries.isEmpty ? nil : entries
        guard next != saved else { return }
        try persist(next)
        modelLimitsRevision = UUID()
    }
    func setReasoningEffort(_ effort: String?, for key: NativeChatModelSelectionKey?) throws {
        guard isLoaded, !preferencesFailed, var next = choices(for: key), var route = next.selected,
              route.provider.isSubscription, let model = route.modelID else {
            throw NativeModelConnectionError.notConfigured
        }
        if let effort {
            guard NativeModelReasoningEffort.isValid(effort),
                  let local = localStore,
                  let option = currentCatalog(for: route.provider, local: local,
                      codexConnection: effectiveCodexConnection(for: key) ?? .managedCodex)?.first(where: { $0.id.utf8.elementsEqual(model.utf8) }),
                  option.reasoningEfforts?.contains(where: { $0.effort.utf8.elementsEqual(effort.utf8) }) == true else {
                throw NativeModelConnectionError.invalidModel
            }
        }
        guard route.reasoningEffort.map({ Data($0.utf8) }) != effort.map({ Data($0.utf8) }) else { return }
        route.reasoningEffort = effort
        next.choices[route.provider.rawValue] = route
        try saveChoice(next, for: key)
    }
    private func saveChoice(_ choice: NativeChatModelChoices, for key: NativeChatModelSelectionKey?) throws {
        guard !invalidChatPreferences else { throw NativeModelConnectionError.preferencesUnavailable }
        var value = choice
        guard preferencesFailed || value != choices(for: key) else { return }
        value.revision = UUID()
        if let key, key.isVolatile {
            guard let cell = volatileCells[key] else { throw NativeModelConnectionError.notConfigured }
            cell.value = value
            return
        }
        var next = saved ?? SavedChoices(defaults: value)
        if let key {
            guard next.owners[key.owner] != nil else { throw NativeModelConnectionError.preferencesUnavailable }
            next.owners[key.owner]?[key.thread] = value
        } else { next.defaults = value }
        if let route = value.choices[NativeLocalProviderKind.custom.rawValue],
           let endpoint = route.endpoint, let model = route.modelID,
           let local = localStore,
           let connection = local.connections.first(where: { $0.kind == .custom && $0.baseURL.utf8.elementsEqual(endpoint.utf8) }),
           let active = local.activeProvider(for: connection),
           currentCatalog(for: .custom, local: local)?.contains(where: { $0.wireID == Data(model.utf8) }) == true {
            let routeKey = Data(active.baseUrl.utf8).base64EncodedString()
            var memory = next.customCatalogMemory?[routeKey] ?? .init(seen: [], lastListed: [])
            let id = Data(model.utf8)
            if !memory.seen.contains(id) { memory.seen.append(id) }
            if !memory.lastListed.contains(id) { memory.lastListed.append(id) }
            next.customCatalogMemory = next.customCatalogMemory ?? [:]
            next.customCatalogMemory?[routeKey] = memory
        }
        try persist(next)
        if let key { cells[key] = cells[key] ?? NativeChatModelChoiceCell(nil); cells[key]?.value = value }
        else { defaultCell.value = value }
        errorMessage = nil
    }
    private func configuredChoice(_ kind: NativeLocalProviderKind, local: NativeModelConnectionStore, model: String? = nil) -> NativeChatModelChoice {
        let c = local.hasUnavailablePreferences ? nil : local.connections.first { $0.kind == kind }
        return .init(provider: kind, endpoint: kind.isSubscription ? nil : c?.baseURL,
            modelID: kind.isSubscription ? model : c?.modelID, manualContextLimit: kind.isSubscription ? nil : c?.customContextLimit,
            lastReportedContextLimit: kind.isSubscription ? nil : c?.advertisedContextLimit)
    }
    func currentCatalog(for provider: NativeLocalProviderKind, local: NativeModelConnectionStore,
                        codexConnection: NativeCodexConnectionReference = .managedCodex) -> [NativeChatModelOption]? {
        if provider == .codex, case .chatGPTRegistration(let id) = codexConnection {
            guard chatGPTRegistrationExists(id), let generation = chatGPTGeneration(id),
                  chatGPTCatalogGenerations[id] == generation else { return nil }
            return chatGPTCatalogs[id]
        }
        guard provider.isSubscription || (catalogRoutes[provider] != nil && catalogRoutes[provider] == local.catalogRouteID(for: provider)) else { return nil }
        return catalogs[provider]
    }
    func currentCatalogError(for provider: NativeLocalProviderKind, local: NativeModelConnectionStore,
                             codexConnection: NativeCodexConnectionReference = .managedCodex) -> String? {
        if provider == .codex, case .chatGPTRegistration(let id) = codexConnection {
            guard chatGPTRegistrationExists(id), let generation = chatGPTGeneration(id),
                  chatGPTErrorGenerations[id] == generation else { return nil }
            return chatGPTCatalogErrors[id]
        }
        guard provider.isSubscription || catalogRoutes[provider] == local.catalogRouteID(for: provider) else { return nil }
        return catalogErrors[provider]
    }
    func updateCatalog(_ models: [NativeChatModelOption], for provider: NativeLocalProviderKind, routeID: UUID? = nil,
                       codexConnection: NativeCodexConnectionReference = .managedCodex,
                       persistObservation: Bool = true) throws {
        guard isLoaded else { throw NativeModelConnectionError.notLoaded }
        if provider != .codex && codexConnection != .managedCodex { throw NativeModelConnectionError.invalidResponse }
        if case .chatGPTRegistration(let id) = codexConnection {
            guard provider == .codex, chatGPTRegistrationExists(id), let routeID,
                  chatGPTGeneration(id) == routeID else { throw NativeModelConnectionError.notConfigured }
        }
        guard models.count <= 1000, Set(models.map(\.id)).count == models.count,
              models.allSatisfy({ option in
                  guard NativeModelEndpoint.validModelID(option.id), NativeModelEndpoint.validModelID(option.displayName),
                        (provider == .claude || option.reportedResolvedModelID == nil),
                        option.reportedResolvedModelID.map({ $0.utf8.count <= 128 && NativeModelEndpoint.validModelID($0) }) ?? true,
                        provider.isSubscription || (option.reasoningEfforts == nil && option.defaultReasoningEffort == nil),
                        provider == .codex || (!option.isHidden && option.defaultReasoningEffort == nil),
                        option.defaultReasoningEffort.map(NativeModelReasoningEffort.isValid) ?? true else { return false }
                  guard let efforts = option.reasoningEfforts else { return true }
                  return efforts.count <= 32 && Set(efforts.map { Data($0.effort.utf8) }).count == efforts.count &&
                      efforts.allSatisfy {
                          NativeModelReasoningEffort.isValid($0.effort) && $0.description.utf8.count <= 1024 &&
                              !$0.description.unicodeScalars.contains {
                                  CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
                              }
                      } &&
                      (efforts.isEmpty || option.defaultReasoningEffort.map { value in
                          efforts.contains { $0.effort.utf8.elementsEqual(value.utf8) }
                      } ?? true)
              }) else {
            throw NativeModelConnectionError.invalidResponse
        }
        if case .chatGPTRegistration(let id) = codexConnection {
            // Configuration is observed during archive preparation; equal writes cancel that preparation.
            guard chatGPTCatalogs[id] != models || chatGPTCatalogErrors[id] != nil ||
                  chatGPTCatalogGenerations[id] != routeID || chatGPTErrorGenerations[id] != nil else { return }
            chatGPTCatalogs[id] = models; chatGPTCatalogErrors[id] = nil
            chatGPTCatalogGenerations[id] = routeID
            chatGPTErrorGenerations[id] = nil
        } else {
            if persistObservation, provider == .custom, let routeID, let local = localStore,
               local.catalogRouteID(for: .custom) == routeID,
               let connection = local.connections.first(where: { $0.kind == .custom }),
               let endpoint = local.activeProvider(for: connection)?.baseUrl, var next = saved {
                let routeKey = Data(endpoint.utf8).base64EncodedString()
                let listed = Set(models.map(\.wireID))
                let prior = next.customCatalogMemory?[routeKey] ?? .init(seen: [], lastListed: [])
                let seen = Set(prior.seen).union(listed)
                let memory = CustomCatalogMemory(seen: seen.sorted { $0.lexicographicallyPrecedes($1) },
                                                 lastListed: listed.sorted { $0.lexicographicallyPrecedes($1) })
                if memory != prior {
                    next.customCatalogMemory = next.customCatalogMemory ?? [:]
                    next.customCatalogMemory?[routeKey] = memory
                    try persist(next)
                }
            }
            catalogs[provider] = models; catalogErrors[provider] = nil
            catalogRoutes[provider] = routeID
        }
        // Catalog observation never changes an existing chat or its remembered model.
        if persistObservation, !preferencesFailed, provider.isSubscription, codexConnection == .managedCodex,
           var next = defaultCell.value,
           next.choices[provider.rawValue]?.modelID == nil,
           (provider != .codex || next.choices[provider.rawValue]?.codexConnection == codexConnection),
           let first = models.first {
            next.choices[provider.rawValue] = .init(provider: provider, endpoint: nil, modelID: first.id,
                                                      codexConnection: provider == .codex ? codexConnection : nil)
            try saveChoice(next, for: nil)
        }
    }
    func setLoading(_ loading: Bool, provider: NativeLocalProviderKind,
                    codexConnection: NativeCodexConnectionReference = .managedCodex,
                    routeID: UUID? = nil) {
        if provider == .codex, case .chatGPTRegistration(let id) = codexConnection {
            guard chatGPTRegistrationExists(id), let routeID, chatGPTGeneration(id) == routeID else { return }
            if loading {
                chatGPTLoadingGenerations[id] = routeID
                loadingChatGPTRegistrations.insert(id)
                chatGPTCatalogErrors[id] = nil; chatGPTErrorGenerations[id] = nil
            } else if chatGPTLoadingGenerations[id] == routeID {
                chatGPTLoadingGenerations[id] = nil
                loadingChatGPTRegistrations.remove(id)
            }
            return
        }
        if loading { loadingProviders.insert(provider); catalogErrors[provider] = nil }
        else { loadingProviders.remove(provider) }
    }
    func isCatalogLoading(for provider: NativeLocalProviderKind,
                          codexConnection: NativeCodexConnectionReference = .managedCodex) -> Bool {
        if provider == .codex, case .chatGPTRegistration(let id) = codexConnection {
            guard chatGPTRegistrationExists(id), let generation = chatGPTGeneration(id) else { return false }
            return chatGPTLoadingGenerations[id] == generation
        }
        return loadingProviders.contains(provider)
    }
    func catalogFailed(_ provider: NativeLocalProviderKind, message: String,
                       codexConnection: NativeCodexConnectionReference = .managedCodex,
                       routeID: UUID? = nil) {
        if provider == .codex, case .chatGPTRegistration(let id) = codexConnection {
            guard chatGPTRegistrationExists(id), let routeID, chatGPTGeneration(id) == routeID else { return }
            chatGPTCatalogErrors[id] = message; chatGPTErrorGenerations[id] = routeID
            if chatGPTLoadingGenerations[id] == routeID {
                chatGPTLoadingGenerations[id] = nil
                loadingChatGPTRegistrations.remove(id)
            }
            return
        }
        catalogErrors[provider] = message; loadingProviders.remove(provider)
    }
    func clearCatalog(_ provider: NativeLocalProviderKind,
                      codexConnection: NativeCodexConnectionReference = .managedCodex,
                      routeID: UUID? = nil) {
        if provider == .codex, case .chatGPTRegistration(let id) = codexConnection {
            guard chatGPTRegistrationExists(id), let routeID, chatGPTGeneration(id) == routeID else { return }
            chatGPTCatalogs[id] = nil; chatGPTCatalogGenerations[id] = nil
        } else { catalogs[provider] = nil }
    }

    /// One shared request per route. Opening the popover itself never calls this.
    func refreshLocalCatalog(for provider: NativeLocalProviderKind, local: NativeModelConnectionStore,
                             detailModelID: String? = nil, persistObservation: Bool = true,
                             onlyIfUnchecked: Bool = false) async {
        guard isLoaded, !provider.isSubscription, !local.pendingCredentials.contains(provider),
              let connection = local.connections.first(where: { $0.kind == provider }),
              let route = local.catalogRouteID(for: provider) else { return }
        if catalogRoutes[provider] == route {
            if loadingProviders.contains(provider) { return }
            if onlyIfUnchecked, catalogs[provider] != nil || catalogErrors[provider] != nil { return }
        } else {
            clearCatalog(provider)
            catalogErrors[provider] = nil
        }
        let request = UUID()
        catalogRoutes[provider] = route
        catalogRequests[provider] = request
        setLoading(true, provider: provider)
        defer {
            if catalogRequests[provider] == request { setLoading(false, provider: provider) }
        }
        do {
            let models = try await local.discoveredModels(kind: provider, baseURL: connection.baseURL,
                apiKeyUpdate: .unchanged, detailModelID: detailModelID ?? connection.modelID)
            try Task.checkCancellation()
            guard catalogRequests[provider] == request, local.catalogRouteID(for: provider) == route else { return }
            let prior = provider == .ollama ? currentCatalog(for: provider, local: local) ?? [] : []
            try updateCatalog(models.map { model in
                let last = prior.first { $0.id.utf8.elementsEqual(model.id.utf8) }
                return .init(id: model.id, displayName: model.displayName ?? model.id,
                    contextAdvertisement: model.contextAdvertisement,
                    providerMaximumOutputTokens: model.maxOutputTokens ?? last?.providerMaximumOutputTokens,
                    supportsFunctionCalling: model.supportsFunctionCalling ?? last?.supportsFunctionCalling,
                    supportsVision: model.supportsVision ?? last?.supportsVision,
                    supportsReasoning: model.supportsReasoning ?? last?.supportsReasoning)
            }, for: provider, routeID: route, persistObservation: persistObservation)
        } catch {
            guard !Task.isCancelled, catalogRequests[provider] == request,
                  local.catalogRouteID(for: provider) == route else { return }
            catalogFailed(provider, message: (error as? LocalizedError)?.errorDescription ?? "Models could not be loaded. Try again.")
        }
    }
    func configuration(local: NativeModelConnectionStore, chat key: NativeChatModelSelectionKey? = nil,
                       subscriptionModels: [NativeChatModelOption]? = nil,
                       admittedCodexConnection: NativeCodexConnectionReference? = nil,
                       refreshNetwork: Bool = true) throws -> NativeModelConfiguration {
        guard isLoaded, !preferencesFailed, let route = choice(for: key), let model = route.modelID else {
            throw NativeModelConnectionError.notConfigured
        }
        if !route.provider.isSubscription, local.named != nil {
            return try localConfiguration(local: local, route: route, option: nil, refreshNetwork: refreshNetwork)
        }
        guard routeAvailable(for: key, local: local) else { throw NativeModelConnectionError.notConfigured }
        if !route.provider.isSubscription {
            if route.provider == .custom && isUnavailableModel(for: key, local: local) {
                throw NativeModelConnectionError.modelNoLongerListed
            }
            let catalog = currentCatalog(for: route.provider, local: local)
            let option = catalog?.first { $0.id.utf8.elementsEqual(model.utf8) }
            if route.provider != .custom, catalog != nil, option == nil {
                throw NativeModelConnectionError.modelNoLongerListed
            }
            return try localConfiguration(local: local, route: route, option: option, refreshNetwork: refreshNetwork)
        }
        let effectiveConnection = route.provider == .codex ? effectiveCodexConnection(for: key) : nil
        if route.provider == .codex, case .some(.chatGPTRegistration(_)) = effectiveConnection {
            guard admittedCodexConnection == effectiveConnection, subscriptionModels == nil else {
                throw NativeModelConnectionError.notConfigured
            }
        }
        let owned = currentCatalog(for: route.provider, local: local,
                                   codexConnection: effectiveConnection ?? .managedCodex)
        let eligible = (effectiveConnection == nil || effectiveConnection == .managedCodex)
            ? (subscriptionModels ?? owned) : owned
        guard let option = eligible?.first(where: { $0.id.utf8.elementsEqual(model.utf8) }) else {
            throw NativeModelConnectionError.invalidModel
        }
        if let effort = route.reasoningEffort {
            guard route.provider.isSubscription,
                  option.reasoningEfforts?.contains(where: { $0.effort.utf8.elementsEqual(effort.utf8) }) == true else {
                throw NativeModelConnectionError.invalidModel
            }
        }
        return .init(provider: .init(kind: route.provider, providerId: route.provider.rawValue, modelId: model, baseUrl: ""),
                     reasoningEffort: route.reasoningEffort, supportsVision: option.supportsVision)
    }
    func localConfiguration(local: NativeModelConnectionStore, route: NativeChatModelChoice,
                            option: NativeChatModelOption?, refreshNetwork: Bool) throws -> NativeModelConfiguration {
        guard let model = route.modelID else { throw NativeModelConnectionError.notConfigured }
        if let named = local.named {
            guard let id = route.connectionID, let endpoint = route.endpoint,
                  let record = named.connection(id), record.runtimeKind == route.provider else {
                throw NativeNamedModelRouteError.missing
            }
            let limits = namedModelLimits(for: record, modelID: model)
            let defaultRoute = defaultCell.value?.choices[route.provider.rawValue]
            return try local.namedConfiguration(connectionID: id, modelID: model, refreshNetwork: refreshNetwork,
                                                expectedEndpoint: endpoint,
                                                manualLimit: route.manualContextLimit ?? limits?.context,
                                                generalDefaultLimit: defaultRoute?.manualContextLimit,
                                                maximumOutput: route.maximumTurnOutputTokens ?? limits?.reply ?? defaultRoute?.maximumTurnOutputTokens)
        }
        let override = route.endpoint.flatMap { modelLimitOverride(kind: route.provider, endpoint: $0, modelID: model) }
        return try local.chatConfiguration(choice: route, refreshNetwork: refreshNetwork,
                                           supportsFunctionCalling: option?.supportsFunctionCalling,
                                           supportsVision: option?.supportsVision,
                                           providerMaximumOutputTokens: option?.providerMaximumOutputTokens,
                                           settingsContextLimit: option?.contextAdvertisement.limit == nil ? override?.contextLimit : nil,
                                           requestedOutputOverrideTokens: option?.providerMaximumOutputTokens == nil
                                               ? override?.requestedReplyLimitTokens : nil)
    }

    private func validate(_ value: SavedChoices) throws {
        guard value.version == 4, value.owners.count <= 128,
              value.owners.values.reduce(0, { $0 + $1.count }) <= 20_000 else { throw NativeModelConnectionError.preferencesUnavailable }
        if let records = value.customCatalogMemory {
            guard records.count <= 128 else { throw NativeModelConnectionError.preferencesUnavailable }
            for (routeKey, memory) in records {
                guard let bytes = Data(base64Encoded: routeKey), let endpoint = String(data: bytes, encoding: .utf8),
                      Data(endpoint.utf8).base64EncodedString() == routeKey,
                      (try? NativeModelEndpoint.canonicalBaseURL(endpoint, kind: .custom)) == endpoint,
                      memory.seen.count <= 20_000,
                      Set(memory.seen).count == memory.seen.count,
                      Set(memory.lastListed).count == memory.lastListed.count,
                      Set(memory.lastListed).isSubset(of: Set(memory.seen)),
                      memory.seen.allSatisfy({ String(data: $0, encoding: .utf8).map(NativeModelEndpoint.validModelID) == true }) else {
                    throw NativeModelConnectionError.preferencesUnavailable
                }
            }
        }
        if let overrides = value.modelLimitOverrides {
            guard overrides.count <= 128 else { throw NativeModelConnectionError.preferencesUnavailable }
            var identities = Set<Data>()
            for entry in overrides {
                guard !entry.kind.isSubscription,
                      (try? NativeModelEndpoint.canonicalBaseURL(entry.endpoint, kind: entry.kind)) == entry.endpoint,
                      NativeModelEndpoint.validModelID(entry.modelID),
                      entry.contextLimit.map(NativeModelEndpoint.validContextLimit) ?? true,
                      entry.requestedReplyLimitTokens.map({ (64...32_768).contains($0) }) ?? true,
                      entry.contextLimit != nil || entry.requestedReplyLimitTokens != nil else {
                    throw NativeModelConnectionError.preferencesUnavailable
                }
                let identity = Data(entry.kind.rawValue.utf8) + Data([0]) + Data(entry.endpoint.utf8) + Data([0]) + Data(entry.modelID.utf8)
                guard identities.insert(identity).inserted else { throw NativeModelConnectionError.preferencesUnavailable }
            }
        }
        try value.defaults.validate()
        for (owner, chats) in value.owners {
            guard UUID(uuidString: owner)?.uuidString == owner else { throw NativeModelConnectionError.preferencesUnavailable }
            for (thread, choice) in chats {
                guard UUID(uuidString: thread)?.uuidString == thread else { throw NativeModelConnectionError.preferencesUnavailable }
                try choice.validate()
            }
        }
    }
    private static func migrated(_ value: NativeChatModelChoices) throws -> NativeChatModelChoices {
        var copy = value
        if var route = copy.choices[NativeLocalProviderKind.codex.rawValue] {
            guard route.codexConnection == nil else { throw NativeModelConnectionError.preferencesUnavailable }
            route.codexConnection = .managedCodex
            copy.choices[NativeLocalProviderKind.codex.rawValue] = route
        }
        return copy
    }
    private func persistMigration(_ value: SavedChoices) throws {
        try validate(value)
        let data = try JSONEncoder().encode(value)
        guard data.count <= 16_777_216 else { throw NativeModelConnectionError.preferencesUnavailable }
        defaults.set(data, forKey: activeChatPreferencesKey)
        guard synchronize(), defaults.data(forKey: activeChatPreferencesKey) == data else {
            throw NativeModelConnectionError.preferencesUnavailable
        }
    }
    private func persist(_ value: SavedChoices) throws {
        try validate(value)
        let data = try JSONEncoder().encode(value)
        guard data.count <= 16_777_216 else { throw NativeModelConnectionError.preferencesUnavailable }
        defaults.set(data, forKey: activeChatPreferencesKey)
        guard synchronize(), defaults.data(forKey: activeChatPreferencesKey) == data else {
            preferencesFailed = true
            errorMessage = "Chat choices could not be saved. No new request was sent."
            throw NativeModelConnectionError.preferencesUnavailable
        }
        saved = value
    }
}
