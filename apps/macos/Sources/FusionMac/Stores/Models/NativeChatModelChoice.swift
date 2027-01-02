import Foundation
import FusionCore
import Observation

struct NativeChatModelSelectionKey: Hashable, Sendable {
    let ownerID: LocalProfileID
    let threadID: UUID
    let isVolatile: Bool
    var owner: String { ownerID.rawValue.uuidString }
    var thread: String { threadID.uuidString }

    init(ownerID: LocalProfileID, threadID: UUID, isVolatile: Bool = false) {
        self.ownerID = ownerID
        self.threadID = threadID
        self.isVolatile = isVolatile
    }
}

/// Durable, non-secret ownership of a Codex-harness choice.
enum NativeCodexConnectionReference: Codable, Equatable, Hashable, Sendable {
    case managedCodex
    case chatGPTRegistration(UUID)

    private enum CodingKeys: String, CodingKey { case kind, registrationID }
    private enum Kind: String, Codable { case managedCodex, chatGPTRegistration }

    init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        switch try value.decode(Kind.self, forKey: .kind) {
        case .managedCodex:
            guard !value.contains(.registrationID) else { throw DecodingError.dataCorruptedError(forKey: .registrationID, in: value, debugDescription: "Managed Codex has no registration") }
            self = .managedCodex
        case .chatGPTRegistration:
            let raw = try value.decode(String.self, forKey: .registrationID)
            guard let id = UUID(uuidString: raw), id.uuidString == raw else {
                throw DecodingError.dataCorruptedError(forKey: .registrationID, in: value, debugDescription: "Invalid registration ID")
            }
            self = .chatGPTRegistration(id)
        }
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .managedCodex: try value.encode(Kind.managedCodex, forKey: .kind)
        case .chatGPTRegistration(let id):
            try value.encode(Kind.chatGPTRegistration, forKey: .kind)
            try value.encode(id.uuidString, forKey: .registrationID)
        }
    }
}

/// A reference and planning intent, never a credential, live proof or tool grant.
struct NativeChatModelChoice: Codable, Equatable, Sendable {
    let provider: NativeLocalProviderKind
    let endpoint: String?
    let modelID: String?
    var manualContextLimit: Int?
    var lastReportedContextLimit: Int?
    var maximumTurnOutputTokens: Int? = nil
    var reasoningEffort: String? = nil
    var codexConnection: NativeCodexConnectionReference? = nil
    var connectionID: UUID? = nil

    init(provider: NativeLocalProviderKind, endpoint: String?, modelID: String?,
         manualContextLimit: Int? = nil, lastReportedContextLimit: Int? = nil,
         maximumTurnOutputTokens: Int? = nil, reasoningEffort: String? = nil,
         codexConnection: NativeCodexConnectionReference? = nil, connectionID: UUID? = nil) {
        self.provider = provider; self.endpoint = endpoint; self.modelID = modelID
        self.manualContextLimit = manualContextLimit; self.lastReportedContextLimit = lastReportedContextLimit
        self.maximumTurnOutputTokens = maximumTurnOutputTokens
        self.reasoningEffort = reasoningEffort
        self.codexConnection = provider == .codex ? codexConnection ?? .managedCodex : codexConnection
        self.connectionID = connectionID
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.provider == rhs.provider && lhs.endpoint == rhs.endpoint &&
            lhs.modelID.map { Data($0.utf8) } == rhs.modelID.map { Data($0.utf8) } &&
            lhs.manualContextLimit == rhs.manualContextLimit &&
            lhs.lastReportedContextLimit == rhs.lastReportedContextLimit &&
            lhs.maximumTurnOutputTokens == rhs.maximumTurnOutputTokens &&
            lhs.reasoningEffort.map { Data($0.utf8) } == rhs.reasoningEffort.map { Data($0.utf8) } &&
            lhs.codexConnection == rhs.codexConnection && lhs.connectionID == rhs.connectionID
    }

    func validate() throws {
        guard modelID.map(NativeModelEndpoint.validModelID) ?? true,
              manualContextLimit.map(NativeModelEndpoint.validContextLimit) ?? true,
              lastReportedContextLimit.map(NativeModelEndpoint.validContextLimit) ?? true,
              maximumTurnOutputTokens.map({ (64...65_536).contains($0) }) ?? true,
              reasoningEffort.map(NativeModelReasoningEffort.isValid) ?? true,
              reasoningEffort == nil || (provider.isSubscription && modelID != nil) else {
            throw NativeModelConnectionError.preferencesUnavailable
        }
        if provider.isSubscription {
            guard connectionID == nil, endpoint == nil, manualContextLimit == nil, lastReportedContextLimit == nil,
                  maximumTurnOutputTokens == nil else {
                throw NativeModelConnectionError.preferencesUnavailable
            }
        } else if let endpoint {
            let canonical = if connectionID == nil {
                try NativeModelEndpoint.canonicalBaseURL(endpoint, kind: provider)
            } else {
                try NativeNamedModelEndpoint.canonical(endpoint, type: .init(legacyKind: provider))
            }
            guard canonical == endpoint else {
                throw NativeModelConnectionError.preferencesUnavailable
            }
        }
        guard (provider == .codex && codexConnection != nil) || (provider != .codex && codexConnection == nil) else {
            throw NativeModelConnectionError.preferencesUnavailable
        }
    }

    var presentationConnection: NativeModelConnection? {
        guard let endpoint, let modelID else { return nil }
        return .init(kind: provider, baseURL: endpoint, modelID: modelID, customContextLimit: manualContextLimit)
    }
}

struct NativeChatModelChoices: Codable, Equatable, Sendable {
    var provider: NativeLocalProviderKind
    var choices: [String: NativeChatModelChoice]
    var revision = UUID()
    // Older preferences have no per-connection history. Their current route
    // is captured the first time another connection of its kind is chosen.
    var lastNamedChoices: [UUID: NativeChatModelChoice]? = nil
    var selected: NativeChatModelChoice? { choices[provider.rawValue] }

    func validate() throws {
        guard choices.count <= NativeLocalProviderKind.allCases.count else { throw NativeModelConnectionError.preferencesUnavailable }
        for (key, choice) in choices {
            guard choice.provider.rawValue == key else { throw NativeModelConnectionError.preferencesUnavailable }
            try choice.validate()
        }
        if let lastNamedChoices {
            for (id, choice) in lastNamedChoices {
                guard choice.connectionID == id, !choice.provider.isSubscription,
                      choice.endpoint != nil, choice.modelID != nil else {
                    throw NativeModelConnectionError.preferencesUnavailable
                }
                try choice.validate()
            }
        }
    }
}

/// Separate observation cells keep an edit in A from invalidating B's preparation.
@MainActor @Observable final class NativeChatModelChoiceCell {
    var value: NativeChatModelChoices?
    init(_ value: NativeChatModelChoices?) { self.value = value }
}
