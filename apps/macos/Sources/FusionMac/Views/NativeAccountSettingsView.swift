import FusionCore
import AppKit
import SwiftUI
#if !FUSION_QA_DEVICE_LINK
struct NativeAccountSettingsView: View {
    @Environment(NativeConnectionStore.self) private var connection
    @Environment(NativeDeviceServices.self) private var deviceServices: NativeDeviceServices?
    @Environment(NativeChatSyncDriver.self) private var chatSync: NativeChatSyncDriver?
    @Environment(NativeVaultSyncDriver.self) private var vaultSync: NativeVaultSyncDriver?
    @Environment(NativeDeviceLinkHost.self) private var linkedPhones: NativeDeviceLinkHost?
#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    @Environment(\.macLinks) private var macLinks: NativeMacLinkedDevices?
#endif
    @Environment(NativeRavenController.self) private var ravenController: NativeRavenController?
    @Environment(NativeAccountRavenController.self) private var accountRavenController: NativeAccountRavenController?
    @Environment(NativeSettingsWorkspaceRouter.self) private var workspaceRouter: NativeSettingsWorkspaceRouter?
    @State private var serverDraft: String?
    @State private var showsServerSwitch = false
    @State private var removal = NativeAccountRemovalState()

    private var serverAddress: Binding<String> {
        Binding(get: { serverDraft ?? connection.serverAddress }, set: { serverDraft = $0 })
    }

    private var currentAccountRaven: NativeAccountRavenController? {
        guard let accountRavenController, connection.connected != nil, accountRavenController.shouldShowInSidebar,
              accountRavenController.presentationMatches(connection.connected?.credentialKey) else { return nil }
        return accountRavenController
    }

