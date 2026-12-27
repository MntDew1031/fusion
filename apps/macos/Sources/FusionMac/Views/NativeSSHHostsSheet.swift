import AppKit
import Darwin
import SwiftUI
import UniformTypeIdentifiers

/// Both entry points use the same enrollment, trust and check actions.
@MainActor
struct NativeSSHHostsSheet: View {
    private enum HostReview {
        case remove(NativeSSHHost)
        case rename(NativeSSHHost)

        var title: String {
            switch self {
            case .remove: "Remove this enrolled host?"
            case .rename: "Rename SSH host"
            }
        }
    }

    private let terminal: (workspace: WorkspaceStore, paneID: UUID)?

    @Environment(\.dismiss) private var dismiss
    @Environment(NativeQuitCoordinator.self) private var quitCoordinator: NativeQuitCoordinator?
    @ObservedObject private var store: NativeSSHStore
    @State private var selectedID: UUID?
    @State private var isEnrolling = false
    @State private var name = ""
    @State private var hostname = ""
    @State private var port = "22"
    @State private var username = ""
#if FUSION_SSH_RECONNECT_QA_PROFILE
    private let useAgent = false
#else
    @State private var useAgent = true
#endif
    @State private var pickedKey: NativeSSHAuthentication?
    @State private var showKeyPicker = false
    @State private var pendingKey: NativeSSHHostKey?
    @State private var pendingHost: NativeSSHHost?
    @State private var confirmReplacement = false
    @State private var showReview = false
    @State private var review: HostReview?
    @State private var renamedHostName = ""
    @State private var task: Task<Void, Never>?
    @State private var status = ""

    init(workspace: WorkspaceStore, paneID: UUID, selectedHostID: UUID? = nil) {
        terminal = (workspace, paneID)
        store = .shared
        _selectedID = State(initialValue: selectedHostID)
    }

    init(store: NativeSSHStore) {
        terminal = nil
        self.store = store
    }

    private var selected: NativeSSHHost? { store.hosts.first { $0.id == selectedID } }
    private var remoteHostID: UUID? {
        guard let terminal else { return nil }
        return terminal.workspace.terminals.sshHostID(paneID: terminal.paneID)
    }
    private var canConnect: Bool {
        guard let terminal else { return false }
        return selected != nil && (remoteHostID == nil || remoteHostID == selectedID) &&
            terminal.workspace.canStartSSHTerminal(paneID: terminal.paneID)
    }

