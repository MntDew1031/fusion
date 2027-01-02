import Darwin
import Foundation

/// Provenance of the resolved local model context capacity.
enum NativeModelContextCapacityProvenance: String, Codable, Sendable, Equatable {
    case manual
    case advertised
    case fallback
}

/// Recognizes the same LiteLLM family suffixes as the bundled runtime.
enum NativeLiteLLMQwenFamily {
    case qwen38
    case qwen4

    static func matching(_ modelID: String?) -> Self? {
        guard let modelID, NativeModelEndpoint.validModelID(modelID),
              let match = modelID.firstMatch(of: #/(?i)(?:^|[./:_-])qwen(3\.8|4)(?:[-:][0-9]+(?:\.[0-9]+)?b)?$/#) else {
            return nil
        }
        return match.1 == "3.8" ? .qwen38 : .qwen4
    }
}

/// The only automatic long-context negotiation route currently admitted by Fusion.
///
/// `NativeModelCatalogClient` obtains this value from a bounded successful GET of the
/// canonical local LiteLLM `/v1/models` endpoint. That row may carry a standard
/// top-level capacity field or the deployment-specific `model_info.max_input_tokens`.
/// Parsing remains provider-neutral for diagnostics, but budget authority is granted
/// only after this exact provider, canonical local endpoint, model ID, and value bound
/// are rechecked together. Model names are never used to infer a capacity.
enum NativeQwenContextNegotiation {
    static func supportsModel(_ modelID: String) -> Bool {
        NativeLiteLLMQwenFamily.matching(modelID) != nil
    }
    /// A smaller target cannot improve the Local Worker’s conservative 16K
    /// policy and may not leave room for the fixed probe reservation.
    static let minimumLocalWorkerProbeLimit = NativeModelContextCapacity.fallbackLimit

    static func supportsLocalWorkerProbeTarget(_ limit: Int?) -> Bool {
        guard let limit else { return false }
        return NativeModelEndpoint.validContextLimit(limit) &&
            limit >= minimumLocalWorkerProbeLimit
    }

    static func trustedAdvertisement(
        kind: NativeLocalProviderKind,
        baseURL: String,
        modelID: String,
        advertisedLimit: Int?,
        viaTailscale: Bool = false
    ) -> NativeModelContextAdvertisement {
        guard let advertisedLimit else { return .absent }
        guard kind == .litellm,
              supportsModel(modelID),
              NativeModelEndpoint.validContextLimit(advertisedLimit),
              let canonical = try? NativeModelEndpoint.canonicalBaseURL(baseURL, kind: kind, allowTailscaleName: viaTailscale),
              canonical == baseURL else {
            return .ambiguous
        }
        return .advertised(advertisedLimit)
    }

    /// Returns the one configured target that a marker-verified local probe may
    /// attempt for the exact Qwen LiteLLM route. A manual value is only a probe
    /// target: it does not change the worker's conservative budget by itself.
    static func localWorkerTargetLimit(for connection: NativeModelConnection, viaTailscale: Bool = false) -> Int? {
        guard connection.kind == .litellm,
              supportsModel(connection.modelID),
              let canonical = try? NativeModelEndpoint.canonicalBaseURL(
                  connection.baseURL,
                  kind: connection.kind,
                  allowTailscaleName: viaTailscale
              ),
              canonical == connection.baseURL else {
            return nil
        }
        if let manual = connection.customContextLimit,
           supportsLocalWorkerProbeTarget(manual) {
            return manual
        }
        guard let advertised = connection.advertisedContextLimit,
              supportsLocalWorkerProbeTarget(advertised),
              trustedAdvertisement(
                  kind: connection.kind,
                  baseURL: connection.baseURL,
                  modelID: connection.modelID,
                  advertisedLimit: advertised,
                  viaTailscale: viaTailscale
              ) == .advertised(advertised) else {
            return nil
        }
        return advertised
    }
}

/// Whether the current discovery result carried a usable advertised context limit.
///
/// This is independent from `NativeModelContextCapacityProvenance`: a manually
/// selected limit can be used when advertised metadata is unavailable or
/// ambiguous. Discovery metadata is a provider report only; Fusion does not
/// treat these states as a measured server acceptance limit.
enum NativeModelContextMetadataAvailability: String, Codable, Sendable, Equatable {
    case available
    case unavailable
    case ambiguous
}

