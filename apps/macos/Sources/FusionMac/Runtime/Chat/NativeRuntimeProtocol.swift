import CryptoKit
import Foundation
import FusionCore
import Security

enum NativeRuntimeProtocolV3 {
    static let name = "fusion.native-runtime"
    static let version = 3
    static let maximumFileTextBytes = 16_384
    static let fileProposalToolName = "proposeNativeFile"
    static let maximumSafeSequence = 9_007_199_254_740_991
    static let bootstrapSecretEnvironment = "FUSION_NATIVE_RUNTIME_BOOTSTRAP_SECRET"
    static let authenticationAlgorithm = "HMAC-SHA256"
    static let maximumFrameBytes = 4_194_304
    static let maximumRequestFrameBytes = 4_194_304
    static let maximumGeneralRequestFrameBytes = 65_536
    static let maximumGeneralResponseFrameBytes = 262_144
    static let maximumPromptCharacters = 32_768
    // Share the runtime's bounded envelope; token/byte checks still decide fit.
    // Twenty slots caused short chats to summarize every five exchanges.
    static let maximumHistoryMessages = 60
    static let maximumConversationCharacters = 65_536
    /// A local request carrying the authenticated context-policy contract may
    /// use a larger text envelope. The bundled runtime still accounts the
    /// complete serialized provider body before every dispatch, and the fixed
    /// authenticated frame ceiling remains authoritative.
    static let maximumContextPromptCharacters = 524_288
    static let maximumContextConversationCharacters = 524_288
    static let maximumContextOutputTokens = 32_768
    static let maximumOutputBytes = 262_144
    static let maximumBufferedEvents = 128
    static let maximumTokenCount: UInt64 = 1_000_000_000
    static let contextPolicyVersion = 1
    static let contextAccountingPolicy = "estimated-openai-compatible-body-v1"
    static let maximumFinishReasonBytes = 80
    // Use the already supported ceiling for ordinary turns: real subscription
    // continuations can exceed one minute. Explicit caller deadlines and Stop
    // remain authoritative; this does not extend cleanup or approval lifetimes.
    static let defaultTimeout: Duration = .seconds(120)
    static let maximumTimeout: Duration = .seconds(120)
    static let workspaceTimeout: Duration = .seconds(600)
    // Must stay in step with RUNTIME_LIMITS.maximumExecutionWaitMs in
    // apps/macos/Runtime/protocol.ts: the capability handshake compares them
    // for exact equality. Five seconds of slack above the longest permitted
    // command so the host, not this fence, reports the timeout.
    static let maximumExecutionWait: Duration = .seconds(605)
    static let maximumExecutionWaitMilliseconds = 605_000
    static let maximumApprovalWait: Duration = .seconds(600)
    static let maximumApprovalWaitMilliseconds = 600_000
}

// Preserve source compatibility for existing callers while upgrading the wire.
typealias NativeRuntimeProtocolV2 = NativeRuntimeProtocolV3
typealias NativeRuntimeProtocolV1 = NativeRuntimeProtocolV3

enum NativeRuntimeFileMode: String, Codable, Sendable { case create, replace }

/// A narrow, authenticated execution profile selected by the native host.
/// Provider-specific transport settings are derived inside the trusted runtime;
/// they never cross the Swift/TypeScript boundary.
enum NativeRuntimeInferenceProfile: String, Codable, Sendable {
    case contextSummary = "context-summary"
    /// Marks an isolated local-worker run even when it has no command
    /// declaration and therefore uses the ordinary workspace-v1 shape.
    case localWorker = "local-worker"
}

private enum NativeRuntimeFileValidation {
    static func contextID(_ value: String) -> Bool {
        UUID(uuidString: value)?.uuidString.lowercased() == value
    }
    static func text(_ value: String) -> Bool {
        value.utf8.count <= NativeRuntimeProtocolV2.maximumFileTextBytes && !value.unicodeScalars.contains { $0.value == 0 }
    }
    static func displayName(_ value: String, maximum: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= maximum && !value.unicodeScalars.contains {
            $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
        }
    }
    static func suggestedName(_ value: String) -> Bool {
        displayName(value, maximum: 255) && value != "." && value != ".." && !value.contains("/") && !value.contains("\\")
    }
}

/// Supplied text and an inert native context stamp, never filesystem authority.
struct NativeRuntimeFileAssistance: Codable, Equatable, Sendable {
    let version = 1
    let contextID: String
    let mode: NativeRuntimeFileMode
    let displayName: String?
    let text: String?

    init(contextID: String, mode: NativeRuntimeFileMode, displayName: String? = nil, text: String? = nil) throws {
        guard NativeRuntimeFileValidation.contextID(contextID) else { throw NativeRuntimeError.malformedResponse }
        switch mode {
        case .create: guard displayName == nil, text == nil else { throw NativeRuntimeError.malformedResponse }
        case .replace:
            guard let displayName, let text, NativeRuntimeFileValidation.displayName(displayName, maximum: 1024),
                  NativeRuntimeFileValidation.text(text) else { throw NativeRuntimeError.malformedResponse }
        }
        self.contextID = contextID; self.mode = mode; self.displayName = displayName; self.text = text
    }

    private enum CodingKeys: String, CodingKey { case version, contextID = "contextId", mode, displayName, text }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let mode = try values.decode(NativeRuntimeFileMode.self, forKey: .mode)
        try requireNativeKeys(decoder, exact: mode == .create ? ["version", "contextId", "mode"] : ["version", "contextId", "mode", "displayName", "text"])
        guard try values.decode(Int.self, forKey: .version) == 1 else { throw NativeRuntimeError.malformedResponse }
        try self.init(contextID: values.decode(String.self, forKey: .contextID), mode: mode,
            displayName: values.decodeIfPresent(String.self, forKey: .displayName), text: values.decodeIfPresent(String.self, forKey: .text))
    }
}

/// An inert runtime proposal. Only a separate native review owner can apply it.
struct NativeRuntimeFileProposal: Codable, Equatable, Sendable {
    let version = 1
    let contextID: String
    let mode: NativeRuntimeFileMode
    let text: String
    let suggestedName: String?

    init(contextID: String, mode: NativeRuntimeFileMode, text: String, suggestedName: String? = nil) throws {
        guard NativeRuntimeFileValidation.contextID(contextID), NativeRuntimeFileValidation.text(text) else { throw NativeRuntimeError.malformedResponse }
        switch mode {
        case .replace: guard suggestedName == nil else { throw NativeRuntimeError.malformedResponse }
        case .create: guard let suggestedName, NativeRuntimeFileValidation.suggestedName(suggestedName) else { throw NativeRuntimeError.malformedResponse }
        }
        self.contextID = contextID; self.mode = mode; self.text = text; self.suggestedName = suggestedName
    }
    func matches(_ context: NativeRuntimeFileAssistance) -> Bool { contextID == context.contextID && mode == context.mode }
    private enum CodingKeys: String, CodingKey { case version, contextID = "contextId", mode, text, suggestedName }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let mode = try values.decode(NativeRuntimeFileMode.self, forKey: .mode)
        try requireNativeKeys(decoder, exact: mode == .replace ? ["version", "contextId", "mode", "text"] : ["version", "contextId", "mode", "text", "suggestedName"])
        guard try values.decode(Int.self, forKey: .version) == 1 else { throw NativeRuntimeError.malformedResponse }
        try self.init(contextID: values.decode(String.self, forKey: .contextID), mode: mode,
            text: values.decode(String.self, forKey: .text), suggestedName: values.decodeIfPresent(String.self, forKey: .suggestedName))
    }
}

struct NativeRuntimeTokenUsage: Equatable, Sendable {
    let inputTokens: UInt64?
    let outputTokens: UInt64?
    let totalTokens: UInt64?
    let reportedCostMicros: UInt64?

    init(inputTokens: UInt64? = nil, outputTokens: UInt64? = nil, totalTokens: UInt64? = nil,
         reportedCostMicros: UInt64? = nil) throws {
        let values = [inputTokens, outputTokens, totalTokens]
        guard values.contains(where: { $0 != nil }) || reportedCostMicros != nil,
              values.allSatisfy({ ($0 ?? 0) <= NativeRuntimeProtocolV1.maximumTokenCount }),
              (reportedCostMicros ?? 0) <= 1_000_000_000_000 else {
            throw NativeRuntimeError.malformedResponse
        }
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.totalTokens = totalTokens
        self.reportedCostMicros = reportedCostMicros
    }
}

/// Inert request telemetry; authentication, admission and request identity belong
/// to the supervisor. These values cannot grant continuation or tool authority.
struct NativeRuntimeContextProgress: Equatable, Sendable {
    enum Phase: String, Decodable, Sendable { case summarizing, ready }
    let phase: Phase
    let coveredCycles: Int
    let summaryRequests: Int

    init(phase: Phase, coveredCycles: Int, summaryRequests: Int) throws {
        guard (1...512).contains(coveredCycles), (1...32).contains(summaryRequests) else {
            throw NativeRuntimeError.malformedResponse
        }
        self.phase = phase; self.coveredCycles = coveredCycles; self.summaryRequests = summaryRequests
    }
}

struct NativeRuntimeContextCharge: Decodable, Equatable, Sendable {
    let reservedInputTokens: Int
    let reservedOutputTokens: Int
    let reported: NativeRuntimeTokenUsage?
    let estimatedInputTokens: Int?

    init(reservedInputTokens: Int, reservedOutputTokens: Int, reported: NativeRuntimeTokenUsage? = nil,
         estimatedInputTokens: Int? = nil) throws {
        guard (1_000...2_000_000).contains(reservedInputTokens), (64...1_024).contains(reservedOutputTokens),
              estimatedInputTokens.map({ $0 >= 0 && UInt64($0) <= NativeRuntimeProtocolV1.maximumTokenCount }) ?? true else {
            throw NativeRuntimeError.malformedResponse
        }
        self.reservedInputTokens = reservedInputTokens
        self.reservedOutputTokens = reservedOutputTokens
        self.reported = reported
        self.estimatedInputTokens = estimatedInputTokens
    }

    private enum CodingKeys: String, CodingKey { case reservedInputTokens, reservedOutputTokens, reported, estimatedInputTokens }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        var keys: Set<String> = ["reservedInputTokens", "reservedOutputTokens"]
        if values.contains(.reported) { keys.insert("reported") }
        if values.contains(.estimatedInputTokens) { keys.insert("estimatedInputTokens") }
        try requireNativeKeys(decoder, exact: keys)
        let reported: NativeRuntimeTokenUsage?
        if values.contains(.reported) {
            reported = try values.decode(NativeRuntimeTokenUsage.self, forKey: .reported)
        } else { reported = nil }
        try self.init(reservedInputTokens: values.decode(Int.self, forKey: .reservedInputTokens),
                      reservedOutputTokens: values.decode(Int.self, forKey: .reservedOutputTokens), reported: reported,
                      estimatedInputTokens: values.contains(.estimatedInputTokens)
                        ? values.decode(Int.self, forKey: .estimatedInputTokens) : nil)
    }
}

struct NativeRuntimeContextSettlement: Equatable, Sendable {
    static let maximumCharges = 16
    let charges: [NativeRuntimeContextCharge]
    let cleanupConfirmed: Bool

    let estimatedInputTokens: Int?

    init(charges: [NativeRuntimeContextCharge], cleanupConfirmed: Bool, estimatedInputTokens: Int? = nil) throws {
        guard charges.count <= Self.maximumCharges else { throw NativeRuntimeError.malformedResponse }
        self.charges = charges; self.cleanupConfirmed = cleanupConfirmed
        self.estimatedInputTokens = estimatedInputTokens
    }
}

enum NativeChatRole: String, Codable, Sendable {
    case user
    case assistant
}

struct NativeChatHistoryMessage: Codable, Equatable, Sendable {
    let role: NativeChatRole
    let content: String
}

