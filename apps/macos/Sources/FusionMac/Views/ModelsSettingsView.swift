import CryptoKit
import SwiftUI

/// A Settings-only choice. vLLM uses the existing OpenAI-compatible provider
/// kind, so it adds no persisted provider flavor or runtime wire value.
enum NativeModelSettingsConnectionPreset: Hashable {
    case provider(NativeLocalProviderKind)
    case vllm

    static let vllmDefaultURL = "http://localhost:8000/v1"
    static let vllmToolHelp = "For tool calling, start vLLM with --enable-auto-tool-choice and --tool-call-parser <parser>. Choose the parser for your model."
    static let pickerCases: [Self] = [
        .provider(.openai), .provider(.custom), .provider(.openrouter), .vllm, .provider(.anthropic),
        .provider(.ollama), .provider(.llamacpp), .provider(.litellm),
    ]

    var kind: NativeLocalProviderKind {
        switch self {
        case .provider(let kind): kind
        case .vllm: .custom
        }
    }

    var name: String {
        switch self {
        case .provider(let kind): kind.connectionPickerName
        case .vllm: "vLLM"
        }
    }
}

/// Transient editing state only. Credentials are never encoded or read back
/// into the form; an empty secure field preserves the saved endpoint-bound key.
struct NativeModelSettingsDraft {
    var preset: NativeModelSettingsConnectionPreset = .provider(.ollama)
    var kind: NativeLocalProviderKind {
        get { preset.kind }
        set { preset = .provider(newValue) }
    }
    var baseURL = ""
    var modelID = ""
    var apiKey = ""
    var removeSavedKey = false
    var customContextLimit: Int? = nil
    var advertisedContextLimit: Int? = nil
    var contextLimitText = ""
    var modelIDWasEnteredManually = false

    var apiKeyUpdate: NativeModelAPIKeyUpdate {
        if removeSavedKey { return .remove }
        return apiKey.isEmpty ? .unchanged : .replace(apiKey)
    }
    var usesPlainHTTP: Bool { URLComponents(string: baseURL)?.scheme?.lowercased() == "http" }

    mutating func updateModelID(_ value: String) {
        guard modelID != value else { return }
        modelID = value
        modelIDWasEnteredManually = true
        customContextLimit = nil
        advertisedContextLimit = nil
        contextLimitText = ""
    }

    mutating func changeKind(_ nextKind: NativeLocalProviderKind, connections: [NativeModelConnection] = []) {
        guard kind != nextKind else { return }
        load(kind: nextKind, connections: connections)
    }

    mutating func changePreset(_ nextPreset: NativeModelSettingsConnectionPreset,
                               connections: [NativeModelConnection] = []) {
        guard preset != nextPreset else { return }
        if nextPreset == .vllm {
            load(kind: .custom, connections: [])
            baseURL = NativeModelSettingsConnectionPreset.vllmDefaultURL
            preset = .vllm
        } else {
            load(kind: nextPreset.kind, connections: connections)
        }
    }

    mutating func changeEndpoint(_ value: String) {
        guard baseURL != value else { return }
        baseURL = value
        apiKey = ""
        removeSavedKey = false
        advertisedContextLimit = nil
    }

    mutating func selectDiscoveredModel(_ model: NativeDiscoveredModel) {
        let changed = modelID != model.id
        modelID = model.id
        modelIDWasEnteredManually = false
        advertisedContextLimit = model.contextLimit
        if changed {
            customContextLimit = nil
            contextLimitText = ""
        }
    }

    mutating func load(kind: NativeLocalProviderKind, connections: [NativeModelConnection]) {
        preset = .provider(kind)
        let saved = connections.first { $0.kind == kind }
        baseURL = kind.publicAPIEndpoint ?? saved?.baseURL ?? (kind == .litellm ? "http://127.0.0.1:4000/v1" : "")
        modelID = saved?.modelID ?? ""
        modelIDWasEnteredManually = false
        customContextLimit = saved?.customContextLimit
        advertisedContextLimit = saved?.advertisedContextLimit
        contextLimitText = saved?.customContextLimit.map { String($0) } ?? ""
        apiKey = ""
        removeSavedKey = false
    }

    func parseCustomContextLimit() throws -> Int? {
        let trimmed = contextLimitText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        guard let value = Int(trimmed), NativeModelEndpoint.validContextLimit(value) else {
            throw NativeModelConnectionError.invalidContextLimit
        }
        return value
    }
}

enum NativeModelSettingsSaveResult: Equatable {
    case saved
    case replyLimitNotSaved

    var message: String {
        switch self {
        case .saved: "Connection saved and selected."
        case .replyLimitNotSaved:
            "Connection saved, but the reply limit was not saved for this model. Check the value, then save again."
        }
    }
}

extension NativeModelSettingsDraft {
    var canonicalEndpoint: String? { try? NativeModelEndpoint.canonicalBaseURL(baseURL, kind: kind) }
    var exactModelID: String { modelID.trimmingCharacters(in: .whitespacesAndNewlines) }

    @MainActor
    func savedModelLimits(in selection: NativeChatModelSelectionStore?) -> NativeModelLimitOverride? {
        guard let canonicalEndpoint else { return nil }
        return selection?.modelLimitOverride(kind: kind, endpoint: canonicalEndpoint, modelID: exactModelID)
    }