/// The effective source Fusion may present for a resolved context capacity.
///
/// A live proof is intentionally separate from the configured provenance. This
/// allows a manually selected or provider-advertised limit to retain its origin
/// while reporting whether an exact live request verified it.
enum NativeModelContextCapacitySource: Sendable, Equatable {
    case fallback
    case manualConfigured
    case serverAdvertised
    case liveProven
}

enum NativeModelContextLiveProofError: Error, Equatable, Sendable {
    case invalidScope
    case insufficientEvidence
}

/// Ephemeral evidence from a controlled request against one exact local model route.
///
/// `serverObservedInputTokens` must come from the serving stack rather than Fusion's
/// character estimate. `requestedOutputTokens` is included because LiteLLM/llama.cpp
/// reserve it in the same context window. Boundary markers must survive at both ends
/// of the input so a nominally accepted but silently truncated request cannot qualify.
struct NativeModelContextLiveProof: Sendable, Equatable {
    let kind: NativeLocalProviderKind
    let canonicalBaseURL: String
    let modelID: String
    let serverObservedInputTokens: Int
    let requestedOutputTokens: Int
    let provenContextLimit: Int
    let viaTailscale: Bool

    init(
        kind: NativeLocalProviderKind,
        baseURL: String,
        modelID: String,
        serverObservedInputTokens: Int,
        requestedOutputTokens: Int,
        preservedBoundaryMarkers: Bool,
        viaTailscale: Bool = false
    ) throws {
        guard !kind.isSubscription,
              NativeModelEndpoint.validModelID(modelID),
              serverObservedInputTokens > 0,
              requestedOutputTokens > 0,
              preservedBoundaryMarkers else {
            throw NativeModelContextLiveProofError.insufficientEvidence
        }
        let canonicalBaseURL: String
        do {
            canonicalBaseURL = try NativeModelEndpoint.canonicalBaseURL(baseURL, kind: kind, allowTailscaleName: viaTailscale)
        } catch {
            throw NativeModelContextLiveProofError.invalidScope
        }
        let (provenContextLimit, overflow) = serverObservedInputTokens.addingReportingOverflow(
            requestedOutputTokens
        )
        guard !overflow, NativeModelEndpoint.validContextLimit(provenContextLimit) else {
            throw NativeModelContextLiveProofError.insufficientEvidence
        }
        self.kind = kind
        self.canonicalBaseURL = canonicalBaseURL
        self.modelID = modelID
        self.serverObservedInputTokens = serverObservedInputTokens
        self.requestedOutputTokens = requestedOutputTokens
        self.provenContextLimit = provenContextLimit
        self.viaTailscale = viaTailscale
    }

    func matches(kind: NativeLocalProviderKind, baseURL: String, modelID: String) -> Bool {
        guard self.kind == kind, self.modelID == modelID,
              let canonical = try? NativeModelEndpoint.canonicalBaseURL(baseURL, kind: kind, allowTailscaleName: viaTailscale) else {
            return false
        }
        return canonical == canonicalBaseURL
    }
}

/// Bounded, provider-neutral representation of a local model's input context capacity.
struct NativeModelContextCapacity: Codable, Sendable, Equatable {
    static let fallbackLimit = 16_384
    static let minimumLimit = 1_000
    static let maximumLimit = 2_000_000

    let limit: Int
    let provenance: NativeModelContextCapacityProvenance
    let advertisedMetadataAvailability: NativeModelContextMetadataAvailability
    private let liveProof: NativeModelContextLiveProof?

    var source: NativeModelContextCapacitySource {
        if liveProof != nil { return .liveProven }
        switch provenance {
        case .manual: return .manualConfigured
        case .advertised: return .serverAdvertised
        case .fallback: return .fallback
        }
    }

    var isMeasuredServerLimit: Bool { liveProof != nil }
    var provenContextLimit: Int? { liveProof?.provenContextLimit }
    var provenOutputReserveTokens: Int? { liveProof?.requestedOutputTokens }

    /// The gateway's JSON guard estimates more densely than native text planning.
    /// This only tightens assembly; exact route/output proof still authorizes frames.
    var conversationPlanningUTF8BytesPerToken: Int {
        liveProof?.kind == .litellm && liveProof.map({ NativeQwenContextNegotiation.supportsModel($0.modelID) }) == true ? 3 : 4
    }

