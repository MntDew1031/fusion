import SwiftUI

struct ChatModelPicker: View {
    @Environment(NativeModelConnectionStore.self) private var local
    @Environment(NativeChatModelSelectionStore.self) private var selection
    @Environment(NativeCodexSubscriptionStore.self) private var codex
    @Environment(NativeClaudeSubscriptionStore.self) private var claude
    @Environment(\.chatGPTConnections) private var chatGPT
    let disabled: Bool
    var isResponding = false
    var hasProjectReadAccess = false
    var chatKey: NativeChatModelSelectionKey? = nil
    var settingsRouter: NativeSettingsWorkspaceRouter? = nil
    var settingsWorkspace: WorkspaceStore? = nil
    var chooserPaneID: UUID? = nil
    var chooserChat: NativeChatPaneStore? = nil
    var keyboardOpenRequest: WorkspaceStore.ChatModelChooserRequest? = nil
    var keyboardOpenAdmitted = false
    var retireKeyboardOpenRequest: (UUID) -> Void = { _ in }
    @State private var contextDraft = ""
    @State private var outputDraft = ""
    @State private var contextIntent: ChatModelContextIntent?
    @State private var outputIntent: ChatModelContextIntent?
    @State private var reasoningIntent: ChatModelReasoningIntent?
    @State private var choiceError: String?
    @State private var replacementNotice: String?
    @State private var dismissedNotice: String?
    @State private var requestedMissingProjectCatalog: ProjectCatalogScope?

    private struct ProjectCatalogScope: Hashable {
        let chat: NativeChatModelSelectionKey
        let generation: UUID
    }
    @State private var chooserAppeared = false
    @State private var errorShakeCount = 0
    @FocusState private var triggerFocused: Bool
    @AppStorage(NativeSettingsTab.storageKey) private var settingsTab = NativeSettingsTab.models
    @Environment(\.openWindow) private var openWindow
    @Environment(\.fusionReduceMotion) private var reduceMotion

    private var provider: NativeLocalProviderKind { selection.provider(for: chatKey) }
    private var persistCatalogObservations: Bool { chatKey?.isVolatile != true }
    private var usesUnifiedChatGPT: Bool { chatGPT != nil }
    private var codexReference: NativeCodexConnectionReference {
        selection.effectiveCodexConnection(for: chatKey) ?? .managedCodex
    }
    private var isChatGPTChoice: Bool {
        if case .chatGPTRegistration = codexReference { return true }
        return false
    }
    private var namedID: UUID? { selection.choice(for: chatKey)?.connectionID }
    private var namedRecord: NativeNamedModelConnection? {
        namedID.flatMap { local.named?.connection($0) }
    }
    private var connectionTitle: String {
        if !provider.isSubscription, local.named != nil { return namedRecord?.name ?? "Choose a connection" }
        return provider == .codex && usesUnifiedChatGPT ? "ChatGPT" : provider.displayName
    }
    private var chatGPTGeneration: UUID? {
        guard case .chatGPTRegistration(let id) = codexReference else { return nil }
        return chatGPT?.catalogGeneration(for: id)
    }
    private var activeCodex: NativeCodexSubscriptionStore? {
        switch codexReference {
        case .managedCodex: return usesUnifiedChatGPT ? nil : codex
        case .chatGPTRegistration(let id): return chatGPT?.connection(for: id)
        }
    }
    private var projectCatalogScope: ProjectCatalogScope? {
        guard provider == .codex, isChatGPTChoice, hasProjectReadAccess, let chatKey, !chatKey.isVolatile,
              let chatGPTGeneration else { return nil }
        return ProjectCatalogScope(chat: chatKey, generation: chatGPTGeneration)
    }

    private func loadMissingProjectCatalog() {
        guard let scope = projectCatalogScope, requestedMissingProjectCatalog != scope,
              let activeCodex, activeCodex.projectModels == nil, !activeCodex.loadingModels else { return }
        activeCodex.loadModels()
        if activeCodex.loadingProjectModels { requestedMissingProjectCatalog = scope }
    }

