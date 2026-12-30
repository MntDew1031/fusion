import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FusionCore

/// A manual shell surface. Every process action is an explicit window-store
/// command; SwiftUI visibility and reconstruction have no process side effects.
struct TerminalPaneView: View {
    @Environment(\.workspacePaneRole) private var paneRole: WorkspacePaneRole
    let workspace: WorkspaceStore
    let paneID: UUID
    @State private var showsDetails = false
    @State private var showsSSHHosts = false
    @State private var showsContainers = false
    @State private var choosingStartupProfile = false
    @State private var shellSettings = NativeTerminalShellSettings.shared
    @State private var reattachHostID: UUID?
    @State private var reattachStatus: String?

    private var shellSetup: NativeTerminalShellSetup {
        binding?.session.shellSetup ?? shellSettings.recordedMode(for: paneID) ?? shellSettings.choice
    }

    private var binding: NativeTerminalRendererBinding? { workspace.terminals.renderers[paneID] }
    private var starting: Bool { workspace.terminals.launchingPaneIDs.contains(paneID) }
    private var terminalIssue: String? { binding?.issue ?? workspace.terminals.issue }
    private var needsStartupReview: Bool {
        workspace.terminals.startupProfiles[paneID] != nil &&
            workspace.terminals.startupDecision(paneID: paneID, project: workspace.terminalStartupProject,
                                                 shellSetup: shellSetup) != .approved
    }
    private var terminalNeedsCleanup: Bool {
        binding?.state == .cleanupIncomplete || binding?.state == .ownershipUnknown
    }
    private var remoteNeedsAttention: Bool {
        binding?.remoteStatus == .reconnecting || binding?.remoteStatus == .disconnected
    }
    private static let cleanupNotice = "This session still owns unfinished cleanup. Keep the pane open and check the remaining job before trying Stop again."
    private var failedOwner: Bool {
        binding == nil && !starting && workspace.terminals.hasSession(paneID: paneID)
    }
    private var directory: URL? { workspace.terminals.initialDirectory(paneID: paneID) ?? workspace.terminalStartDirectory }
    private var focusRequestID: UUID? {
        workspace.keyboardFocusRequest?.paneID == paneID ? workspace.keyboardFocusRequest?.requestID : nil
    }
    private var admitsInteraction: Bool {
        !workspace.quickOpen.isPresented && workspace.isPaneVisible(paneID) && !workspace.isClosed &&
            !workspace.isInputFrozen && !workspace.hasPendingConfirmation
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if let issue = terminalIssue {
                NativeDismissibleNoticeStrip(identity: issue) {
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(Spectrum.warning)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 10).padding(.vertical, 8)
                        .accessibilityIdentifier("terminal.issue.\(paneID)")
                }
                .padding(.trailing, 10)
            }
            if let binding {
                if remoteNeedsAttention {
                    NativeDismissibleNoticeStrip(identity: "\(statusTitle) \(binding.remoteCanReconnect)") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(statusTitle).accessibilityIdentifier("terminal.ssh.reconnectStatus")
                            if !binding.remoteCanReconnect {
                                Text("Start was not confirmed. Close this pane to start again.")
                                    .foregroundStyle(Spectrum.secondary)
                            }
                        }
                        .font(.callout).padding(.leading, 10).padding(.vertical, 6)
                    }
                    .padding(.trailing, 10)
                } else if binding.isRemote && !binding.session.supportsRemoteReattach {
                    NativeDismissibleNoticeStrip(identity: "remote-helper-version") {
                        Text("Reattach needs remote helper 1.4")
                            .font(.caption).foregroundStyle(Spectrum.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    }
                }
                if terminalNeedsCleanup {
                    NativeDismissibleNoticeStrip(identity: statusTitle) {
                        Text(Self.cleanupNotice)
                            .font(.callout).foregroundStyle(Spectrum.warning)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    }
                    .padding(.trailing, 10)
                }
                NativeTerminalHost(binding: binding, isVisible: workspace.isPaneVisible(paneID),
                    focusRequestID: focusRequestID,
                    admitsInput: { admitsInteraction },
                    isFocusRequestCurrent: { request in
                        admitsInteraction && workspace.layout.focusedPaneID == paneID &&
                            workspace.keyboardFocusRequest?.paneID == paneID &&
                            workspace.keyboardFocusRequest?.requestID == request
                    }, onFocus: { workspace.recordKeyboardFocus(paneID) })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("terminal.surface.\(paneID)")
            } else {
                introduction
            }
            Divider()
            details
        }
        .background(paneRole.background)
        .foregroundStyle(Spectrum.text)
        .tint(Spectrum.accent)
        .focusedSceneValue(\.workspaceStore, workspace)
        .sheet(isPresented: $showsSSHHosts) {
            NativeSSHHostsSheet(workspace: workspace, paneID: paneID, selectedHostID: reattachHostID)
        }
        .sheet(isPresented: $showsContainers) {
            NativeContainerWorkspaceSheet(workspace: workspace, paneID: paneID)
        }
        .task(id: paneID) {
            if let check = workspace.beginSSHCheck(paneID: paneID, operation: { await inspectSavedTerminal() }) {
                await withTaskCancellationHandler { await check.value } onCancel: { check.cancel() }
            }
        }
        .fileImporter(isPresented: $choosingStartupProfile, allowedContentTypes: [.json]) { result in
            if case .success(let url) = result { workspace.terminals.importStartupProfile(url, paneID: paneID) }
        }
    }

    @MainActor
    private func inspectSavedTerminal() async {
#if !FUSION_CHATSTORE_69E_QA_PROFILE || FUSION_SSH_RECONNECT_QA_PROFILE
        guard binding == nil else { return }
        let store = NativeSSHPTYRecordStore.live, id = paneID
        let prior: NativeSSHPTYRecord?
        do {
            prior = try await Task.detached(priority: .utility) { try store.load(id) }.value
        } catch {
            if !Task.isCancelled, binding == nil { reattachStatus = "Could not read the saved SSH session." }
            return
        }
        guard !Task.isCancelled, binding == nil, let saved = prior,
              let host = NativeSSHStore.shared.hosts.first(where: { $0.id == saved.hostID }) else { return }
        let agentSocket: String?
        if case .agent = host.authentication {
            agentSocket = getenv("SSH_AUTH_SOCK").flatMap { String(validatingCString: $0) }
        } else { agentSocket = nil }
        do {
            let alive = try await NativeSSHPTYLink.isListed(host: host, agentSocket: agentSocket, record: saved)
            guard !Task.isCancelled, binding == nil,
                  host.matchesEnrollment(NativeSSHStore.shared.hosts.first(where: { $0.id == host.id })) else { return }
            reattachHostID = alive ? host.id : nil
            reattachStatus = alive ? nil : "Session ended"
            if !alive {
                _ = try? await Task.detached(priority: .utility) { try store.remove(saved, paneID: id) }.value
            }
        } catch {
            guard !Task.isCancelled, binding == nil else { return }
            reattachHostID = host.id
            reattachStatus = "Could not check the saved SSH session."
        }
#endif
    }

    private var toolbar: some View {
        let statusTitle = self.statusTitle
        return HStack(spacing: 8) {
            Text(binding?.isRemote == true ? "SSH terminal" : shellSetup.sessionLabel).font(.caption)
                .accessibilityIdentifier("terminal.shellSetup.\(paneID)")
            Text(statusTitle).font(.caption.weight(.medium)).lineLimit(1)
                .foregroundStyle(statusIsWarning ? Spectrum.warning : Spectrum.secondary)
                .accessibilityIdentifier("terminal.status.\(paneID)")
                .accessibilityLabel("Terminal status")
                .accessibilityValue(Text(verbatim: statusTitle))
                .help(terminalNeedsCleanup ? Self.cleanupNotice : statusTitle)
            Spacer(minLength: 4)
            ViewThatFits(in: .horizontal) {
                controls.labelStyle(.titleAndIcon)
                controls.labelStyle(.iconOnly)
            }.fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10).frame(minHeight: 36)
        .background(Spectrum.surface)
    }

    private var controls: some View {
        HStack(spacing: 6) {
            if binding?.isRemote != true {
                Button("Start", systemImage: "play.fill") { workspace.startTerminal(paneID: paneID) }
                    .disabled(!workspace.canStartTerminal(paneID: paneID) || needsStartupReview)
                    .help(needsStartupReview ? "Review the startup profile in Session details before starting."
                          : terminalIssue ?? "Start a local shell in the shown project folder")
                    .accessibilityIdentifier("terminal.start.\(paneID)")
            }
            Menu("Terminal actions", systemImage: "ellipsis.circle") {
#if !FUSION_CHATSTORE_69E_QA_PROFILE || FUSION_SSH_RECONNECT_QA_PROFILE
                Button(binding?.isRemote == true && binding?.state == .exited ? "Reconnect…" : "SSH Hosts…",
                       systemImage: "network") { showsSSHHosts = true }
                    .disabled(starting || workspace.hasPendingConfirmation || workspace.isInputFrozen)
                    .accessibilityIdentifier("terminal.ssh.hosts")
#endif
#if !FUSION_CHATSTORE_69E_QA_PROFILE
                Button("Container Workspaces…", systemImage: "shippingbox") { showsContainers = true }
                    .disabled(starting || workspace.hasPendingConfirmation || workspace.isInputFrozen)
                    .accessibilityIdentifier("terminal.container.workspaces")
#endif
                if let binding {
                    if remoteNeedsAttention {
                        if binding.remoteCanReconnect {
                            Button("Reconnect", systemImage: "arrow.clockwise") { Task { await binding.session.reconnect() } }
                                .disabled(!admitsInteraction)
                        }
                        Button("Close", systemImage: "xmark", role: .destructive) { workspace.requestClose(paneID) }
                            .disabled(!admitsInteraction)
                            .help("Close this pane to start a new terminal")
                    }
                    let chatTarget = workspace.projectChatContextTarget
                    Button("Ask about selection", systemImage: "text.quote") {
                        guard admitsInteraction, workspace.terminals.renderers[paneID] === binding else { return }
                        guard let selection = binding.renderer.selectedText else {
                            workspace.errorMessage = "Select text in the terminal first."
                            return
                        }
                        workspace.quoteSelectionInChat(selection, target: chatTarget)
                    }
                    .help("Quote selected text in Chat")
                    .disabled(chatTarget == nil)
                }
                Button("Interrupt", systemImage: "pause.fill") { workspace.interruptTerminal(paneID: paneID) }
                    .disabled(!workspace.canInterruptTerminal(paneID: paneID))
                    .help("Interrupt the foreground terminal job (Control-C)")
                    .accessibilityIdentifier("terminal.interrupt.\(paneID)")
            }
            .accessibilityIdentifier("terminal.actions")
            Button("Stop", systemImage: "stop.fill", role: .destructive) { workspace.stopTerminal(paneID: paneID) }
                .disabled(!workspace.canStopTerminal(paneID: paneID))
                .help("Stop this terminal session and check its remaining jobs")
                .accessibilityIdentifier("terminal.stop.\(paneID)")
                .labelStyle(.titleAndIcon)
        }.buttonStyle(.bordered).controlSize(.small)
    }

    private var introduction: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Label(starting ? "Starting terminal…" : failedOwner ? "Terminal could not start" : directory == nil ? "Open a Project" : "Local terminal",
                      systemImage: "terminal")
                    .font(.title3.weight(.semibold))
                if starting {
                    ProgressView().controlSize(.small)
                    Text("Preparing the shell. This pane will keep its session when you switch tabs.")
                } else if failedOwner {
                    Text("This pane retains the failed session until cleanup finishes. Use Stop or close the pane before starting another terminal.")
                } else if directory == nil {
                    Text("Open a Project to choose where the shell starts, then select Start.")
                } else {
                    Text("Select Start to open a local shell in this folder. Nothing runs until you start it.")
                }
                if let directory {
                    Text(directory.path).font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if let reattachStatus {
                    NativeDismissibleNoticeStrip(identity: reattachStatus) {
                        Text(reattachStatus).foregroundStyle(Spectrum.secondary)
                    }
                }
                if reattachHostID != nil {
                    Button("Reattach") { showsSSHHosts = true }
                        .accessibilityIdentifier("terminal.ssh.reattach")
                }
                if !starting, !failedOwner, needsStartupReview {
                    Button("Review startup profile") { showsDetails = true }
                }
                Text("The shell uses your ordinary user permissions to access files and the network. It is separate from agent access and approvals.")
                    .font(.callout).foregroundStyle(Spectrum.secondary)
            }
            .frame(maxWidth: 540, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var startupReview: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            if let profile = workspace.terminals.startupProfiles[paneID] {
                Text("Imported startup: \(profile.name)").font(.headline)
                Text("Shell: \(profile.shell)").font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                Text(workspace.terminalStartupProject.map { "Startup folder: \($0.directory.path)" } ?? "Open a Project before approving startup.")
                    .font(.callout).textSelection(.enabled)
                Text("Exact startup command").font(.caption)
                Text(profile.command.isEmpty ? "(No startup command)" : profile.command)
                    .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Imported environment").font(.caption)
                if profile.environment.isEmpty { Text("None").font(.callout) }
                ForEach(profile.environment.keys.sorted(), id: \.self) { key in
                    Text("\(key)=\(profile.environment[key]!)")
                        .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(workspace.terminals.startupDecision(paneID: paneID, project: workspace.terminalStartupProject, shellSetup: shellSetup) == .approved
                     ? "Approved for one Start. Approval expires when Fusion quits."
                     : workspace.terminals.startupDecision(paneID: paneID, project: workspace.terminalStartupProject, shellSetup: shellSetup) == .denied
                     ? "Denied. This exact profile stays denied after restart. You can explicitly approve it once."
                     : "Not approved. Importing a profile never runs it.")
                    .font(.callout).accessibilityIdentifier("terminal.startup.decision")
                HStack {
                    Button("Approve Once") { workspace.terminals.decideStartup(paneID: paneID, project: workspace.terminalStartupProject, approve: true, shellSetup: shellSetup) }
                        .disabled(workspace.terminalStartupProject == nil)
                        .accessibilityIdentifier("terminal.startup.approve")
                    Button("Deny", role: .destructive) { workspace.terminals.decideStartup(paneID: paneID, project: workspace.terminalStartupProject, approve: false, shellSetup: shellSetup) }
                        .accessibilityIdentifier("terminal.startup.deny")
                }.buttonStyle(.bordered)
                Button("Remove Profile and Decision") { workspace.terminals.removeStartup(paneID: paneID) }
                    .accessibilityIdentifier("terminal.startup.remove")
            } else {
                Text(shellSetup == .user ? "Shell: Your account’s login shell" : "Default shell: \(NativeTerminalStartupStore.defaultShell)")
                    .font(.system(.callout, design: .monospaced))
                Text(shellSetup == .user
                     ? "Opens your login shell interactively with your startup files and SSH agent. Agent tools cannot access this terminal."
                     : "Uses an isolated shell with a private home and ZDOTDIR, without your startup files or SSH agent.")
                    .font(.caption).foregroundStyle(Spectrum.secondary)
            }
            Button("Import Startup Profile…") { choosingStartupProfile = true }
                .disabled(!workspace.terminals.canStart(paneID: paneID))
                .accessibilityIdentifier("terminal.startup.import")
        }
    }

    private var details: some View {
        DisclosureGroup("Session details", isExpanded: $showsDetails) {
            VStack(alignment: .leading, spacing: 8) {
                if binding?.isRemote == true {
                    Text("This SSH shell and its scrollback are available only in your terminal.")
                } else if let directory {
                    Text("Initial folder").font(.caption).foregroundStyle(Spectrum.secondary)
                    Text(directory.path).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
                if binding?.isRemote == true {
                    EmptyView()
                } else if let binding, shellSetup == .isolated {
                    Text("Session home").font(.caption).foregroundStyle(Spectrum.secondary)
                    Text(binding.session.privateHome.path).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    Text("Files saved in the session home are retained. Project selection changes do not move this shell.")
                        .font(.caption).foregroundStyle(Spectrum.secondary)
                    Button("Reveal Session Home", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([binding.session.privateHome])
                    }
                    .buttonStyle(.borderless).controlSize(.small)
                    .disabled(binding.homeDisposition == .removedEmpty)
                } else if shellSetup == .isolated {
                    Text("Each started session gets its own home folder. Files saved there are retained.")
                        .font(.caption).foregroundStyle(Spectrum.secondary)
                } else {
                    Text("Your shell setup is available only to you in this terminal.")
                        .font(.caption).foregroundStyle(Spectrum.secondary)
                }
                if binding == nil, !starting, !failedOwner { startupReview }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
        }
        .font(.caption).padding(.horizontal, 10).padding(.vertical, 8)
        .background(Spectrum.surface)
    }

    private var statusIsWarning: Bool {
        binding?.state == .cleanupIncomplete || binding?.state == .ownershipUnknown ||
            (binding?.isRemote == true && binding?.state == .exited && binding?.terminalOutcome != "Stopped")
    }
    private var statusTitle: String {
        if binding?.remoteStatus == .reconnecting { return "Reconnecting…" }
        if binding?.remoteStatus == .disconnected { return "Disconnected" }
        if binding?.remoteStatus == .ended, binding?.state == .exited { return "Session ended" }
        guard let state = binding?.state else { return starting ? "Starting…" : failedOwner ? "Could not start" : "Not started" }
        switch state {
        case .starting: return "Starting…"
        case .running: return "Running"
        case .stopping: return "Stopping…"
        case .exited:
            if binding?.isRemote == true {
                return binding?.terminalOutcome ?? "Disconnected"
            }
            return binding?.terminalOutcome.map { "Stopped · \($0)" } ?? "Stopped"
        case .cleanupIncomplete: return "Cleanup incomplete"
        case .ownershipUnknown: return "Ownership unresolved"
        }
    }
}