    /// Confirms that this in-memory capacity still carries the exact live proof
    /// for the route and total window that will receive the request. A
    /// `.liveProven` source label alone is insufficient because capacity values
    /// can be passed independently of their eventual provider configuration.
    func hasLiveProof(
        kind: NativeLocalProviderKind,
        baseURL: String,
        modelID: String,
        requestedOutputTokens: Int,
        viaTailscale: Bool = false
    ) -> Bool {
        guard let liveProof, liveProof.viaTailscale == viaTailscale,
              liveProof.matches(kind: kind, baseURL: baseURL, modelID: modelID),
              (64...NativeRuntimeProtocolV3.maximumContextOutputTokens).contains(requestedOutputTokens),
              requestedOutputTokens < limit,
              liveProof.provenContextLimit >= limit else {
            return false
        }
        return true
    }

    init(limit: Int,
         provenance: NativeModelContextCapacityProvenance,
         advertisedMetadataAvailability: NativeModelContextMetadataAvailability? = nil) {
        self.limit = limit
        self.provenance = provenance
        self.advertisedMetadataAvailability = advertisedMetadataAvailability ??
            (provenance == .advertised ? .available : .unavailable)
        self.liveProof = nil
    }

    private init(
        limit: Int,
        provenance: NativeModelContextCapacityProvenance,
        advertisedMetadataAvailability: NativeModelContextMetadataAvailability,
        liveProof: NativeModelContextLiveProof
    ) {
        self.limit = limit
        self.provenance = provenance
        self.advertisedMetadataAvailability = advertisedMetadataAvailability
        self.liveProof = liveProof
    }

    private enum CodingKeys: String, CodingKey {
        case limit
        case provenance
        case advertisedMetadataAvailability
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let limit = try container.decode(Int.self, forKey: .limit)
        let provenance = try container.decode(
            NativeModelContextCapacityProvenance.self,
            forKey: .provenance
        )
        self.init(
            limit: limit,
            provenance: provenance,
            advertisedMetadataAvailability: try container.decodeIfPresent(
                NativeModelContextMetadataAvailability.self,
                forKey: .advertisedMetadataAvailability
            )
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(limit, forKey: .limit)
        try container.encode(provenance, forKey: .provenance)
        try container.encode(advertisedMetadataAvailability, forKey: .advertisedMetadataAvailability)
    }

    /// Applies an exact live proof without changing the selected capacity.
    ///
    /// A mismatched route/model or a probe that covered fewer tokens leaves the
    /// capacity unverified. This prevents missing metadata or a proof for a nearby
    /// model alias from silently raising the request budget.
    func applying(
        liveProof: NativeModelContextLiveProof?,
        kind: NativeLocalProviderKind,
        baseURL: String,
        modelID: String
    ) -> NativeModelContextCapacity {
        guard let liveProof,
              liveProof.matches(kind: kind, baseURL: baseURL, modelID: modelID),
              liveProof.provenContextLimit >= limit else {
            return self
        }
        return .init(
            limit: limit,
            provenance: provenance,
            advertisedMetadataAvailability: advertisedMetadataAvailability,
            liveProof: liveProof
        )
    }

    /// Resolves context capacity given optional manual override and advertised endpoint capacity.
    /// Returns a quiet one-line notice when the server's reported active context window
    /// is smaller than the request that was sent, meaning the server may have cut the text.
    static func truncationNotice(sentEstimatedTokens: Int, reportedLimit: Int, modelName: String) -> String? {
        guard sentEstimatedTokens > reportedLimit, reportedLimit > 0 else { return nil }
        return "The server reports a \(reportedLimit.formatted())-token context window for \(modelName), smaller than the request sent (about \(sentEstimatedTokens.formatted()) tokens), so the server may have cut the text."
    }

    /// Returns a quiet one-line notice when Ollama loaded a smaller context window
    /// than Fusion requested.
    static func smallerThanRequestedNotice(askedTokens: Int, reportedLimit: Int, modelName: String) -> String? {
        guard askedTokens > 0, reportedLimit > 0, reportedLimit < askedTokens else { return nil }
        return "Ollama loaded \(modelName) with \(reportedLimit.formatted()) tokens instead of the \(askedTokens.formatted()) requested. Fusion will use \(reportedLimit.formatted())."
    }

