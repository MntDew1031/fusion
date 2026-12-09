import Foundation

/// Non-secret presentation. Catalog observations never grant runtime authority.
struct ChatModelChooserPresentation {
    enum State: Equatable { case configured, loading, loaded, empty, failed, unavailable, stale, waiting }
    let state: State
    let status: String
    let detail: String
    let destination: String
    let context: String
    let planning: String
    let output: String
    let canVerifyContextCapacity: Bool
    let warning: String?
    var needsAttention: Bool { warning != nil || [.failed, .unavailable, .stale].contains(state) }

    init(provider: NativeLocalProviderKind, connection: NativeModelConnection?, chosen: String,
         catalog: [NativeChatModelOption]?, loading: Bool, error: String?, connected: Bool,
         credentialPending: Bool, credentialFailed: Bool, preferencesUnavailable: Bool = false, selectionProblem: String? = nil, lastReportedContextLimit: Int? = nil,
         codexConnection: NativeCodexConnectionReference = .managedCodex, warning: String? = nil,
         effectiveContextCapacity: NativeModelContextCapacity? = nil,
         providerMaximumOutputTokens: Int? = nil,
         localGenerationOutputAllowanceTokens: Int? = nil,
         requestedOutputOverrideTokens: Int? = nil,
         settingsContextOverride: Bool = false,
         manual: Bool = false, unifiedChatGPT: Bool = false, routedDestination: String? = nil) {
        self.warning = warning
        canVerifyContextCapacity = provider == .litellm && NativeQwenContextNegotiation.supportsModel(chosen)
        let isChatGPT: Bool
        if provider == .codex, case .chatGPTRegistration = codexConnection { isChatGPT = true }
        else { isChatGPT = false }
        destination = unifiedChatGPT && provider == .codex ? "ChatGPT" : isChatGPT ? "ChatGPT in Fusion" : preferencesUnavailable && !provider.isSubscription ? "Connection settings unavailable" : routedDestination ?? Self.destination(provider: provider, connection: connection)
        if let selectionProblem {
            state = .unavailable; status = "Saved choice unavailable"; detail = selectionProblem
        } else if preferencesUnavailable && !provider.isSubscription {
            state = .unavailable; status = "Connection settings unavailable"
            detail = "Saved model settings could not be read. Review this connection in Models settings."
        } else if credentialPending {
            state = .waiting; status = "Waiting for Keychain"
            detail = "Credential access is pending. You can choose another connection."
        } else if credentialFailed {
            state = .unavailable; status = "Credential unavailable"
            detail = NativeModelConnectionError.keychainUnavailable.localizedDescription
        } else if provider.isSubscription && !connected {
            state = .unavailable; status = "Not connected"
            detail = (isChatGPT || (unifiedChatGPT && provider == .codex))
                ? "Connect ChatGPT in Models settings. Your saved model choice is retained."
                : "Connect \(provider.displayName) in Models settings."
        } else if !provider.isSubscription && connection == nil {
            state = .unavailable; status = "Not configured"
            detail = "Set up this connection in Models settings."
        } else if manual {
            state = .configured; status = "Manual"
            detail = "Fusion will use this exact model ID for this connection."
        } else if loading {
            state = .loading; status = "Loading catalog…"
            detail = catalog == nil ? "Checking this connection’s model list." : "Showing last-known choices while checking the catalog."
        } else if let error {
            state = catalog == nil ? .failed : .stale
            status = catalog == nil ? "Catalog failed" : "Last-known catalog"
            detail = error
        } else if let catalog {
            if catalog.isEmpty {
                state = .empty; status = warning == nil ? "Empty catalog" : "No supported models"
                detail = warning.map { "No supported models were reported. A saved model ID is retained. " + $0 }
                    ?? "The server returned no models. A saved model ID is retained; edit it in Models settings."
            } else if !chosen.isEmpty && !catalog.contains(where: { $0.id.utf8.elementsEqual(chosen.utf8) }) {
                state = .unavailable; status = "Selected model not listed"
                detail = "The saved choice was not replaced. Refresh or choose a model from this connection." + (warning.map { " " + $0 } ?? "")
            } else {
                state = .loaded
                status = "Catalog loaded · \(catalog.count) \(catalog.count == 1 ? "model" : "models")"
                detail = (provider == .claude
                    ? "Choices reported by the connected Claude Code session. This is not proof of quota, complete account entitlements or ongoing connectivity."
                    : isChatGPT
                    ? "Models reported by this ChatGPT connection. This is not proof of quota, complete account entitlements or ongoing connectivity."
                    : provider == .codex
                    ? "Models reported by the connected Codex client. This is not proof of complete account entitlements or ongoing connectivity."
                    : "A model list is not an inference or ongoing connectivity check.") + (warning.map { " " + $0 } ?? "")
            }
        } else {
            state = .configured; status = "Configured · catalog not checked"
            detail = "The saved model is a configuration, not proof the server is available."
        }

        if let connection, !provider.isSubscription {
            let capacity = effectiveContextCapacity ?? connection.contextCapacity
            if capacity.source == .liveProven {
                context = "\(capacity.limit.formatted()) tokens · Verified for this route"
            } else if capacity.provenance == .manual {
                context = "\(capacity.limit.formatted()) tokens · \(settingsContextOverride ? "Settings override" : "Manual chat/connection setting")"
            } else if capacity.provenance == .advertised {
                context = "\(capacity.limit.formatted()) tokens · Provider-reported for this route"
            } else {
                let catalogReport = catalog?.first(where: { $0.id.utf8.elementsEqual(chosen.utf8) })?.contextAdvertisement.limit
                let fallback = "\(capacity.limit.formatted()) tokens · Fusion fallback (provider limit unverified)"
                if let catalogReport, NativeModelEndpoint.validContextLimit(catalogReport) {
                    context = fallback + ". The catalog reports \(catalogReport.formatted())\(loading || error != nil ? " (last-known)" : "")"
                } else if let lastReportedContextLimit, NativeModelEndpoint.validContextLimit(lastReportedContextLimit) {
                    context = fallback + ". Previously reported \(lastReportedContextLimit.formatted()) (saved, not reverified)"
                } else {
                    context = fallback
                }
            }
            let resolution = try? NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation,
                providerMaximumOutputTokens: providerMaximumOutputTokens,
                localGenerationOutputAllowanceTokens: localGenerationOutputAllowanceTokens,
                requestedOutputOverrideTokens: requestedOutputOverrideTokens)
            if let resolution {
                let state = capacity.source == .liveProven ? " · Verified for this route"
                    : canVerifyContextCapacity ? " until verified" : " · unverified capacity"
                planning = "Fusion input budget: \(resolution.budget.maximumEstimatedInputTokens.formatted()) estimated tokens\(state). Server token counts use different accounting; output and framing have separate reserves."
            } else {
                planning = "Planning budget unavailable. Review this connection in Models settings."
            }
            let outputSource = providerMaximumOutputTokens != nil ? "provider cap" :
                requestedOutputOverrideTokens != nil ? "Settings override" : "Fusion default"
            output = resolution.map { "\($0.maximumOutputTokens.formatted()) tokens requested · \(outputSource), bounded by context and generation allowance" } ?? "Unknown"
        } else {
            context = "Unknown · not reported here"
            planning = "Context and output are separate limits. Advanced configuration is in Models settings."
            output = provider.isSubscription ? "Provider-managed · not reported here" : "Unknown"
        }
    }

    static func destination(provider: NativeLocalProviderKind, connection: NativeModelConnection?) -> String {
        if provider.isSubscription { return "\(provider.displayName) account" }
        guard let connection else { return "No configured server" }
        return endpointDescription(connection.baseURL, kind: provider, route: nil)
    }

    static func endpointDescription(_ baseURL: String, kind: NativeLocalProviderKind,
                                    route: NativeModelNetworkRoute.Path?) -> String {
        guard let canonical = try? NativeModelEndpoint.canonicalBaseURL(baseURL, kind: kind,
                  allowTailscaleName: true), canonical == baseURL,
              let url = URLComponents(string: canonical), let host = url.host else { return "No configured server" }
        // Do not render arbitrary URL paths, user-info, query values or fragments.
        let address = (url.scheme ?? "") + "://" + host + (url.port.map { ":\($0)" } ?? "")
        switch route {
        case .home: return "Home · " + address
        case .tailscale: return "Tailscale · " + address
        case nil: return address
        }
    }

    static func filtered(_ options: [NativeChatModelOption], query: String) -> [NativeChatModelOption] {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return options.filter { model in
            terms.allSatisfy { model.id.localizedCaseInsensitiveContains($0) || model.displayName.localizedCaseInsensitiveContains($0) ||
                model.reportedResolvedModelID?.localizedCaseInsensitiveContains($0) == true }
        }
    }
}