/// A request-owned statement of the local model budget that the runtime must
/// apply before every provider dispatch in this generation. The values are
/// derived from one captured native budget resolution and are never persisted.
struct NativeRuntimeContextPolicy: Codable, Equatable, Sendable {
    let version: Int
    let capacityTokens: Int
    let capacityProvenance: NativeModelContextCapacityProvenance
    let outputReserveTokens: Int
    let accountingPolicy: String

    private init(
        capacityTokens: Int,
        capacityProvenance: NativeModelContextCapacityProvenance,
        outputReserveTokens: Int
    ) throws {
        guard Self.isValid(
            version: NativeRuntimeProtocolV3.contextPolicyVersion,
            capacityTokens: capacityTokens,
            outputReserveTokens: outputReserveTokens,
            accountingPolicy: NativeRuntimeProtocolV3.contextAccountingPolicy
        ) else {
            throw NativeRuntimeError.invalidRequest("The local context policy is invalid.")
        }
        version = NativeRuntimeProtocolV3.contextPolicyVersion
        self.capacityTokens = capacityTokens
        self.capacityProvenance = capacityProvenance
        self.outputReserveTokens = outputReserveTokens
        accountingPolicy = NativeRuntimeProtocolV3.contextAccountingPolicy
    }

    init(resolution: NativeChatContextBudgetPolicy.Resolution) throws {
        try self.init(
            capacityTokens: resolution.capacity.limit,
            capacityProvenance: resolution.capacity.provenance,
            outputReserveTokens: resolution.outputReserve
        )
    }

    private enum CodingKeys: String, CodingKey {
        case version, capacityTokens, capacityProvenance, outputReserveTokens, accountingPolicy
    }

    init(from decoder: Decoder) throws {
        try requireNativeKeys(decoder, exact: [
            "version", "capacityTokens", "capacityProvenance", "outputReserveTokens", "accountingPolicy",
        ])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let version = try values.decode(Int.self, forKey: .version)
        let capacityTokens = try values.decode(Int.self, forKey: .capacityTokens)
        let capacityProvenance = try values.decode(NativeModelContextCapacityProvenance.self, forKey: .capacityProvenance)
        let outputReserveTokens = try values.decode(Int.self, forKey: .outputReserveTokens)
        let accountingPolicy = try values.decode(String.self, forKey: .accountingPolicy)
        guard Self.isValid(
            version: version,
            capacityTokens: capacityTokens,
            outputReserveTokens: outputReserveTokens,
            accountingPolicy: accountingPolicy
        ) else {
            throw NativeRuntimeError.malformedResponse
        }
        self.version = version
        self.capacityTokens = capacityTokens
        self.capacityProvenance = capacityProvenance
        self.outputReserveTokens = outputReserveTokens
        self.accountingPolicy = accountingPolicy
    }

    private static func isValid(
        version: Int,
        capacityTokens: Int,
        outputReserveTokens: Int,
        accountingPolicy: String
    ) -> Bool {
        version == NativeRuntimeProtocolV3.contextPolicyVersion
            && (NativeModelContextCapacity.minimumLimit...NativeModelContextCapacity.maximumLimit).contains(capacityTokens)
            && (64...NativeRuntimeProtocolV3.maximumContextOutputTokens).contains(outputReserveTokens)
            && outputReserveTokens < capacityTokens
            && accountingPolicy == NativeRuntimeProtocolV3.contextAccountingPolicy
    }

    /// Leave room for framing, safety margin, and a small input even when a
    /// provider advertises an output limit larger than a quarter of its window.
    static func conversationOutputCeiling(forCapacityTokens capacityTokens: Int) -> Int {
        let framingReserve = min(2_048, max(128, capacityTokens / 8))
        let safetyMargin = max(128, (capacityTokens + 19) / 20)
        return capacityTokens - framingReserve - safetyMargin - 256
    }
}

/// Native-only authority to send one initial generate frame above the ordinary
/// request limit. It is derived from the same live-proven resolution as the
/// encoded context policy, never serialized, and cannot be reconstructed from
/// manual or advertised capacity metadata.
struct NativeRuntimeExpandedFrameAuthorization: Equatable, Sendable {
    private let policy: NativeRuntimeContextPolicy
    private let kind: NativeLocalProviderKind
    private let providerID: String
    private let modelID: String
    private let canonicalBaseURL: String
    private let credentialFingerprint: Data
    private let viaTailscale: Bool

    private init(
        policy: NativeRuntimeContextPolicy,
        provider: NativeLocalModelProvider,
        canonicalBaseURL: String,
        credentialFingerprint: Data
    ) {
        self.policy = policy
        kind = provider.kind
        providerID = provider.providerId
        modelID = provider.modelId
        self.canonicalBaseURL = canonicalBaseURL
        self.credentialFingerprint = credentialFingerprint
        self.viaTailscale = provider.networkRoute?.path == .tailscale
    }

    static func liveProven(
        resolution: NativeChatContextBudgetPolicy.Resolution,
        provider: NativeLocalModelProvider,
        apiKey: String? = nil
    ) throws -> Self? {
        guard resolution.capacity.source == .liveProven,
              resolution.budget.maximumUTF8Bytes >
                NativeChatContextBudget.nativeDefault.maximumUTF8Bytes else {
            return nil
        }
        let viaTailscale = provider.networkRoute?.path == .tailscale
        guard !provider.kind.isSubscription,
              resolution.capacity.hasLiveProof(
                kind: provider.kind,
                baseURL: provider.baseUrl,
                modelID: provider.modelId,
                requestedOutputTokens: resolution.maximumOutputTokens,
                viaTailscale: viaTailscale
              ),
              let canonicalBaseURL = try? NativeModelEndpoint.canonicalBaseURL(
                provider.baseUrl,
                kind: provider.kind,
                allowTailscaleName: viaTailscale
              ) else {
            throw NativeRuntimeError.unsafeCapabilities
        }
        return try Self(
            policy: NativeRuntimeContextPolicy(resolution: resolution),
            provider: provider,
            canonicalBaseURL: canonicalBaseURL,
            credentialFingerprint: Self.fingerprint(apiKey)
        )
    }

    fileprivate func authorizes(
        _ candidate: NativeRuntimeContextPolicy?,
        provider: NativeLocalModelProvider,
        apiKey: String?
    ) -> Bool {
        guard candidate == policy,
              provider.kind == kind,
              provider.providerId == providerID,
              provider.modelId == modelID,
              Self.fingerprint(apiKey) == credentialFingerprint,
              (provider.networkRoute?.path == .tailscale) == viaTailscale,
              let candidateBaseURL = try? NativeModelEndpoint.canonicalBaseURL(
                provider.baseUrl,
                kind: provider.kind,
                allowTailscaleName: viaTailscale
              ) else {
            return false
        }
        return candidateBaseURL == canonicalBaseURL
    }

    private static func fingerprint(_ apiKey: String?) -> Data {
        guard let apiKey else { return Data([0]) }
        return Data(SHA256.hash(data: Data(apiKey.utf8)))
    }
}

enum NativeLocalProviderKind: String, Codable, CaseIterable, Sendable {
    case ollama
    case llamacpp
    case litellm
    case custom
    case openai
    case openrouter
    case anthropic
    case codex
    case claude

    var isSubscription: Bool { self == .codex || self == .claude }
    static let localCases: [Self] = [.ollama, .llamacpp, .litellm, .custom, .openai, .openrouter, .anthropic]

    var publicAPIEndpoint: String? {
        switch self {
        case .openai: "https://api.openai.com/v1"
        case .openrouter: "https://openrouter.ai/api/v1"
        case .anthropic: "https://api.anthropic.com/v1"
        default: nil
        }
    }

    var connectionPickerName: String {
        self == .openai ? "OpenAI (frontier models)" : displayName
    }
}

/// Non-secret provider routing only. Provider credentials belong in Keychain
/// and are deliberately absent from durable provider metadata.
struct NativeModelNetworkRoute: Codable, Hashable, Sendable {
    enum Path: String, Codable, Hashable, Sendable { case home, tailscale }
    let path: Path
    var gatewayMAC: String? = nil
    var fallbackBaseURL: String? = nil
}

struct NativeLocalModelProvider: Codable, Equatable, Sendable {
    let kind: NativeLocalProviderKind
    let providerId: String
    let modelId: String
    let baseUrl: String
    let namedAdapter: NativeNamedModelConnectionType?

    // Only NativeRuntimeWireProvider encodes the one-request route lease.
    private(set) var networkRoute: NativeModelNetworkRoute? = nil
    private(set) var namedReplyRoute: NativeNamedModelReplyRoute? = nil
    var ollamaGeneralDefaultTokens: Int? = nil
    var ollamaPreviousContext: NativeOllamaContextReadback? = nil
    private enum CodingKeys: String, CodingKey { case kind, providerId, modelId, baseUrl, namedAdapter }

    init(kind: NativeLocalProviderKind, providerId: String, modelId: String, baseUrl: String,
         networkRoute: NativeModelNetworkRoute? = nil, namedAdapter: NativeNamedModelConnectionType? = nil,
         namedReplyRoute: NativeNamedModelReplyRoute? = nil) {
        self.kind = kind; self.providerId = providerId; self.modelId = modelId
        self.baseUrl = baseUrl; self.networkRoute = networkRoute
        self.namedAdapter = namedAdapter
        self.namedReplyRoute = namedReplyRoute
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.kind == rhs.kind && lhs.providerId == rhs.providerId && lhs.modelId == rhs.modelId &&
            lhs.baseUrl == rhs.baseUrl && lhs.networkRoute == rhs.networkRoute && lhs.namedAdapter == rhs.namedAdapter &&
            lhs.ollamaGeneralDefaultTokens == rhs.ollamaGeneralDefaultTokens
    }

    var withoutNetworkRoute: Self {
        var provider = Self(kind: kind, providerId: providerId, modelId: modelId, baseUrl: baseUrl, namedAdapter: namedAdapter)
        provider.ollamaGeneralDefaultTokens = ollamaGeneralDefaultTokens
        provider.ollamaPreviousContext = ollamaPreviousContext
        return provider
    }

    static let developerDefault = NativeLocalModelProvider(
        kind: .ollama,
        providerId: "ollama",
        modelId: "qwen3:4b-instruct-2507-q4_K_M",
        baseUrl: "http://127.0.0.1:11434"
    )
}

/// Position supplied only by the trusted planner, never discovered in user text.
struct NativeRuntimeCriticalStateExpectation: Encodable, Equatable, Sendable {
    let version: Int
    let historyIndex: Int
    let receiptCount: Int

    func matches(_ history: [NativeChatHistoryMessage]) -> Bool {
        version == 1 && (1...512).contains(receiptCount)
            && history.indices.contains(historyIndex)
            && history[historyIndex].role == .assistant
    }
}

struct NativeRuntimeRequestWitness: Equatable, Sendable {
    let invocation: Int
    let receiptCount: Int

    init(invocation: Int, receiptCount: Int) throws {
        let maximumInvocations = NativeWorkspaceToolLimits.maximumCalls + NativeBrowserToolLimits.maximumCalls + 1
        guard (1...maximumInvocations).contains(invocation), (1...512).contains(receiptCount) else {
            throw NativeRuntimeError.malformedResponse
        }
        self.invocation = invocation
        self.receiptCount = receiptCount
    }
}

struct NativeRuntimeComposerAttachment: Encodable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let name: String
    let mediaType: String
    let bytes: Data
    var description: String { "NativeRuntimeComposerAttachment([redacted])" }
    var debugDescription: String { description }
}

/// A Memory note copy loses both dispatch and result publication when its vault is forgotten.
final class NativeComposerMemoryPublication: Sendable, Equatable {
    let input = NativeMemoryGrantPublicationGate()
    let result: NativeWorkspacePublicationFence