    @MainActor
    func clearModelContextLimit(in selection: NativeChatModelSelectionStore) throws {
        guard let limits = savedModelLimits(in: selection), limits.contextLimit != nil else { return }
        try selection.setModelLimitOverride(kind: limits.kind, endpoint: limits.endpoint,
            modelID: limits.modelID, contextLimitText: "",
            requestedReplyLimitText: limits.requestedReplyLimitTokens.map(String.init) ?? "")
    }

    @MainActor
    func save(replyLimitText: String, connections: NativeModelConnectionStore,
              selection: NativeChatModelSelectionStore?) async throws -> NativeModelSettingsSaveResult {
        try await connections.save(kind: kind, baseURL: baseURL, modelID: modelID,
                                   customContextLimit: try parseCustomContextLimit(),
                                   advertisedContextLimit: advertisedContextLimit, apiKeyUpdate: apiKeyUpdate)
        guard let selection else { return .saved }
        guard let canonicalEndpoint else { return .replyLimitNotSaved }
        do {
            let context = savedModelLimits(in: selection)?.contextLimit.map(String.init) ?? ""
            try selection.setModelLimitOverride(kind: kind, endpoint: canonicalEndpoint, modelID: exactModelID,
                                                contextLimitText: context, requestedReplyLimitText: replyLimitText)
            return .saved
        } catch {
            return .replyLimitNotSaved
        }
    }
}

/// Transient result of an explicit catalog request. It stores only a digest of
/// a replacement key, never a second copy of the key or a durable credential.
struct NativeModelSettingsConnectionTest {
    enum Outcome { case listed([String]), unsupportedListing }
    private enum KeyIntent: Equatable {
        case unchanged, remove, replace([UInt8])

        init(_ draft: NativeModelSettingsDraft) {
            if draft.removeSavedKey { self = .remove }
            else if draft.apiKey.isEmpty { self = .unchanged }
            else { self = .replace(Array(SHA256.hash(data: Data(draft.apiKey.utf8)))) }
        }
    }

    private let kind: NativeLocalProviderKind
    private let baseURL: String
    private let modelID: String
    private let keyIntent: KeyIntent
    private let outcome: Outcome

    init(draft: NativeModelSettingsDraft, outcome: Outcome) {
        kind = draft.kind; baseURL = draft.baseURL; modelID = draft.modelID
        keyIntent = KeyIntent(draft); self.outcome = outcome
    }

    func admits(_ draft: NativeModelSettingsDraft) -> Bool {
        guard kind == draft.kind, baseURL == draft.baseURL,
              keyIntent == KeyIntent(draft) else { return false }
        return switch outcome {
        case .listed(let ids): ids.contains { $0.utf8.elementsEqual(draft.modelID.utf8) }
        case .unsupportedListing: modelID.utf8.elementsEqual(draft.modelID.utf8) &&
            draft.modelIDWasEnteredManually && NativeModelEndpoint.validModelID(draft.modelID)
        }
    }
}

struct NativeModelSettingsTestRequiredNotice: View {
    static let message = "Test this exact connection with Load Models before saving. If model listing is unsupported, enter the exact model ID manually."

    var body: some View {
        Text(Self.message)
            .font(.caption).foregroundStyle(Spectrum.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("models.connection.testRequired")
    }
}

enum NativeModelSettingsSaveDecision {
    static func allowsSave(draft: NativeModelSettingsDraft,
                           savedConnection: NativeModelConnection?,
                           tested: NativeModelSettingsConnectionTest? = nil) -> Bool {
        guard !draft.baseURL.isEmpty, !draft.modelID.isEmpty else { return false }
        if let savedConnection, savedConnection.kind == draft.kind,
           savedConnection.baseURL == draft.baseURL, draft.apiKey.isEmpty {
            if !draft.removeSavedKey { return true }
            if draft.kind == .anthropic && savedConnection.modelID.utf8.elementsEqual(draft.exactModelID.utf8) {
                return true
            }
        }
        return tested?.admits(draft) == true
    }
}

/// Presentation-only state for the explicit Qwen capacity check. The probe keeps
/// its own guards; this makes its prerequisites visible without granting any new
/// capacity authority from saved configuration alone.
enum NativeQwenCapacityVerificationControlState: Equatable {
    case hidden
    case needsConfiguration
    case ready

    init(
        kind: NativeLocalProviderKind?,
        modelID: String?,
        customContextLimit: Int?,
        advertisedContextLimit: Int?
    ) {
        guard kind == .litellm,
              NativeQwenContextNegotiation.supportsModel(modelID ?? "") else {
            self = .hidden
            return
        }
        if NativeQwenContextNegotiation.supportsLocalWorkerProbeTarget(customContextLimit) ||
            NativeQwenContextNegotiation.supportsLocalWorkerProbeTarget(advertisedContextLimit) {
            self = .ready
        } else {
            self = .needsConfiguration
        }
    }

    var displaysControl: Bool { self != .hidden }
    var enablesVerification: Bool { self == .ready }