    /// Resolves the num_ctx to request from Ollama: chat limit, then model limit,
    /// then max(ollamaOwnLimit, 16,384) without shrinking a larger Ollama setting;
    /// generalDefault counts only where the server reports nothing.
    static func ollamaRequestedNumCtx(
        chatLimit: Int?,
        modelLimit: Int?,
        ollamaOwnLimit: Int?,
        generalDefault: Int?
    ) -> Int {
        if let chatLimit, chatLimit >= minimumLimit { return chatLimit }
        if let modelLimit, modelLimit >= minimumLimit { return modelLimit }
        if let ollamaOwnLimit, ollamaOwnLimit >= minimumLimit {
            return max(ollamaOwnLimit, fallbackLimit)
        }
        if let generalDefault, generalDefault >= minimumLimit {
            return max(generalDefault, fallbackLimit)
        }
        return fallbackLimit
    }

    static func resolve(manual: Int?, advertised: Int?) -> NativeModelContextCapacity {
        resolve(
            manual: manual,
            advertisement: advertised.map(NativeModelContextAdvertisement.advertised) ?? .absent
        )
    }

    /// Resolves a discovery result while retaining whether unusable metadata was
    /// absent or ambiguous. Neither state can select an advertised capacity.
    static func resolve(
        manual: Int?,
        advertisement: NativeModelContextAdvertisement
    ) -> NativeModelContextCapacity {
        let advertised: Int?
        let advertisedMetadataAvailability: NativeModelContextMetadataAvailability
        switch advertisement {
        case .advertised(let value) where (minimumLimit...maximumLimit).contains(value):
            advertised = value
            advertisedMetadataAvailability = .available
        case .advertised, .ambiguous:
            advertised = nil
            advertisedMetadataAvailability = .ambiguous
        case .absent:
            advertised = nil
            advertisedMetadataAvailability = .unavailable
        }
        if let manual, (minimumLimit...maximumLimit).contains(manual) {
            return .init(limit: manual, provenance: .manual,
                         advertisedMetadataAvailability: advertisedMetadataAvailability)
        }
        if let advertised, (minimumLimit...maximumLimit).contains(advertised) {
            return .init(limit: advertised, provenance: .advertised,
                         advertisedMetadataAvailability: advertisedMetadataAvailability)
        }
        return .init(limit: fallbackLimit, provenance: .fallback,
                     advertisedMetadataAvailability: advertisedMetadataAvailability)
    }
}

/// Ephemeral request configuration. Deliberately not Codable or persisted.
struct NativeModelConfiguration: Sendable, Equatable {
    let provider: NativeLocalModelProvider
    let apiKey: String?
    let subscriptionConnectionID: String?
    let reasoningEffort: String?
    let supportsSubscriptionWorkspaceReads: Bool
    /// Capability snapshots only; the pinned account profile and original native grant govern each operation.
    let supportsSubscriptionWorkspaceMutations: Bool
    let supportsSubscriptionWorkspaceCommands: Bool
    let contextCapacity: NativeModelContextCapacity?
    /// Host-only revocation scope captured even before verification; never expanded-frame authority.
    let contextProofScope: NativeModelContextProofScope?
    let maximumTurnOutputTokens: Int?
    let providerMaximumOutputTokens: Int?
    let requestedOutputOverrideTokens: Int?
    let supportsFunctionCalling: Bool?
    let supportsVision: Bool?
    /// A loaded Ollama model can report 4,096 before the next native
    /// request raises it. Admit that request to the runtime at the normal
    /// automatic floor, while preserving model and chat limits set by the user.
    var chatPlanningContextCapacity: NativeModelContextCapacity? {
        guard provider.kind == .ollama, let contextCapacity else { return contextCapacity }
        let floor = NativeModelContextCapacity.fallbackLimit
        if provider.ollamaGeneralDefaultTokens != nil {
            return .init(limit: max(floor, contextCapacity.limit), provenance: .fallback)
        }
        if contextCapacity.provenance == .advertised && contextCapacity.limit < floor {
            return .init(limit: floor, provenance: .fallback)
        }
        return contextCapacity
    }