    init() throws {
        result = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
    }

    static func == (lhs: NativeComposerMemoryPublication, rhs: NativeComposerMemoryPublication) -> Bool { lhs === rhs }
    var isCurrent: Bool { input.isCurrent }

    func revoke() {
        result.revoke()
        input.revoke()
    }
}

struct NativeRuntimeGenerateRequest: Equatable, Sendable {
    let requestID: String
    /// Native-only timestamp used to bound replay admission for local usage.
    let usageCreatedAt: Date
    let prompt: String
    let history: [NativeChatHistoryMessage]
    let provider: NativeLocalModelProvider
    let timeout: Duration
    let maximumOutputTokens: Int
    /// Only ordinary contextual local/API turns use a refreshable generation deadline.
    var usesGenerationIdleTimeout: Bool {
        contextPolicy != nil && inferenceProfile == nil && fileAssistance == nil
    }
    var maximumResponseTextBytes: Int {
        usesGenerationIdleTimeout ? NativeChatLibraryLimits.maximumStreamedAssistantMessageBytes : NativeRuntimeProtocolV1.maximumOutputBytes
    }
    /// One authenticated local generation, including runtime-owned summaries.
    let maximumTurnOutputTokens: Int?
    static let defaultMaximumTurnOutputTokens = 32_768
    let inferenceProfile: NativeRuntimeInferenceProfile?
    let contextPolicy: NativeRuntimeContextPolicy?
    let criticalStateExpectation: NativeRuntimeCriticalStateExpectation?
    /// Host-only admission evidence. This is deliberately absent from the wire
    /// envelope and applies only to the initial generate frame.
    let expandedFrameAuthorization: NativeRuntimeExpandedFrameAuthorization?
    let fileAssistance: NativeRuntimeFileAssistance?
    let attachments: [NativeRuntimeComposerAttachment]
    let attachmentPublication: NativeComposerMemoryPublication?
    let workspace: NativeWorkspaceConfiguration?
    let memory: NativeMemoryConfiguration?
    let apiKey: String?

    /// Opaque send-time connection generation; never encoded or persisted.
    let subscriptionConnectionID: String?
    /// Native-only summary/archived-history intent; never encoded for a provider.
    let subscriptionPurpose: NativeSubscriptionRequestPurpose?
    var isSubscriptionSummary: Bool { subscriptionPurpose == .summary }
    /// Captured subscription preference, revalidated against its current catalog before dispatch.
    let reasoningEffort: String?
    private(set) var browserBinding: NativeBrowserRunBinding?
    private(set) var memoryBinding: NativeMemoryRunBinding?
    private(set) var extensionBinding: NativeExtensionRunBinding?
    /// Skills picked for this message in a ChatGPT or Claude chat. Other chats carry them in `extensionBinding`.
    let subscriptionSkills: [NativeSentSkill]
    var browser: NativeBrowserConfiguration? { browserBinding?.configuration }

    @MainActor func withBrowserChatHistoryBridge(_ bridge: NativeBrowserChatHistoryBridge) -> Self {
        var request = self
        request.browserBinding = browserBinding?.withChatHistoryBridge(bridge)
        return request
    }

    init(
        requestID: String = UUID().uuidString.lowercased(),
        prompt: String,
        history: [NativeChatHistoryMessage] = [],
        provider: NativeLocalModelProvider,
        timeout: Duration? = nil,
        maximumOutputTokens: Int = 2_048,
        maximumTurnOutputTokens: Int? = nil,
        inferenceProfile: NativeRuntimeInferenceProfile? = nil,
        contextPolicy: NativeRuntimeContextPolicy? = nil,
        criticalStateExpectation: NativeRuntimeCriticalStateExpectation? = nil,
        expandedFrameAuthorization: NativeRuntimeExpandedFrameAuthorization? = nil,
        fileAssistance: NativeRuntimeFileAssistance? = nil,
        attachments: [NativeRuntimeComposerAttachment] = [],
        attachmentPublication: NativeComposerMemoryPublication? = nil,
        apiKey: String? = nil,
        workspace: NativeWorkspaceConfiguration? = nil,
        memory: NativeMemoryConfiguration? = nil,
        subscriptionConnectionID: String? = nil,
        subscriptionPurpose: NativeSubscriptionRequestPurpose? = nil,
        reasoningEffort: String? = nil,
        browserBinding: NativeBrowserRunBinding? = nil,
        memoryBinding: NativeMemoryRunBinding? = nil,
        extensionBinding: NativeExtensionRunBinding? = nil,
        subscriptionSkills: [NativeSentSkill] = [],
        usageCreatedAt: Date = Date()
    ) throws {
        guard Self.isValidRequestID(requestID) else {
            throw NativeRuntimeError.invalidRequest("The request identifier is invalid.")
        }
        let maximumPromptCharacters = contextPolicy == nil
            ? NativeRuntimeProtocolV1.maximumPromptCharacters
            : NativeRuntimeProtocolV1.maximumContextPromptCharacters
        let maximumConversationCharacters = contextPolicy == nil
            ? NativeRuntimeProtocolV1.maximumConversationCharacters
            : NativeRuntimeProtocolV1.maximumContextConversationCharacters
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              prompt.utf16.count <= maximumPromptCharacters else {
            throw NativeRuntimeError.invalidRequest("The prompt is empty or too large.")
        }
        guard history.count <= NativeRuntimeProtocolV1.maximumHistoryMessages,
              history.allSatisfy({ !$0.content.isEmpty && $0.content.utf16.count <= maximumPromptCharacters }),
              prompt.utf16.count + history.reduce(0, { $0 + $1.content.utf16.count }) <= maximumConversationCharacters else {
            throw NativeRuntimeError.invalidRequest("The conversation is too large.")
        }
        guard Self.isValidProvider(provider) else {
            throw NativeRuntimeError.invalidRequest("The local model configuration is invalid.")
        }
        if let apiKey, !NativeModelEndpoint.validAPIKey(apiKey) {
            throw NativeRuntimeError.invalidRequest("The model API key is invalid.")
        }
        if provider.kind == .anthropic && provider.namedAdapter == nil && apiKey == nil {
            throw NativeRuntimeError.invalidRequest("An Anthropic API key is required.")
        }
        if let criticalStateExpectation {
            guard !provider.kind.isSubscription, inferenceProfile == nil, contextPolicy != nil,
                  criticalStateExpectation.matches(history) else {
                throw NativeRuntimeError.invalidRequest("Critical tool-state verification is unavailable for this request.")
            }
        }
        if let reasoningEffort {
            guard provider.kind.isSubscription, NativeModelReasoningEffort.isValid(reasoningEffort) else {
                throw NativeRuntimeError.invalidRequest("The reasoning setting is unavailable for this connection.")
            }
        }
        guard expandedFrameAuthorization?.authorizes(
            contextPolicy,
            provider: provider,
            apiKey: apiKey
        ) != false else {
            throw NativeRuntimeError.unsafeCapabilities
        }
        if !attachments.isEmpty {
            guard inferenceProfile == nil, fileAssistance == nil,
                  provider.kind.isSubscription ? contextPolicy == nil && subscriptionPurpose != .summary : contextPolicy != nil else {
                throw NativeRuntimeError.invalidRequest("Remove attachments to use this chat mode.")
            }
            if provider.kind.isSubscription {
                try NativeSubscriptionAttachmentAdmission.validate(attachments, provider: provider.kind)
            }
            guard attachments.count <= NativeComposerAttachment.Limits.maxFiles,
                  attachments.allSatisfy({ $0.bytes.count <= NativeComposerAttachment.Limits.maxImageBytes }),
                  attachments.reduce(0, { $0 + $1.bytes.count }) <= NativeComposerAttachment.Limits.maxTotalBytes else {
                throw NativeRuntimeError.invalidRequest("Attachments exceed the request limit.")
            }
        } else if attachmentPublication != nil {
            throw NativeRuntimeError.unsafeCapabilities
        }
        if provider.kind.isSubscription {
            guard maximumTurnOutputTokens == nil else {
                throw NativeRuntimeError.invalidRequest("Subscription requests do not support a local turn output budget.")
            }
            guard let subscriptionConnectionID, UUID(uuidString: subscriptionConnectionID) != nil else {
                throw NativeRuntimeError.invalidRequest("Reconnect this subscription before sending.")
            }
            guard contextPolicy == nil else {
                throw NativeRuntimeError.invalidRequest("Subscription requests cannot carry a local context policy.")
            }
            guard apiKey == nil, workspace == nil, fileAssistance == nil, memory == nil else {
                throw NativeRuntimeError.invalidRequest("Subscription requests cannot carry local API credentials, raw workspace configuration or file context.")
            }
        } else if subscriptionConnectionID != nil {
            throw NativeRuntimeError.unsafeCapabilities
        }
        if inferenceProfile == .contextSummary {
            guard !provider.kind.isSubscription,
                  contextPolicy == nil, fileAssistance == nil,
                  workspace == nil, browserBinding == nil, memory == nil,
                  subscriptionConnectionID == nil,
                  maximumOutputTokens <= 2_048 else {
                throw NativeRuntimeError.invalidRequest("Context summaries support bounded local text generation only.")
            }
        }
        if inferenceProfile == .localWorker {
            let commandlessWorkspaceHasRawCommand = workspace?.version == 1
                && (workspace?.tools.contains("runCommand") ?? false)
            guard !provider.kind.isSubscription,
                  workspace != nil, contextPolicy != nil, fileAssistance == nil,
                  browserBinding == nil, memory == nil, subscriptionConnectionID == nil,
                  history.isEmpty, !commandlessWorkspaceHasRawCommand else {
                throw NativeRuntimeError.invalidRequest("Local Worker supports a fresh local workspace task only.")
            }
        }
        if workspace?.version == 2, inferenceProfile != .localWorker {
            throw NativeRuntimeError.invalidRequest("Declared workspace commands require the Local Worker profile.")
        }
        guard fileAssistance == nil || (workspace == nil && browserBinding == nil) else {
            throw NativeRuntimeError.invalidRequest("File assistance and agent access cannot share a turn.")
        }
        guard memory == nil || (!provider.kind.isSubscription && workspace == nil && browserBinding == nil && fileAssistance == nil && inferenceProfile == nil) else {
            throw NativeRuntimeError.invalidRequest("Memory tools require a separate local chat grant.")
        }
        guard memory == memoryBinding?.configuration else { throw NativeRuntimeError.unsafeCapabilities }
        // Local coding spans multiple model/tool steps; its total generation
        // budget is separate from each offline command's unchanged time limit.
        let extendedContextDeadline = contextPolicy != nil && !provider.kind.isSubscription
        let ordinaryDeadline = provider.kind.isSubscription || (workspace == nil && browserBinding == nil && memory == nil && !extendedContextDeadline)
        let maximumTimeout = ordinaryDeadline ? NativeRuntimeProtocolV1.maximumTimeout : NativeRuntimeProtocolV1.workspaceTimeout
        let timeout = timeout ?? (ordinaryDeadline ? NativeRuntimeProtocolV1.defaultTimeout : NativeRuntimeProtocolV1.workspaceTimeout)
        let contextualConversation = contextPolicy != nil && inferenceProfile == nil && fileAssistance == nil
        let maximumOutput = provider.kind.isSubscription ? 4_096
            : contextualConversation ? NativeRuntimeProtocolV3.maximumContextOutputTokens : 8_192
        guard timeout >= .seconds(1), timeout <= maximumTimeout,
              (64...maximumOutput).contains(maximumOutputTokens),
              maximumOutputTokens <= 8_192 || (contextPolicy.map {
                  $0.capacityProvenance != .fallback &&
                      maximumOutputTokens <= NativeRuntimeContextPolicy.conversationOutputCeiling(
                          forCapacityTokens: $0.capacityTokens)
              } ?? false) else {
            throw NativeRuntimeError.invalidRequest("The generation limits are invalid.")
        }
        if let maximumTurnOutputTokens, !(64...65_536).contains(maximumTurnOutputTokens) {
            throw NativeRuntimeError.invalidRequest("The turn output budget is invalid.")
        }
        if let contextPolicy, contextPolicy.outputReserveTokens != maximumOutputTokens {
            throw NativeRuntimeError.invalidRequest("The local context policy output reserve must match the generation output limit.")
        }
        self.requestID = requestID
        self.usageCreatedAt = usageCreatedAt
        self.prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        self.history = history
        self.provider = provider
        self.timeout = timeout
        self.maximumOutputTokens = maximumOutputTokens
        self.maximumTurnOutputTokens = maximumTurnOutputTokens
        self.inferenceProfile = inferenceProfile
        self.contextPolicy = contextPolicy
        self.criticalStateExpectation = criticalStateExpectation
        self.expandedFrameAuthorization = expandedFrameAuthorization
        self.fileAssistance = fileAssistance
        self.attachments = attachments
        self.attachmentPublication = attachmentPublication
        self.workspace = workspace
        self.memory = memory
        self.apiKey = apiKey
        self.subscriptionConnectionID = subscriptionConnectionID
        self.subscriptionPurpose = subscriptionPurpose
        self.reasoningEffort = reasoningEffort
        self.browserBinding = browserBinding
        guard extensionBinding == nil || (!provider.kind.isSubscription && inferenceProfile == nil && fileAssistance == nil)
        else { throw NativeRuntimeError.unsafeCapabilities }
        guard subscriptionSkills.isEmpty || (provider.kind.isSubscription && subscriptionPurpose != .summary)
        else { throw NativeRuntimeError.unsafeCapabilities }
        self.memoryBinding = memoryBinding
        self.extensionBinding = extensionBinding
        self.subscriptionSkills = subscriptionSkills
        try NativeSubscriptionRequestContract.validate(self)
    }