    var prerequisiteText: String? {
        switch self {
        case .hidden, .ready:
            nil
        case .needsConfiguration:
            "Enter a context limit of at least 16384 such as 32768, or load models that advertise capacity, then save before verifying."
        }
    }
}

struct ModelsSettingsView: View {
    var showsSubscriptionAccounts = true
    var modelUsage: NativeModelUsageStore? = nil
    private let vendorPrograms = NativeVendorProgramSettings.shared
    @Environment(NativeModelConnectionStore.self) private var connections
    @Environment(NativeChatModelSelectionStore.self) private var modelSelection: NativeChatModelSelectionStore?
    @Environment(NativeSettingsWorkspaceRouter.self) private var settingsRouter: NativeSettingsWorkspaceRouter?
    @Environment(NativeClaudeSubscriptionStore.self) private var claudeSubscription
    @Environment(\.chatGPTConnections) private var chatGPTConnections
    @State private var initializedDraft = false
    @State private var draft = NativeModelSettingsDraft()
    @State private var tailscaleAddress = ""
    @State private var awayMode = NativeAwayMode.ask
    @State private var homeLabel = "Home"
    @State private var showsSaveHome = false
    @State private var homeSaveError: String?
    @State private var models: [String] = []
    @State private var discoveredModelsList: [NativeDiscoveredModel] = []
    @State private var showsLimitPrecedenceHelp = false
    @State private var modelReplyOverrideText = ""
    @State private var search = ""
    @State private var catalogWasLoaded = false
    @State private var testedConnection: NativeModelSettingsConnectionTest?
    @State private var showsCatalog = false
    @State private var showsKeyDetails = false
    @State private var showsAdvancedModelLimits = false
    @Environment(NativeSettingsReveal.self) private var reveal: NativeSettingsReveal?
    @State private var showsAdvancedRouting = false
    @State private var isWorking = false
    @State private var isSaving = false
    @State private var operationDescription = "Connecting and loading models…"
    @State private var status: String?
    @State private var failed = false
    @State private var saveFeedbackRouteID: UUID?
    @State private var operationID = UUID()
    @State private var operation: Task<Void, Never>?

    private var filteredModels: [String] {
        search.isEmpty ? models : models.filter { $0.localizedCaseInsensitiveContains(search) }
    }

    private var savedModelLimits: NativeModelLimitOverride? { draft.savedModelLimits(in: modelSelection) }

    private func loadModelLimits() {
        modelReplyOverrideText = savedModelLimits?.requestedReplyLimitTokens.map(String.init) ?? ""
    }

    private func clearModelContext() {
        guard !isWorking, let modelSelection else { return }
        do {
            try draft.clearModelContextLimit(in: modelSelection)
            status = "Model context limit cleared."; failed = false
        } catch {
            status = "The model context limit could not be cleared."; failed = true
        }
    }

    private var limitLabels: (context: String, reply: String) {
        let endpoint = draft.canonicalEndpoint
        let model = draft.exactModelID
        let matchingConnection = connections.connections.first { $0.kind == draft.kind && $0.baseURL == endpoint }
        let catalogModel = matchingConnection.flatMap { _ in
            modelSelection?.currentCatalog(for: draft.kind, local: connections)?.first { $0.id.utf8.elementsEqual(model.utf8) }
        }
        let pendingConnection = matchingConnection?.modelID.utf8.elementsEqual(model.utf8) != true
        let providerReply = catalogModel?.providerMaximumOutputTokens
        let manualContext = try? draft.parseCustomContextLimit()
        let invalidContext = manualContext == nil && !draft.contextLimitText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let modelContext = catalogModel?.contextAdvertisement.limit == nil ? savedModelLimits?.contextLimit : nil
        let prospective = NativeModelContextCapacity.resolve(manual: manualContext ?? modelContext,
            advertised: pendingConnection ? nil : matchingConnection?.advertisedContextLimit)
        let configured = endpoint.flatMap { endpoint in
            try? connections.chatConfiguration(choice: .init(provider: draft.kind, endpoint: endpoint, modelID: model,
                manualContextLimit: manualContext), refreshNetwork: false, settingsContextLimit: modelContext)
        }
        let capacity = configured?.contextCapacity ?? prospective
        let context: String
        switch capacity.source {
        case .liveProven: context = "Verified · \(capacity.limit.formatted()) tokens"
        case .manualConfigured:
            if manualContext == nil, let modelContext {
                context = "Set for this model: \(modelContext.formatted()) tokens"
            } else {
                context = "Set by you"
            }
        case .serverAdvertised: context = "Auto · \(capacity.limit.formatted()) tokens (from server)"
        case .fallback: context = "Fusion default · \(capacity.limit.formatted()) tokens"
        }
        let replyText = modelReplyOverrideText.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedReply = replyText.utf8.allSatisfy { (48...57).contains($0) } ? Int(replyText) : nil
        let validReply = parsedReply.flatMap { (64...NativeRuntimeProtocolV3.maximumContextOutputTokens).contains($0) ? $0 : nil }
        let replyOverride = providerReply == nil ? validReply : nil
        let replyLimit = try? NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation,
            providerMaximumOutputTokens: providerReply, requestedOutputOverrideTokens: replyOverride).maximumOutputTokens
        let reply: String
        if !replyText.isEmpty && validReply == nil {
            reply = "Enter a valid reply limit"
        } else if let replyLimit {
            let tokens = "\(replyLimit.formatted()) tokens"
            if let providerReply {
                reply = "Auto · \(tokens)" + (replyLimit == providerReply ? " (from server)" : " (server and Fusion limits)")
            } else if let replyOverride {
                reply = replyLimit == replyOverride ? "Set by you · \(tokens)" : "Set by you · capped at \(tokens)"
            } else {
                reply = "Fusion default · \(tokens)"
            }
        } else {
            reply = "Automatic"
        }
        return (invalidContext ? "Enter 1,000–2,000,000 tokens" : context, reply)
    }

