import CryptoKit
import Foundation
import FusionCore

/// Catalog lookups are passive. Discovery and subscription admission remain
/// with the same stores the Mac composer uses.
@MainActor
struct NativeDeviceLinkModelCatalogSource {
    let selection: NativeChatModelSelectionStore
    let local: NativeModelConnectionStore
    let codex: NativeCodexSubscriptionStore
    let claude: NativeClaudeSubscriptionStore
    let chatGPT: NativeChatGPTConnectionStore?

    private enum Route: Equatable {
        case local(NativeModelConnection)
        case codex(NativeCodexConnectionReference)
        case claude

        var provider: NativeLocalProviderKind {
            switch self {
            case .local(let connection): connection.kind
            case .codex: .codex
            case .claude: .claude
            }
        }

        var scope: String {
            switch self {
            case .local(let connection): connection.baseURL
            case .codex(.managedCodex): "managed"
            case .codex(.chatGPTRegistration(let registration)): registration.uuidString
            case .claude: "managed"
            }
        }
    }

    private struct Entry {
        let route: Route
        let option: NativeChatModelOption
        let model: NativeDeviceLinkBody.Model
    }

    private func codexAccount(_ reference: NativeCodexConnectionReference) -> NativeCodexSubscriptionStore? {
        switch reference {
        case .managedCodex: return chatGPT == nil ? codex : nil
        case .chatGPTRegistration(let id): return chatGPT?.connection(for: id)
        }
    }