    private static func isValidRequestID(_ value: String) -> Bool {
        guard (1...64).contains(value.utf8.count) else { return false }
        return value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) ||
            ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95
        }
    }

    private static func isValidProvider(_ provider: NativeLocalModelProvider) -> Bool {
        if provider.kind.isSubscription {
            return provider.namedAdapter == nil && provider.providerId == provider.kind.rawValue &&
                provider.baseUrl.isEmpty && NativeModelEndpoint.validModelID(provider.modelId)
        }
        if let adapter = provider.namedAdapter {
            guard adapter.legacyKind == provider.kind,
                  UUID(uuidString: provider.providerId)?.uuidString.lowercased() == provider.providerId,
                  (try? NativeNamedModelEndpoint.canonical(provider.baseUrl, type: adapter)) == provider.baseUrl,
                  provider.networkRoute?.fallbackBaseURL == nil else { return false }
        } else if let fixed = provider.kind.publicAPIEndpoint {
            guard provider.networkRoute == nil, provider.baseUrl == fixed else { return false }
        }
        guard (1...80).contains(provider.providerId.count),
              provider.providerId.utf8.allSatisfy({
                  ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) ||
                  ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 46 || $0 == 95
              }),
              NativeModelEndpoint.validModelID(provider.modelId),
              (1...500).contains(provider.baseUrl.utf16.count),
              let components = URLComponents(string: provider.baseUrl),
              components.scheme == "http" || components.scheme == "https",
              components.host != nil,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return false }
        return provider.namedAdapter != nil ||
            (try? NativeModelEndpoint.canonicalBaseURL(provider.baseUrl, kind: provider.kind, allowTailscaleName: provider.networkRoute?.path == .tailscale)) != nil
    }
}

enum NativeRuntimeEvent: Equatable, Sendable {
    case waitingForConnection(NativeLocalProviderKind)
    case accepted
    case delta(String)
    case reasoningDelta(String)
    case answeringModel(String)
    case contextProgress(NativeRuntimeContextProgress)
    case contextSettled(NativeRuntimeContextSettlement)
    case requestWitness(NativeRuntimeRequestWitness)
    case toolActivity(toolName: String, path: String)
    /// A scoped workspace action accepted by the native authority. Counts are
    /// transient UI telemetry, never task receipt or journal data.
    case workspaceToolActivity(toolName: String, path: String, usedCalls: Int, remainingCalls: Int)
    /// A Local Worker host receipt was durably recorded and its authenticated result frame was delivered.
    /// It intentionally carries no tool arguments, file paths, or output.
    case toolReceiptDelivered
    case completed(text: String, finishReason: String?, usage: NativeRuntimeTokenUsage?)
    case fileProposal(text: String, finishReason: String?, usage: NativeRuntimeTokenUsage?, proposal: NativeRuntimeFileProposal)
}

enum NativeRuntimeError: Error, Equatable, LocalizedError, Sendable {
    case invalidRequest(String)
    case runtimeUnavailable
    case projectAccessPreparing
    case busy
    case launchFailed
    case writeFailed
    case authenticationFailed
    case replayedHandshake
    case foreignSession
    case replayedResponse(Int)
    case invalidResponseSequence(expected: Int, actual: Int)
    case unsupportedVersion(Int?)
    case unsupportedContextPolicy
    case unsupportedTurnOutputBudget
    case unsafeCapabilities
    case claudeTextProtocolRejected(NativeClaudeTextDiagnostic)
    case malformedResponse
    case claudeMalformedResponse(NativeClaudeMalformedDiagnostic)
    case unexpectedEvent(String)
    case foreignResponse(expected: String, actual: String)
    case frameTooLarge
    case outputTooLarge
    case timedOut
    case cancelled
    case childExited(Int32)
    case runtimeFailure(code: String, message: String, provider: NativeProviderFailureDetails? = nil)

    var errorDescription: String? {
        switch self {
        case .invalidRequest(let message): message
        case .runtimeUnavailable: "The local model runtime is unavailable."
        case .projectAccessPreparing: "Preparing project tools. Wait a moment, then send your message."
        case .busy: "This model connection is already handling a request."
        case .launchFailed: "The local model runtime could not be started."
        case .writeFailed: "Fusion could not send the request to the local model runtime."
        case .authenticationFailed: "Fusion could not authenticate the local model runtime."
        case .replayedHandshake: "The local model runtime repeated an authentication handshake."
        case .foreignSession: "The local model runtime responded on another authenticated session."
        case .replayedResponse: "The local model runtime replayed a response."
        case .invalidResponseSequence: "The local model runtime skipped an authenticated response."
        case .unsupportedVersion: "The local model runtime is not compatible with this app version."
        case .unsupportedContextPolicy: "Update the local model runtime before sending a context-managed request."
        case .unsupportedTurnOutputBudget: "Update the local model runtime before sending a turn with an output budget."
        case .unsafeCapabilities: "The local runtime requested capabilities that this chat does not grant."
        case .claudeTextProtocolRejected(let diagnostic): diagnostic.message
        case .claudeMalformedResponse(let diagnostic): diagnostic.message
        case .malformedResponse: "The local model runtime returned an invalid response."
        case .unexpectedEvent: "The local model runtime returned an unexpected event."
        case .foreignResponse: "The local model runtime returned a response for another request."
        case .frameTooLarge: "The local model runtime returned an oversized response."
        case .outputTooLarge: NativeRuntimeFailurePresentation.responseStorageLimit
        case .timedOut: NativeRuntimeFailurePresentation.timedOut
        case .cancelled: "The local model request was cancelled."
        case .childExited: "The local model runtime stopped unexpectedly."
        case .runtimeFailure(let code, _, let provider): NativeRuntimeFailurePresentation.message(code: code) + (provider?.notice ?? "")
        }
    }
}

enum NativeJSONLineDecodeEvent: Equatable {
    case line(Data)
    case oversizedFrame
}

/// Incremental UTF-8-agnostic framing. Oversized frames are discarded through
/// their newline so attacker-controlled output cannot grow memory without bound.
struct NativeBoundedJSONLineDecoder {
    private let maximumBytes: Int
    private var pending = Data()
    private var isDiscardingOversizedFrame = false

    init(maximumBytes: Int = NativeRuntimeProtocolV1.maximumFrameBytes) {
        self.maximumBytes = maximumBytes
    }

    mutating func feed(_ chunk: Data) -> [NativeJSONLineDecodeEvent] {
        var remaining = chunk
        var events: [NativeJSONLineDecodeEvent] = []
        while !remaining.isEmpty {
            if isDiscardingOversizedFrame {
                guard let newline = remaining.firstIndex(of: 0x0A) else { return events }
                remaining.removeSubrange(...newline)
                isDiscardingOversizedFrame = false
                continue
            }
            let newline = remaining.firstIndex(of: 0x0A)
            let end = newline ?? remaining.endIndex
            let segment = remaining[..<end]
            if pending.count + segment.count > maximumBytes {
                pending.removeAll(keepingCapacity: true)
                events.append(.oversizedFrame)
                if let newline { remaining.removeSubrange(...newline) }
                else {
                    isDiscardingOversizedFrame = true
                    remaining.removeAll()
                }
                continue
            }
            pending.append(segment)
            guard let newline else { return events }
            remaining.removeSubrange(...newline)
            if pending.last == 0x0D { pending.removeLast() }
            if !pending.isEmpty { events.append(.line(pending)) }
            pending.removeAll(keepingCapacity: true)
        }
        return events
    }

    mutating func finish() -> [NativeJSONLineDecodeEvent] {
        guard !isDiscardingOversizedFrame else {
            isDiscardingOversizedFrame = false
            pending.removeAll()
            return []
        }
        guard !pending.isEmpty else { return [] }
        defer { pending.removeAll(keepingCapacity: true) }
        return [.line(pending)]
    }
}

private struct NativeRuntimeDynamicCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

private func requireNativeKeys(_ decoder: Decoder, exact expected: Set<String>) throws {
    let values = try decoder.container(keyedBy: NativeRuntimeDynamicCodingKey.self)
    guard Set(values.allKeys.map(\.stringValue)) == expected else { throw NativeRuntimeError.malformedResponse }
}

extension NativeRuntimeTokenUsage: Decodable {
    private enum CodingKeys: String, CodingKey { case inputTokens, outputTokens, totalTokens, reportedCostMicros }

    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: NativeRuntimeDynamicCodingKey.self)
        let allowed: Set<String> = ["inputTokens", "outputTokens", "totalTokens", "reportedCostMicros"]
        let keys = Set(raw.allKeys.map(\.stringValue))
        guard !keys.isEmpty, keys.isSubset(of: allowed) else {
            throw NativeRuntimeError.malformedResponse
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func token(_ key: CodingKeys) throws -> UInt64? {
            guard values.contains(key) else { return nil }
            guard try !values.decodeNil(forKey: key) else { throw NativeRuntimeError.malformedResponse }
            let value = try values.decode(UInt64.self, forKey: key)
            guard value <= NativeRuntimeProtocolV1.maximumTokenCount else {
                throw NativeRuntimeError.malformedResponse
            }
            return value
        }
        let cost = values.contains(.reportedCostMicros)
            ? try values.decode(UInt64.self, forKey: .reportedCostMicros) : nil
        try self.init(
            inputTokens: token(.inputTokens),
            outputTokens: token(.outputTokens),
            totalTokens: token(.totalTokens),
            reportedCostMicros: cost
        )
    }
}

struct NativeInvalidToolCallDiagnostic: Equatable, Sendable {
    enum Reason: String, Decodable, Sendable {
        case invalidJSON = "invalid-json"
        case unknownTool = "unknown-tool"
        case invalidArguments = "invalid-arguments"
    }

    let reason: Reason
    let preview: String