    var body: some View {
        Form {
            Section("Cloud account") {
                TextField("Server", text: serverAddress, prompt: Text("https://fusion.example.com"))
                    .settingsAnchor(.cloudServer)
                    .textContentType(.URL)
                    .disabled(connection.isBusy)
                    .onSubmit { connection.connect(to: serverAddress.wrappedValue) }
                    .accessibilityHint("Enter the HTTPS address of your Cloud server, not a sign-in URL.")
                HStack {
                    Button(connection.serverEndedAccount == nil ? "Sign in using browser" : "Sign in again",
                           systemImage: "person.crop.circle.badge.checkmark") {
                        connection.connect(to: serverAddress.wrappedValue)
                    }
                    .disabled(connection.isBusy || serverAddress.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if connection.phase == .signingIn || connection.phase == .reconnecting {
                        Button("Cancel") { connection.cancelSignIn() }
                    }
                }
                if connection.canChooseDifferentAccount(at: serverAddress.wrappedValue) {
                    Button("Sign in to a different account") {
                        connection.connect(to: serverAddress.wrappedValue, choosingDifferentAccount: true)
                    }
                    .disabled(connection.isBusy)
                }
                Text("Sync is optional. Connect to your own Cloud server to sync chats and memory. Local project files stay on this Mac. Set up models in Models.")
                    .font(.callout)
                    .foregroundStyle(Spectrum.secondary)
            }

            Section("Connection") {
                VStack(alignment: .leading, spacing: 8) {
                    if let session = connection.connected {
                        Label(session.account.displayName, systemImage: "checkmark.shield")
                            .foregroundStyle(Spectrum.success)
                        Text(session.account.email).foregroundStyle(Spectrum.secondary)
                        LabeledContent("Organization", value: session.account.organizationId ?? "None")
                        LabeledContent("Server", value: session.issuer.authority)
                            .accessibilityLabel("Server: \(session.issuer.authority)")
                        Text(connection.renewsAutomatically ? "Signed in · renews automatically" : "Signed in")
                        if let end = connection.sessionEndsAt {
                            LabeledContent("Session ends", value: end.formatted(date: .abbreviated, time: .shortened))
                        }
                        if connection.isBusy {
                            Label(connection.phase.label, systemImage: "clock")
                                .foregroundStyle(Spectrum.secondary)
                        }
                        if let hosted = connection.hostedSession {
                            NativeHostedAccountDetails(hosted: hosted, accountIsBusy: connection.isBusy)
                            if hosted.canRequestVaultSyncConsent {
                                Button("Authorize Cloud Memory Vault…") { connection.authorizeVaultSync() }
                                    .disabled(connection.isBusy || hosted.isRunning)
                            }
                        }
                        Button("Sign out of this account", role: .destructive) { connection.signOut() }
                            .disabled(connection.isBusy)
                        Text("This does not sign you out in your browser.")
                            .font(.caption).foregroundStyle(Spectrum.secondary)
                    } else if connection.isBusy {
                        Label(connection.phase.label, systemImage: "clock")
                            .foregroundStyle(Spectrum.secondary)
                    } else if connection.serverEndedAccount == nil {
                        Label("No verified account connection", systemImage: "person.crop.circle.badge.questionmark")
                            .foregroundStyle(Spectrum.secondary)
                    }
                    if let notice = connection.notice {
                        Label(notice, systemImage: connection.hasError ? "exclamationmark.triangle" : "info.circle")
                            .font(.callout)
                            .foregroundStyle(connection.hasError ? Spectrum.danger : Spectrum.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 54, alignment: .topLeading)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Connection status")
            }

            if let chatSync, connection.connected != nil || chatSync.signInAgainIssuer != nil {
                NativeAccountSyncSection(connection: connection, chatSync: chatSync, vaultSync: vaultSync,
                                         library: deviceServices?.chats)
            }

            if let linkedPhones, connection.hostedSession?.advertisesDeviceLink == true ||
                !linkedPhones.phones.isEmpty || linkedPhones.pendingUnlinkCount > 0 {
                NativeLinkedPhonesSettingsView(
                    host: linkedPhones,
                    canEnableLinking: connection.hostedSession?.advertisesDeviceLink == true,
                    canOpenFolder: workspaceRouter?.canManageFolderAccess == true,
                    onOpenFolder: { _ = workspaceRouter?.openProject() }
                )
            }

#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            if let macLinks {
                NativeMacLinkedDevicesSettingsView(links: macLinks)
            }
#endif

            if ravenController?.ravenVisibilityEnabled == true {
                if let accountRavenController, accountRavenController.shouldShowInSidebar,
                   accountRavenController.presentationMatches(connection.connected?.credentialKey) {
                    Section("Raven") {
                        LabeledContent("Account Raven", value: accountRavenController.statusText)
                            .accessibilityIdentifier("settings.accountRaven.status")
                    }
                }
                if let credential = connection.connected?.credentialKey, connection.ravenIdentity.supportsEditing,
                   connection.ravenIdentity.matches(credential) {
                    Section("Raven’s name and picture") {
                        NativeRavenIdentitySettings(store: connection.ravenIdentity, credential: credential)
                            .id(credential)
                    }
                }

                if let ravenController,
                   ravenController.isLinked || currentAccountRaven?.advertisesAccount == true ||
                    (accountRavenController?.shouldShowInSidebar != true && connection.hostedSession?.advertisesDeviceLinkRaven == true) {
                    NativeLinkedAgentsSettingsView(
                        controller: ravenController,
                        canLinkRaven: connection.hostedSession?.advertisesDeviceLinkRaven == true,
                        accountRavenAvailable: accountRavenController?.shouldShowInSidebar == true,
                        showsAccountDiagnostics: currentAccountRaven?.advertisesAccount == true,
                        lastRavenError: currentAccountRaven?.lastFailedRun
                    )
                }
            }

            if let hosted = connection.hostedSession, hosted.advertisesSharing, hosted.hasCurrentShareConsent {
                NativeHostedShareControls(hosted: hosted, generation: hosted.shareGrantID).id(hosted.shareGrantID)
            } else {
                Section("Sharing and Cloud citations") { NativeShareAvailabilityView().settingsAnchor(.sharing) }
            }

            NativeSettingSection("Local citation receipts", .citationReceipts) {
                if let chats = deviceServices?.chats {
                    NativeLocalCitationStatus(chats: chats).id(chats.ownerID)
                } else {
                    Text("Local chat storage is unavailable.").foregroundStyle(.secondary)
                }
            }

            NativeSettingSection("Saved accounts on this Mac", .savedAccounts) {
                if connection.accounts.isEmpty {
                    Text(connection.phase == .loading ? "Reading account metadata…" : "No saved accounts.")
                        .foregroundStyle(Spectrum.secondary)
                    if connection.canReloadSavedAccounts {
                        Button("Retry loading saved accounts") { connection.loadAccounts() }
                    }
                }
                ForEach(connection.accounts, id: \.key) { account in
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(account.session.account.displayName)
                            Text(account.session.issuer.rawValue)
                                .font(.caption)
                                .foregroundStyle(Spectrum.secondary)
                                .lineLimit(1)
                                .help(account.session.issuer.rawValue)
                        }
                        Spacer()
                        if connection.connected?.key == account.key {
                            Text("Connected").font(.caption).foregroundStyle(Spectrum.success)
                        } else {
                            if !connection.requiresNewSignIn(for: account) {
                                Button("Reconnect") { connection.reconnect(account) }
                                    .disabled(connection.isBusy)
                            }
                            Button("Remove", role: .destructive) { removal.request(account) }
                                .disabled(connection.isBusy)
                        }
                    }
                }
                Text("Credentials stay in this Mac’s Keychain. Reconnecting verifies the saved session with the server before granting account access.")
                    .font(.caption)
                    .foregroundStyle(Spectrum.secondary)
            }
        }
        .formStyle(.grouped)
        .task { connection.loadAccounts() }
        .onChange(of: connection.serverAddress) { serverDraft = nil }
        .onChange(of: connection.pendingServerSwitch?.id) { _, id in
            showsServerSwitch = id != nil
        }
        .confirmationDialog(connection.pendingServerSwitch?.title ?? "Switch server?",
                            isPresented: $showsServerSwitch, titleVisibility: .visible,
                            presenting: connection.pendingServerSwitch) { request in
            Button("Switch server", role: .destructive) {
                serverDraft = nil
                connection.confirmServerSwitch(request)
            }
            Button("Cancel", role: .cancel) {
                serverDraft = nil
                connection.cancelServerSwitch(request)
            }
        } message: { request in
            Text(request.message)
        }
        .confirmationDialog("Remove saved account from this Mac?", isPresented: $removal.isPresented) {
            Button("Remove saved account", role: .destructive) {
                if let account = removal.confirm() { connection.removeSavedAccount(account) }
            }
            Button("Cancel", role: .cancel) { removal.cancel() }
        } message: {
            Text("This removes its saved credential and account metadata from this Mac. It does not delete project files or sign out browser tabs. An existing server session can remain valid until expiry.")
        }
    }
}