    var admitsModelTools: Bool { supportsFunctionCalling != false }
    var effectiveMaximumTurnOutputTokens: Int? {
        provider.kind.isSubscription ? nil : maximumTurnOutputTokens ?? NativeRuntimeGenerateRequest.defaultMaximumTurnOutputTokens
    }
    var admitsWorkspaceBinding: Bool {
        admitsModelTools && (!provider.kind.isSubscription || supportsSubscriptionWorkspaceReads)
    }
    init(provider: NativeLocalModelProvider, apiKey: String? = nil, subscriptionConnectionID: String? = nil,
         reasoningEffort: String? = nil,
         supportsSubscriptionWorkspaceReads: Bool = false, supportsSubscriptionWorkspaceMutations: Bool = false,
         supportsSubscriptionWorkspaceCommands: Bool = false,
         contextCapacity: NativeModelContextCapacity? = nil, maximumTurnOutputTokens: Int? = nil,
         contextProofScope: NativeModelContextProofScope? = nil, supportsFunctionCalling: Bool? = nil, supportsVision: Bool? = nil,
         providerMaximumOutputTokens: Int? = nil, requestedOutputOverrideTokens: Int? = nil) {
        self.provider = provider; self.apiKey = apiKey
        self.subscriptionConnectionID = subscriptionConnectionID
        self.reasoningEffort = reasoningEffort
        let supportsReadBinding = provider.kind == .codex || provider.kind == .claude
        self.supportsSubscriptionWorkspaceReads = supportsReadBinding && supportsSubscriptionWorkspaceReads
        self.supportsSubscriptionWorkspaceMutations = supportsReadBinding &&
            self.supportsSubscriptionWorkspaceReads && supportsSubscriptionWorkspaceMutations
        self.supportsSubscriptionWorkspaceCommands = supportsReadBinding &&
            self.supportsSubscriptionWorkspaceMutations && supportsSubscriptionWorkspaceCommands
        self.contextCapacity = provider.kind.isSubscription ? nil : contextCapacity
        self.contextProofScope = provider.kind.isSubscription ? nil : contextProofScope
        self.supportsFunctionCalling = provider.kind.isSubscription ? nil : supportsFunctionCalling
        self.supportsVision = supportsVision
        self.providerMaximumOutputTokens = provider.kind.isSubscription ? nil : providerMaximumOutputTokens
        self.requestedOutputOverrideTokens = provider.kind.isSubscription ? nil : requestedOutputOverrideTokens
        self.maximumTurnOutputTokens = provider.kind.isSubscription ? nil : maximumTurnOutputTokens
    }
}

func nativeModelCapabilityBadges(tools: Bool?, images: Bool?, reasoning: Bool?) -> [String] {
    [(tools, "Tools"), (images, "Images"), (reasoning, "Reasoning")].compactMap { value, label in
        value == true ? label : nil
    }
}

enum NativeModelAPIKeyUpdate: Sendable { case unchanged, replace(String), remove }

extension NativeLocalProviderKind {
    var displayName: String {
        switch self {
        case .ollama: "Ollama"
        case .llamacpp: "llama.cpp"
        case .litellm: "LiteLLM"
        case .custom: "OpenAI compatible"
        case .openai: "OpenAI"
        case .openrouter: "OpenRouter"
        case .anthropic: "Anthropic"
        case .codex: "Codex"
        case .claude: "Claude Code"
        }
    }
}

struct NativeModelConnection: Codable, Identifiable, Equatable, Sendable {
    private enum AdvertisedContextTrust: Equatable, Sendable {
        case absent
        case verified(Int)
        case rejected

        var limit: Int? {
            guard case .verified(let limit) = self else { return nil }
            return limit
        }

        var advertisement: NativeModelContextAdvertisement {
            switch self {
            case .absent: .absent
            case .verified(let limit): .advertised(limit)
            case .rejected: .ambiguous
            }
        }
    }

    let kind: NativeLocalProviderKind
    let baseURL: String
    let modelID: String
    let customContextLimit: Int?
    private let advertisedContextTrust: AdvertisedContextTrust
    var advertisedContextLimit: Int? { advertisedContextTrust.limit }

    var id: NativeLocalProviderKind { kind }
    var displayName: String { kind.displayName }
    var provider: NativeLocalModelProvider {
        .init(kind: kind, providerId: kind.rawValue, modelId: modelID, baseUrl: baseURL)
    }
    var contextCapacity: NativeModelContextCapacity { contextCapacity(viaTailscale: false) }

    func contextCapacity(viaTailscale: Bool) -> NativeModelContextCapacity {
        // Invalid, public, noncanonical, and subscription routes cannot turn either
        // persisted field into request-budget authority. Saved production connections
        // are canonicalized earlier; this repeat check protects decoded/direct values.
        guard !kind.isSubscription,
              let canonical = try? NativeModelEndpoint.canonicalBaseURL(baseURL, kind: kind, allowTailscaleName: viaTailscale),
              canonical == baseURL else {
            return NativeModelContextCapacity.resolve(
                manual: nil,
                advertisement: advertisedContextTrust == .absent ? .absent : .ambiguous
            )
        }
        return NativeModelContextCapacity.resolve(
            manual: customContextLimit,
            advertisement: advertisedContextTrust.advertisement
        )
    }