    init(reason: Reason, preview: String) throws {
        let allowed = Set("[]{}:,\"x .".utf8)
        guard (1...512).contains(preview.utf8.count), preview.utf8.allSatisfy(allowed.contains) else {
            throw NativeRuntimeError.malformedResponse
        }
        self.reason = reason
        self.preview = preview
    }
}

struct NativeOllamaContextReadback: Codable, Equatable, Sendable {
    let requestedTokens: Int
    let activeTokens: Int

    private enum CodingKeys: String, CodingKey { case requestedTokens, activeTokens }

    init(requestedTokens: Int, activeTokens: Int) throws {
        guard (1_000...2_000_000).contains(requestedTokens), (1_000..<requestedTokens).contains(activeTokens) else {
            throw NativeRuntimeError.malformedResponse
        }
        self.requestedTokens = requestedTokens
        self.activeTokens = activeTokens
    }

    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: NativeRuntimeDynamicCodingKey.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard Set(raw.allKeys.map(\.stringValue)) == ["requestedTokens", "activeTokens"] else {
            throw NativeRuntimeError.malformedResponse
        }
        try self.init(requestedTokens: values.decode(Int.self, forKey: .requestedTokens),
                      activeTokens: values.decode(Int.self, forKey: .activeTokens))
    }
}

struct NativeRuntimeOutputEnvelope: Decodable {
    struct Limits: Decodable {
        struct TurnOutputBudgetSupport: Decodable {
            let version: Int
            let minimumTokens: Int
            let maximumTokens: Int

            private enum CodingKeys: String, CodingKey { case version, minimumTokens, maximumTokens }

            init(from decoder: Decoder) throws {
                try requireNativeKeys(decoder, exact: ["version", "minimumTokens", "maximumTokens"])
                let values = try decoder.container(keyedBy: CodingKeys.self)
                version = try values.decode(Int.self, forKey: .version)
                minimumTokens = try values.decode(Int.self, forKey: .minimumTokens)
                maximumTokens = try values.decode(Int.self, forKey: .maximumTokens)
            }

            func supports(_ amount: Int) -> Bool {
                version == 1 && minimumTokens == 64 && maximumTokens == 65_536
                    && (minimumTokens...maximumTokens).contains(amount)
            }
        }

        struct ContextPolicySupport: Decodable, Equatable {
            let version: Int
            let accountingPolicy: String

            private enum CodingKeys: String, CodingKey { case version, accountingPolicy }

            init(from decoder: Decoder) throws {
                try requireNativeKeys(decoder, exact: ["version", "accountingPolicy"])
                let values = try decoder.container(keyedBy: CodingKeys.self)
                version = try values.decode(Int.self, forKey: .version)
                accountingPolicy = try values.decode(String.self, forKey: .accountingPolicy)
            }

            func supports(_ policy: NativeRuntimeContextPolicy) -> Bool {
                version == policy.version && accountingPolicy == policy.accountingPolicy
            }
        }

        let contextPolicy: ContextPolicySupport?
        let turnOutputBudget: TurnOutputBudgetSupport?
        struct CriticalStateWitnessSupport: Decodable {
            let version: Int
            private enum CodingKeys: String, CodingKey { case version }
            init(from decoder: Decoder) throws {
                try requireNativeKeys(decoder, exact: ["version"])
                version = try decoder.container(keyedBy: CodingKeys.self).decode(Int.self, forKey: .version)
            }
        }
        let criticalStateWitness: CriticalStateWitnessSupport?