    private var chosen: String { selection.modelID(for: provider, local: local, chat: chatKey) ?? "" }
    private var options: [NativeChatModelOption] {
        if !provider.isSubscription, local.named != nil {
            return namedRecord?.models.filter(\.isVisible).map { .init(id: $0.id, displayName: $0.name) } ?? []
        }
        guard provider.isSubscription else {
            return local.hasUnavailablePreferences ? [] : selection.options(for: provider, local: local, chat: chatKey)
        }
        var result = catalog ?? []
        if !chosen.isEmpty && !result.contains(where: { $0.id.utf8.elementsEqual(chosen.utf8) }) {
            result.insert(.init(id: chosen, displayName: chosen), at: 0)
        }
        return result
    }
    @State private var showsChooser = false
    @State private var chooserPresentationID: UUID?
    @State private var focusTriggerOnDismiss = true
    @State private var keyboardOpenedRequestID: UUID?
    @State private var pendingChoice: ChatModelChoiceIntent?
    private var connection: NativeModelConnection? { selection.choice(for: chatKey)?.presentationConnection }
    private var routeAvailable: Bool { selection.routeAvailable(for: chatKey, local: local) }
    private var manualModel: Bool { selection.isManualModel(for: chatKey, local: local) }
    private var unavailableModel: Bool {
        if !provider.isSubscription, local.named != nil {
            return !chosen.isEmpty && namedRecord?.option(chosen) == nil
        }
        guard routeAvailable, !chosen.isEmpty else { return false }
        if provider == .custom { return selection.isUnavailableModel(for: chatKey, local: local) }
        return catalog.map { rows in !rows.contains { $0.id.utf8.elementsEqual(chosen.utf8) } } ?? false
    }
    private var currentSubscriptionDefaultID: String? {
        guard chatKey != nil, unavailableModel, signedIn else { return nil }
        switch provider {
        case .codex:
            let defaults = activeCodex?.models.filter {
                $0.isDefault && (!hasProjectReadAccess || activeCodex?.projectModelProblem(for: $0.id) == nil)
            } ?? []
            return defaults.count == 1 ? defaults.first?.id : nil
        case .claude: return catalog?.first { $0.id.utf8.elementsEqual("default".utf8) }?.id
        default: return nil
        }
    }
    private var selectionProblem: String? {
        if !provider.isSubscription, local.named != nil, namedID != nil {
            guard let record = namedRecord else { return NativeNamedModelRouteError.missing.errorDescription }
            guard record.isEnabled else { return NativeNamedModelRouteError.disabled.errorDescription }
            guard selection.choice(for: chatKey)?.endpoint == record.baseURL else {
                return "This connection’s address changed. Choose it again to continue."
            }
            guard provider == record.runtimeKind else {
                return "This connection’s type changed. Choose it again to continue."
            }
            if unavailableModel { return NativeNamedModelRouteError.modelMissing.errorDescription }
            if chosen.isEmpty { return nil }
        }
        if selection.choices(for: chatKey) == nil { return "This chat has no saved model choice. Choose a connection before sending." }
        if provider == .codex, usesUnifiedChatGPT, !signedIn { return nil }
        if !routeAvailable {
            return isChatGPTChoice
                ? "The saved ChatGPT connection is unavailable. Sign in in Models settings, then choose the new connection explicitly. This choice remains saved."
                : "The saved connection is missing or changed. Choose its configured replacement explicitly; no request will use a different server automatically."
        }
        if provider == .codex, isChatGPTChoice, hasProjectReadAccess, activeCodex?.loadingProjectModels == true { return nil }
        if provider == .codex, isChatGPTChoice, hasProjectReadAccess, !chosen.isEmpty,
           let problem = activeCodex?.projectModelProblem(for: chosen) { return problem }
        if unavailableModel { return NativeModelConnectionError.modelNoLongerListed.errorDescription }
        if provider.isSubscription, let effort = selection.reasoningEffort(for: chatKey),
           chosenCatalogModel?.reasoningEfforts?.contains(where: { $0.effort.utf8.elementsEqual(effort.utf8) }) != true {
            return "The saved reasoning level is not available for this model. Choose a listed level or Provider default before sending."
        }
        return nil
    }
    private var subscriptionConnectionID: String? { provider == .codex ? activeCodex?.chatAdmissionID : provider == .claude ? claude.chatAdmissionID : nil }
    private var signedIn: Bool { provider == .codex ? activeCodex?.isConnected == true : provider == .claude ? claude.isConnected : true }
    private var loading: Bool { selection.isCatalogLoading(for: provider, codexConnection: codexReference) || (provider == .codex && activeCodex?.loadingModels == true) || (provider == .claude && claude.loadingModels) }
    private var catalog: [NativeChatModelOption]? {
        guard provider == .codex, isChatGPTChoice, hasProjectReadAccess, let activeCodex else {
            return accountCatalog
        }
        guard activeCodex.projectModels != nil else { return nil }
        return accountCatalog?.filter { activeCodex.projectModelProblem(for: $0.id) == nil }
    }
    private var accountCatalog: [NativeChatModelOption]? {
        guard routeAvailable else { return nil }
        if provider == .codex, isChatGPTChoice {
            return selection.currentCatalog(for: .codex, local: local, codexConnection: codexReference)
        }
        if provider == .codex {
            return codex.hasUsableModelCatalog ? NativeChatModelOption.codexOptions(codex.models) : nil
        }
        if provider == .claude {
            return claude.hasUsableModelCatalog ? NativeChatModelOption.claudeOptions(claude.models) : nil
        }
        return selection.currentCatalog(for: provider, local: local)
    }
    private var catalogError: String? {
        selection.currentCatalogError(for: provider, local: local, codexConnection: codexReference)
            ?? (provider == .codex ? activeCodex?.modelStatus : provider == .claude ? claude.modelStatus : nil)
    }
    private var chosenCatalogModel: NativeChatModelOption? {
        catalog?.first { $0.id.utf8.elementsEqual(chosen.utf8) }
    }
    private var presentation: ChatModelChooserPresentation {
        .init(provider: provider, connection: connection, chosen: chosen, catalog: catalog, loading: loading,
              error: catalogError, connected: signedIn, credentialPending: local.pendingCredentials.contains(provider),
              credentialFailed: local.keyFailures.contains(provider), preferencesUnavailable: local.hasUnavailablePreferences, selectionProblem: selectionProblem,
              lastReportedContextLimit: selection.choice(for: chatKey)?.lastReportedContextLimit,
              codexConnection: codexReference, warning: provider == .claude ? claude.modelWarning : nil,
              effectiveContextCapacity: effectiveConfiguration?.contextCapacity,
              providerMaximumOutputTokens: effectiveConfiguration?.providerMaximumOutputTokens,
              localGenerationOutputAllowanceTokens: effectiveConfiguration?.effectiveMaximumTurnOutputTokens,
              requestedOutputOverrideTokens: effectiveConfiguration?.requestedOutputOverrideTokens,
              settingsContextOverride: selection.choice(for: chatKey)?.manualContextLimit == nil &&
                  effectiveConfiguration?.contextCapacity?.provenance == .manual,
              manual: manualModel, unifiedChatGPT: usesUnifiedChatGPT,
              routedDestination: resolvedDestination(for: provider, connection: connection))
    }