    private var keyPrompt: String {
#if FUSION_CUSTOM_CATALOG_QA_PROFILE
        if connections.pendingCredentials.contains(draft.kind) { return "Checking the session key…" }
        if connections.keyFailures.contains(draft.kind) { return "Session key unavailable" }
        return connections.hasSavedKey(for: draft.kind, baseURL: draft.baseURL)
            ? "Held in memory for this session" : "Leave blank if not required"
#else
        if connections.pendingCredentials.contains(draft.kind) { return "Checking Keychain…" }
        if connections.keyFailures.contains(draft.kind) { return "Keychain unavailable" }
        if draft.kind == .anthropic {
            return connections.hasSavedKey(for: draft.kind, baseURL: draft.baseURL)
                ? "Saved in Keychain" : "Required"
        }
        return connections.hasSavedKey(for: draft.kind, baseURL: draft.baseURL)
            ? "Saved in Keychain" : "Leave blank if not required"
#endif
    }

    private var keyWaitingText: String {
#if FUSION_CUSTOM_CATALOG_QA_PROFILE
        "Checking the key held in memory for this session."
#else
        "Waiting for Keychain access. Subscription accounts and other provider choices remain available."
#endif
    }

    private var keyStorageText: String {
#if FUSION_CUSTOM_CATALOG_QA_PROFILE
        "The key is held in memory for this session. Leave the field blank to keep it until Fusion quits."
#else
        "Keys stay in this Mac’s Keychain. Leave the field blank to keep a saved key. Changing the endpoint does not reuse its saved key."
#endif
    }

    private var savedPrivateConnection: NativeModelConnection? {
        connections.connections.first {
            $0.kind == draft.kind && NativeAwayRouting.isHomeAddress($0.baseURL) &&
                (draft.preset != .vllm || $0.baseURL == draft.baseURL)
        }
    }

    private var awayRouteLabel: String {
        switch connections.awayDecision(for: draft.kind).route {
        case .home: "Home"
        case .tailscale: "Tailscale"
        case .ask, .unavailable: "Unavailable"
        case .tailscaleDown: "Tailscale isn't connected"
        }
    }

    /// Capacity verification must operate on the saved connection, never on
    /// unsaved form text that could differ from the runtime route or key.
    private var savedQwenWorkerRoute: NativeModelConnection? {
        connections.connections.first {
            $0.kind == .litellm &&
                NativeQwenContextNegotiation.supportsModel($0.modelID)
        }
    }

    private var qwenCapacityVerificationState: NativeQwenCapacityVerificationControlState {
        let route = savedQwenWorkerRoute.map(connections.contextVerificationConnection)
        return .init(kind: route?.kind, modelID: route?.modelID, customContextLimit: route?.customContextLimit,
                     advertisedContextLimit: route?.advertisedContextLimit)
    }

    /// The action may remain visible while the saved route refreshes its
    /// process-local metadata, but the probe retains its existing readiness
    /// guard through this property.
    private var savedQwenWorkerConnection: NativeModelConnection? {
        guard qwenCapacityVerificationState.enablesVerification else { return nil }
        return savedQwenWorkerRoute
    }

    private var canLoadProviderCatalog: Bool {
        guard draft.kind == .anthropic else { return true }
        guard !draft.removeSavedKey else { return false }
        return !draft.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            connections.hasSavedKey(for: draft.kind, baseURL: draft.baseURL)
    }