#if DEBUG && !FUSION_RELEASE_BUILD
extension EnvironmentValues {
    @Entry var measuresChatSyncSettingsControls = false
}

/// A geometry marker for an explicitly opted-in hosted Settings fixture.
final class ChatSyncSettingsMarker: NSView {
    enum Control: Equatable {
        case syncToggle, disclosure, review(UUID), open(UUID), undo(UUID)
        case deleteEverywhere(UUID), deleteAll
    }

    var control: Control?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct ChatSyncSettingsControlProbe: ViewModifier {
    @Environment(\.measuresChatSyncSettingsControls) private var enabled
    let control: ChatSyncSettingsMarker.Control

    func body(content: Content) -> some View {
        content.background {
            if enabled { Marker(control: control).accessibilityHidden(true) }
        }
    }

    private struct Marker: NSViewRepresentable {
        let control: ChatSyncSettingsMarker.Control

        func makeNSView(context: Context) -> ChatSyncSettingsMarker { ChatSyncSettingsMarker() }
        func updateNSView(_ view: ChatSyncSettingsMarker, context: Context) { view.control = control }
        func sizeThatFits(_ proposal: ProposedViewSize, nsView: ChatSyncSettingsMarker, context: Context) -> CGSize? {
            guard let width = proposal.width, let height = proposal.height else { return nil }
            return CGSize(width: width, height: height)
        }
    }
}
#endif

struct NativeAccountSyncSection: View {
    @Environment(NativeSettingsWorkspaceRouter.self) private var workspaceRouter: NativeSettingsWorkspaceRouter?
    let connection: NativeConnectionStore
    let chatSync: NativeChatSyncDriver
    let vaultSync: NativeVaultSyncDriver?
    let library: NativeChatLibraryService?
    var initiallyShowsRemovedChats = false

