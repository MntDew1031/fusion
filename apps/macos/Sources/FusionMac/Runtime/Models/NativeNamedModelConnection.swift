import Foundation

enum NativeNamedModelConnectionType: String, Codable, CaseIterable, Sendable, Identifiable {
    case openAICompatible = "openai-compatible"
    case anthropicCompatible = "anthropic-compatible"
    case ollama

    var id: String { rawValue }

    var label: String {
        switch self {
        case .openAICompatible: "OpenAI-compatible"
        case .anthropicCompatible: "Anthropic-compatible"
        case .ollama: "Ollama"
        }
    }

    var legacyKind: NativeLocalProviderKind {
        switch self {
        case .openAICompatible: .custom
        case .anthropicCompatible: .anthropic
        case .ollama: .ollama
        }
    }

    init(legacyKind: NativeLocalProviderKind) {
        switch legacyKind {
        case .ollama: self = .ollama
        case .anthropic: self = .anthropicCompatible
        default: self = .openAICompatible
        }
    }
}

struct NativeNamedModelOption: Codable, Equatable, Sendable, Identifiable {
    let id: String
    var name: String
    var isManual: Bool = false
    var isVisible: Bool = true
    var limits: NativeNamedModelLimits? = nil
    var wireID: Data { Data(id.utf8) }
}

struct NativeNamedModelLimits: Codable, Equatable, Sendable {
    let context: Int?
    let reply: Int?

    var isValid: Bool {
        (context.map(NativeModelEndpoint.validContextLimit) ?? true) &&
            (reply.map { (64...32_768).contains($0) } ?? true)
    }
}

struct NativeNamedModelAlternateCredential: Codable, Equatable, Sendable {
    let endpoint: String
    let revision: UUID?
}

/// A historical connection check. The on-disk value has no server reply,
/// diagnostic, URL, credential, or other free text.
struct NativeNamedModelTestRecord: Codable, Equatable, Sendable {
    enum Outcome: String, Codable, Sendable {
        case passed, modelListUnavailable, failed
    }

    let outcome: Outcome
    let completedAt: Date

    var isValid: Bool {
        (0...253_402_300_799).contains(completedAt.timeIntervalSince1970)
    }
}

struct NativeNamedModelLegacyProofCredential: Codable, Equatable, Sendable {
    let revision: UUID?
}

struct NativeNamedModelConnection: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    var name: String
    var type: NativeNamedModelConnectionType
    var baseURL: String
    var isEnabled: Bool = true
    var models: [NativeNamedModelOption] = []
    var selectedModelID: String? = nil
    var credentialRevision: UUID? = nil
    var legacyKind: NativeLocalProviderKind? = nil
    var legacyEndpoint: String? = nil
    var customContextLimit: Int? = nil
    var alternateCredential: NativeNamedModelAlternateCredential? = nil
    var awaySettings: NativeAwaySettings? = nil
    var lastTest: NativeNamedModelTestRecord? = nil
    var legacyProofCredential: NativeNamedModelLegacyProofCredential? = nil
    var namedContextProof: NativePersistedContextProof? = nil

    var exactLegacyKind: NativeLocalProviderKind? {
        guard let legacyKind, baseURL == legacyEndpoint, type == .init(legacyKind: legacyKind) else { return nil }
        return legacyKind
    }

    var runtimeKind: NativeLocalProviderKind { exactLegacyKind ?? type.legacyKind }

    func option(_ id: String) -> NativeNamedModelOption? {
        models.first { $0.isVisible && $0.id.utf8.elementsEqual(id.utf8) }
    }

    func hasSameTestRoute(as other: Self) -> Bool {
        id == other.id && type == other.type &&
            baseURL.utf8.elementsEqual(other.baseURL.utf8) &&
            exactLegacyKind == other.exactLegacyKind && credentialRevision == other.credentialRevision &&
            awaySettings == other.awaySettings && alternateCredential == other.alternateCredential
    }
}