        private enum CodingKeys: String, CodingKey { case contextPolicy, turnOutputBudget, criticalStateWitness }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            if values.contains(.contextPolicy) {
                guard try !values.decodeNil(forKey: .contextPolicy) else {
                    throw NativeRuntimeError.malformedResponse
                }
                contextPolicy = try values.decode(ContextPolicySupport.self, forKey: .contextPolicy)
            } else {
                contextPolicy = nil
            }
            if values.contains(.turnOutputBudget) {
                guard try !values.decodeNil(forKey: .turnOutputBudget) else {
                    throw NativeRuntimeError.malformedResponse
                }
                turnOutputBudget = try values.decode(TurnOutputBudgetSupport.self, forKey: .turnOutputBudget)
            } else {
                turnOutputBudget = nil
            }
            if values.contains(.criticalStateWitness) {
                criticalStateWitness = try values.decode(CriticalStateWitnessSupport.self, forKey: .criticalStateWitness)
            } else { criticalStateWitness = nil }
        }
    }

    struct Capabilities: Decodable {
        let generate: Bool
        let cancel: Bool
        let tools: Bool
        let filesystem: Bool
        let toolNames: [String]
        let fileProposals: FileProposals
        let workspaceTools: WorkspaceTools
        let browserTools: BrowserTools?
        struct MemoryTools: Decodable {
            let version: Int
            let toolNames: [String]
            let maximumCallsPerTurn: Int
            private enum CodingKeys: String, CodingKey { case version, toolNames, maximumCallsPerTurn }
            init(from decoder: Decoder) throws {
                try requireNativeKeys(decoder, exact: ["version", "toolNames", "maximumCallsPerTurn"])
                let values = try decoder.container(keyedBy: CodingKeys.self)
                version = try values.decode(Int.self, forKey: .version)
                toolNames = try values.decode([String].self, forKey: .toolNames)
                maximumCallsPerTurn = try values.decode(Int.self, forKey: .maximumCallsPerTurn)
            }
            var isAllowed: Bool { version == 1 && toolNames == NativeMemoryToolLimits.names && maximumCallsPerTurn == NativeMemoryToolLimits.maximumCalls }
        }
        let memoryTools: MemoryTools?
        struct ExtensionTools: Decodable {
            let version: Int
            let maximumCallsPerTurn: Int
            let maximumResultUTF8Bytes: Int
            private enum CodingKeys: String, CodingKey { case version, maximumCallsPerTurn, maximumResultUTF8Bytes }
            init(from decoder: Decoder) throws {
                try requireNativeKeys(decoder, exact: ["version", "maximumCallsPerTurn", "maximumResultUTF8Bytes"])
                let values = try decoder.container(keyedBy: CodingKeys.self)
                version = try values.decode(Int.self, forKey: .version)
                maximumCallsPerTurn = try values.decode(Int.self, forKey: .maximumCallsPerTurn)
                maximumResultUTF8Bytes = try values.decode(Int.self, forKey: .maximumResultUTF8Bytes)
            }
            var isAllowed: Bool { version == 1 && maximumCallsPerTurn == 8 && maximumResultUTF8Bytes == 16_384 }
        }
        let extensionTools: ExtensionTools?
        struct BrowserTools: Decodable {
            let version: Int
            let toolNames: [String]
            let maximumResultUTF8Bytes: Int
            let maximumResultUTF8BytesPerTurn: Int
            let maximumCallsPerTurn: Int
            private enum CodingKeys: String, CodingKey {
                case version, toolNames, maximumResultUTF8Bytes, maximumResultUTF8BytesPerTurn, maximumCallsPerTurn
            }
            init(from decoder: Decoder) throws {
                try requireNativeKeys(decoder, exact: ["version", "toolNames", "maximumResultUTF8Bytes", "maximumResultUTF8BytesPerTurn", "maximumCallsPerTurn"])
                let values = try decoder.container(keyedBy: CodingKeys.self)
                version = try values.decode(Int.self, forKey: .version)
                toolNames = try values.decode([String].self, forKey: .toolNames)
                maximumResultUTF8Bytes = try values.decode(Int.self, forKey: .maximumResultUTF8Bytes)
                maximumResultUTF8BytesPerTurn = try values.decode(Int.self, forKey: .maximumResultUTF8BytesPerTurn)
                maximumCallsPerTurn = try values.decode(Int.self, forKey: .maximumCallsPerTurn)
            }
            var isAllowed: Bool {
                version == 1 && (toolNames == NativeBrowserToolLimits.names || toolNames == NativeBrowserToolLimits.siteTools)
                    && maximumResultUTF8Bytes == NativeBrowserToolLimits.maximumResultBytes
                    && maximumResultUTF8BytesPerTurn == NativeBrowserToolLimits.maximumResultBytesPerTurn
                    && maximumCallsPerTurn == NativeBrowserToolLimits.maximumCalls
            }
        }
        struct FileProposals: Decodable {
            let version: Int
            let modes: [String]
            let maximumTextUTF8Bytes: Int
            let maximumProposalsPerTurn: Int
            private enum CodingKeys: String, CodingKey { case version, modes, maximumTextUTF8Bytes, maximumProposalsPerTurn }
            init(from decoder: Decoder) throws {
                try requireNativeKeys(decoder, exact: ["version", "modes", "maximumTextUTF8Bytes", "maximumProposalsPerTurn"])
                let values = try decoder.container(keyedBy: CodingKeys.self)
                version = try values.decode(Int.self, forKey: .version)
                modes = try values.decode([String].self, forKey: .modes)
                maximumTextUTF8Bytes = try values.decode(Int.self, forKey: .maximumTextUTF8Bytes)
                maximumProposalsPerTurn = try values.decode(Int.self, forKey: .maximumProposalsPerTurn)
            }
        }
        struct WorkspaceTools: Decodable {
            let version: Int
            let approvalToolNames: [String]
            let toolNames: [String]
            let maximumResultUTF8Bytes: Int
            let maximumFileUTF8Bytes: Int
            let maximumFragmentUTF8Bytes: Int
            let maximumReadContextUTF8BytesPerTurn: Int
            let maximumResultUTF8BytesPerTurn: Int
            let maximumFrameBytes: Int

            let maximumCallsPerTurn: Int
            let maximumApprovalWaitMs: Int
            let maximumExecutionWaitMs: Int
            private enum CodingKeys: String, CodingKey {
                case version, approvalToolNames, toolNames, maximumFileUTF8Bytes, maximumFragmentUTF8Bytes, maximumReadContextUTF8BytesPerTurn, maximumResultUTF8BytesPerTurn, maximumFrameBytes, maximumResultUTF8Bytes, maximumCallsPerTurn, maximumApprovalWaitMs, maximumExecutionWaitMs
            }
            init(from decoder: Decoder) throws {
                try requireNativeKeys(decoder, exact: ["version", "approvalToolNames", "toolNames", "maximumFileUTF8Bytes", "maximumFragmentUTF8Bytes", "maximumReadContextUTF8BytesPerTurn", "maximumResultUTF8BytesPerTurn", "maximumFrameBytes", "maximumResultUTF8Bytes", "maximumCallsPerTurn", "maximumApprovalWaitMs", "maximumExecutionWaitMs"])
                let values = try decoder.container(keyedBy: CodingKeys.self)
                version = try values.decode(Int.self, forKey: .version)
                toolNames = try values.decode([String].self, forKey: .toolNames)
                maximumResultUTF8Bytes = try values.decode(Int.self, forKey: .maximumResultUTF8Bytes)
                maximumFileUTF8Bytes = try values.decode(Int.self, forKey: .maximumFileUTF8Bytes)
                maximumFragmentUTF8Bytes = try values.decode(Int.self, forKey: .maximumFragmentUTF8Bytes)
                maximumReadContextUTF8BytesPerTurn = try values.decode(Int.self, forKey: .maximumReadContextUTF8BytesPerTurn)
                maximumResultUTF8BytesPerTurn = try values.decode(Int.self, forKey: .maximumResultUTF8BytesPerTurn)
                maximumFrameBytes = try values.decode(Int.self, forKey: .maximumFrameBytes)

                maximumCallsPerTurn = try values.decode(Int.self, forKey: .maximumCallsPerTurn)
                maximumApprovalWaitMs = try values.decode(Int.self, forKey: .maximumApprovalWaitMs)
                maximumExecutionWaitMs = try values.decode(Int.self, forKey: .maximumExecutionWaitMs)
                approvalToolNames = try values.decode([String].self, forKey: .approvalToolNames)
            }
        }
        var isAllowed: Bool {
            (browserTools?.isAllowed ?? true) && (memoryTools?.isAllowed ?? true) && (extensionTools?.isAllowed ?? true) && generate && cancel && tools && !filesystem && toolNames == [NativeRuntimeProtocolV2.fileProposalToolName]
                && fileProposals.version == 1 && fileProposals.modes == ["create", "replace"]
                && fileProposals.maximumTextUTF8Bytes == NativeRuntimeProtocolV2.maximumFileTextBytes
                && fileProposals.maximumProposalsPerTurn == 1
                && workspaceTools.version == 6
                && workspaceTools.maximumFileUTF8Bytes == NativeWorkspaceToolLimits.maximumTextBytes
                && workspaceTools.maximumFragmentUTF8Bytes == NativeWorkspaceToolLimits.maximumFragmentBytes
                && workspaceTools.maximumReadContextUTF8BytesPerTurn == NativeWorkspaceToolLimits.maximumReadContextBytes
                && workspaceTools.maximumResultUTF8BytesPerTurn == NativeWorkspaceToolLimits.maximumResultBytesPerTurn
                && workspaceTools.maximumFrameBytes == NativeRuntimeProtocolV3.maximumFrameBytes

                && workspaceTools.approvalToolNames == NativeWorkspaceToolLimits.approvalToolNames
                && workspaceTools.maximumExecutionWaitMs == NativeRuntimeProtocolV3.maximumExecutionWaitMilliseconds
                && workspaceTools.maximumApprovalWaitMs == NativeRuntimeProtocolV3.maximumApprovalWaitMilliseconds
                && workspaceTools.toolNames == NativeWorkspaceToolLimits.toolNames
                && workspaceTools.maximumResultUTF8Bytes == NativeWorkspaceToolLimits.maximumResultBytes
                && workspaceTools.maximumCallsPerTurn == NativeWorkspaceToolLimits.maximumCalls
        }
        private enum CodingKeys: String, CodingKey {
            case generate, cancel, tools, filesystem, toolNames, fileProposals, workspaceTools, browserTools, memoryTools, extensionTools
        }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            var expected: Set<String> = ["generate", "cancel", "tools", "filesystem", "toolNames", "fileProposals", "workspaceTools"]
            if values.contains(.browserTools) { expected.insert("browserTools") }
            if values.contains(.memoryTools) { expected.insert("memoryTools") }
            if values.contains(.extensionTools) { expected.insert("extensionTools") }
            try requireNativeKeys(decoder, exact: expected)
            browserTools = values.contains(.browserTools) ? try values.decode(BrowserTools.self, forKey: .browserTools) : nil
            memoryTools = values.contains(.memoryTools) ? try values.decode(MemoryTools.self, forKey: .memoryTools) : nil
            extensionTools = values.contains(.extensionTools) ? try values.decode(ExtensionTools.self, forKey: .extensionTools) : nil
            generate = try values.decode(Bool.self, forKey: .generate)
            cancel = try values.decode(Bool.self, forKey: .cancel)
            tools = try values.decode(Bool.self, forKey: .tools)
            filesystem = try values.decode(Bool.self, forKey: .filesystem)
            toolNames = try values.decode([String].self, forKey: .toolNames)
            fileProposals = try values.decode(FileProposals.self, forKey: .fileProposals)
            workspaceTools = try values.decode(WorkspaceTools.self, forKey: .workspaceTools)
        }
    }

    let type: String
    let requestID: String?
    let sessionID: String?
    let text: String?
    let finishReason: String?
    let code: String?
    let message: String?
    let supportedVersion: Int?
    let providerFailure: NativeProviderFailureDetails?
    let capabilities: Capabilities?
    let limits: Limits?
    let usage: NativeRuntimeTokenUsage?
    let proposal: NativeRuntimeFileProposal?
    let callID: String?
    let grantID: String?
    let toolName: String?
    let arguments: NativeWorkspaceToolArguments?
    let browserArguments: NativeBrowserToolArguments?
    let memoryArguments: NativeMemoryToolArguments?
    let extensionCall: NativeExtensionToolCall?
    let contextProgress: NativeRuntimeContextProgress?
    let contextSettlement: NativeRuntimeContextSettlement?
    let requestWitness: NativeRuntimeRequestWitness?
    let routePath: String?
    let routeTrigger: String?
    let reportedModelID: String?
    let estimatedInputTokens: Int?
    let ollamaContext: NativeOllamaContextReadback?
    let invalidToolCall: NativeInvalidToolCallDiagnostic?

    private enum CodingKeys: String, CodingKey {
        case type, requestID = "requestId", sessionID = "sessionId", text, finishReason, code, message, supportedVersion, capabilities, limits, usage, proposal
        case callID = "callId", grantID = "grantId", serverID = "serverId", toolName, arguments
        case phase, coveredCycles, summaryRequests, charges, cleanupConfirmed
        case version, stage, invocation, receiptCount, copies, path, trigger, httpStatus, providerCode, retryAfterSeconds, reportedModelID
        case reasoningTokens, reasoningTokensEstimated, providerOutputObserved, errorBodyType, transportCode, localNetworkEndpoint
        case reason, preview, estimatedInputTokens, ollamaContext
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        type = try values.decode(String.self, forKey: .type)
        let raw = try decoder.container(keyedBy: NativeRuntimeDynamicCodingKey.self)
        let allowed: Set<String>
        switch type {
        case "ready": allowed = ["type", "requestId", "sessionId", "capabilities", "limits"]
        case "accepted", "pong", "model-progress": allowed = ["type", "requestId"]
        case "delta", "reasoning-delta": allowed = ["type", "requestId", "text"]
        case "context-progress": allowed = ["type", "requestId", "phase", "coveredCycles", "summaryRequests"]
        case "context-settled": allowed = ["type", "requestId", "charges", "cleanupConfirmed", "estimatedInputTokens"]
        case "request-witness": allowed = ["type", "requestId", "version", "stage", "invocation", "receiptCount", "copies"]
        case "model-route": allowed = ["type", "requestId", "path", "trigger"]
        case "invalid-tool-call": allowed = ["type", "requestId", "reason", "preview"]
        case "tool-call", "browser-tool-call", "memory-tool-call": allowed = ["type", "requestId", "callId", "grantId", "toolName", "arguments"]
        case "extension-tool-call": allowed = ["type", "requestId", "callId", "grantId", "serverId", "toolName", "arguments"]
        case "result": allowed = ["type", "requestId", "text", "finishReason", "usage", "proposal", "reportedModelID", "estimatedInputTokens", "ollamaContext"]
        case "failure":
            allowed = ["type", "requestId", "code", "message", "supportedVersion",
                       "httpStatus", "providerCode", "retryAfterSeconds", "reasoningTokens", "reasoningTokensEstimated", "providerOutputObserved", "errorBodyType", "transportCode", "localNetworkEndpoint"]
        case "cancel-acknowledged": allowed = ["type", "requestId", "targetRequestId", "accepted"]
        default: allowed = ["type", "requestId"]
        }
        let suppliedKeys = Set(raw.allKeys.map(\.stringValue))
        let requiredKeys = type == "context-settled" ? allowed.subtracting(["estimatedInputTokens"]) : allowed
        guard ["tool-call", "browser-tool-call", "memory-tool-call", "extension-tool-call", "context-progress", "context-settled", "request-witness", "model-route", "model-progress", "invalid-tool-call"].contains(type)
            ? (type == "context-settled" ? requiredKeys.isSubset(of: suppliedKeys) && suppliedKeys.isSubset(of: allowed) : suppliedKeys == allowed)
            : suppliedKeys.isSubset(of: allowed) else {
            throw NativeRuntimeError.malformedResponse
        }
        if type == "context-progress" || type == "context-settled" || type == "request-witness" || type == "model-route" || type == "model-progress" || type == "invalid-tool-call" {
            let identity = try values.decode(String.self, forKey: .requestID)
            guard (1...64).contains(identity.utf8.count), identity.utf8.allSatisfy({
                ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) ||
                ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95
            }) else { throw NativeRuntimeError.malformedResponse }
        }
        if type == "context-progress" {
            contextProgress = try NativeRuntimeContextProgress(
                phase: values.decode(NativeRuntimeContextProgress.Phase.self, forKey: .phase),
                coveredCycles: values.decode(Int.self, forKey: .coveredCycles),
                summaryRequests: values.decode(Int.self, forKey: .summaryRequests))
        } else { contextProgress = nil }
        if type == "context-settled" {
            var items = try values.nestedUnkeyedContainer(forKey: .charges)
            var charges: [NativeRuntimeContextCharge] = []
            while !items.isAtEnd {
                guard charges.count < NativeRuntimeContextSettlement.maximumCharges else {
                    throw NativeRuntimeError.malformedResponse
                }
                charges.append(try items.decode(NativeRuntimeContextCharge.self))
            }
            let settledEstimate: Int?
            if values.contains(.estimatedInputTokens) {
                settledEstimate = try values.decode(Int.self, forKey: .estimatedInputTokens)
                guard let settledEstimate, settledEstimate >= 0,
                      UInt64(settledEstimate) <= NativeRuntimeProtocolV1.maximumTokenCount else {
                    throw NativeRuntimeError.malformedResponse
                }
            } else { settledEstimate = nil }
            contextSettlement = try NativeRuntimeContextSettlement(charges: charges,
                cleanupConfirmed: values.decode(Bool.self, forKey: .cleanupConfirmed),
                estimatedInputTokens: settledEstimate)
        } else { contextSettlement = nil }
        if type == "request-witness" {
            guard try values.decode(Int.self, forKey: .version) == 1,
                  try values.decode(String.self, forKey: .stage) == "transport-responded",
                  try values.decode(Int.self, forKey: .copies) == 1 else {
                throw NativeRuntimeError.malformedResponse
            }
            requestWitness = try NativeRuntimeRequestWitness(
                invocation: values.decode(Int.self, forKey: .invocation),
                receiptCount: values.decode(Int.self, forKey: .receiptCount))
        } else { requestWitness = nil }
        if type == "model-route" {
            let path = try values.decode(String.self, forKey: .path)
            let trigger = try values.decode(String.self, forKey: .trigger)
            guard ["Home", "Tailscale", "Unavailable"].contains(path),
                  ["saved-home", "selected-tailscale", "home-gateway-unavailable", "home-socket-refused",
                   "home-connect-failed", "fallback-tailscale", "tailscale-down", "legacy-local-name",
                   "request-rejected"].contains(trigger) else { throw NativeRuntimeError.malformedResponse }
            routePath = path
            routeTrigger = trigger
        } else { routePath = nil; routeTrigger = nil }
        if type == "invalid-tool-call" {
            invalidToolCall = try NativeInvalidToolCallDiagnostic(
                reason: values.decode(NativeInvalidToolCallDiagnostic.Reason.self, forKey: .reason),
                preview: values.decode(String.self, forKey: .preview))
        } else { invalidToolCall = nil }
        requestID = try values.decodeIfPresent(String.self, forKey: .requestID)
        sessionID = try values.decodeIfPresent(String.self, forKey: .sessionID)
        text = try values.decodeIfPresent(String.self, forKey: .text)
        code = try values.decodeIfPresent(String.self, forKey: .code)
        message = try values.decodeIfPresent(String.self, forKey: .message)
        supportedVersion = try values.decodeIfPresent(Int.self, forKey: .supportedVersion)
        let hasHTTPDiagnostic = values.contains(.httpStatus) || values.contains(.providerCode) ||
            values.contains(.retryAfterSeconds)
        let observed = values.contains(.providerOutputObserved) ? try values.decode(Bool.self, forKey: .providerOutputObserved) : nil
        if values.contains(.localNetworkEndpoint) && code != "provider-connection-failed-before-request" {
            throw NativeRuntimeError.malformedResponse
        }
        if values.contains(.reasoningTokens) || values.contains(.reasoningTokensEstimated) {
            guard code == "provider-output-incomplete", !hasHTTPDiagnostic else {
                throw NativeRuntimeError.malformedResponse
            }
            do {
                providerFailure = try NativeProviderFailureDetails(
                    reasoningTokens: values.decode(Int.self, forKey: .reasoningTokens),
                    estimated: values.contains(.reasoningTokensEstimated)
                        ? values.decode(Bool.self, forKey: .reasoningTokensEstimated) : false, providerOutputObserved: observed)
            } catch { throw NativeRuntimeError.malformedResponse }
        } else if hasHTTPDiagnostic || observed != nil || values.contains(.errorBodyType) || values.contains(.transportCode) || values.contains(.localNetworkEndpoint) {
            do {
                providerFailure = try NativeProviderFailureDetails(
                    httpStatus: values.contains(.httpStatus) ? values.decode(Int.self, forKey: .httpStatus) : nil,
                    providerCode: values.contains(.providerCode) ? values.decode(String.self, forKey: .providerCode) : nil,
                    retryAfterSeconds: values.contains(.retryAfterSeconds) ? values.decode(Int.self, forKey: .retryAfterSeconds) : nil,
                    providerOutputObserved: observed,
                    errorBodyType: values.contains(.errorBodyType) ? values.decode(String.self, forKey: .errorBodyType) : nil,
                    transportCode: values.contains(.transportCode) ? values.decode(String.self, forKey: .transportCode) : nil,
                    localNetworkEndpoint: values.contains(.localNetworkEndpoint)
                        ? values.decode(Bool.self, forKey: .localNetworkEndpoint) : nil)
            } catch { throw NativeRuntimeError.malformedResponse }
        } else { providerFailure = nil }
        if values.contains(.capabilities) {
            do { capabilities = try values.decode(Capabilities.self, forKey: .capabilities) }
            catch { throw NativeRuntimeError.unsafeCapabilities }
        } else { capabilities = nil }
        if values.contains(.limits) {
            do {
                guard try !values.decodeNil(forKey: .limits) else {
                    throw NativeRuntimeError.malformedResponse
                }
                limits = try values.decode(Limits.self, forKey: .limits)
            } catch {
                throw NativeRuntimeError.unsafeCapabilities
            }
        } else { limits = nil }
        if values.contains(.proposal) {
            guard type == "result" else { throw NativeRuntimeError.malformedResponse }
            proposal = try values.decode(NativeRuntimeFileProposal.self, forKey: .proposal)
        } else { proposal = nil }
        if type == "tool-call" || type == "browser-tool-call" || type == "memory-tool-call" {
            callID = try values.decode(String.self, forKey: .callID)
            grantID = try values.decode(String.self, forKey: .grantID)
            toolName = try values.decode(String.self, forKey: .toolName)
            if type == "tool-call" {
                arguments = try values.decode(NativeWorkspaceToolArguments.self, forKey: .arguments)
                browserArguments = nil
                memoryArguments = nil
            } else if type == "browser-tool-call" {
                arguments = nil
                browserArguments = try values.decode(NativeBrowserToolArguments.self, forKey: .arguments)
                memoryArguments = nil
            } else {
                arguments = nil
                browserArguments = nil
                memoryArguments = try values.decode(NativeMemoryToolArguments.self, forKey: .arguments)
            }
        } else {
            callID = nil; grantID = nil; toolName = nil; arguments = nil; browserArguments = nil; memoryArguments = nil
        }

        if type == "extension-tool-call" {
            let args = try values.decode([String: NativeExtensionJSON].self, forKey: .arguments)
            let encoded = try JSONEncoder().encode(args)
            guard encoded.count <= 16_384 else { throw NativeRuntimeError.malformedResponse }
            extensionCall = NativeExtensionToolCall(callID: try values.decode(String.self, forKey: .callID),
                grantID: try values.decode(UUID.self, forKey: .grantID),
                serverID: try values.decode(UUID.self, forKey: .serverID),
                toolName: try values.decode(String.self, forKey: .toolName), arguments: encoded)
        } else { extensionCall = nil }

        if values.contains(.finishReason) {
            guard try !values.decodeNil(forKey: .finishReason) else {
                throw NativeRuntimeError.malformedResponse
            }
            let raw = try values.decode(String.self, forKey: .finishReason)
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty,
                  normalized.utf8.count <= NativeRuntimeProtocolV1.maximumFinishReasonBytes,
                  !normalized.unicodeScalars.contains(where: {
                      CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
                  }) else {
                throw NativeRuntimeError.malformedResponse
            }
            finishReason = normalized
        } else {
            finishReason = nil
        }

        if values.contains(.reportedModelID) {
            let identifier = try values.decode(String.self, forKey: .reportedModelID)
            guard NativeProviderAutomaticModel.validReportedID(identifier) else {
                throw NativeRuntimeError.malformedResponse
            }
            reportedModelID = identifier
        } else {
            reportedModelID = nil
        }

        if values.contains(.usage) {
            guard try !values.decodeNil(forKey: .usage) else {
                throw NativeRuntimeError.malformedResponse
            }
            usage = try values.decode(NativeRuntimeTokenUsage.self, forKey: .usage)
        } else {
            usage = nil
        }

        ollamaContext = values.contains(.ollamaContext)
            ? try values.decode(NativeOllamaContextReadback.self, forKey: .ollamaContext) : nil

        if type == "result", values.contains(.estimatedInputTokens) {
            let estimate = try values.decode(Int.self, forKey: .estimatedInputTokens)
            guard estimate >= 0, UInt64(estimate) <= NativeRuntimeProtocolV1.maximumTokenCount else {
                throw NativeRuntimeError.malformedResponse
            }
            estimatedInputTokens = estimate
        } else {
            estimatedInputTokens = contextSettlement?.estimatedInputTokens
        }
    }
}