    func resolvedContextCapacity(liveProof: NativeModelContextLiveProof?) -> NativeModelContextCapacity {
        contextCapacity.applying(
            liveProof: liveProof,
            kind: kind,
            baseURL: baseURL,
            modelID: modelID
        )
    }

    init(kind: NativeLocalProviderKind, baseURL: String, modelID: String,
         customContextLimit: Int? = nil, advertisedContextLimit: Int? = nil) {
        self.kind = kind
        self.baseURL = baseURL
        self.modelID = modelID
        self.customContextLimit = customContextLimit
        // A raw integer has no catalog/route provenance. Keep the compatibility
        // parameter fail-closed so decoded fixtures and direct callers cannot mint
        // automatic request-budget authority or an advertised UI label.
        self.advertisedContextTrust = advertisedContextLimit == nil ? .absent : .rejected
    }

    /// Creates the ephemeral in-memory result of one matching successful catalog discovery.
    /// The model store supplies the latest route-bound row. The llama.cpp row uses
    /// its active serving context for ordinary chat. The worker still requires the LiteLLM proof.
    static func verifiedAdvertised(
        customContextLimit: Int?,
        evidence: NativeVerifiedModelContextAdvertisement,
        viaTailscale: Bool = false
    ) -> NativeModelConnection {
        let advertisement: NativeModelContextAdvertisement
        if evidence.kind == .llamacpp,
           NativeModelEndpoint.validModelID(evidence.modelID),
           NativeModelEndpoint.validContextLimit(evidence.limit),
           (try? NativeModelEndpoint.canonicalBaseURL(evidence.baseURL, kind: .llamacpp,
                allowTailscaleName: viaTailscale)) == evidence.baseURL {
            advertisement = .advertised(evidence.limit)
        } else {
            advertisement = NativeQwenContextNegotiation.trustedAdvertisement(
                kind: evidence.kind,
                baseURL: evidence.baseURL,
                modelID: evidence.modelID,
                advertisedLimit: evidence.limit,
                viaTailscale: viaTailscale
            )
        }
        let trust: AdvertisedContextTrust
        if case .advertised(let limit) = advertisement {
            trust = .verified(limit)
        } else {
            trust = .rejected
        }
        return .init(
            kind: evidence.kind,
            baseURL: evidence.baseURL,
            modelID: evidence.modelID,
            customContextLimit: customContextLimit,
            advertisedContextTrust: trust
        )
    }

    private init(
        kind: NativeLocalProviderKind,
        baseURL: String,
        modelID: String,
        customContextLimit: Int?,
        advertisedContextTrust: AdvertisedContextTrust
    ) {
        self.kind = kind
        self.baseURL = baseURL
        self.modelID = modelID
        self.customContextLimit = customContextLimit
        self.advertisedContextTrust = advertisedContextTrust
    }

    private enum CodingKeys: String, CodingKey {
        case kind, baseURL, modelID, customContextLimit, advertisedContextLimit
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.kind = try container.decode(NativeLocalProviderKind.self, forKey: .kind)
        self.baseURL = try container.decode(String.self, forKey: .baseURL)
        self.modelID = try container.decode(String.self, forKey: .modelID)
        let rawCustom = try container.decodeIfPresent(Int.self, forKey: .customContextLimit)
        if let rawCustom {
            guard NativeModelEndpoint.validContextLimit(rawCustom) else {
                throw DecodingError.dataCorrupted(DecodingError.Context(
                    codingPath: container.codingPath + [CodingKeys.customContextLimit],
                    debugDescription: "Invalid custom context limit"
                ))
            }
            self.customContextLimit = rawCustom
        } else {
            self.customContextLimit = nil
        }
        let rawAdvertised = try container.decodeIfPresent(Int.self, forKey: .advertisedContextLimit)
        if let rawAdvertised {
            guard NativeModelEndpoint.validContextLimit(rawAdvertised) else {
                throw DecodingError.dataCorrupted(DecodingError.Context(
                    codingPath: container.codingPath + [CodingKeys.advertisedContextLimit],
                    debugDescription: "Invalid advertised context limit"
                ))
            }
        }
        // Server advertisement evidence is deliberately process-local. A persisted
        // integer is retained only as legacy input validation, never as authority.
        self.advertisedContextTrust = rawAdvertised == nil ? .absent : .rejected
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encode(baseURL, forKey: .baseURL)
        try container.encode(modelID, forKey: .modelID)
        try container.encodeIfPresent(customContextLimit, forKey: .customContextLimit)
        // A later process must perform discovery again; do not persist the ephemeral
        // catalog witness or a raw value that could be mistaken for one.
    }