    var body: some View {
        Section("Sync") {
            NativeChatSyncAccountControl(connection: connection, driver: chatSync, library: library)
                .settingsAnchor(.syncChats)
            LabeledContent("Cloud chats last synced", value: syncDate(chatSync.lastSync))
            LabeledContent("Cloud vault last synced", value: syncDate(vaultSync?.lastSync))
            Button("Sync now") { chatSync.checkSoon(); vaultSync?.checkSoon() }
                .disabled(chatSync.isSyncing || chatSync.isEnabling || connection.isBusy || (!chatSync.enabled && vaultSync?.session == nil))
            if let notice = vaultSync?.notice { Text(notice).foregroundStyle(Spectrum.secondary) }
            if !chatSync.conflictReviews.isEmpty {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 8) {
                        let eligible = chatSync.reviewedDeletions
                        if eligible.count >= 2 {
                            Button("Delete all", role: .destructive) {
                                chatSync.deleteReviewed(eligible, connection: connection, library: library)
                            }
                            .buttonStyle(.borderless)
                            .disabled(chatSync.isSyncing || chatSync.isEnabling || connection.isBusy)
#if DEBUG && !FUSION_RELEASE_BUILD
                            .modifier(ChatSyncSettingsControlProbe(control: .deleteAll))
#endif
                        }
                        ForEach(chatSync.conflictReviews) { review in
                            HStack(alignment: .top, spacing: 12) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(review.title)
                                    Text(conflictMessage(review.reason))
                                        .foregroundStyle(Spectrum.secondary)
                                }
                                .fixedSize(horizontal: false, vertical: true)
#if DEBUG && !FUSION_RELEASE_BUILD
                                    .modifier(ChatSyncSettingsControlProbe(control: .review(review.id)))
#endif
                                Spacer()
                                if let deleted = chatSync.trashed.first(where: { $0.chatId == review.id }) {
                                    HStack(spacing: 12) {
                                        if eligible.contains(deleted) {
                                            Button("Delete everywhere", role: .destructive) {
                                                chatSync.deleteReviewed([deleted], connection: connection, library: library)
                                            }
                                            .buttonStyle(.borderless)
                                            .accessibilityLabel("Delete everywhere for \(review.title)")
#if DEBUG && !FUSION_RELEASE_BUILD
                                            .modifier(ChatSyncSettingsControlProbe(control: .deleteEverywhere(review.id)))
#endif
                                        }
                                        Button("Undo delete") { chatSync.restore(deleted, connection: connection, library: library) }
                                            .accessibilityLabel("Undo delete for \(review.title)")
#if DEBUG && !FUSION_RELEASE_BUILD
                                            .modifier(ChatSyncSettingsControlProbe(control: .undo(review.id)))
#endif
                                    }
                                    .disabled(chatSync.isSyncing || chatSync.isEnabling || connection.isBusy)
                                    .fixedSize(horizontal: true, vertical: false)
                                } else if let library, let workspaceRouter {
                                    Button(review.copyID == nil ? "Open chat" : "Open copy") {
                                        workspaceRouter.openNotificationChat(ownerID: library.ownerID,
                                            threadID: review.copyID ?? review.id, currentOwnerID: library.ownerID)
                                    }
                                    .accessibilityLabel(review.copyID == nil ? "Open chat \(review.title)" : "Open copy of \(review.title)")
#if DEBUG && !FUSION_RELEASE_BUILD
                                        .modifier(ChatSyncSettingsControlProbe(control: .open(review.id)))
#endif
                                }
                            }
                        }
                    }
                    .padding(.bottom, 12)
                    .fixedSize(horizontal: false, vertical: true)
                } label: {
                    Text("Chats to review (\(chatSync.conflictReviews.count))")
#if DEBUG && !FUSION_RELEASE_BUILD
                        .modifier(ChatSyncSettingsControlProbe(control: .disclosure))
#endif
                }
            }
            if !chatSync.trashed.isEmpty {
                NativeRemovedChatsDisclosure(
                    trashed: chatSync.trashed,
                    isUndoDisabled: chatSync.isSyncing || chatSync.isEnabling || connection.isBusy,
                    initiallyExpanded: initiallyShowsRemovedChats
                ) { deleted in
                    chatSync.restore(deleted, connection: connection, library: library)
                }
            }
        }
    }

    private func conflictMessage(_ reason: NativeChatSyncCoordinator.ConflictReason) -> String {
        switch reason {
        case .differingMessages: "Both versions were saved. Open the copy to compare them."
        case .messageRefused: "A message couldn’t be shared with your other devices. It’s still on this Mac."
        case .newerCloudMessages: "This chat was kept because it has a newer message."
        case .deletionNeedsReview: "Removing this chat still needs your attention."
        case .writeRefused: "A change couldn’t be shared with your other devices."
        }
    }

    private func syncDate(_ date: Date?) -> String {
        date?.formatted(date: .abbreviated, time: .shortened) ?? "Never"
    }
}

struct NativeChatSyncAccountControl: View {
    let connection: NativeConnectionStore
    let driver: NativeChatSyncDriver
    let library: NativeChatLibraryService?