struct NativeRuntimeFrameHeader: Decodable {
    let protocolName: String?
    let version: Int?
    let type: String?
    let code: String?
    let message: String?
    let supportedVersion: Int?

    private enum CodingKeys: String, CodingKey {
        case protocolName = "protocol"
        case version, type, code, message, supportedVersion
    }
}

struct NativeRuntimeChallengeEnvelope: Decodable {
    let protocolName: String
    let version: Int
    let type: String
    let algorithm: String
    let childNonce: String

    private enum CodingKeys: String, CodingKey {
        case protocolName = "protocol"
        case version, type, algorithm, childNonce
    }
}

struct NativeRuntimeAuthenticatedEnvelope: Codable, Equatable {
    let protocolName: String
    let version: Int
    let type: String
    let sessionID: String
    let sequence: Int
    let payload: String
    let mac: String

    private enum CodingKeys: String, CodingKey {
        case protocolName = "protocol"
        case version, type, sessionID = "sessionId", sequence, payload, mac
    }
}

struct NativeRuntimeAuthenticationMaterial {
    let clientNonce: String
    let proof: String
    let sessionKey: Data
    let sessionID: String
}

private struct NativeRuntimeWireProvider: Encodable {
    let kind: NativeLocalProviderKind
    let providerId: String
    let modelId: String
    let baseUrl: String
    let apiKey: String?
    let networkRoute: NativeModelNetworkRoute?
    let namedAdapter: NativeNamedModelConnectionType?
    let ollamaGeneralDefaultTokens: Int?
    let ollamaPreviousContext: NativeOllamaContextReadback?
    init(_ provider: NativeLocalModelProvider, apiKey: String?) {
        kind = provider.kind; providerId = provider.providerId; modelId = provider.modelId
        baseUrl = provider.baseUrl; self.apiKey = apiKey; networkRoute = provider.networkRoute
        namedAdapter = provider.namedAdapter
        ollamaGeneralDefaultTokens = provider.ollamaGeneralDefaultTokens
        ollamaPreviousContext = provider.ollamaPreviousContext
    }
}

private struct NativeRuntimeGenerateEnvelope: Encodable {
    let type = "generate"
    let requestID: String
    let prompt: String
    let history: [NativeChatHistoryMessage]
    let provider: NativeRuntimeWireProvider
    let timeoutMilliseconds: Int
    let maximumOutputTokens: Int
    let maximumTurnOutputTokens: Int?
    let inferenceProfile: NativeRuntimeInferenceProfile?
    let contextPolicy: NativeRuntimeContextPolicy?
    let criticalStateExpectation: NativeRuntimeCriticalStateExpectation?
    let fileAssistance: NativeRuntimeFileAssistance?
    let attachments: [NativeRuntimeComposerAttachment]?
    let workspace: NativeWorkspaceConfiguration?
    let browser: NativeBrowserConfiguration?
    let memory: NativeMemoryConfiguration?
    let memoryContext: String?
    let extensions: NativeExtensionConfiguration?

    private enum CodingKeys: String, CodingKey {
        case type, requestID = "requestId", prompt, history, provider, inferenceProfile, contextPolicy, criticalStateExpectation, fileAssistance, attachments, workspace, browser, memory, memoryContext, extensions
        case timeoutMilliseconds = "timeoutMs"
        case maximumOutputTokens = "maxOutputTokens"
        case maximumTurnOutputTokens = "maxTurnOutputTokens"
    }
}

private struct NativeRuntimeToolResultEnvelope: Encodable {
    let type: String
    let requestID: String
    let callID: String
    let grantID: String
    let success: Bool
    let output: String

    private enum CodingKeys: String, CodingKey {
        case type, requestID = "requestId", callID = "callId", grantID = "grantId", success, output
    }
}

private struct NativeRuntimeCancelEnvelope: Encodable {
    let type = "cancel"
    let requestID: String
    let targetRequestID: String

    private enum CodingKeys: String, CodingKey {
        case type, requestID = "requestId", targetRequestID = "targetRequestId"
    }
}

private struct NativeRuntimeAuthenticateEnvelope: Encodable {
    let protocolName = NativeRuntimeProtocolV1.name
    let version = NativeRuntimeProtocolV1.version
    let type = "authenticate"
    let requestID: String
    let clientNonce: String
    let proof: String

    private enum CodingKeys: String, CodingKey {
        case protocolName = "protocol"
        case version, type, requestID = "requestId", clientNonce, proof
    }
}

enum NativeRuntimeWireCodec {
    static func makeBootstrapSecret() throws -> Data { try randomBytes(count: 32) }