    var body: some View {
        Form {
            if let named = connections.named {
                NativeNamedModelsSettingsSection(local: connections, named: named, selection: modelSelection,
                    modelUsage: modelUsage)
                if let status {
                    HStack {
                        Label(status, systemImage: failed ? "exclamationmark.triangle" : "checkmark.circle")
                            .foregroundStyle(failed ? Spectrum.warning : Spectrum.secondary)
                        Spacer()
                        Button("Dismiss", systemImage: "xmark") { self.status = nil }
                            .buttonStyle(.borderless).labelStyle(.iconOnly)
                    }
                }
            } else {
            Section("Local & API models") {
                #if FUSION_CUSTOM_CATALOG_QA_PROFILE
                LabeledContent("Connection", value: NativeLocalProviderKind.custom.connectionPickerName)
                #else
                Picker("Provider", selection: Binding(get: { draft.preset }, set: changePreset)) {
                    ForEach(NativeModelSettingsConnectionPreset.pickerCases, id: \.self) { preset in
                        Text(preset.name).tag(preset)
                    }
                }
                .disabled(isWorking)
                .accessibilityIdentifier("models.connectionPreset")
                .settingsAnchor(.provider)
                #endif
                if let endpoint = draft.kind.publicAPIEndpoint {
                    LabeledContent("API endpoint", value: endpoint)
                    if draft.kind == .anthropic {
                        Text("Use a Claude Console API key. API usage is billed separately from Claude Code.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("Community tested").font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    TextField("Home address", text: Binding(get: { draft.baseURL }, set: { draft.changeEndpoint($0); clearCatalog() }), prompt: Text("Enter the server URL"))
                        .textContentType(.URL)
                        .autocorrectionDisabled()
                        .disabled(isWorking)
                }
                if draft.preset == .vllm {
                    Text(NativeModelSettingsConnectionPreset.vllmToolHelp)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if draft.usesPlainHTTP {
                    Label("HTTP sends prompts and any API key unencrypted on your network.", systemImage: "lock.open")
                        .font(.caption).foregroundStyle(Spectrum.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                SecureField(draft.kind == .anthropic ? "API key" : "API key (optional)",
                    text: Binding(get: { draft.apiKey }, set: { draft.apiKey = $0; clearCatalog() }),
                    prompt: Text(keyPrompt))
                    .disabled(isWorking || draft.removeSavedKey)
                    .settingsAnchor(.apiKey)
                if connections.hasSavedKey(for: draft.kind, baseURL: draft.baseURL) {
                    Toggle("Remove saved API key", isOn: Binding(get: { draft.removeSavedKey }, set: { draft.removeSavedKey = $0; clearCatalog() }))
                        .disabled(isWorking)
                }
                if connections.pendingCredentials.contains(draft.kind) {
                    Text(keyWaitingText)
                        .font(.caption).foregroundStyle(.secondary)
                }
                DisclosureGroup("API key storage", isExpanded: $showsKeyDetails) {
                    Text(keyStorageText)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if savedPrivateConnection != nil {
                  DisclosureGroup("Advanced routing", isExpanded: $showsAdvancedRouting) {
                    LabeledContent("Current path", value: awayRouteLabel)
                        .accessibilityIdentifier("models.away.currentPath")
                    if connections.awayDecision(for: draft.kind).route == .unavailable {
                        Text("Away from home")
                            .font(.caption).foregroundStyle(Spectrum.warning)
                    }
                    if connections.awayDecision(for: draft.kind).route == .tailscaleDown {
                        Text("Away from home. Turn on Tailscale on this Mac to use this provider. Nothing is sent until it is connected.")
                            .font(.caption).foregroundStyle(Spectrum.warning)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("models.away.tailscaleDown")
                    }
                    TextField("Tailscale address (optional)", text: $tailscaleAddress, prompt: Text("100.64.0.1 or host.ts.net"))
                        .textContentType(.URL)
                        .autocorrectionDisabled()
                        .disabled(isWorking)
                        .accessibilityIdentifier("models.away.tailscaleAddress")
                    Text("A Tailscale IP or .ts.net host. Leave port and path blank to use the home address’s values.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Picker("When away from home", selection: $awayMode) {
                        Text("Off").tag(NativeAwayMode.off)
                        Text("Ask me").tag(NativeAwayMode.ask)
                        Text("Switch automatically").tag(NativeAwayMode.automatic)
                    }
                    .disabled(isWorking)
                    .accessibilityIdentifier("models.away.mode")
                    Button("Save away settings", action: saveAwaySettings)
                        .disabled(isWorking || draft.baseURL != savedPrivateConnection?.baseURL)
                        .accessibilityIdentifier("models.away.save")
                    if draft.baseURL != savedPrivateConnection?.baseURL {
                        Text("Save the changed home address before editing its away route.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if connections.homeNetworks.isEmpty {
                        NativeDismissibleNoticeStrip(identity: "awayHomeNeedsNetwork") {
                            Text("Press ‘This is my home network’ below while at home so Fusion can tell when this provider is away.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .accessibilityIdentifier("models.away.homeHint")
                    }
                  }
                }
            }
            Section("Model") {
                let labels = limitLabels
                let modelContext = savedModelLimits?.contextLimit.map { "Set for this model: \($0.formatted()) tokens" }
                TextField("Exact model ID", text: Binding(get: { draft.modelID }, set: { draft.updateModelID($0) }), prompt: Text("Enter an ID or choose a discovered model"))
                    .settingsAnchor(.modelID)
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled()
                    .disabled(isWorking)

                DisclosureGroup(isExpanded: $showsAdvancedModelLimits) {
                HStack(spacing: 8) {
                    TextField("Context window (tokens)", text: $draft.contextLimitText, prompt: Text("Automatic"))
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled()
                        .disabled(isWorking)
                        .accessibilityLabel("Context window in tokens")
                    Button {
                        showsLimitPrecedenceHelp.toggle()
                    } label: {
                        Image(systemName: "questionmark.circle")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("How context and reply limits are chosen")
                    .popover(isPresented: $showsLimitPrecedenceHelp, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Context window")
                                .font(.headline)
                            Text("A chat’s saved manual limit comes first. Fusion copies the connection limit when it sets up the chat’s model route. With no manual limit, Fusion uses the saved limit for this model if the catalog reports no context limit. Otherwise Fusion uses a verified server value or its \(NativeModelContextCapacity.fallbackLimit.formatted())-token default.")
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("Longest reply")
                                .font(.headline)
                            Text("Fusion uses the server’s reply limit when available, then your saved limit for this model, then its automatic budget. The context window and each chat’s reply allowance can lower that cap.")
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding()
                        .frame(width: 340)
                    }
                }

                HStack(spacing: 8) {
                    Text(modelContext.map { $0 == labels.context ? $0 : "\(labels.context) · \($0)" } ?? labels.context)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("models.contextSource")
                    if let savedModelLimits, savedModelLimits.contextLimit != nil {
                        Button("Clear", action: clearModelContext)
                            .controlSize(.small)
                            .disabled(isWorking || !connections.connections.contains {
                                $0.kind == savedModelLimits.kind && $0.baseURL == savedModelLimits.endpoint
                            })
                            .accessibilityLabel("Clear per-model context limit")
                    }
                }

                if modelSelection != nil {
                    TextField("Longest reply (tokens)", text: $modelReplyOverrideText, prompt: Text("Automatic"))
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled()
                        .disabled(isWorking)
                        .accessibilityIdentifier("models.modelReplyOverride")
                    Text("\(labels.reply). Blank = automatic. 64–32,768.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("models.replySource")
                }
                } label: {
                    Text("Advanced model limits").settingsAnchor(.modelLimits)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        modelActions
                        Spacer(minLength: 0)
                    }
                    VStack(alignment: .leading, spacing: 8) { modelActions }
                }
                if isWorking {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(operationDescription)
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if !isSaving { Button("Cancel", action: cancelOperation) }
                    }
                }
                if let status {
                    Label(status, systemImage: failed ? "exclamationmark.triangle" : "checkmark.circle")
                        .foregroundStyle(failed ? Spectrum.warning : Spectrum.success)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("models.operationStatus")
                }
                if catalogWasLoaded {
                    if models.isEmpty {
                        Text("The server returned no models. Save is unavailable until a successful test lists the model.")
                            .foregroundStyle(.secondary)
                    } else {
                        DisclosureGroup("Discovered models (\(models.count))", isExpanded: $showsCatalog) {
                            TextField("Filter discovered models", text: $search)
                            if filteredModels.isEmpty {
                                Text("No matching models. Clear the filter or choose a listed model.")
                                    .foregroundStyle(.secondary)
                            }
                            // Inline native buttons keep every full ID accessible in
                            // the form's scrolling content, without a clipped popover.
                            ForEach(filteredModels, id: \.self) { model in
                                Button {
                                    if let discovered = discoveredModelsList.first(where: { $0.id == model }) {
                                        draft.selectDiscoveredModel(discovered)
                                    } else {
                                        draft.selectDiscoveredModel(NativeDiscoveredModel(id: model, contextLimit: nil))
                                    }
                                    status = "Connected. This model is listed and the draft can be saved."
                                    failed = false
                                } label: {
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(model).font(.system(.body, design: .monospaced))
                                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                        if let discovered = discoveredModelsList.first(where: { $0.id.utf8.elementsEqual(model.utf8) }) {
                                            let badges = nativeModelCapabilityBadges(tools: discovered.supportsFunctionCalling,
                                                images: discovered.supportsVision, reasoning: discovered.supportsReasoning)
                                            if let limit = discovered.contextLimit {
                                                Text("(\(limit.formatted()) tokens)").font(.caption).foregroundStyle(.secondary)
                                            }
                                            if !badges.isEmpty {
                                                Text(badges.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer(minLength: 8)
                                        if draft.modelID == model { Image(systemName: "checkmark").foregroundStyle(Spectrum.accent) }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(model)
                                .accessibilityAddTraits(draft.modelID == model ? .isSelected : [])
                            }
                        }
                    }
                }
            }
            }
            NativeChatModelLimitsSettingsSection(selection: modelSelection,
                scope: settingsRouter?.modelLimitsScope ?? .defaultForNewChats, router: settingsRouter)
            Section("Advanced · Home networks") {
              DisclosureGroup(isExpanded: $showsAdvancedRouting) {
                Picker("Network location", selection: Binding(get: { connections.networkLocation }, set: { location in
                    do { try connections.selectNetworkLocation(location) }
                    catch { status = error.localizedDescription; failed = true }
                })) {
                    Text("Automatic").tag(NativeNetworkLocation.automatic)
                    Text("Home").tag(NativeNetworkLocation.home)
                    Text("Away").tag(NativeNetworkLocation.away).disabled(!connections.canForceAway)
                }
                .disabled(!connections.isLoaded)
                .accessibilityIdentifier("models.away.networkLocation")
                if !connections.canForceAway {
                    Text("Save a Tailscale address to choose Away.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if connections.networkLocation == .home && !connections.isOnSavedHomeNetwork {
                    Text("Connect to a saved home network to use your Home address.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button("This is my home network") {
                    homeLabel = "Home"
                    showsSaveHome = true
                }
                .disabled(!connections.isLoaded)
                .accessibilityIdentifier("models.away.saveCurrentHome")
                Text(connections.homeNetworkStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("models.away.homeStatus")
                Text("Use this while connected to your home network. Fusion identifies it by its router and saves only the label shown here.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(connections.homeNetworks) { home in
                    HStack {
                        Text(home.label)
                        Spacer()
                        Button("Remove", systemImage: "trash", role: .destructive) { connections.removeHome(id: home.id) }
                            .labelStyle(.iconOnly)
                            .accessibilityLabel("Remove \(home.label)")
                    }
                }
              } label: {
                  Text("Home network and away routing").settingsAnchor(.homeNetwork)
              }
            }
            if showsSubscriptionAccounts {
                if let chatGPTConnections {
                    NativeChatGPTSettingsSection(connections: chatGPTConnections)
                } else {
                    Section("Codex") {
                        NativeVendorProgramStatusView(vendor: .codex, status: vendorPrograms.codexStatus,
                                                      isChecking: vendorPrograms.isChecking) {
                            Task { await vendorPrograms.refresh() }
                        }
                    }
                }
                NativeClaudeSubscriptionSettingsSection(subscription: claudeSubscription)
            }
        }
        .formStyle(.grouped)
        .onChange(of: reveal?.request, initial: true) { _, request in
            if request?.setting == .modelLimits { showsAdvancedModelLimits = true }
            if request?.setting == .homeNetwork { showsAdvancedRouting = true }
        }
        .task {
            connections.refreshHomeNetworkStatus()
            await connections.load()
        }
        .onChange(of: connections.errorMessage, initial: true) { _, error in
            if connections.named != nil, let error { status = error; failed = true }
        }
        .onChange(of: connections.isLoaded, initial: true) { _, loaded in
            guard connections.named == nil, loaded, !initializedDraft else { return }
            initializedDraft = true
            draft.load(kind: connections.selectedKind, connections: connections.connections)
            loadModelLimits()
            loadAwaySettings(for: draft.kind)
            if let error = connections.errorMessage { status = error; failed = true }
        }
        .onChange(of: modelSelection?.isLoaded) { _, loaded in
            if loaded == true { loadModelLimits() }
        }
        .onChange(of: draft.kind) { _, _ in loadModelLimits() }
        .onChange(of: draft.baseURL) { _, _ in loadModelLimits() }
        .onChange(of: draft.modelID) { _, _ in loadModelLimits() }
        .onChange(of: connections.catalogRouteID(for: draft.kind)) { _, routeID in
            guard !isSaving else { return }
            if let saveFeedbackRouteID, saveFeedbackRouteID == routeID {
                return
            }
            cancelOperation()
            clearCatalog()
        }
        .alert("Save current home network", isPresented: $showsSaveHome) {
            TextField("Short label", text: $homeLabel)
            Button("Save") { saveCurrentHome() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(connections.homeNetworkStatus + "\nSave only while you are at home.")
        }
        .alert("Home network could not be saved", isPresented: Binding(
            get: { homeSaveError != nil }, set: { if !$0 { homeSaveError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(homeSaveError ?? "")
        }
        .onDisappear { cancelOperation(); draft.apiKey = ""; testedConnection = nil }
    }

    @ViewBuilder private var modelActions: some View {
        Button("Load Models", systemImage: "arrow.clockwise", action: loadModels)
            .buttonStyle(.fusionProminent)
            .disabled(isWorking || draft.baseURL.isEmpty || !canLoadProviderCatalog ||
                      connections.pendingCredentials.contains(draft.kind))
            .help("Test this endpoint and discover the model IDs it advertises.")
        Button("Save", action: save)
            .accessibilityIdentifier("models.saveConnection")
            .disabled(isWorking || !NativeModelSettingsSaveDecision.allowsSave(
                draft: draft, savedConnection: connections.connections.first { $0.kind == draft.kind },
                tested: testedConnection) ||
                !connections.isLoaded || connections.pendingCredentials.contains(draft.kind))
        if !draft.baseURL.isEmpty && !draft.modelID.isEmpty && !NativeModelSettingsSaveDecision.allowsSave(
            draft: draft, savedConnection: connections.connections.first { $0.kind == draft.kind },
            tested: testedConnection) {
            NativeModelSettingsTestRequiredNotice()
        }
        if qwenCapacityVerificationState.displaysControl {
            Button("Verify Context Capacity", systemImage: "checkmark.seal", action: verifyQwenWorkerCapacity)
                .disabled(isWorking || !connections.isLoaded || !qwenCapacityVerificationState.enablesVerification)
                .help("Verifies the active LiteLLM Qwen address for chats. Local Worker uses the Home verification. The check sends synthetic text and can take several minutes.")
        }
        if let prerequisiteText = qwenCapacityVerificationState.prerequisiteText {
            Text(prerequisiteText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func changePreset(_ preset: NativeModelSettingsConnectionPreset) {
        cancelOperation()
        draft.changePreset(preset, connections: connections.connections)
        loadAwaySettings(for: draft.kind)
        clearCatalog()
    }
    private func loadAwaySettings(for kind: NativeLocalProviderKind) {
        let saved = connections.awaySettings(for: kind)
        tailscaleAddress = saved.tailscaleAddress ?? ""
        awayMode = saved.mode
    }
    private func saveAwaySettings() {
        do {
            try connections.saveAwaySettings(for: draft.kind, address: tailscaleAddress, mode: awayMode)
            loadAwaySettings(for: draft.kind)
            status = "Away settings saved."
            failed = false
        } catch {
            status = (error as? LocalizedError)?.errorDescription ?? "Check the Tailscale address and try again."
            failed = true
        }
    }
    private func saveCurrentHome() {
        do {
            try connections.saveCurrentHome(label: homeLabel)
            status = "Home network saved."
            failed = false
        } catch {
            homeSaveError = (error as? LocalizedError)?.errorDescription ?? "Fusion could not save this home network."
            status = homeSaveError
            failed = true
        }
    }
    private func clearCatalog() {
        models = []; discoveredModelsList = []; search = ""; catalogWasLoaded = false; showsCatalog = false
        testedConnection = nil; status = nil
    }
    private func cancelOperation() {
        operationID = UUID()
        // Discovery is cancellable. An accepted Save finishes its store
        // transaction even if this view disappears; only presentation retires.
        if !isSaving { operation?.cancel() }
        operation = nil; isWorking = false; isSaving = false
        operationDescription = "Connecting and loading models…"
    }
    private func loadModels() {
        cancelOperation()
        let id = operationID, snapshot = draft
        testedConnection = nil
        isWorking = true; isSaving = false; operationDescription = "Connecting and loading models…"; status = nil; failed = false
        operation = Task {
            do {
                let result = try await connections.discoveredModels(kind: snapshot.kind, baseURL: snapshot.baseURL,
                    apiKeyUpdate: snapshot.apiKeyUpdate, detailModelID: snapshot.modelID)
                guard !Task.isCancelled, operationID == id else { return }
                discoveredModelsList = result
                models = result.map(\.id)
                catalogWasLoaded = true; showsCatalog = true
                testedConnection = NativeModelSettingsConnectionTest(draft: snapshot,
                    outcome: .listed(result.map(\.id)))
                status = result.isEmpty ? "Connected. No models were advertised; this draft cannot be saved." :
                    models.contains(snapshot.modelID) ? "Connected. This model is listed and the draft can be saved." :
                    "Connected. This model was not listed. Choose a listed model to save."
                failed = false
            } catch {
                guard !Task.isCancelled, operationID == id else { return }
                discoveredModelsList = []; models = []; catalogWasLoaded = false
                if (error as? NativeModelConnectionError) == .unsupportedDiscovery {
                    testedConnection = NativeModelSettingsConnectionTest(draft: snapshot,
                        outcome: .unsupportedListing)
                    status = snapshot.modelIDWasEnteredManually
                        ? "Connected, but this server does not support model listing. The manually entered exact model ID can be saved."
                        : "Connected, but this server does not support model listing. Enter the exact model ID manually, then test again."
                    failed = false
                } else {
                    testedConnection = nil
                    status = (error as? LocalizedError)?.errorDescription ?? "The model server could not be reached. Check the connection and try again."
                    failed = true
                }
            }
            guard operationID == id else { return }
            isWorking = false; isSaving = false; operation = nil
        }
    }
    private func save() {
        cancelOperation()
        let id = operationID, snapshot = draft, replyLimitText = modelReplyOverrideText
        let previousRouteID = connections.catalogRouteID(for: snapshot.kind)
        guard NativeModelSettingsSaveDecision.allowsSave(
            draft: snapshot, savedConnection: connections.connections.first { $0.kind == snapshot.kind },
            tested: testedConnection) else {
            status = "Test this exact connection successfully before saving it."
            failed = true
            return
        }
        isWorking = true; isSaving = true; operationDescription = "Saving connection…"; status = nil; failed = false
        operation = Task {
            let message: String
            let saveFailed: Bool
            do {
                let result = try await snapshot.save(replyLimitText: replyLimitText,
                    connections: connections, selection: modelSelection)
                guard !Task.isCancelled, operationID == id else { return }
                draft.load(kind: snapshot.kind, connections: connections.connections)
                if snapshot.preset == .vllm { draft.preset = .vllm }
                testedConnection = nil
                message = result.message
                saveFailed = result == .replyLimitNotSaved
            } catch {
                guard !Task.isCancelled, operationID == id else { return }
                message = (error as? NativeModelConnectionError)?.errorDescription ?? "The connection could not be saved. Try again."
                saveFailed = true
            }
            let routeID = connections.catalogRouteID(for: snapshot.kind)
            if routeID != previousRouteID {
                clearCatalog()
                // The route observer may run after this Save finishes.
                saveFeedbackRouteID = routeID
            }
            status = message; failed = saveFailed
            isWorking = false; isSaving = false; operation = nil
        }
    }

    private func verifyQwenWorkerCapacity() {
        guard savedQwenWorkerConnection != nil else { return }
        cancelOperation()
        let id = operationID
        isWorking = true; isSaving = false; operationDescription = "Verifying Context Capacity…"; status = nil; failed = false
        operation = Task {
            do {
                let proof = try await connections.measureQwenWorkerContext()
                guard !Task.isCancelled, operationID == id else { return }
                let policy = try NativeChatContextBudgetPolicy.resolve(
                    connections.chatConfiguration(for: .litellm).contextCapacity, purpose: .conversation)
                let duration = proof.viaTailscale
                    ? "Tailscale verification lasts until the route changes or Fusion quits."
                    : "Verification is saved across restarts until this connection changes or the server rejects its context."
                status = "Verified Context Capacity: \(proof.provenContextLimit.formatted()) total tokens. Chat can plan about \(policy.budget.maximumEstimatedInputTokens.formatted()) input tokens. \(duration)"
                failed = false
            } catch {
                guard !Task.isCancelled, operationID == id else { return }
                status = (error as? LocalizedError)?.errorDescription ?? "Fusion could not verify this Qwen route. Chat and Local Worker kept their conservative planning budgets."
                failed = true
            }
            guard operationID == id else { return }
            isWorking = false; isSaving = false; operation = nil
        }
    }
}