struct ChatModelChoiceIntent {
    let provider: NativeLocalProviderKind
    let modelID: String
    let connection: NativeModelConnection?
    let routeID: UUID?
    var chatKey: NativeChatModelSelectionKey? = nil
    var selectionRevision: UUID? = nil
    var subscriptionConnectionID: String? = nil
    var codexConnection: NativeCodexConnectionReference? = nil
    var catalogGeneration: UUID? = nil
    var manualEntry = false

    @MainActor func isCurrent(selection: NativeChatModelSelectionStore, local: NativeModelConnectionStore, subscriptionConnectionID currentAccount: String? = nil,
                              catalogGeneration currentGeneration: UUID? = nil, catalog: [NativeChatModelOption]? = nil) -> Bool {
        let selectedReference = selection.effectiveCodexConnection(for: chatKey)
        let expectedReference = codexConnection ?? .managedCodex
        if provider == .codex {
            guard selectedReference == expectedReference else { return false }
            if case .chatGPTRegistration = expectedReference {
                guard let catalogGeneration, catalogGeneration == currentGeneration,
                      let subscriptionConnectionID, subscriptionConnectionID == currentAccount else { return false }
            }
        }
        return (!provider.isSubscription || subscriptionConnectionID == currentAccount) && selection.provider(for: chatKey) == provider &&
            (selectionRevision == nil || selection.choices(for: chatKey)?.revision == selectionRevision) && local.catalogRouteID(for: provider) == routeID
            && local.connections.first(where: { $0.kind == provider }) == connection
            && (manualEntry
                ? provider == .custom && selection.customModelState(for: chatKey, local: local, typedID: modelID) == .manual
                : (catalog ?? selection.options(for: provider, local: local, chat: chatKey)).contains(where: { $0.id.utf8.elementsEqual(modelID.utf8) }))
    }
}

