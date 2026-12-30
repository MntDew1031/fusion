import SwiftUI

struct NativeChatGPTPlanNotice {
    private(set) var sawBrowserSignIn = false

    mutating func observe(_ state: NativeCodexSubscriptionStore.State?) {
        if state == .awaitingBrowser { sawBrowserSignIn = true }
    }

    mutating func shouldPresent(mergedState: NativeChatGPTConnectionStore.MergedState,
                                acknowledged: Bool) -> Bool {
        guard case .connected = mergedState, sawBrowserSignIn, !acknowledged else { return false }
        sawBrowserSignIn = false
        return true
    }
}

struct NativeChatGPTSettingsSection: View {
    let connections: NativeChatGPTConnectionStore
    @State private var showsModels = false
    @State private var planNotice = NativeChatGPTPlanNotice()
    @State private var showsPlanNotice = false
    @AppStorage("chatGPT.planNoticeAcknowledged") private var planNoticeAcknowledged = false
    var programs: NativeVendorProgramSettings = .shared

    private var codexUnavailable: Bool {
        programs.prepared && programs.codexStatus?.state == .unavailable && connections.activeMergedRegistrationID == nil
    }

    var body: some View {
        NativeSubscriptionSettingsCard(title: "ChatGPT", subtitle: "Used for chats and for Codex agent work.",
                                       symbol: "bubble.left.and.bubble.right") {
            Text(status)
                .foregroundStyle(connections.activeMergedRegistrationID == nil ? Color.secondary : Spectrum.success)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("chatGPT.connectionStatus")
                .settingsAnchor(.chatGPT)
                .accessibilityLabel(status)
                .help(connections.status ?? status)
                .contextMenu {
                    if connections.activeMergedRegistrationID == nil, connections.canDisconnectMerged {
                        Button("Disconnect", role: .destructive) { Task { await connections.disconnectMerged() } }
                    }
                }
        } action: {
            if connections.activeMergedRegistrationID != nil {
                Button("Disconnect") { Task { await connections.disconnectMerged() } }
                    .disabled(!connections.canDisconnectMerged)
                    .accessibilityIdentifier("chatGPT.disconnect")
            } else if connections.subscription?.isConnecting == true {
                Button("Cancel Sign-in") { Task { await connections.cancelSignIn() } }
            } else if codexUnavailable {
                Button(programs.isChecking ? "Checking Codex…" : "Check for Codex") {
                    Task { await programs.refresh() }
                }
                .buttonStyle(.fusionProminent)
                .disabled(programs.isChecking)
                .accessibilityIdentifier("chatGPT.checkInstallation")
            } else {
                Button("Continue with ChatGPT") { connections.connectMerged() }
                    .buttonStyle(.fusionProminent)
                    .disabled(!connections.canConnectMerged)
                    .accessibilityIdentifier("chatGPT.connect")
            }
        } details: {
            if codexUnavailable {
                Text(programs.codexStatus?.reason ?? "No supported Codex installation was found.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if programs.prepared || programs.isChecking {
                NativeVendorProgramStatusView(vendor: .codex, status: programs.codexStatus,
                                              isChecking: programs.isChecking) {
                    Task { await programs.refresh() }
                }
            }
            if let id = connections.activeMergedRegistrationID, let subscription = connections.connection(for: id) {
                DisclosureGroup("Available ChatGPT models", isExpanded: $showsModels) {
                    HStack(spacing: Spectrum.Space.sm) {
                        Button("Refresh Models", systemImage: "arrow.clockwise") { subscription.loadModels() }
                            .disabled(subscription.loadingModels || subscription.loadingProjectModels || subscription.activeChatRequestID != nil)
                            .accessibilityIdentifier("chatGPT.refreshModels")
                        if subscription.loadingModels || subscription.loadingProjectModels {
                            ProgressView().controlSize(.small)
                        }
                    }
                    Text("ChatGPT models").font(.subheadline.weight(.semibold))
                    if let status = subscription.modelStatus {
                        Text(status).font(.caption).foregroundStyle(Spectrum.warning)
                    }
                    ForEach(subscription.models) { model in
                        modelLabel(model)
                    }
                    Text("Codex project models").font(.subheadline.weight(.semibold))
                    if let models = subscription.projectModels {
                        ForEach(models) { model in modelLabel(model) }
                    } else if let status = subscription.projectModelStatus {
                        Text(status).font(.caption).foregroundStyle(Spectrum.warning)
                    } else if !subscription.loadingProjectModels {
                        Text("Refresh Models to load the Codex project catalog.")
                            .font(.caption).foregroundStyle(Spectrum.secondary)
                    }
                }
            } else if let diagnostic = connections.connectionDiagnostic {
                Text(diagnostic.message).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("chatGPT.diagnostic")
            }
        }
        .onChange(of: connections.subscription?.state) { _, state in
            planNotice.observe(state)
        }
        .onChange(of: connections.mergedState) { _, state in
            showsPlanNotice = planNotice.shouldPresent(mergedState: state,
                                                       acknowledged: planNoticeAcknowledged)
        }
        .alert("You're using your ChatGPT plan", isPresented: $showsPlanNotice) {
            Button("Got it") { planNoticeAcknowledged = true }
        }
    }

    private func modelLabel(_ model: NativeCodexModel) -> some View {
        Text("\(model.displayName) (\(model.id))")
            .font(.system(.caption, design: .monospaced))
            .textSelection(.enabled)
    }

    private var status: String {
        if codexUnavailable {
            return programs.isChecking ? "Checking Codex installation…" : "Codex installation not found"
        }
        return switch connections.mergedState {
        case .checking: "Checking saved connection…"
        case .disconnected: "Not connected"
        case .signInAgain: "Sign in again"
        case .connecting: "Connecting…"
        case .connected(let plan): plan.map { "Connected · " + $0 } ?? "Connected"
        }
    }
}