    var body: some View {
        Toggle("Sync chats with Cloud", isOn: Binding(get: { driver.enabled }, set: {
            driver.setEnabled($0, connection: connection, library: library)
        }))
        .accessibilityIdentifier("settings.chatSync.enabled")
#if DEBUG && !FUSION_RELEASE_BUILD
        .modifier(ChatSyncSettingsControlProbe(control: .syncToggle))
#endif
        .disabled(connection.isBusy || connection.connected == nil || driver.isEnabling || driver.isSyncing ||
                  library?.usesFolderStorage != true)

        if driver.needsChatSyncPermission(connection: connection, library: library) {
            Text("Chat sync is waiting for permission from your Cloud account.")
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Reconnect chat sync") {
                driver.setEnabled(true, connection: connection, library: library)
            }
            .disabled(connection.isBusy || driver.isEnabling || driver.isSyncing)
        }
        if let notice = driver.notice ?? disabledReason {
            Text(notice)
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("settings.chatSync.status")
        }
        if let details = driver.copyDetails {
            Button("Copy sync details") {
                Self.copySyncDetails(details, to: .general)
            }
            .accessibilityIdentifier("settings.chatSync.copyDetails")
        }
        if driver.signInAgainIssuer != nil {
            Button("Sign in again") { driver.signInAgain(connection: connection) }
                .disabled(connection.isBusy)
        }
    }

    static func copySyncDetails(_ details: String, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.setString(details, forType: .string)
    }

    private var disabledReason: String? {
        if connection.isBusy { return "An account operation is in progress. Try again when it finishes." }
        if driver.isSyncing { return "Chat sync is in progress." }
        if library?.usesFolderStorage != true { return "Local chat storage is unavailable." }
        return nil
    }
}

private struct NativeRemovedChatsDisclosure: View {
    let trashed: [NativeChatSyncTombstone]
    let isUndoDisabled: Bool
    let restore: (NativeChatSyncTombstone) -> Void
    @State private var isExpanded: Bool

    init(trashed: [NativeChatSyncTombstone], isUndoDisabled: Bool, initiallyExpanded: Bool,
         restore: @escaping (NativeChatSyncTombstone) -> Void) {
        self.trashed = trashed
        self.isUndoDisabled = isUndoDisabled
        self.restore = restore
        _isExpanded = State(initialValue: initiallyExpanded)
    }

    var body: some View {
        DisclosureGroup("Removed chats (\(trashed.count))", isExpanded: $isExpanded) {
            ForEach(trashed, id: \.chatId) { deleted in
                let date = Date(timeIntervalSince1970: Double(deleted.deletedAt) / 1_000)
                LabeledContent("Chat removed \(date.formatted(date: .abbreviated, time: .shortened))") {
                    Button("Undo delete") { restore(deleted) }
                        .disabled(isUndoDisabled)
                }
            }
        }
        .accessibilityIdentifier("settings.chatSync.removedChats")
    }
}

private struct NativeHostedAccountDetails: View {
    let hosted: NativeHostedSession
    let accountIsBusy: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProjectFileOriginLabel(.hosted, showsDetail: true)
            if let handshake = hosted.handshake {
                LabeledContent("Server version", value: handshake.serverVersion)
                LabeledContent("Cloud protocol", value: String(handshake.protocolVersion))
                LabeledContent("Supported client protocols", value: "\(handshake.minClientProtocol)–\(handshake.maxClientProtocol)")
                LabeledContent("Cloud capabilities", value: handshake.capabilities.joined(separator: ", "))
            } else {
                LabeledContent("Server version", value: "Not negotiated")
            }
            Button(hosted.isRunning ? "Checking Cloud protocol…" : "Check Cloud protocol") {
                hosted.checkConnection(checkEvents: false)
            }
            .disabled(accountIsBusy || hosted.isRunning || hosted.isBlocked)
            .accessibilityHint("Checks compatibility using this account session.")
            if let notice = hosted.notice {
                Label(notice, systemImage: hosted.hasError ? "exclamationmark.triangle" : "info.circle")
                    .font(.callout)
                    .foregroundStyle(hosted.hasError ? Spectrum.danger : Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Cloud connection details")
    }
}

/// SwiftUI can dismiss a confirmation before invoking its selected action.
/// Presentation changes must not discard the action's exact account target.
struct NativeAccountRemovalState {
    var isPresented = false
    private(set) var pending: NativeStoredAccount?
    mutating func request(_ account: NativeStoredAccount) { pending = account; isPresented = true }
    mutating func confirm() -> NativeStoredAccount? {
        let account = pending
        cancel()
        return account
    }
    mutating func cancel() { pending = nil; isPresented = false }
}
#endif
