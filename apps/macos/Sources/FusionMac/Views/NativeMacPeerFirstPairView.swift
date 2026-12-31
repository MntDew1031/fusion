#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import SwiftUI

/// Inline pairing controls for Linked Macs. The presentation also accepts state
/// directly so every stage can be rendered without opening a connection.
struct NativeMacPeerFirstPairView: View {
    struct NetworkChoice {
        let name: String
        let transport: NativeMacPeerDirectTransport
        let identityName: String
    }

    let coordinator: NativeMacPeerFirstPair
    let networks: [NetworkChoice]
    var onDone: () -> Void = {}
    var allowWebPermission: (() -> Void)? = nil

    @State private var selectedNetwork: String?
    @State private var codeDraft = ""
    @State private var operation: Task<Void, Never>?
    @State private var actionInFlight = false
    @State private var operationID: UUID?
    @State private var fallbackError: String?

    private var selectedChoice: NetworkChoice? {
        networks.first { $0.identityName == selectedNetwork }
    }

    var body: some View {
        NativeMacPeerFirstPairPresentation(
            state: coordinator.state, code: coordinator.code,
            networks: networks.map { .init(name: $0.name, identityName: $0.identityName) },
            selectedNetwork: $selectedNetwork, codeDraft: $codeDraft,
            actionInFlight: actionInFlight, fallbackError: fallbackError,
            create: create, join: join, approve: approve, decline: decline,
            cancel: cancel, done: onDone,
            savedConnection: coordinator.showsSavedPair ? coordinator.workspaceConnection : nil,
            connectSavedPair: connectSavedPair,
            disclosure: coordinator.comparisonDisclosure,
            needsWebPermission: coordinator.needsPermissionBeforeWords,
            allowWebPermission: allowWebPermission
        )
        .onDisappear {
            if !coordinator.isPaired { cancel() }
            else if coordinator.workspaceConnection != .connected { operation?.cancel() }
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !actionInFlight else { return }
        fallbackError = nil
        actionInFlight = true
        let id = UUID()
        operationID = id
        operation = Task { @MainActor in
            do { try await action() }
            catch {
                if !Task.isCancelled, operationID == id, !(error is NativeMacPeerFirstPair.Problem) {
                    fallbackError = coordinator.isPaired ? "Could not connect to the other Mac. Try again."
                        : "Pairing could not be completed. Please try again."
                }
            }
            if operationID == id {
                actionInFlight = false
                operation = nil
                operationID = nil
            }
        }
    }

    private func create() {
        guard let choice = selectedChoice else { return }
        run { _ = try await coordinator.create(over: choice.transport) }
    }

    private func join() {
        guard let choice = selectedChoice else { return }
        let code = codeDraft
        run { try await coordinator.join(code: code, over: choice.transport) }
    }

    private func connectSavedPair() {
        guard let choice = selectedChoice else { return }
        run { try await coordinator.reconnectWorkspace(over: choice.transport) }
    }

    private func approve() { run { try await coordinator.approve() } }

    private func decline() {
        guard !actionInFlight else { return }
        actionInFlight = true
        let id = UUID()
        operationID = id
        operation = Task { @MainActor in
            await coordinator.decline()
            if operationID == id {
                actionInFlight = false
                operation = nil
                operationID = nil
            }
        }
    }

    private func cancel() {
        operation?.cancel()
        operationID = nil
        operation = nil
        actionInFlight = false
        fallbackError = nil
        coordinator.cancel()
    }
}

struct NativeMacPeerFirstPairPresentation: View {
    struct Network: Identifiable {
        let name: String
        let identityName: String
        var id: String { identityName }
    }

    let state: NativeMacPeerFirstPair.State
    let code: String?
    let networks: [Network]
    @Binding var selectedNetwork: String?
    @Binding var codeDraft: String
    let actionInFlight: Bool
    let fallbackError: String?
    let create: () -> Void
    let join: () -> Void
    let approve: () -> Void
    let decline: () -> Void
    let cancel: () -> Void
    let done: () -> Void
    var savedConnection: NativeMacPeerFirstPair.WorkspaceConnection? = nil
    var connectSavedPair: () -> Void = {}
    var disclosure = "Approving links these Macs on your home network."
    var needsWebPermission = false
    var allowWebPermission: (() -> Void)? = nil

