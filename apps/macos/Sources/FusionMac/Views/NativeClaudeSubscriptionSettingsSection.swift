import SwiftUI

struct NativeClaudeSubscriptionSettingsSection: View {
    @Bindable var subscription: NativeClaudeSubscriptionStore
    private let programs = NativeVendorProgramSettings.shared
    @State private var choice = NativeClaudeSubscriptionStore.AuthenticationChoice.subscription
    @State private var showsDetails = false
    @State private var showsModels = false
    @State private var authorizationCode = ""

    var body: some View {
        NativeSubscriptionSettingsCard(title: "Claude Code",
                                       subtitle: "Runs Claude Code by Anthropic on your own Claude account. Fusion never sees your sign-in.",
                                       symbol: "person.crop.circle") {
            connectionStatus.settingsAnchor(.claudeCode)
        } action: {
            connectionAction
        } details: {
            if programs.prepared || programs.isChecking {
                NativeVendorProgramStatusView(vendor: .claude, status: programs.claudeStatus,
                                              isChecking: programs.isChecking) {
                    Task {
                        await programs.refresh()
                        if subscription.isConnected { subscription.loadModels() }
                    }
                }
            }
            if subscription.isConnected && !subscription.cleanupIncomplete {
                modelsDisclosure
            }
            if subscription.canConnect {
                Picker("Sign-in method", selection: $choice) {
                    Text("Claude subscription").tag(NativeClaudeSubscriptionStore.AuthenticationChoice.subscription)
                    Text("Anthropic Console").tag(NativeClaudeSubscriptionStore.AuthenticationChoice.console)
                }
                Text(choice == .subscription
                     ? "For a new sign-in, use your Claude Pro, Max, Team or Enterprise account."
                     : "For a new sign-in, use Console API billing instead of a Claude subscription.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Claude's page may tell you to paste the code into a terminal. Paste it here in Fusion instead.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if subscription.state == .awaitingBrowser {
                VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                    Text("Claude's page may tell you to paste the code into a terminal. Paste it here in Fusion instead.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    SecureField("Authorization code", text: $authorizationCode)
                        .textFieldStyle(.roundedBorder)
                        .privacySensitive()
                        .accessibilityLabel("Claude authorization code")
                        .accessibilityIdentifier("subscription.claude.authorizationCode")
                        .disabled(!subscription.canSubmitAuthorizationCode)
                        .onSubmit(submitAuthorizationCode)
                    Button("Finish Sign-in", action: submitAuthorizationCode)
                        .buttonStyle(.fusionProminent)
                        .disabled(authorizationCode.isEmpty || !subscription.canSubmitAuthorizationCode)
                    if let message = subscription.authorizationCodeStatus {
                        Text(message).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Text(NativeChatProjectToolPresentation(provider: .claude,
                codexWorkspaceReadsAvailable: false,
                claudeWorkspaceReadsAvailable: subscription.workspaceReadsAvailable,
                claudeWorkspaceMutationsAvailable: subscription.workspaceMutationsAvailable,
                claudeWorkspaceCommandsAvailable: subscription.workspaceCommandsAvailable).summary)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            DisclosureGroup("About this connection", isExpanded: $showsDetails) {
                Text("Claude Code handles sign-in on the official vendor website. Fusion reconnects its saved account when available. Disconnect closes the connection and keeps that sign-in saved. Your other Claude Code sessions are separate. Model choices are reported by Claude Code and depend on your account.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: subscription.activeLoginID) { _, _ in authorizationCode = "" }
        .onChange(of: subscription.state) { _, _ in authorizationCode = "" }
        .onDisappear {
            authorizationCode = ""
            if subscription.isConnecting { Task { await subscription.cancel() } }
        }
    }

    private var connectionStatus: some View {
        HStack(alignment: .top, spacing: Spectrum.Space.sm) {
            if subscription.isConnecting || subscription.state == .stopping {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Claude Code connection in progress")
            } else {
                Image(systemName: isFailed ? "exclamationmark.triangle" : subscription.hasCheckedConnection ? "checkmark.circle" : "circle.dotted")
                    .foregroundStyle(statusColor).accessibilityHidden(true)
            }
            Text(subscription.connectionStatusText)
                .foregroundStyle(statusColor)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("subscription.claude.connectionStatus")
                .accessibilityLabel(subscription.connectionStatusText)
        }
    }

    @ViewBuilder private var connectionAction: some View {
        if subscription.cleanupIncomplete {
            Button("Retry Disconnect", systemImage: "arrow.clockwise") {
                Task { await subscription.disconnect() }
            }
        } else if subscription.canConnect {
            Button(subscription.savedSignInUnavailable ? "Sign in" : isFailed ? "Try Connecting Again" : "Connect Claude Code", systemImage: "person.crop.circle.badge.checkmark") {
                subscription.connect(choice: choice)
            }
            .buttonStyle(.fusionProminent)
        } else if subscription.isConnecting {
            HStack {
                Button("Cancel Sign-in") { Task { await subscription.cancel() } }
                if subscription.state == .awaitingBrowser {
                    Button("Open Sign-in Again", systemImage: "arrow.up.right.square") {
                        subscription.reopenLogin()
                    }
                }
            }
        } else if subscription.isConnected {
            Button("Disconnect") { Task { await subscription.disconnect() } }
                .accessibilityIdentifier("subscription.claude.disconnect")
        }
    }

    private var modelsDisclosure: some View {
        DisclosureGroup("Available subscription models", isExpanded: $showsModels) {
            HStack(spacing: Spectrum.Space.sm) {
                Button("Refresh Models", systemImage: "arrow.clockwise") { subscription.loadModels() }
                    .accessibilityIdentifier("subscription.claude.refreshModels")
                    .disabled(subscription.loadingModels)
                if subscription.loadingModels {
                    ProgressView().controlSize(.small)
                    Text("Loading…").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let status = subscription.modelStatus ?? subscription.modelWarning {
                Label(status, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(Spectrum.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(subscription.models) { model in
                Text(model.displayName).font(.system(.caption, design: .monospaced))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    private func submitAuthorizationCode() {
        guard subscription.canSubmitAuthorizationCode, let loginID = subscription.activeLoginID else {
            authorizationCode = ""; return
        }
        let value = authorizationCode
        authorizationCode = ""
        Task { await subscription.submitAuthorizationCode(value, loginID: loginID) }
    }

    private var isFailed: Bool {
        if case .failed = subscription.state { return true }
        return false
    }
    private var statusColor: Color {
        isFailed ? Spectrum.warning : subscription.hasCheckedConnection ? Spectrum.success : .secondary
    }
}