    static let developerDefault = NativeModelConnection(kind: .ollama,
        baseURL: NativeLocalModelProvider.developerDefault.baseUrl,
        modelID: NativeLocalModelProvider.developerDefault.modelId)
}

enum NativeModelConnectionError: Error, LocalizedError, Equatable, Sendable {
#if FUSION_CUSTOM_CATALOG_QA_PROFILE
    case customCatalogQAOnly
#endif
    case invalidEndpoint, invalidModel, invalidKey, invalidContextLimit, invalidOutputAllowance, notConfigured, notLoaded, busy
    case modelNoLongerListed
    case preferencesUnavailable, keychainUnavailable, credentialPending
    case authentication, unreachable, secureConnection, serverFailure, rateLimited, requestRejected
    case localNetworkDenied
    case timedOut, unsupportedDiscovery, invalidResponse, redirect, cancelled
    var errorDescription: String? {
        switch self {
#if FUSION_CUSTOM_CATALOG_QA_PROFILE
        case .customCatalogQAOnly: "Custom catalog QA permits only its pinned 127.0.0.1 fixture."
#endif
        case .invalidEndpoint: "Enter an HTTP or HTTPS endpoint using localhost or a numeric private network address. Remove credentials, queries, fragments, and ambiguous paths."
        case .invalidModel: "The model ID is empty, too long, or contains unsupported characters."
        case .modelNoLongerListed: "The saved model is no longer listed by this server. Refresh the catalog or select an available model."
        case .invalidKey: "The API key must contain 1–1,000 visible ASCII characters without spaces."
        case .invalidContextLimit: "Enter a context limit between 1,000 and 2,000,000 tokens, or leave it blank for automatic."
        case .invalidOutputAllowance: "Enter a local generation output allowance from 64 to 65,536 tokens, or leave it blank for the 32,768-token default."
        case .notConfigured: "Save a model connection before selecting it."
        case .notLoaded: "Model connections are still loading."
        case .credentialPending: "Waiting for this provider’s Keychain access. You can switch providers while it loads."
        case .busy: "A model connection change is already in progress."
        case .preferencesUnavailable: "Saved model settings could not be read or written."
        case .keychainUnavailable: "The model API key could not be accessed in this Mac’s Keychain."
        case .authentication: "The server rejected authentication. Check the API key."
        case .unreachable: "The model server could not be reached. Check its address and network connection, and Fusion's access in System Settings → Privacy & Security → Local Network."
        case .localNetworkDenied: "macOS denied Fusion access to the local network. Allow Fusion in System Settings → Privacy & Security → Local Network, then test again. If Fusion is missing from that list, macOS has not made its permission available there."
        case .secureConnection: "The secure connection to the model server failed. Check its certificate and HTTPS configuration."
        case .serverFailure: "The model server returned a server error. Check the server and try again."
        case .rateLimited: "The model server is busy or rate limited. Wait briefly and try again."
        case .requestRejected: "The model server rejected model discovery. Check its endpoint and connection settings."
        case .timedOut: "The model server did not respond before the connection timeout."
        case .unsupportedDiscovery: "This server does not support model discovery. Enter a model ID manually."
        case .invalidResponse: "The server returned an invalid or oversized model list."
        case .redirect: "The server redirected the request. Enter the final server endpoint directly."
        case .cancelled: "Model discovery was cancelled."
        }
    }
}

enum NativeModelEndpoint {
    static func validModelID(_ value: String) -> Bool {
        (1...200).contains(value.utf8.count) && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && !value.unicodeScalars.contains { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format }
    }
    static let minimumContextLimit = 1_000
    static let maximumContextLimit = 2_000_000
    static let defaultFallbackContextLimit = 16_384

    static func validContextLimit(_ value: Int) -> Bool {
        (minimumContextLimit...maximumContextLimit).contains(value)
    }