    private func resolvedDestination(for kind: NativeLocalProviderKind, connection: NativeModelConnection?) -> String {
        if !kind.isSubscription, local.named != nil {
            guard let record = namedRecord else { return "No connection selected" }
            if let active = effectiveConfiguration?.provider {
                return ChatModelChooserPresentation.endpointDescription(active.baseUrl, kind: kind, route: active.networkRoute?.path)
            }
            return record.baseURL
        }
        guard !kind.isSubscription, let connection else {
            return ChatModelChooserPresentation.destination(provider: kind, connection: connection)
        }
        guard let active = local.activeProvider(for: connection) else { return "Network path unavailable" }
        return ChatModelChooserPresentation.endpointDescription(active.baseUrl, kind: kind, route: active.networkRoute?.path)
    }

    private var effectiveConfiguration: NativeModelConfiguration? {
        guard !provider.isSubscription else { return nil }
        return try? selection.configuration(local: local, chat: chatKey, refreshNetwork: false)
    }
    private var modelTitle: String {
        if local.hasUnavailablePreferences && !provider.isSubscription { return "Connection unavailable" }
        if !provider.isSubscription, local.named != nil, namedRecord?.isEnabled == false { return "Connection off" }
        if unavailableModel { return "Model unavailable" }
        let title = options.first { $0.id.utf8.elementsEqual(chosen.utf8) }?.displayName ?? (chosen.isEmpty ? "Choose a model" : chosen)
        return NativeProviderAutomaticModel.title(provider: provider, modelID: chosen, fallback: title)
    }
    private var localRouteLabel: String? {
        if !provider.isSubscription, let namedID, let decision = local.namedAwayDecision(namedID),
           let record = namedRecord, NativeAwayRouting.isHomeAddress(record.baseURL) {
            switch decision.route {
            case .home: return "Home"
            case .tailscale: return "Tailscale"
            case .ask, .unavailable: return "Unavailable"
            case .tailscaleDown: return "Tailscale isn’t connected"
            }
        }
        guard !provider.isSubscription,
              let saved = local.connections.first(where: { $0.kind == provider }),
              NativeAwayRouting.isHomeAddress(saved.baseURL) else { return nil }
        switch local.awayDecision(for: provider).route {
        case .home: return "Home"
        case .tailscale: return "Tailscale"
        case .ask, .unavailable: return "Unavailable"
        case .tailscaleDown: return "Tailscale isn't connected"
        }
    }

    private var pickerContent: some View {
        let modelTitle = self.modelTitle
        let localRouteLabel = self.localRouteLabel
        let connectionTitle = self.connectionTitle
        let effort = provider.isSubscription ? selection.reasoningEffort(for: chatKey) : nil
        let presentation = self.presentation
        let routeDescription = localRouteLabel.map { "\($0), " } ?? ""
        let activityDescription = isResponding ? ", response running" : ""
        let modelDescription = "\(modelTitle), \(connectionTitle), \(routeDescription)\(presentation.destination), \(presentation.status)\(activityDescription)"
        return VStack(alignment: .leading, spacing: 2) {
            ChatModelPickerButton(title: modelTitle, route: localRouteLabel,
                detail: effort,
                isPresented: showsChooser, isEnabled: !disabled && selection.isLoaded, focus: $triggerFocused) {
                if showsChooser { showsChooser = false }
                else { presentChooser() }
            }
            .disabled(disabled || !selection.isLoaded)
            .accessibilityLabel("Model and connection for the next message")
            .accessibilityValue(Text(verbatim: modelDescription))
            .accessibilityIdentifier("chat.modelChooser")
            .help("\(chosen.isEmpty || modelTitle == chosen ? modelTitle : "\(modelTitle) (\(chosen))")\(effort.map { " · \($0)" } ?? "")\(localRouteLabel.map { " · \($0)" } ?? "") · \(connectionTitle) · \(presentation.destination). \(presentation.detail) Running responses keep their original model.")
            .popover(isPresented: $showsChooser, arrowEdge: .bottom) {
                chooserSheet
            }
            if let replacementNotice {
                HStack(spacing: Spectrum.Space.xs) {
                    Text(replacementNotice)
                        .lineLimit(1)
                        .help(replacementNotice)
                        .accessibilityIdentifier("chat.modelReplacementNotice")
                    Button("Dismiss", systemImage: "xmark") { self.replacementNotice = nil }
                        .buttonStyle(.borderless).labelStyle(.iconOnly)
                }
                .font(.caption2)
                .foregroundStyle(Spectrum.secondary)
            }
            if provider == .codex, isChatGPTChoice, activeCodex?.isConnected == true {
                HStack(spacing: Spectrum.Space.xs) {
                    Text("Using ChatGPT plan")
                    Link("Manage usage", destination: URL(string: "https://chatgpt.com/settings/usage")!)
                }
                .font(.caption2)
                .foregroundStyle(Spectrum.secondary)
                .accessibilityIdentifier("chat.chatGPTPlan")
            }
        }
    }

