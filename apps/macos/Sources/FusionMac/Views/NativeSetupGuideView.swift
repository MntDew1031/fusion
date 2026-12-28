import AppKit
import SwiftUI

struct NativeSetupGuideWindow: View {
    let router: NativeSettingsWorkspaceRouter
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        NativeSetupGuideView(canOpenProject: router.canManageFolderAccess,
            openProject: router.openProjectFromSetupGuide,
            openSettings: { tab in
                router.requestSettingsTab(tab)
                openWindow(id: FusionSettingsView.windowID)
            }, close: { dismissWindow(id: NativeSetupGuideView.windowID) })
            .background(SetupGuideWindowRestoration())
    }
}

private struct SetupGuideWindowRestoration: NSViewRepresentable {
    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) {}

    final class Observer: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.isRestorable = false
        }
    }
}

struct NativeSetupGuideView: View {
    static let windowID = "fusion-setup-guide"

    enum Step: Int, CaseIterable {
        case welcome, models, project, sync

        var title: String {
            switch self {
            case .welcome: "Welcome to Fusion"
            case .models: "Connect a model"
            case .project: "Open a Project"
            case .sync: "Sync (optional)"
            }
        }

        var symbol: String {
            switch self {
            case .welcome: "desktopcomputer"
            case .models: "cpu"
            case .project: "folder"
            case .sync: "arrow.triangle.2.circlepath"
            }
        }
    }

    let canOpenProject: Bool
    let openProject: () -> Bool
    let openSettings: (NativeSettingsTab) -> Void
    let close: () -> Void
    @Environment(NativeModelConnectionStore.self) private var connections: NativeModelConnectionStore?
    @Environment(NativeChatModelSelectionStore.self) private var modelSelection: NativeChatModelSelectionStore?
    @State private var step: Step = .welcome
    @State private var draft = NativeModelSettingsDraft()
    @State private var models: [NativeDiscoveredModel] = []
    @State private var testedConnection: NativeModelSettingsConnectionTest?
    @State private var catalogLoaded = false
    @State private var busy = false
    @State private var saving = false
    @State private var showsOptionalKey = false
    @State private var status: String?
    @State private var failed = false
    @State private var operation: Task<Void, Never>?
    @State private var operationID = UUID()

    private var savedConnection: NativeModelConnection? {
        connections?.connections.first { $0.kind == draft.kind }
    }