struct ChatModelContextIntent {
    let chatKey: NativeChatModelSelectionKey?
    let revision: UUID

    @MainActor func isCurrent(chatKey: NativeChatModelSelectionKey?, selection: NativeChatModelSelectionStore) -> Bool {
        self.chatKey == chatKey && selection.choices(for: chatKey)?.revision == revision
    }
}

struct ChatModelReasoningIntent {
    let chatKey: NativeChatModelSelectionKey?
    let revision: UUID
    let modelID: String
    let subscriptionConnectionID: String?
    var codexConnection: NativeCodexConnectionReference? = nil
    var catalogGeneration: UUID? = nil

    @MainActor func isCurrent(chatKey: NativeChatModelSelectionKey?, selection: NativeChatModelSelectionStore,
                              subscriptionConnectionID currentAccount: String?, catalogGeneration currentGeneration: UUID? = nil,
                              catalog: [NativeChatModelOption]?) -> Bool {
        if selection.provider(for: chatKey) == .codex {
            guard selection.effectiveCodexConnection(for: chatKey) == (codexConnection ?? .managedCodex) else { return false }
            if case .some(.chatGPTRegistration) = codexConnection {
                guard let catalogGeneration, catalogGeneration == currentGeneration else { return false }
            }
        }
        return self.chatKey == chatKey && self.subscriptionConnectionID == currentAccount &&
            selection.choices(for: chatKey)?.revision == revision &&
            selection.provider(for: chatKey).isSubscription &&
            selection.choice(for: chatKey)?.modelID.map { $0.utf8.elementsEqual(modelID.utf8) } == true &&
            catalog?.contains(where: { $0.id.utf8.elementsEqual(modelID.utf8) }) == true
    }
}