    static func parseUserContextLimit(_ text: String) -> Result<Int?, NativeModelConnectionError> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .success(nil) }
        guard let value = Int(trimmed), validContextLimit(value) else {
            return .failure(.invalidContextLimit)
        }
        return .success(value)
    }

    static func validAPIKey(_ value: String) -> Bool {
        (1...1000).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }
    static func canonicalBaseURL(_ input: String, kind: NativeLocalProviderKind,
                                 allowTailscaleName: Bool = false, allowPublicHTTPS: Bool = false) throws -> String {
        guard !kind.isSubscription else { throw NativeModelConnectionError.invalidEndpoint }
        // Reject controls before trimming; URL parsers can otherwise silently remove them.
        guard input.utf16.count <= 500, !input.unicodeScalars.contains(where: {
            $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
        }) else { throw NativeModelConnectionError.invalidEndpoint }
        let raw = input.trimmingCharacters(in: .whitespaces)
        if let fixed = kind.publicAPIEndpoint {
            guard raw == fixed || raw == fixed + "/" else { throw NativeModelConnectionError.invalidEndpoint }
            return fixed
        }
        guard let schemeEnd = raw.range(of: "://"),
              let authority = raw[schemeEnd.upperBound...].split(separator: "/", omittingEmptySubsequences: false).first,
              !authority.hasSuffix(":") else { throw NativeModelConnectionError.invalidEndpoint }
        guard !raw.contains("%"), !raw.contains("\\"), !raw.contains("?"), !raw.contains("#"),
              var c = URLComponents(string: raw), let scheme = c.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let rawHost = c.host,
              c.user == nil, c.password == nil,
              c.port == nil || (1...65535).contains(c.port!) else { throw NativeModelConnectionError.invalidEndpoint }
        var host = rawHost.lowercased().replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "")
        if host.contains(":") {
            var address = in6_addr()
            guard host.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else { throw NativeModelConnectionError.invalidEndpoint }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else { throw NativeModelConnectionError.invalidEndpoint }
            host = String(cString: buffer)
        }
        if host.hasSuffix("."), NativeAwayRouting.isLocalDNSHost(host) { host.removeLast() }
        guard isLocalHost(host) || NativeAwayRouting.isLocalDNSHost(host)
                || (allowTailscaleName && NativeAwayRouting.isTailscaleHost(host))
                || (allowPublicHTTPS && scheme == "https" && isPublicEndpointHost(host)) else {
            throw NativeModelConnectionError.invalidEndpoint
        }
        let path = c.percentEncodedPath
        let pathAllowed = Set("/ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._~-")
        guard path.allSatisfy({ pathAllowed.contains($0) }), !path.contains("//"),
              !path.split(separator: "/", omittingEmptySubsequences: true).contains(where: { $0 == "." || $0 == ".." }) else {
            throw NativeModelConnectionError.invalidEndpoint
        }
        var canonicalPath = path.hasSuffix("/") ? String(path.dropLast()) : path
        if kind == .ollama {
            if canonicalPath.hasSuffix("/v1") { canonicalPath = String(canonicalPath.dropLast(3)) }
        } else if !canonicalPath.hasSuffix("/v1") { canonicalPath += "/v1" }
        c.scheme = scheme
        c.host = host.contains(":") ? "[\(host)]" : host
        if (scheme == "http" && c.port == 80) || (scheme == "https" && c.port == 443) { c.port = nil }
        c.path = canonicalPath
        guard let result = c.string, result.utf16.count <= 500 else { throw NativeModelConnectionError.invalidEndpoint }
        return result
    }

    private static func isPublicEndpointHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 253 else { return false }
        var address = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 || host.contains(":") { return true }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 1 else { return false }
        return labels.allSatisfy { label in
            guard (1...63).contains(label.utf8.count), label.first != "-", label.last != "-" else { return false }
            return label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }
    private static func isLocalHost(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".localhost") {
            let alphanumeric: (UInt8) -> Bool = { (97...122).contains($0) || (48...57).contains($0) }
            return host.utf8.count <= 253 && host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
                let bytes = Array(label.utf8)
                guard let first = bytes.first, let last = bytes.last, bytes.count <= 63,
                      alphanumeric(first), alphanumeric(last) else { return false }
                return bytes.allSatisfy { alphanumeric($0) || $0 == 45 }
            }
        }
        var v4 = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
            let octets = host.split(separator: ".").compactMap { Int($0) }
            guard octets.count == 4 else { return false }
            let a = octets[0], b = octets[1]
            return a == 10 || a == 127 || (a == 100 && (64...127).contains(b)) || (a == 169 && b == 254)
                || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
        }
        var v6 = in6_addr()
        guard host.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 else { return false }
        return withUnsafeBytes(of: v6) { bytes in
            let loopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
            return loopback || (bytes[0] & 0xFE) == 0xFC || (bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80)
        }
    }
}