    private var canSave: Bool {
        guard let connections else { return false }
        return connections.isLoaded && !busy && testedConnection?.admits(draft) == true &&
            !connections.pendingCredentials.contains(draft.kind) &&
            NativeModelSettingsSaveDecision.allowsSave(draft: draft, savedConnection: savedConnection,
                                                       tested: testedConnection)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.lg) {
            Label(step.title, systemImage: step.symbol)
                .font(.system(size: Spectrum.TypeSize.largeHeading, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            detail
                .font(.system(size: Spectrum.TypeSize.body))
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if step == .models, connections?.named == nil {
                ScrollView { modelForm }
            } else if step != .models {
                actions
            }
            Spacer(minLength: 0)
            Divider()
            footer
        }
        .padding(Spectrum.Space.xxl)
        .frame(width: 620, height: step == .models && connections?.named == nil ? 530 : 332, alignment: .topLeading)
        .foregroundStyle(Spectrum.text)
        .background(Spectrum.canvas)
        .accessibilityIdentifier("setupGuide")
        .task {
            guard let connections else { return }
            await connections.load()
            guard !Task.isCancelled else { return }
            draft.load(kind: connections.hasSavedModelConnection ? connections.selectedKind : .ollama,
                       connections: connections.connections)
#if FUSION_QA_PROFILE
            if ProcessInfo.processInfo.environment["FUSION_QA_SETUP_GUIDE_STEP"] == "models" { step = .models }
#endif
        }
        .onDisappear {
            cancelOperation()
            draft.apiKey = ""
            step = .welcome
        }
    }

    @ViewBuilder private var detail: some View {
        switch step {
        case .welcome:
            Text("Fusion is a local-first agent app for your own models. Chat, work on files and use your memory vault on this Mac without a Cloud server or account.")
        case .models:
            Text("Enter your model server address, load its models, then choose one. Fusion will not send a chat until you ask it to.")
        case .project:
            Text("Open a Project to browse and edit files, use Git and run a terminal. You choose the folder it works in. You can do this later from the sidebar.")
        case .sync:
            Text("Connect to your own Cloud server if you want to sync chats and memory with the web app and your other devices. You can set it up later in Account settings.")
        }
    }

    private var modelForm: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
            Picker("Server", selection: Binding(get: { draft.preset }, set: { preset in
                cancelOperation(); draft.changePreset(preset, connections: connections?.connections ?? []); clearCatalog()
            })) {
                ForEach(NativeModelSettingsConnectionPreset.pickerCases, id: \.self) { preset in
                    Text(preset.name).tag(preset)
                }
            }
            .disabled(busy)
            .accessibilityIdentifier("setupGuide.model.server")
            TextField("Server address", text: Binding(get: { draft.baseURL }, set: {
                draft.changeEndpoint($0); clearCatalog()
            }), prompt: Text("http://127.0.0.1:11434"))
                .textContentType(.URL)
                .autocorrectionDisabled()
                .disabled(busy || draft.kind.publicAPIEndpoint != nil)
                .accessibilityIdentifier("setupGuide.model.address")
            if draft.usesPlainHTTP {
                Label("HTTP sends prompts and any API key unencrypted on your network.", systemImage: "lock.open")
                    .font(.caption).foregroundStyle(Spectrum.warning)
            }
            if draft.kind.publicAPIEndpoint != nil {
                apiKeyField
            } else {
                DisclosureGroup("API key (if required)", isExpanded: $showsOptionalKey) {
                    apiKeyField
                }
            }
            HStack {
                Button("Load models", action: loadModels)
                    .disabled(busy || draft.baseURL.isEmpty || connections?.isLoaded != true)
                    .accessibilityIdentifier("setupGuide.model.load")
                if busy { ProgressView().controlSize(.small) }
                if busy && !saving { Button("Cancel", action: cancelOperation) }
            }
            if catalogLoaded {
                if models.isEmpty {
                    Text("The server returned no models. Check its address or start a model, then load again.")
                        .font(.caption).foregroundStyle(Spectrum.secondary)
                        .accessibilityIdentifier("setupGuide.model.empty")
                } else {
                    Picker("Model", selection: Binding(get: { draft.modelID }, set: { id in
                        if let model = models.first(where: { $0.id == id }) { draft.selectDiscoveredModel(model) }
                    })) {
                        Text("Choose a model").tag("")
                        ForEach(models, id: \.id) { model in Text(model.id).tag(model.id) }
                    }
                    .disabled(busy)
                    .accessibilityIdentifier("setupGuide.model.picker")
                }
            }
            if let status {
                Label(status, systemImage: failed ? "exclamationmark.triangle" : "checkmark.circle")
                    .font(.caption).foregroundStyle(failed ? Spectrum.warning : Spectrum.success)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("setupGuide.model.status")
            }
            DisclosureGroup("Advanced") {
                Button("Routing and model limits…") { openSettings(.models) }.buttonStyle(.link)
            }
            Button("Subscriptions and API settings…") { openSettings(.models) }
                .buttonStyle(.link)
        }
    }

    private var apiKeyField: some View {
        SecureField("API key", text: Binding(get: { draft.apiKey }, set: {
            draft.apiKey = $0; clearCatalog()
        }))
        .disabled(busy)
        .accessibilityIdentifier("setupGuide.model.apiKey")
    }

    @ViewBuilder private var actions: some View {
        switch step {
        case .welcome, .models: EmptyView()
        case .project:
            Button("Open a project…") { if openProject() { step = .sync } }
                .disabled(!canOpenProject)
        case .sync:
            Button("Set up sync") { openSettings(.account); close() }
        }
    }

    private var footer: some View {
        HStack {
            if step == .models {
                Button("Skip for now") { cancelOperation(); step = .project }
                    .disabled(saving)
                    .accessibilityIdentifier("setupGuide.model.skip")
            }
            Spacer()
            if step != .welcome {
                Button("Back") { cancelOperation(); step = Step(rawValue: step.rawValue - 1) ?? .welcome }
                    .disabled(saving)
            }
            switch step {
            case .welcome:
                Button("Continue") { step = connections?.hasSavedModelConnection == true ? .project : .models }
                    .keyboardShortcut(.defaultAction)
            case .models:
                if connections?.named != nil {
                    Button("Open Models settings") {
                        openSettings(.models)
                        close()
                    }
                    .buttonStyle(.fusionProminent)
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("Save and return to chat", action: save)
                        .buttonStyle(.fusionProminent)
                        .disabled(!canSave)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("setupGuide.model.save")
                }
            case .project:
                Button("Skip") { step = .sync }
                    .keyboardShortcut(.defaultAction)
            case .sync:
                Button("Not now", action: close)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func clearCatalog() {
        models = []; catalogLoaded = false; testedConnection = nil; status = nil
    }

    private func cancelOperation() {
        operationID = UUID()
        if !saving { operation?.cancel() }
        operation = nil; busy = false; saving = false
    }

    private func loadModels() {
        guard let connections else { return }
        cancelOperation()
        let id = operationID, snapshot = draft
        busy = true; status = nil; failed = false; testedConnection = nil
        operation = Task {
            do {
                let result = try await connections.discoveredModels(kind: snapshot.kind, baseURL: snapshot.baseURL,
                    apiKeyUpdate: snapshot.apiKeyUpdate, detailModelID: snapshot.modelID)
                guard !Task.isCancelled, operationID == id else { return }
                models = result; catalogLoaded = true
                draft.modelID = ""
                testedConnection = NativeModelSettingsConnectionTest(draft: snapshot,
                    outcome: .listed(result.map(\.id)))
                status = result.isEmpty ? nil : "Models loaded. Choose one to save."
            } catch {
                guard !Task.isCancelled, operationID == id else { return }
                clearCatalog()
                status = (error as? LocalizedError)?.errorDescription ?? "Could not reach the model server. Check the address and try again."
                failed = true
            }
            guard operationID == id else { return }
            busy = false; operation = nil
        }
    }

    private func save() {
        guard canSave, let connections else { return }
        cancelOperation()
        let id = operationID, snapshot = draft
        busy = true; saving = true; status = nil; failed = false
        operation = Task {
            do {
                try await connections.save(kind: snapshot.kind, baseURL: snapshot.baseURL, modelID: snapshot.modelID,
                    advertisedContextLimit: snapshot.advertisedContextLimit, apiKeyUpdate: snapshot.apiKeyUpdate)
                guard operationID == id else { return }
                if let modelSelection {
                    if !modelSelection.isLoaded { modelSelection.load(local: connections) }
                    try modelSelection.selectProvider(snapshot.kind)
                }
                close()
            } catch {
                guard operationID == id else { return }
                status = (error as? LocalizedError)?.errorDescription ?? "Could not save this model. Try again."
                failed = true
            }
            guard operationID == id else { return }
            busy = false; saving = false; operation = nil
        }
    }
}

struct NativeSetupGuideAutomaticPresentation: ViewModifier {
    let device: NativeDeviceServices
    let models: NativeModelConnectionStore
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content
            .onChange(of: device.setupGuideAutoOfferProfileID, initial: true) { _, _ in offerIfReady() }
            .onChange(of: models.isLoaded, initial: true) { _, _ in offerIfReady() }
    }

    private func offerIfReady() {
#if FUSION_VISUAL_QA_PROFILE
        if ProcessInfo.processInfo.environment["FUSION_QA_78A_SCREEN"] != nil { return }
#endif
        guard models.isLoaded, device.claimSetupGuideAutomaticOffer() else { return }
        if !models.hasSavedModelConnection { openWindow(id: NativeSetupGuideView.windowID) }
    }
}

struct NativeSetupGuideCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .help) {
            Button("Fusion Setup Guide…") { openWindow(id: NativeSetupGuideView.windowID) }
        }
    }
}