    static func id(profile: LocalProfileID, provider: NativeLocalProviderKind, scope: String, modelID: String) -> String {
        // The private local profile UUID is stable across relaunch and pairs.
        // Neither it nor the route scope or provider's raw model ID is sent.
        let key = SymmetricKey(data: Data(profile.rawValue.uuidString.utf8))
        let material = Data("fusion-device-link-model-v1\0\(provider.rawValue)\0\(scope)\0\(modelID)".utf8)
        return "fdlm1_" + Data(HMAC<SHA256>.authenticationCode(for: material, using: key))
            .base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func shareableName(_ name: String) -> Bool {
        guard NativeModelEndpoint.validModelID(name), !name.contains("://"), !name.contains("@") else { return false }
        let credentialPattern = #"(?i)(?:\bbearer +[a-z0-9._-]{8,}|\b(?:sk[-_]|fna1_|fnr1_|gh[pousr]_)[a-z0-9_-]{12,}|\beyJ[a-z0-9_-]{8,}\.[a-z0-9_-]{8,}\.)"#
        return name.range(of: credentialPattern, options: .regularExpression) == nil
    }

    func catalog(profile: LocalProfileID) -> NativeDeviceLinkHost.ModelCatalog {
        let snapshot = availableEntries(profile: profile)
        return .init(models: snapshot.entries.map(\.model), defaultModelID: snapshot.defaultID)
    }

    private func availableEntries(profile: LocalProfileID) -> (entries: [Entry], defaultID: String?) {
        guard selection.isLoaded else { return ([], nil) }
        let preferred = selection.choice(for: nil)
        var entries: [Entry] = []
        var seen = Set<String>()
        var defaultID: String?
        func append(_ options: [NativeChatModelOption], for route: Route) {
            for option in options where NativeModelEndpoint.validModelID(option.id) {
                let name = NativeProviderAutomaticModel.title(provider: route.provider, modelID: option.id,
                                                              fallback: option.displayName)
                guard Self.shareableName(name) else { continue }
                let id = Self.id(profile: profile, provider: route.provider, scope: route.scope, modelID: option.id)
                guard seen.insert(id).inserted else { continue }
                let model = NativeDeviceLinkBody.Model(id: id, name: name, provider: route.provider.rawValue)
                let entry = Entry(route: route, option: option, model: model)
                let defaultRoute: Bool
                switch route {
                case .local(let connection): defaultRoute = preferred?.endpoint == connection.baseURL
                case .codex(let reference): defaultRoute = selection.effectiveCodexConnection() == reference
                case .claude: defaultRoute = true
                }
                if defaultRoute, preferred?.provider == route.provider,
                   preferred?.modelID?.utf8.elementsEqual(option.id.utf8) == true,
                   preferred?.reasoningEffort.map({ effort in
                       option.reasoningEfforts?.contains { $0.effort.utf8.elementsEqual(effort.utf8) } == true
                   }) ?? true {
                    defaultID = id
                    entries.insert(entry, at: 0)
                } else {
                    entries.append(entry)
                }
            }
        }

        for connection in local.connections where !connection.kind.isSubscription {
            let kind = connection.kind
            guard connection != .developerDefault || local.hasSavedModelConnection,
                  (try? local.configuration(for: kind)) != nil, local.activeProvider(for: connection) != nil else { continue }
            let reported = selection.currentCatalog(for: kind, local: local)
            var options = reported ?? [.init(id: connection.modelID, displayName: connection.modelID)]
            if kind == .custom, reported == nil,
               selection.customModelState(for: nil, local: local, typedID: connection.modelID) == .unavailable {
                options.removeAll()
            }
            if kind == .custom, preferred?.provider == kind, preferred?.endpoint == connection.baseURL,
               selection.isManualModel(for: nil, local: local), let id = preferred?.modelID,
               !options.contains(where: { $0.id.utf8.elementsEqual(id.utf8) }) {
                options.append(.init(id: id, displayName: id))
            }
            append(options, for: .local(connection))
        }

        let codexReference: NativeCodexConnectionReference?
        if let chatGPT {
            codexReference = chatGPT.activeMergedRegistrationID.map { .chatGPTRegistration($0) }
        } else {
            codexReference = .managedCodex
        }
        if let codexReference, let account = codexAccount(codexReference),
           account.hasUsableModelCatalog, account.chatAdmissionID != nil {
            let options = NativeChatModelOption.codexOptions(account.models).filter {
                account.projectModelProblem(for: $0.id) == nil
            }
            append(options, for: .codex(codexReference))
        }
        if claude.hasUsableModelCatalog, claude.chatAdmissionID != nil {
            append(NativeChatModelOption.claudeOptions(claude.models), for: .claude)
        }
        return (entries, defaultID)
    }

    func name(for configuration: NativeModelConfiguration) -> String? {
        let provider = configuration.provider
        let options: [NativeChatModelOption]?
        switch provider.kind {
        case .codex:
            let account = chatGPT?.activeMergedRegistrationID.flatMap { chatGPT?.connection(for: $0) }
                ?? (chatGPT == nil ? codex : nil)
            options = account.map { NativeChatModelOption.codexOptions($0.models) }
        case .claude: options = NativeChatModelOption.claudeOptions(claude.models)
        default: options = selection.currentCatalog(for: provider.kind, local: local)
        }
        let displayName = options?.first(where: { $0.id.utf8.elementsEqual(provider.modelId.utf8) })?.displayName ?? provider.modelId
        let name = NativeProviderAutomaticModel.title(provider: provider.kind, modelID: provider.modelId, fallback: displayName)
        return Self.shareableName(name) ? name : nil
    }

    /// Whether linked devices could pick exactly this model on this connection.
    func offers(_ configuration: NativeModelConfiguration, profile: LocalProfileID) -> Bool {
        let snapshot = availableEntries(profile: profile)
        let offered = Set(NativeDeviceLinkHost.ModelCatalog(models: snapshot.entries.map(\.model),
                                                            defaultModelID: snapshot.defaultID).models.map(\.id))
        return snapshot.entries.contains { entry in
            guard offered.contains(entry.model.id), entry.route.provider == configuration.provider.kind,
                  entry.option.id.utf8.elementsEqual(configuration.provider.modelId.utf8) else { return false }
            switch entry.route {
            case .local(let connection): return connection.baseURL == configuration.provider.baseUrl
            case .codex(let reference): return codexAccount(reference)?.chatAdmissionID == configuration.subscriptionConnectionID
            case .claude: return claude.chatAdmissionID == configuration.subscriptionConnectionID
            }
        }
    }

    func resolve(_ id: String, profile: LocalProfileID, refreshNetwork: Bool) throws
        -> (configuration: NativeModelConfiguration, name: String) {
        let unavailable = NativePhoneRunAdmissionError(.modelUnavailable,
            localNotice: "The selected model is unavailable. Check Models in Settings.")
        let snapshot = availableEntries(profile: profile)
        let catalog = NativeDeviceLinkHost.ModelCatalog(models: snapshot.entries.map(\.model),
                                                        defaultModelID: snapshot.defaultID)
        guard catalog.models.contains(where: { $0.id == id }),
              let entry = snapshot.entries.first(where: { $0.model.id == id }) else { throw unavailable }
        let option = entry.option
        let config: NativeModelConfiguration
        switch entry.route {
        case .local(let connection):
            let choice = NativeChatModelChoice(provider: connection.kind, endpoint: connection.baseURL, modelID: option.id,
                manualContextLimit: connection.modelID.utf8.elementsEqual(option.id.utf8) ? connection.customContextLimit : nil)
            do {
                config = try selection.localConfiguration(local: local, route: choice,
                    option: option, refreshNetwork: refreshNetwork)
            } catch { throw unavailable }
        case .codex(let reference):
            guard let account = codexAccount(reference), let ticket = account.chatAdmissionID else { throw unavailable }
            config = .init(provider: .init(kind: .codex, providerId: "codex", modelId: option.id, baseUrl: ""),
                subscriptionConnectionID: ticket,
                supportsSubscriptionWorkspaceReads: account.workspaceReadsAvailable,
                supportsSubscriptionWorkspaceMutations: account.workspaceMutationsAvailable,
                supportsSubscriptionWorkspaceCommands: account.workspaceCommandsAvailable,
                supportsVision: option.supportsVision)
        case .claude:
            guard let ticket = claude.chatAdmissionID else { throw unavailable }
            config = .init(provider: .init(kind: .claude, providerId: "claude", modelId: option.id, baseUrl: ""),
                subscriptionConnectionID: ticket,
                supportsSubscriptionWorkspaceReads: claude.workspaceReadsAvailable,
                supportsSubscriptionWorkspaceMutations: claude.workspaceMutationsAvailable,
                supportsSubscriptionWorkspaceCommands: claude.workspaceCommandsAvailable,
                supportsVision: option.supportsVision)
        }
        return (config, entry.model.name)
    }
}