    static func authentication(
        bootstrapSecret: Data,
        requestID: String,
        childNonce: String
    ) throws -> NativeRuntimeAuthenticationMaterial {
        guard bootstrapSecret.count == 32, let decodedChild = decodeBase64URL(childNonce),
              decodedChild.count == 32 else { throw NativeRuntimeError.authenticationFailed }
        let clientNonce = base64URL(try randomBytes(count: 32))
        let proofInput = "\(NativeRuntimeProtocolV1.name)|\(NativeRuntimeProtocolV1.version)|client-auth|\(requestID)|\(childNonce)|\(clientNonce)"
        let proof = base64URL(authenticate(Data(proofInput.utf8), key: bootstrapSecret))
        let salt = Data("\(childNonce)|\(clientNonce)".utf8)
        let info = Data("\(NativeRuntimeProtocolV1.name)|\(NativeRuntimeProtocolV1.version)|session-key".utf8)
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: bootstrapSecret),
            salt: salt,
            info: info,
            outputByteCount: 32
        )
        let sessionKey = key.withUnsafeBytes { Data($0) }
        let sessionLabel = Data("\(NativeRuntimeProtocolV1.name)|\(NativeRuntimeProtocolV1.version)|session-id".utf8)
        let sessionID = base64URL(authenticate(sessionLabel, key: sessionKey))
        return .init(clientNonce: clientNonce, proof: proof, sessionKey: sessionKey, sessionID: sessionID)
    }

    static func authenticate(
        requestID: String,
        material: NativeRuntimeAuthenticationMaterial
    ) throws -> Data {
        try framed(NativeRuntimeAuthenticateEnvelope(
            requestID: requestID, clientNonce: material.clientNonce, proof: material.proof
        ), maximumBytes: NativeRuntimeProtocolV1.maximumRequestFrameBytes)
    }

    static func generate(_ request: NativeRuntimeGenerateRequest, memoryContext: String? = nil,
                         includingAttachments: Bool = true) throws -> Data {
        guard !request.provider.kind.isSubscription else { throw NativeRuntimeError.unsafeCapabilities }
        let milliseconds = request.timeout.components.seconds * 1_000 +
            request.timeout.components.attoseconds / 1_000_000_000_000_000
        let envelope = NativeRuntimeGenerateEnvelope(
            requestID: request.requestID,
            prompt: request.prompt,
            history: request.history,
            provider: NativeRuntimeWireProvider(request.provider, apiKey: request.apiKey),
            timeoutMilliseconds: Int(milliseconds),
            maximumOutputTokens: request.maximumOutputTokens,
            maximumTurnOutputTokens: request.maximumTurnOutputTokens,
            inferenceProfile: request.inferenceProfile,
            contextPolicy: request.contextPolicy,
            criticalStateExpectation: request.criticalStateExpectation,
            fileAssistance: request.fileAssistance,
            attachments: includingAttachments && !request.attachments.isEmpty ? request.attachments : nil,
            workspace: request.workspace,
            browser: request.browser,
            memory: request.memory,
            memoryContext: memoryContext,
            extensions: request.extensionBinding?.configuration
        )
        return try JSONEncoder().encode(envelope)
    }

    /// May run before durable turn insertion. Fixed-size authentication fields
    /// and the widest permitted sequence bound the actual future envelope.
    static func preflight(_ request: NativeRuntimeGenerateRequest) throws {
        try NativeSubscriptionRequestContract.validate(request)
        if request.provider.kind.isSubscription {
            guard request.apiKey == nil, request.workspace == nil, request.fileAssistance == nil,
                  request.contextPolicy == nil, request.inferenceProfile == nil,
                  request.prompt.utf8.count + request.history.reduce(0, { $0 + $1.content.utf8.count }) <= 65_536 else {
                throw NativeRuntimeError.invalidRequest("Subscription chat supports a bounded text conversation only.")
            }
            return
        }
        let frame = try authenticatedRequest(payload: generate(request), sessionKey: Data(repeating: 0, count: 32),
            sessionID: base64URL(Data(repeating: 0, count: 32)), sequence: NativeRuntimeProtocolV2.maximumSafeSequence)
        let limit = NativeRuntimeProtocolV3.maximumGeneralRequestFrameBytes + 1
        if request.expandedFrameAuthorization == nil, frame.count > limit {
            // Attachments can enlarge only the copied payload. History, tools and the prompt keep their existing ceiling.
            guard !request.attachments.isEmpty else { throw NativeRuntimeError.frameTooLarge }
            try preflightComposerBaseline(request, memoryContext: nil)
        }
    }

    static func preflightComposerBaseline(_ request: NativeRuntimeGenerateRequest, memoryContext: String?) throws {
        guard request.expandedFrameAuthorization == nil, !request.attachments.isEmpty else { return }
        let baseline = try authenticatedRequest(payload: generate(request, memoryContext: memoryContext, includingAttachments: false),
            sessionKey: Data(repeating: 0, count: 32), sessionID: base64URL(Data(repeating: 0, count: 32)),
            sequence: NativeRuntimeProtocolV3.maximumSafeSequence)
        guard baseline.count <= NativeRuntimeProtocolV3.maximumGeneralRequestFrameBytes + 1 else {
            throw NativeRuntimeError.frameTooLarge
        }
    }

    static func cancel(targetRequestID: String) throws -> Data {
        let envelope = NativeRuntimeCancelEnvelope(
            requestID: UUID().uuidString.lowercased(), targetRequestID: targetRequestID
        )
        return try JSONEncoder().encode(envelope)
    }

    static func toolExecution(requestID: String, call: NativeWorkspaceToolCall, started: Bool) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "type": "tool-execution", "requestId": requestID, "callId": call.callID,
            "grantId": call.grantID, "state": started ? "started" : "finished",
        ])
    }

    static func toolApproval(requestID: String, call: NativeWorkspaceToolCall, waiting: Bool) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "type": "tool-approval", "requestId": requestID, "callId": call.callID,
            "grantId": call.grantID, "state": waiting ? "waiting" : "resumed",
        ])
    }

    static func toolResult(
        requestID: String,
        call: NativeWorkspaceToolCall,
        result: NativeWorkspaceToolResult
    ) throws -> Data {
        try JSONEncoder().encode(NativeRuntimeToolResultEnvelope(
            type: "tool-result", requestID: requestID, callID: call.callID, grantID: call.grantID,
            success: result.success, output: result.output
        ))
    }

    static func browserToolResult(requestID: String, call: NativeBrowserToolCall, result: NativeBrowserToolResult) throws -> Data {
        try JSONEncoder().encode(NativeRuntimeToolResultEnvelope(type: "browser-tool-result",
            requestID: requestID, callID: call.callID, grantID: call.grantID,
            success: result.success, output: result.output))
    }

    static func memoryToolResult(requestID: String, call: NativeMemoryToolCall, result: NativeMemoryToolResult) throws -> Data {
        try JSONEncoder().encode(NativeRuntimeToolResultEnvelope(type: "memory-tool-result",
            requestID: requestID, callID: call.callID, grantID: call.grantID,
            success: result.success, output: result.output))
    }

    static func extensionToolResult(requestID: String, call: NativeExtensionToolCall,
                                    result: NativeWorkspaceToolResult) throws -> Data {
        try JSONEncoder().encode(NativeRuntimeToolResultEnvelope(type: "extension-tool-result",
            requestID: requestID, callID: call.callID, grantID: call.grantID.uuidString,
            success: result.success, output: result.output))
    }

    static func authenticatedRequest(
        payload: Data,
        sessionKey: Data,
        sessionID: String,
        sequence: Int
    ) throws -> Data {
        try authenticatedFrame(
            type: "request", payload: payload, sessionKey: sessionKey,
            sessionID: sessionID, sequence: sequence,
            maximumBytes: NativeRuntimeProtocolV1.maximumRequestFrameBytes
        )
    }

    static func decodeHeader(_ data: Data) throws -> NativeRuntimeFrameHeader {
        do { return try JSONDecoder().decode(NativeRuntimeFrameHeader.self, from: data) }
        catch { throw NativeRuntimeError.malformedResponse }
    }

    static func decodeChallenge(_ data: Data) throws -> NativeRuntimeChallengeEnvelope {
        do {
            let challenge = try JSONDecoder().decode(NativeRuntimeChallengeEnvelope.self, from: data)
            guard challenge.protocolName == NativeRuntimeProtocolV1.name,
                  challenge.version == NativeRuntimeProtocolV1.version,
                  challenge.type == "challenge",
                  challenge.algorithm == NativeRuntimeProtocolV1.authenticationAlgorithm,
                  let nonce = decodeBase64URL(challenge.childNonce), nonce.count == 32 else {
                throw NativeRuntimeError.authenticationFailed
            }
            return challenge
        } catch let error as NativeRuntimeError { throw error }
        catch { throw NativeRuntimeError.authenticationFailed }
    }

    static func decodeAuthenticatedResponse(
        _ data: Data,
        sessionKey: Data,
        expectedSessionID: String,
        expectedSequence: Int
    ) throws -> NativeRuntimeOutputEnvelope {
        let payload = try authenticatedResponsePayload(data, sessionKey: sessionKey,
            expectedSessionID: expectedSessionID, expectedSequence: expectedSequence)
        do { return try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: payload) }
        catch let error as NativeRuntimeError { throw error }
        catch { throw NativeRuntimeError.malformedResponse }
    }

    /// Reuses the existing authenticated envelope verification for provider-free services.
    /// The caller owns the service-specific strict JSON/schema validation.
    static func authenticatedResponsePayload(
        _ data: Data, sessionKey: Data, expectedSessionID: String, expectedSequence: Int
    ) throws -> Data {
        guard data.count <= NativeRuntimeProtocolV2.maximumFrameBytes else { throw NativeRuntimeError.frameTooLarge }
        let envelope: NativeRuntimeAuthenticatedEnvelope
        do { envelope = try JSONDecoder().decode(NativeRuntimeAuthenticatedEnvelope.self, from: data) }
        catch { throw NativeRuntimeError.authenticationFailed }
        guard envelope.protocolName == NativeRuntimeProtocolV1.name,
              envelope.version == NativeRuntimeProtocolV1.version,
              envelope.type == "response" else { throw NativeRuntimeError.authenticationFailed }
        guard envelope.sessionID == expectedSessionID else { throw NativeRuntimeError.foreignSession }
        if envelope.sequence < expectedSequence { throw NativeRuntimeError.replayedResponse(envelope.sequence) }
        guard envelope.sequence == expectedSequence else {
            throw NativeRuntimeError.invalidResponseSequence(expected: expectedSequence, actual: envelope.sequence)
        }
        let input = Data("\(NativeRuntimeProtocolV1.name)|\(NativeRuntimeProtocolV1.version)|response|\(envelope.sessionID)|\(envelope.sequence)|\(envelope.payload)".utf8)
        let expectedMAC = authenticate(input, key: sessionKey)
        guard let suppliedMAC = decodeBase64URL(envelope.mac),
              suppliedMAC.count == 32,
              constantTimeEqual(expectedMAC, suppliedMAC),
              let payload = decodeBase64URL(envelope.payload), !payload.isEmpty else {
            throw NativeRuntimeError.authenticationFailed
        }
        guard String(data: payload, encoding: .utf8) != nil else { throw NativeRuntimeError.malformedResponse }
        return payload
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decodeBase64URL(_ value: String) -> Data? {
        guard !value.isEmpty, value.utf8.allSatisfy({
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) ||
            ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95
        }) else { return nil }
        let padding = String(repeating: "=", count: (4 - value.count % 4) % 4)
        let standard = value.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + padding
        guard let data = Data(base64Encoded: standard), base64URL(data) == value else { return nil }
        return data
    }

    private static func authenticatedFrame(
        type: String,
        payload: Data,
        sessionKey: Data,
        sessionID: String,
        sequence: Int,
        maximumBytes: Int
    ) throws -> Data {
        guard (1...NativeRuntimeProtocolV2.maximumSafeSequence).contains(sequence), sessionKey.count == 32,
              decodeBase64URL(sessionID)?.count == 32 else { throw NativeRuntimeError.authenticationFailed }
        let encodedPayload = base64URL(payload)
        let input = Data("\(NativeRuntimeProtocolV1.name)|\(NativeRuntimeProtocolV1.version)|\(type)|\(sessionID)|\(sequence)|\(encodedPayload)".utf8)
        let mac = base64URL(authenticate(input, key: sessionKey))
        return try framed(NativeRuntimeAuthenticatedEnvelope(
            protocolName: NativeRuntimeProtocolV1.name,
            version: NativeRuntimeProtocolV1.version,
            type: type,
            sessionID: sessionID,
            sequence: sequence,
            payload: encodedPayload,
            mac: mac
        ), maximumBytes: maximumBytes)
    }

    private static func authenticate(_ data: Data, key: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private static func randomBytes(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
            throw NativeRuntimeError.runtimeUnavailable
        }
        return Data(bytes)
    }

    private static func framed<T: Encodable>(_ value: T, maximumBytes: Int) throws -> Data {
        var data = try JSONEncoder().encode(value)
        guard data.count <= maximumBytes else { throw NativeRuntimeError.frameTooLarge }
        data.append(0x0A)
        return data
    }
}