    private var chooserSheet: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                    ChatModelChooserPanel(provider: Binding(get: { provider }, set: changeProvider),
                        destinations: Dictionary(uniqueKeysWithValues: NativeLocalProviderKind.allCases.map { kind in
                            if kind == .codex, usesUnifiedChatGPT {
                                return (kind, chatGPT?.activeMergedRegistrationID == nil ? "Not connected" : "Connected")
                            }
                            return (kind, local.hasUnavailablePreferences && !kind.isSubscription ? "Settings unavailable" : resolvedDestination(for: kind, connection: local.connections.first { $0.kind == kind }))
                        }), chosen: chosen, models: options, catalogIDs: Set((catalog ?? []).map(\.wireID)),
                        presentation: presentation, canChoose: signedIn && !disabled && routeAvailable,
                        canRefresh: signedIn && routeAvailable && !loading && !local.pendingCredentials.contains(provider) && (provider.isSubscription || local.catalogRouteID(for: provider) != nil),
                        choose: { choose($0) }, refresh: { Task { await refresh() } }, settings: showSettings,
                        checkForCatalogUpdates: {
                            if provider == .codex { activeCodex?.refreshModelsIfStale() }
                            else if provider == .claude { claude.refreshModelsIfStale() }
                        },
                        codexConnection: codexReference, chatGPTRegistrationID: chatGPT?.activeMergedRegistrationID,
                        unifiedChatGPT: usesUnifiedChatGPT,
                        selectCodexConnection: changeCodexConnection,
                        scopeLabel: chatKey == nil ? "Default for new chats · existing chats stay unchanged" : "This chat · running responses stay unchanged",
                        contextLimit: provider.isSubscription ? nil : $contextDraft, applyContext: applyContext,
                        effectiveOutputAllowance: provider.isSubscription ? nil :
                            "\((selection.choice(for: chatKey)?.maximumTurnOutputTokens ?? NativeRuntimeGenerateRequest.defaultMaximumTurnOutputTokens).formatted()) tokens",
                        outputAllowance: provider.isSubscription ? nil : $outputDraft,
                        applyOutputAllowance: provider.isSubscription ? nil : applyOutputAllowance,
                        reasoningEffort: provider.isSubscription ? selection.reasoningEffort(for: chatKey) : nil,
                        reasoningOptions: provider.isSubscription ? chosenCatalogModel?.reasoningEfforts : nil,
                        reportedDefaultReasoningEffort: provider == .codex ? chosenCatalogModel?.defaultReasoningEffort : nil,
                        canChooseReasoning: provider.isSubscription && signedIn && !disabled && chosenCatalogModel != nil,
                        chooseReasoning: provider.isSubscription ? applyReasoning : nil,
                        manualSelection: manualModel, unavailableSelection: unavailableModel,
                        manualState: { selection.customModelState(for: chatKey, local: local, typedID: $0) },
                        chooseManual: { choose($0, manualEntry: true) },
                        namedRecords: local.named?.records, selectedNamedID: namedID,
                        canChooseNamed: !disabled && selection.isLoaded, chooseNamed: chooseNamed,
                        selectNamedConnection: changeNamedConnection)
                    if let id = currentSubscriptionDefaultID {
                        Button("Use current default") { choose(id) }
                            .disabled(disabled || loading)
                            .padding(.horizontal, Spectrum.Space.lg)
                    }
                    if !routeAvailable && (provider.isSubscription || local.named == nil) {
                        if provider == .codex && usesUnifiedChatGPT {
                            Button("Open ChatGPT settings", action: showConnectionSettings).padding(.horizontal, Spectrum.Space.lg)
                        } else {
                            Button("Use configured connection for this chat") { changeProvider(provider) }
                                .disabled(!provider.isSubscription && !local.connections.contains { $0.kind == provider })
                                .padding(.horizontal, Spectrum.Space.lg)
                        }
                    }
                    if let error = choiceError ?? selection.errorMessage ??
                        (!provider.isSubscription && local.named != nil && namedID != nil ? selectionProblem : nil),
                       dismissedNotice != error {
                        HStack(alignment: .top) {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(Spectrum.warning)
                            Spacer(minLength: 6)
                            Button("Dismiss", systemImage: "xmark") { dismissedNotice = error }
                                .buttonStyle(.borderless).labelStyle(.iconOnly)
                                .accessibilityIdentifier("chat.named.dismissNotice")
                        }
                        .padding(.horizontal, Spectrum.Space.lg)
                    }
                    HStack {
                        Spacer()
                        Button("Cancel", role: .cancel) { showsChooser = false }
                            .keyboardShortcut(.cancelAction)
                            .disabled(pendingChoice != nil)
                    }.padding(.horizontal, Spectrum.Space.lg)
        }
        .padding(.bottom, Spectrum.Space.sm)
        .background(Spectrum.menu, in: RoundedRectangle(cornerRadius: Spectrum.Radius.panel))
        .overlay {
            RoundedRectangle(cornerRadius: Spectrum.Radius.panel)
                .strokeBorder(Spectrum.separator, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .scaleEffect(chooserAppeared || reduceMotion ? 1 : 0.94, anchor: .bottom)
        .opacity(chooserAppeared || reduceMotion ? 1 : 0)
        .onAppear {
            if reduceMotion {
                chooserAppeared = true
            } else {
                chooserAppeared = false
                withAnimation(FusionMotion.spring(reduceMotion: false)) {
                    chooserAppeared = true
                }
            }
        }
        .onDisappear { chooserAppeared = false }
        .onChange(of: choiceError) { _, next in
            if next != nil { errorShakeCount += 1 }
        }
        .confirmationDialog("Switch model and reset its manual context limit?", isPresented: Binding(
            get: { pendingChoice != nil }, set: { if !$0 { pendingChoice = nil } }), titleVisibility: .visible) {
                if let intent = pendingChoice {
                    Button("Switch model") { commit(intent) }
                    Button("Cancel", role: .cancel) { pendingChoice = nil }
                }
        } message: {
            Text("The manual limit belongs to the selected model. Choosing a different model restores automatic planning. Review model limits in Settings > Models. Other chats and running responses are unchanged.")
        }
    }

    private var keyboardLifecycle: some View {
        pickerContent
        .onAppear { openFromKeyboardRequest() }
        .onChange(of: chatKey) { _, _ in
            showsChooser = false; pendingChoice = nil; contextIntent = nil; outputIntent = nil; reasoningIntent = nil
            choiceError = nil; replacementNotice = nil; replaceUnavailableModel()
        }
        .onChange(of: hasProjectReadAccess) { _, _ in replaceUnavailableModel() }
        .onChange(of: chooserPresentationIsCurrent) { _, current in
            if showsChooser && !current { showsChooser = false }
        }
        .onChange(of: disabled) { _, disabled in if !disabled { replaceUnavailableModel() } }
        .onChange(of: isResponding) { _, responding in if !responding { replaceUnavailableModel() } }
        .onChange(of: keyboardOpenRequest?.requestID) { _, _ in openFromKeyboardRequest() }
        .onChange(of: keyboardOpenAdmitted) { _, admitted in
            if admitted { openFromKeyboardRequest() }
            else {
                if keyboardOpenedRequestID != nil && !chooserPresentationIsCurrent { showsChooser = false }
                if let requestID = keyboardOpenRequest?.requestID { retireKeyboardOpenRequest(requestID) }
            }
        }
        .onChange(of: selection.choices(for: chatKey)?.revision) { _, _ in if !showsChooser { resetContextDraft() } }
        .onChange(of: showsChooser) { _, showing in
            if showing { resetContextDraft() }
            else {
                if focusTriggerOnDismiss { triggerFocused = true }
                focusTriggerOnDismiss = true
                pendingChoice = nil
                if let id = chooserPresentationID { settingsWorkspace?.retireChatModelChooserPresentation(id) }
                chooserPresentationID = nil
                if let requestID = keyboardOpenedRequestID {
                    keyboardOpenedRequestID = nil
                    retireKeyboardOpenRequest(requestID)
                }
            }
        }
        .onDisappear {
            pendingChoice = nil
            if let id = chooserPresentationID { settingsWorkspace?.retireChatModelChooserPresentation(id) }
            chooserPresentationID = nil
            if let requestID = keyboardOpenRequest?.requestID ?? keyboardOpenedRequestID {
                retireKeyboardOpenRequest(requestID)
            }
            keyboardOpenedRequestID = nil
        }
    }

    private var catalogLifecycle: some View {
        // The built-in Ollama preset is available before anyone has chosen
        // a model connection. Probe that preset only on a chooser action.
        let usesBuiltInPreset = local.connections.first { $0.kind == provider } == NativeModelConnection.developerDefault
        let mayDiscover = !usesBuiltInPreset || showsChooser
        return keyboardLifecycle
        .task(id: "\(mayDiscover)-\(selection.isLoaded)-\(provider.rawValue)-\(local.pendingCredentials.contains(provider))-\(local.catalogRouteID(for: provider)?.uuidString ?? "account")-\(codexReference)-\(chatGPTGeneration?.uuidString ?? "none")") {
            if provider == .codex, isChatGPTChoice {
                if let activeCodex, activeCodex.hasLoadedModels { updateCodex(activeCodex.models, connection: codexReference) }
            } else if provider == .codex {
                if !usesUnifiedChatGPT, codex.hasLoadedModels { updateCodex(codex.models) }
            }
            else if provider == .claude {
                if persistCatalogObservations { selection.clearCatalog(.claude) }
                if claude.hasLoadedModels { updateClaude() }
            }
            else if local.named == nil, mayDiscover,
                    ProcessInfo.processInfo.environment["FUSION_QA_SKIP_AUTOMATIC_MODEL_CATALOG"] != "1" {
                await refresh(onlyIfUnchecked: true)
            }
        }
        .onChange(of: codex.isConnected) { _, connected in
            if !connected { selection.clearCatalog(.codex) }
        }
        .onChange(of: codex.models) { _, models in updateCodex(models) }
        .onChange(of: codex.loadingModels) { _, loading in
            if !loading && codex.modelStatus == nil { updateCodex(codex.models) }
        }
    }

    private var subscriptionLifecycle: some View {
        catalogLifecycle
        .task(id: projectCatalogScope) { loadMissingProjectCatalog() }
        .onChange(of: chatGPT?.registrationID) { _, _ in
            if isChatGPTChoice, let activeCodex, activeCodex.hasLoadedModels { updateCodex(activeCodex.models, connection: codexReference) }
        }
        .onChange(of: activeCodex?.models) { _, models in
            if isChatGPTChoice, let models { updateCodex(models, connection: codexReference) }
        }
        .onChange(of: activeCodex?.loadingModels) { _, loading in
            if isChatGPTChoice, loading == false, activeCodex?.modelStatus == nil,
               let models = activeCodex?.models { updateCodex(models, connection: codexReference) }
            if loading == false { loadMissingProjectCatalog() }
        }
        .onChange(of: claude.isConnected) { _, connected in
            if !connected { selection.clearCatalog(.claude) }
        }
        .onChange(of: claude.models) { _, _ in updateClaude() }
        .onChange(of: claude.loadingModels) { _, loading in
            if !loading && claude.modelStatus == nil { updateClaude() }
        }
    }

    var body: some View { subscriptionLifecycle }

    private func chooseNamed(_ connectionID: UUID, _ modelID: String) {
        guard !disabled, chooserPresentationIsCurrent else { return }
        do {
            try selection.selectNamedModel(connectionID: connectionID, modelID: modelID, local: local, chat: chatKey)
            choiceError = nil
            dismissedNotice = nil
            resetContextDraft()
            showsChooser = false
        } catch {
            dismissedNotice = nil
            choiceError = error.localizedDescription
        }
    }

    private func changeNamedConnection(_ id: UUID) {
        guard !disabled, chooserPresentationIsCurrent else { return }
        pendingChoice = nil
        replacementNotice = nil
        do {
            try selection.selectNamedConnection(id, local: local, chat: chatKey)
            choiceError = nil
            dismissedNotice = nil
            resetContextDraft()
        } catch {
            dismissedNotice = nil
            choiceError = "The connection choice could not be saved."
        }
    }

    private func changeProvider(_ value: NativeLocalProviderKind) {
        pendingChoice = nil; replacementNotice = nil
        do { try selection.selectProvider(value, for: chatKey); choiceError = nil; resetContextDraft() }
        catch { choiceError = "The connection choice could not be saved." }
    }
    private func changeCodexConnection(_ value: NativeCodexConnectionReference) {
        pendingChoice = nil; replacementNotice = nil
        do { try selection.selectCodexConnection(value, for: chatKey); choiceError = nil; resetContextDraft() }
        catch { choiceError = "The ChatGPT connection choice could not be saved. Review Models settings." }
    }
    private func openFromKeyboardRequest() {
        guard let requestID = keyboardOpenRequest?.requestID, keyboardOpenAdmitted,
              !disabled, selection.isLoaded else { return }
        guard !showsChooser, presentChooser() else {
            retireKeyboardOpenRequest(requestID)
            return
        }
        keyboardOpenedRequestID = requestID
    }

    private var chooserPresentationIsCurrent: Bool {
        guard let id = chooserPresentationID else { return false }
        guard let settingsWorkspace else { return true }
        guard let chooserPaneID, let chooserChat else { return false }
        return settingsWorkspace.isChatModelChooserPresentationCurrent(id, paneID: chooserPaneID,
            chat: chooserChat, modelKey: chatKey)
    }

    @discardableResult private func presentChooser() -> Bool {
        let id = UUID()
        if let settingsWorkspace {
            guard let chooserPaneID, let chooserChat,
                  settingsWorkspace.beginChatModelChooserPresentation(id, paneID: chooserPaneID,
                      chat: chooserChat, modelKey: chatKey) else { return false }
        }
        chooserPresentationID = id
        showsChooser = true
        return true
    }

    private func choose(_ id: String, manualEntry: Bool = false) {
        let intent = ChatModelChoiceIntent(provider: provider, modelID: id, connection: local.connections.first { $0.kind == provider }, routeID: local.catalogRouteID(for: provider),
            chatKey: chatKey, selectionRevision: selection.choices(for: chatKey)?.revision, subscriptionConnectionID: subscriptionConnectionID,
            codexConnection: provider == .codex ? codexReference : nil, catalogGeneration: provider == .codex ? chatGPTGeneration : nil,
            manualEntry: manualEntry)
        if !id.utf8.elementsEqual(chosen.utf8) && connection?.customContextLimit != nil { pendingChoice = intent }
        else { commit(intent) }
    }
    private func commit(_ intent: ChatModelChoiceIntent) {
        defer { pendingChoice = nil }
        guard !disabled, intent.chatKey == chatKey, intent.isCurrent(selection: selection, local: local,
            subscriptionConnectionID: subscriptionConnectionID, catalogGeneration: chatGPTGeneration, catalog: catalog) else {
            choiceError = "The connection changed. Review the model choice again."; return
        }
        if provider.isSubscription {
            guard signedIn, let accountCatalog, catalog?.contains(where: { $0.id.utf8.elementsEqual(intent.modelID.utf8) }) == true else {
                choiceError = "That account no longer reports this model. Refresh its catalog."; return
            }
            do { try selection.updateCatalog(accountCatalog, for: provider,
                routeID: isChatGPTChoice ? chatGPTGeneration : nil,
                codexConnection: provider == .codex ? codexReference : .managedCodex,
                persistObservation: persistCatalogObservations) }
            catch { choiceError = "The account model list could not be used."; return }
        }
        do {
            if intent.manualEntry {
                try selection.selectManualModel(intent.modelID, local: local, chat: chatKey)
            } else {
                try selection.selectModel(intent.modelID, local: local, chat: chatKey)
            }
            choiceError = nil; replacementNotice = nil
            showsChooser = false
            if intent.provider == .ollama { Task { await refresh() } }
        }
        catch { choiceError = "That model choice could not be saved. Refresh models or check the connection." }
    }
    private func resetContextDraft() {
        contextDraft = selection.choice(for: chatKey)?.manualContextLimit.map(String.init) ?? ""
        outputDraft = selection.choice(for: chatKey)?.maximumTurnOutputTokens.map(String.init) ?? ""
        refreshLimitIntents()
        refreshReasoningIntent()
    }
    private func refreshReasoningIntent() {
        reasoningIntent = selection.choices(for: chatKey).map {
            .init(chatKey: chatKey, revision: $0.revision, modelID: chosen, subscriptionConnectionID: subscriptionConnectionID,
                  codexConnection: provider == .codex ? codexReference : nil,
                  catalogGeneration: provider == .codex ? chatGPTGeneration : nil)
        }
    }
    private func refreshLimitIntents() {
        contextIntent = selection.choices(for: chatKey).map { .init(chatKey: chatKey, revision: $0.revision) }
        outputIntent = contextIntent
    }
    private func applyContext() {
        guard !disabled, contextIntent?.isCurrent(chatKey: chatKey, selection: selection) == true else {
            choiceError = "The model choice changed. Review its context limit again."; resetContextDraft(); return
        }
        do { try selection.setContextLimit(contextDraft, for: chatKey); choiceError = nil; refreshLimitIntents() }
        catch { choiceError = (error as? NativeModelConnectionError)?.localizedDescription ?? "The context choice could not be saved." }
    }
    private func applyOutputAllowance() {
        guard !disabled, !provider.isSubscription,
              outputIntent?.isCurrent(chatKey: chatKey, selection: selection) == true else {
            choiceError = "The model choice changed. Review its reply context reserve again."; resetContextDraft(); return
        }
        do { try selection.setOutputAllowance(outputDraft, for: chatKey); choiceError = nil; refreshLimitIntents() }
        catch { choiceError = (error as? NativeModelConnectionError)?.localizedDescription ??
            "The reply context reserve was not saved. Enter 64–65,536 whole tokens, or leave blank for 32,768." }
    }
    private func applyReasoning(_ effort: String?) {
        guard !disabled, reasoningIntent?.isCurrent(chatKey: chatKey, selection: selection,
            subscriptionConnectionID: subscriptionConnectionID, catalogGeneration: chatGPTGeneration, catalog: catalog) == true else {
            choiceError = "The model or account changed. Review the reasoning choice again."; return
        }
        do {
            if let accountCatalog {
                try selection.updateCatalog(accountCatalog, for: provider,
                    routeID: isChatGPTChoice ? chatGPTGeneration : nil,
                    codexConnection: provider == .codex ? codexReference : .managedCodex,
                    persistObservation: persistCatalogObservations)
            }
            try selection.setReasoningEffort(effort, for: chatKey)
            refreshReasoningIntent()
            choiceError = nil
        } catch { choiceError = "That reasoning level is unavailable for this model. Refresh the catalog." }
    }
    private func showSettings() {
        openModelsSettings(forCurrentChat: true)
    }
    private func showConnectionSettings() {
        openModelsSettings(forCurrentChat: false)
    }
    private func openModelsSettings(forCurrentChat: Bool) {
        focusTriggerOnDismiss = false
        showsChooser = false
        if forCurrentChat, let settingsWorkspace {
            settingsRouter?.requestModelLimits(for: chatKey, workspace: settingsWorkspace)
        } else {
            settingsRouter?.clearModelLimitsRequest()
        }
        settingsRouter?.requestSettingsTab(.models)
        settingsTab = .models
        openWindow(id: FusionSettingsView.windowID)
    }
    private func updateCodex(_ models: [NativeCodexModel], connection: NativeCodexConnectionReference = .managedCodex) {
        let active: NativeCodexSubscriptionStore?
        let generation: UUID?
        switch connection {
        case .managedCodex: active = usesUnifiedChatGPT ? nil : codex; generation = nil
        case .chatGPTRegistration(let id): active = chatGPT?.connection(for: id); generation = chatGPT?.catalogGeneration(for: id)
        }
        guard selection.isLoaded, active?.isConnected == true,
              connection == .managedCodex || generation != nil else { return }
        do { try selection.updateCatalog(NativeChatModelOption.codexOptions(models), for: .codex,
            routeID: generation, codexConnection: connection,
            persistObservation: persistCatalogObservations)
            replaceUnavailableModel()
        }
        catch { selection.catalogFailed(.codex, message: "The account model list could not be used.",
            codexConnection: connection, routeID: generation) }
    }
    private func replaceUnavailableModel() {
        guard !disabled, !isResponding, provider == .codex, isChatGPTChoice,
              let chatKey, let activeCodex else { return }
        do {
            if let message = try selection.replaceUnavailableCodexModel(local: local, chat: chatKey,
                connection: codexReference, subscription: activeCodex, hasProjectReadAccess: hasProjectReadAccess) {
                replacementNotice = message
                resetContextDraft()
            }
        } catch { choiceError = "The replacement model could not be saved. Choose a model before sending." }
    }

    private func updateClaude() {
        guard selection.isLoaded, claude.isConnected else { return }
        do { try selection.updateCatalog(NativeChatModelOption.claudeOptions(claude.models),
            for: .claude, persistObservation: persistCatalogObservations) }
        catch { selection.catalogFailed(.claude, message: "Claude model choices are unavailable.") }
    }
    private func refresh(onlyIfUnchecked: Bool = false) async {
        let captured = provider
        guard selection.isLoaded, routeAvailable else { return }
        if captured == .codex {
            let connection = codexReference
            if let activeCodex, activeCodex.isConnected {
                if !activeCodex.models.isEmpty { updateCodex(activeCodex.models, connection: connection) }
                activeCodex.loadModels()
            }
            return
        }
        if captured == .claude {
            if claude.isConnected { if !claude.models.isEmpty { updateClaude() }; claude.loadModels() }
            return
        }
        await selection.refreshLocalCatalog(for: captured, local: local, detailModelID: chosen,
            persistObservation: persistCatalogObservations, onlyIfUnchecked: onlyIfUnchecked)
    }
}