    private var hasCodeDraft: Bool {
        !codeDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasNetwork: Bool { networks.contains { $0.identityName == selectedNetwork } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if savedConnection == nil {
                Text("Both Macs must be on the same network. Choose the network on each Mac, then create a code on one and enter it on the other.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if needsWebPermission, state == .idle {
                Text("This pairs for your home network. To use it away from home too, allow Fusion Web first.")
                    .font(.callout).foregroundStyle(.secondary)
                if let allowWebPermission {
                    Button("Allow Fusion Web", action: allowWebPermission)
                        .accessibilityIdentifier("firstPair.allowWebPermission")
                }
            }

            switch state {
            case .idle, .failed:
                setupControls
            case .opening:
                ProgressView("Opening connection…")
            case .waiting:
                ProgressView("Waiting for the other Mac…")
                if let code, let grouped = NativeMacPeerFirstPair.Code(code)?.grouped {
                    LabeledContent("Pairing code") {
                        Text(grouped).font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .accessibilityIdentifier("firstPair.code")
                    }
                    Text("Enter this code on the other Mac.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            case .compare(let words):
                comparisonControls(words)
            case .approved:
                ProgressView("Waiting for the other Mac to approve…")
            case .paired:
                Label("Macs paired", systemImage: "checkmark.circle")
                if let savedConnection {
                    Text(savedConnection.label).foregroundStyle(.secondary)
                    if savedConnection == .offline {
                        Text("Choose the network both Macs are using.")
                            .font(.callout).foregroundStyle(.secondary)
                        networkPicker
                        Button("Connect", action: connectSavedPair)
                            .disabled(!hasNetwork || actionInFlight)
                            .accessibilityIdentifier("firstPair.connectSaved")
                    }
                } else {
                    Button("Done", action: done)
                        .accessibilityIdentifier("firstPair.done")
                }
            }

            if case .failed(let problem) = state {
                errorLabel(problem.message)
            } else if let fallbackError {
                errorLabel(fallbackError)
            }

            switch state {
            case .opening, .waiting, .compare, .approved:
                Button("Cancel pairing", action: cancel)
                    .accessibilityIdentifier("firstPair.cancel")
            default: EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var setupControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            networkPicker
            if networks.isEmpty {
                Text("No networks are available for pairing.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Button("Create code", action: create)
                .disabled(!hasNetwork || actionInFlight)
                .accessibilityIdentifier("firstPair.create")
            HStack {
                TextField("8-character code", text: $codeDraft)
                    .textContentType(.oneTimeCode)
                    .onSubmit { if hasCodeDraft && hasNetwork && !actionInFlight { join() } }
                    .accessibilityIdentifier("firstPair.invitationInput")
                Button("Enter code", action: join)
                    .disabled(!hasNetwork || !hasCodeDraft || actionInFlight)
                    .accessibilityIdentifier("firstPair.join")
            }
        }
    }

    private var networkPicker: some View {
        Picker("Network", selection: $selectedNetwork) {
            Text("Choose a network").tag(nil as String?)
            ForEach(networks) { network in
                Text("\(network.name) (\(network.identityName))").tag(Optional(network.identityName))
            }
        }
        .accessibilityIdentifier("firstPair.network")
    }

    private func comparisonControls(_ words: [String]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(disclosure)
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("Compare these words on both Macs").font(.body.weight(.medium))
            Text(words.joined(separator: " · "))
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .accessibilityIdentifier("firstPair.words")
            HStack {
                Button("Words match — approve", action: approve)
                    .accessibilityIdentifier("firstPair.approve")
                Button("Words do not match", role: .destructive, action: decline)
                    .accessibilityIdentifier("firstPair.decline")
            }
            .disabled(actionInFlight)
        }
    }

    private func errorLabel(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("firstPair.error")
    }
}
#endif