    @ViewBuilder
    var body: some View {
        if terminal != nil {
            content.frame(width: 520)
        } else {
            ScrollView {
                content.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(terminal == nil ? "SSH hosts" : "SSH Hosts").font(.headline)
                Spacer()
                if terminal != nil { Button("Done") { dismiss() } }
            }
            if isEnrolling { enrollment } else { enrolledHosts }
            if let message = status.isEmpty ? store.error : status {
                Text(message).font(.callout)
                    .accessibilityIdentifier("ssh.connection.status")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if task != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Button("Cancel Connection Check") { task?.cancel() }
                }
            }
        }
        .padding(20)
        .onAppear {
            if selectedID == nil { selectedID = remoteHostID ?? store.hosts.first?.id }
            if terminal != nil, store.hosts.isEmpty { isEnrolling = true }
        }
        .onDisappear { task?.cancel() }
        .onChange(of: selectedID) { _, _ in clearObservation() }
        .onChange(of: selected) { old, current in
            if old?.matchesEnrollment(current) != true { task?.cancel() }
        }
        .fileImporter(isPresented: $showKeyPicker, allowedContentTypes: [.item]) { result in
            do {
                pickedKey = try NativeSSHStore.keyFile(result.get())
                status = ""
            } catch {
                pickedKey = nil
                status = "Fusion could not retain access to the selected key file."
            }
        }
        .confirmationDialog("Replace the pinned host key?", isPresented: $confirmReplacement, titleVisibility: .visible) {
            Button("Trust New Key", role: .destructive) { trust(replacing: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let pinned = pendingHost?.pin, let replacement = pendingKey {
                Text("Pinned key: \(pinned.fingerprint)\nNew key: \(replacement.fingerprint)\nVerify the new fingerprint through a trusted source before replacing the pin.")
            } else {
                Text("Verify the new fingerprint through a trusted source before replacing the pin.")
            }
        }
        .alert(review?.title ?? "SSH host", isPresented: $showReview, presenting: review) { action in
            switch action {
            case .remove(let host):
                Button("Remove Host", role: .destructive) { remove(host) }
            case .rename(let host):
                TextField("Name", text: $renamedHostName)
                Button("Rename") { rename(host) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            if case .remove(let host) = action {
                Text(verbatim: "\(host.name)\nOpen SSH terminals stay connected until closed. They cannot reconnect with this enrollment. Project files and chats are kept.")
            }
        }
    }

    private var enrolledHosts: some View {
        VStack(alignment: .leading, spacing: 10) {
            if terminal == nil {
                if store.hosts.isEmpty {
                    Text("No SSH hosts enrolled.").foregroundStyle(.secondary)
                }
                ForEach(store.hosts) { host in
                    let address = "\(host.user)@\(host.hostname) · Port \(host.port)"
                    let lastCheck = host.lastCheck.map { "Last check: \($0.summary)" } ?? "Not checked"
                    Button { selectedID = host.id } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(verbatim: host.name).font(.callout.weight(.semibold))
                                Text(verbatim: address).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 12)
                            Text(verbatim: lastCheck).font(.caption).foregroundStyle(.secondary)
                            if host.id == selectedID { Image(systemName: "checkmark").accessibilityHidden(true) }
                        }
                        .padding(.vertical, 4)
                    }
                    .accessibilityLabel(Text(verbatim: "\(host.name), \(address), \(lastCheck)"))
                    .accessibilityAddTraits(host.id == selectedID ? .isSelected : [])
                    .disabled(task != nil)
                }
            } else {
                Picker("SSH host", selection: $selectedID) {
                    Text("Choose a host").tag(UUID?.none)
                    ForEach(store.hosts) { host in Text(host.name).tag(Optional(host.id)) }
                }
                .disabled(task != nil)
                .accessibilityIdentifier("ssh.host.picker")
            }
            if let host = selected {
                if terminal != nil {
                    Text(verbatim: "\(host.user)@\(host.hostname) · Port \(host.port)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let pin = host.pin {
                    Self.fingerprint("Pinned key", pin)
                }
                if pendingHost?.matchesEnrollment(host) == true, let pendingKey {
                    Self.fingerprint(host.pin == nil ? "Presented key" : "New key", pendingKey)
                    if host.pin == nil {
                        Button("Trust Host Key") { trust(replacing: false) }
                    } else {
                        Button("Review New Fingerprint…") { confirmReplacement = true }
                    }
                }
                HStack {
                    Button("Test") { check(.test) }.disabled(task != nil)
                    if terminal != nil {
                        Button(remoteHostID == nil ? "Open Remote Terminal" : "Reconnect") { check(.terminal) }
                            .disabled(task != nil || !canConnect)
                    } else {
                        Button("Rename…") {
                            renamedHostName = host.name
                            review = .rename(host)
                            showReview = true
                        }
                        .disabled(task != nil)
                    }
                    Spacer()
                    Button("Remove Host…") {
                        review = .remove(host)
                        showReview = true
                    }
                    .disabled(task != nil)
                }
                if let terminal, host.pin != nil {
                    NativeSSHHelperHostCard(host: host, busy: task != nil,
                        isHostCurrent: { host.matchesEnrollment(selected) },
                        selectCodingProject: { project in
                            guard host.matchesEnrollment(selected) else { return }
                            terminal.workspace.sshReviewedProject = project
                            dismiss()
                        }) { operation in
                        beginHelperAction(host: host, operation)
                    }
                    .id(host.knownHostsName + (host.pin?.fingerprint ?? ""))
                }
            }
            Button("Add SSH Host…") {
                clearObservation()
                isEnrolling = true
            }
            .disabled(task != nil)
            .settingsAnchor(.sshHosts)
        }
    }

    private var enrollment: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Host name", text: $name).accessibilityIdentifier("ssh.enroll.name")
            TextField("Hostname or IP", text: $hostname).accessibilityIdentifier("ssh.enroll.hostname")
            TextField("Port", text: $port).accessibilityIdentifier("ssh.enroll.port")
            TextField("Username", text: $username).accessibilityIdentifier("ssh.enroll.username")
#if !FUSION_SSH_RECONNECT_QA_PROFILE
            Picker("Authentication", selection: $useAgent) {
                Text("Running ssh-agent").tag(true)
                Text("Selected key file").tag(false)
            }.accessibilityIdentifier("ssh.enroll.authentication")
#endif
            if !useAgent {
                Button(pickedKey == nil ? "Choose Key File…" : "Choose Another Key File…") {
                    showKeyPicker = true
                }
                if pickedKey != nil { Text("Key file selected").font(.caption) }
            }
            HStack {
                Button("Add Host", action: add)
                    .disabled(name.isEmpty || hostname.isEmpty || username.isEmpty || (!useAgent && pickedKey == nil))
                Button("Back") { clearObservation(); isEnrolling = false }
            }
        }
    }

    static func fingerprint(_ title: String, _ key: NativeSSHHostKey) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("\(title) · \(key.algorithm)").font(.caption.weight(.semibold)).accessibilityHidden(true)
            SSHFingerprintField(label: "\(title) · \(key.algorithm)", value: key.fingerprint)
                .fixedSize()
        }
    }

    private func clearObservation() {
        pendingHost = nil
        pendingKey = nil
        status = ""
    }

    private func add() {
        guard let parsedPort = Int(port), let auth = useAgent ? .agent : pickedKey else {
            status = "Choose a valid port and an authentication method."
            return
        }
        do {
            let newHost = try store.add(name: name, hostname: hostname, port: parsedPort,
                                        user: username, authentication: auth)
            isEnrolling = false
            selectedID = newHost.id
            name = ""; hostname = ""; username = ""; port = "22"; pickedKey = nil
#if !FUSION_SSH_RECONNECT_QA_PROFILE
            useAgent = true
#endif
        } catch { status = readable(error) }
    }

    private func rename(_ host: NativeSSHHost) {
        guard task == nil else { return }
        do {
            try store.rename(host, to: renamedHostName)
            clearObservation()
        } catch { status = readable(error) }
    }

    private func remove(_ host: NativeSSHHost) {
        guard task == nil else { return }
        do {
            try store.remove(host)
            clearObservation()
            selectedID = store.hosts.first?.id
        } catch { status = readable(error) }
    }

    private func trust(replacing: Bool) {
        guard let host = selected, host.matchesEnrollment(pendingHost), let key = pendingKey,
              (host.pin != nil) == replacing else { return }
        do {
            try store.trust(key: key, for: host.id, replacing: host.pin)
            clearObservation()
            status = terminal == nil ? "Host key pinned. You can now test the connection."
                : "Host key pinned. You can now test the connection or open the terminal."
        } catch { status = readable(error) }
    }

    private enum Action { case test, terminal }

    private func check(_ action: Action) {
        guard task == nil, let host = selected, action != .terminal || canConnect else { return }
        clearObservation()
        status = "Checking the presented host key…"
        task = beginCheck {
            defer { task = nil }
            do {
                try Task.checkCancellation()
                let observed = try await NativeSSHTransport.observe(host: host)
                try Task.checkCancellation()
                guard host.matchesEnrollment(selected) else { return }
                guard observed == host.pin else {
                    let failure: NativeSSHFailure = host.pin == nil ? .hostKeyUnknown : .hostKeyChanged
                    pendingHost = try store.recordCheck(.failed(failure), for: host)
                    pendingKey = observed
                    status = host.pin == nil
                        ? "Host key unknown. Verify this fingerprint before trusting it."
                        : "Host key changed. Authentication is blocked. Verify the old and new fingerprints."
                    return
                }
                let agentSocket: String?
                if case .agent = host.authentication {
                    agentSocket = getenv("SSH_AUTH_SOCK").flatMap { String(validatingCString: $0) }
                } else { agentSocket = nil }
                switch action {
                case .test:
                    try await NativeSSHTransport.test(host: host, agentSocket: agentSocket)
                    try Task.checkCancellation()
                    guard host.matchesEnrollment(selected) else { return }
                    _ = try store.recordCheck(.succeeded, for: host)
                    status = NativeSSHCheckResult.succeeded.summary
                case .terminal:
                    guard let terminal else { return }
                    let launch = try await NativeSSHTransport.prepareTerminalLaunch(host: host, agentSocket: agentSocket, paneID: terminal.paneID)
                    try Task.checkCancellation()
                    guard host.matchesEnrollment(selected) else { return }
                    guard terminal.workspace.startSSHTerminal(paneID: terminal.paneID, launch: launch) else {
                        status = "This terminal pane is unavailable."
                        return
                    }
                    dismiss()
                }
            } catch NativeSSHFailure.storageUnavailable {
                status = readable(NativeSSHFailure.storageUnavailable)
            } catch {
                let failure = (error as? NativeSSHFailure) ?? (error is CancellationError ? .cancelled : .disconnected)
                if host.matchesEnrollment(selected) {
                    do {
                        _ = try store.recordCheck(.failed(failure), for: host)
                        status = readable(failure)
                    } catch { status = readable(error) }
                }
            }
        }
        if task == nil { status = "An SSH action is already running or Fusion is closing." }
    }

    private func beginCheck(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        if let terminal {
            return terminal.workspace.beginSSHCheck(paneID: terminal.paneID, operation: operation)
        }
        guard let quitCoordinator else { return nil }
        return store.beginSettingsCheck(quitCoordinator: quitCoordinator, operation: operation)
    }

    private func beginHelperAction(host: NativeSSHHost, _ operation: @escaping @MainActor () async throws -> Void) {
        guard task == nil, host.pin != nil, host.matchesEnrollment(selected) else { return }
        clearObservation()
        task = beginCheck {
            defer { task = nil }
            guard host.matchesEnrollment(selected) else { return }
            do { try await operation() }
            catch is CancellationError {
                if host.matchesEnrollment(selected) { status = "Helper action cancelled." }
            }
            catch {
                if host.matchesEnrollment(selected) { status = readable(error) }
            }
        }
        if task == nil { status = "This terminal pane is unavailable." }
    }

    private func readable(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "Fusion could not complete this SSH action."
    }
}

private struct SSHFingerprintField: NSViewRepresentable {
    let label: String
    let value: String

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(labelWithString: value)
        field.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        field.isSelectable = true
        field.setAccessibilityElement(true)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        field.stringValue = value
        field.setAccessibilityLabel(label)
        field.setAccessibilityValue(value)
    }
}