/// As wide as its content up to a maximum, and narrower when there is less room.
private struct ShrinkableWidth: ViewModifier {
    let maximum: CGFloat
    func body(content: Content) -> some View { Sizing(maximum: maximum) { content } }

    private struct Sizing: Layout {
        let maximum: CGFloat
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard let content = subviews.first else { return .zero }
            let width = min(maximum, content.sizeThatFits(.unspecified).width, proposal.width ?? .infinity)
            return content.sizeThatFits(.init(width: width, height: proposal.height))
        }
        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, proposal: .init(bounds.size))
        }
    }
}

/// The composer model selector is shared by ordinary chats and the Raven catalog.
struct ChatModelPickerButton: View {
    let title: String
    var route: String?
    var detail: String?
    let isPresented: Bool
    let isEnabled: Bool
    let focus: FocusState<Bool>.Binding
    let action: () -> Void

    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var hovered = false
    @Environment(\.composerRowIsNarrow) private var isNarrow

    var body: some View {
        Button(action: action) {
            // A few letters say nothing, so a name with no room becomes an icon. The tooltip has the full name.
            ViewThatFits(in: .horizontal) {
                row(.whole)
                row(.shortened)
                row(.icon)
            }
            .font(.system(size: Spectrum.TypeSize.control))
            .padding(.horizontal, Spectrum.Space.sm)
            .modifier(ShrinkableWidth(maximum: 200))
            .frame(height: Spectrum.Metric.control)
            .background(hovered && isEnabled ? Spectrum.composerControlHover : .clear,
                        in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous))
            .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: hovered)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused(focus)
        .focusEffectDisabled()
        .fusionKeyboardFocusRing(isFocused: focus.wrappedValue, cornerRadius: Spectrum.Radius.md)
        .onHover { hovered = $0 }
        .disabled(!isEnabled)
    }

    private enum Name { case whole, shortened, icon }
    /// The least width in which the start of a model name can be recognized.
    static let readableName: CGFloat = 52

    private func row(_ name: Name) -> some View {
        HStack(spacing: Spectrum.Space.xs) {
            switch name {
            case .whole:
                Text(title).foregroundStyle(Spectrum.text).lineLimit(1)
            case .shortened:
                Text(title).foregroundStyle(Spectrum.text).lineLimit(1)
                    .frame(minWidth: Self.readableName, idealWidth: Self.readableName, maxWidth: .infinity, alignment: .leading)
            case .icon:
                Image(systemName: "cpu").font(.system(size: 14)).foregroundStyle(Spectrum.secondary)
            }
            if isNarrow {
                // The tooltip has the route and the effort. A route that does not work still shows here.
                if let route, !["Home", "Tailscale"].contains(route) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(Spectrum.warning)
                        .accessibilityLabel(route)
                        .accessibilityIdentifier("chat.modelRoute")
                }
            } else if let route {
                Text(route)
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundStyle(Spectrum.secondary)
                    .accessibilityIdentifier("chat.modelRoute")
            }
            if !isNarrow, let detail {
                Text(detail).foregroundStyle(Spectrum.secondary).fixedSize()
            }
            Image(systemName: "chevron.down")
                .font(.system(size: 9))
                .foregroundStyle(Spectrum.secondary)
                .rotationEffect(.degrees(isPresented ? 180 : 0))
                .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: isPresented)
                .accessibilityHidden(true)
        }
    }
}