/// Native-only configuration evidence carried from admission to completion.
/// Credential revisions identify a saved choice without carrying credentials.
struct NativeNamedModelReplyRoute: Hashable, Sendable {
    let connectionID: UUID
    private let type: NativeNamedModelConnectionType
    private let endpoint: Data
    private let legacyKind: NativeLocalProviderKind?
    private let credentialRevision: UUID?
    private let alternateCredential: NativeNamedModelAlternateCredential?
    private let awaySettings: NativeAwaySettings?

    init(_ record: NativeNamedModelConnection) {
        connectionID = record.id
        type = record.type
        endpoint = Data(record.baseURL.utf8)
        legacyKind = record.exactLegacyKind
        credentialRevision = record.credentialRevision
        alternateCredential = record.alternateCredential
        awaySettings = record.awaySettings
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(connectionID)
        hasher.combine(type.rawValue)
        hasher.combine(endpoint)
        hasher.combine(legacyKind?.rawValue)
        hasher.combine(credentialRevision)
        hasher.combine(alternateCredential?.endpoint)
        hasher.combine(alternateCredential?.revision)
        hasher.combine(awaySettings?.tailscaleAddress)
        hasher.combine(awaySettings?.mode.rawValue)
    }
}

struct NativeNamedModelLegacySnapshot: Codable, Equatable, Sendable {
    var connections: Data? = nil
    var selection: Data? = nil
    var chatChoices: Data? = nil
    var away: Data? = nil

    @MainActor init(defaults: UserDefaults) throws {
        func read(_ key: String) throws -> Data? {
            guard let raw = defaults.object(forKey: key) else { return nil }
            guard let data = raw as? Data else { throw NativeModelConnectionError.preferencesUnavailable }
            return data
        }
        connections = try read("nativeModelConnections.v1")
        selection = try read("nativeChatModelSelection.v1")
        chatChoices = try read("nativeChatModelSelection.v2")
        away = try read("nativeModelAwayRoutes.v1")
    }

    init(connections: Data? = nil, selection: Data? = nil, chatChoices: Data? = nil, away: Data? = nil) {
        self.connections = connections
        self.selection = selection
        self.chatChoices = chatChoices
        self.away = away
    }
}

struct NativeNamedModelDocument: Codable, Equatable, Sendable {
    var version = 2
    var records: [NativeNamedModelConnection] = []
    var defaultConnectionID: UUID? = nil
    var defaultModelID: String? = nil
    var legacy: NativeNamedModelLegacySnapshot? = nil
    var migrationPending = false
}

protocol NativeNamedModelPersisting: Sendable {
    func load() async throws -> NativeNamedModelDocument?
    func replace(_ replacement: NativeNamedModelDocument, expecting prior: NativeNamedModelDocument?) async throws -> Bool
}

struct NativeNamedModelKeyScope: Hashable, Sendable {
    let connectionID: UUID
    let endpoint: String
    let revision: UUID
}

protocol NativeNamedModelCredentialVault: Sendable {
    func load(_ scope: NativeNamedModelKeyScope) async throws -> String?
    func save(_ value: String?, for scope: NativeNamedModelKeyScope) async throws
}

enum NativeNamedModelEndpoint {
    static func canonical(_ input: String, type: NativeNamedModelConnectionType) throws -> String {
        try NativeModelEndpoint.canonicalBaseURL(input, kind: type == .ollama ? .ollama : .custom,
                                                 allowTailscaleName: true, allowPublicHTTPS: true)
    }
}

enum NativeNamedModelRouteError: Error, LocalizedError, Equatable {
    case missing, disabled, modelMissing

    var errorDescription: String? {
        switch self {
        case .missing: "This chat’s connection was removed. Choose a connection to continue."
        case .disabled: "This chat’s connection is off. Turn it on or choose a connection."
        case .modelMissing: "This model is unavailable on the selected connection. Choose a model to continue."
        }
    }
}
