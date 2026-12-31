#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import SwiftUI

struct NativeMacLinkedDevicesSettingsView: View {
    let links: NativeMacLinkedDevices

#if DEBUG && !FUSION_RELEASE_BUILD
    @State private var codeDraft = ""
    @State private var joinRequested = false
#endif

    @State private var pendingUnpair: NativeMacLinkedDevices.UnpairTarget?

#if DEBUG && !FUSION_RELEASE_BUILD
    private var trimmedCode: String {
        codeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }
#endif

    var body: some View {
        Group {
#if DEBUG && !FUSION_RELEASE_BUILD
            if links.usesLocalSettings || links.firstPair != nil { localSettings }
            else { existingSettings }
#else
            localSettings
#endif
        }
        .confirmationDialog("Unpair this Mac?", isPresented: Binding(
            get: { pendingUnpair != nil },
            set: { if !$0 { pendingUnpair = nil } }
        ), titleVisibility: .visible, presenting: pendingUnpair) { target in
            Button("Unpair Mac", role: .destructive) { links.unpair(target) }
                .accessibilityIdentifier("settings.linkedMacs.unpairConfirm")
            Button("Cancel", role: .cancel) {}
                .accessibilityIdentifier("settings.linkedMacs.unpairCancel")
        } message: { _ in
            Text("This ends the Mac link and stops sharing chats with the other Mac. You can pair again later.")
        }
        .onChange(of: links.unpairTarget) { _, current in
            if pendingUnpair != current { pendingUnpair = nil }
        }
    }

    private var localSettings: some View {
        Section("Linked Macs") {
            if !links.isEnabled {
                Text("Off. Nothing is shared and this Mac does not look for other Macs.")
                    .foregroundStyle(Spectrum.secondary)
                    .accessibilityIdentifier("settings.linkedMacs.off")
            }
            Toggle("Allow linked Macs", isOn: Binding(
                get: { links.isEnabled }, set: { links.setEnabled($0) }
            ))
            .disabled(!links.isAvailable && !links.isEnabled)
            .accessibilityIdentifier("settings.linkedMacs.allow")
            Text("Link another Mac to open the projects and chats it shares. You choose which projects to share. Chats without a project are always shared. Both Macs must be on the same home network the first time you pair.")
                .foregroundStyle(Spectrum.secondary)
            if links.enabledChoiceNotSaved {
                Text("Linked Macs is off on this Mac. This choice couldn’t be saved.")
                    .foregroundStyle(Spectrum.secondary)
                Button("Try again") { links.retrySavingOff() }
                    .accessibilityIdentifier("settings.linkedMacs.retryOff")
            }
            if let error = links.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Spectrum.danger)
                    .accessibilityIdentifier("settings.linkedMacs.error")
            }
            if links.isEnabled, let firstPair = links.firstPair {
                if links.localSharingPaused || links.isLocalUnpairing {
                    Text(links.statusText).foregroundStyle(Spectrum.secondary)
                        .accessibilityIdentifier("settings.linkedMacs.status")
                } else {
                    NativeMacFirstPairSettingsContent(coordinator: firstPair,
                                                      allowWebPermission: links.allowWebPermission)
                }
                if links.usesLocalSettings, links.isPaired {
                    Toggle("Pause sharing on this Mac", isOn: Binding(
                        get: { links.localSharingPaused }, set: { links.setLocalSharingPaused($0) }
                    ))
                    .disabled(links.isLocalUnpairing || links.localUnpairFailed)
                    .accessibilityIdentifier("settings.linkedMacs.pauseLocal")
                    if links.localPauseNotSaved {
                        Text("Sharing is paused, but this choice wasn’t saved.")
                            .foregroundStyle(Spectrum.secondary)
                        Button("Try again") { links.setLocalSharingPaused(true) }
                            .accessibilityIdentifier("settings.linkedMacs.retryLocalPause")
                    }
                    if links.showsLocalWebStatus {
                        Text(links.localWebStatus)
                            .foregroundStyle(Spectrum.secondary)
                            .accessibilityIdentifier("settings.linkedMacs.localWebStatus")
                        if links.canTurnOffLocalFusionWeb {
                            Button("Turn off Fusion Web") { links.setFusionWeb(false) }
                                .accessibilityIdentifier("settings.linkedMacs.localWebOff")
                        }
                    }
                    if let notice = links.fusionWebOffNotice {
                        Text(notice).foregroundStyle(Spectrum.secondary)
                        Button("Try again") { Task { await links.retryFusionWebPause() } }
                            .accessibilityIdentifier("settings.linkedMacs.retryLocalWebOff")
                    }
                    if !links.projects.isEmpty {
                        Text("Projects to share").font(.body.weight(.medium))
                        ForEach(links.projects) { project in
                            Toggle(project.title, isOn: Binding(
                                get: { links.projects.first { $0.id == project.id }?.isShared == true },
                                set: { links.setShared($0, projectID: project.id) }
                            ))
                            .disabled(links.isLocalUnpairing || links.localUnpairFailed || links.localPauseNotSaved)
                            .accessibilityIdentifier("settings.linkedMacs.project.\(project.id.uuidString.lowercased())")
                        }
                    }
                    interruptedDeliveryControls
                    unpairButton.disabled(links.isLocalUnpairing)
                }
            }
        }
        .task(id: links.localProjectRefreshID) {
            await links.refreshLocalProjects()
        }
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    private var existingSettings: some View {
        Section("Linked Macs") {
            Toggle("Allow linked Macs", isOn: Binding(
                get: { links.isEnabled },
                set: { links.setEnabled($0) }
            ))
            .disabled(!links.isAvailable && !links.isEnabled)
            .accessibilityIdentifier("settings.linkedMacs.allow")

            if !links.isAvailable {
                Text("Linking Macs is unavailable in this setup.")
                    .font(.callout)
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.linkedMacs.unavailable")
            }

            Text(links.statusText)
                .font(.callout)
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("settings.linkedMacs.status")

            if let error = links.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(Spectrum.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.linkedMacs.error")
            }

            if links.isEnabled {
                if links.isPaired {
                    pairedControls
                } else if links.canManageSavedWebPause {
                    fusionWebControls
                    unpairButton
                } else {
                    pairingControls
                }
            }
        }
        .onChange(of: links.isPaired) { _, paired in
            if paired {
                codeDraft = ""
                joinRequested = false
            }
        }
        .onChange(of: links.isEnabled) { _, enabled in
            if !enabled { joinRequested = false }
        }
    }

    @ViewBuilder
    private var pairingControls: some View {
        Text("Both Macs may need to be on the same network the first time. Compare the words on both Macs before approving. After pairing, Fusion can use your home network or your Fusion server. You can turn either connection off later.")
            .font(.callout)
            .foregroundStyle(Spectrum.secondary)
            .fixedSize(horizontal: false, vertical: true)

        Button("Create pairing code…", systemImage: "desktopcomputer") {
            links.makePairingCode()
        }
        .disabled(!links.canCreatePairingCode)
        .accessibilityIdentifier("settings.linkedMacs.createCode")

        if let code = links.pairingCode, !code.isEmpty {
            LabeledContent("Pairing code") {
                Text(code)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .accessibilityIdentifier("settings.linkedMacs.pairingCode")
            }
            Text("Enter this code on the other Mac.")
                .font(.caption)
                .foregroundStyle(Spectrum.secondary)
        }

        HStack(alignment: .lastTextBaseline, spacing: Spectrum.Space.sm) {
            TextField("Code from another Mac", text: $codeDraft)
                .textContentType(.oneTimeCode)
                .onSubmit(joinWithCode)
                .accessibilityIdentifier("settings.linkedMacs.codeInput")
            Button("Join") { joinWithCode() }
                .disabled(!links.canJoinPairing || trimmedCode.isEmpty)
                .accessibilityIdentifier("settings.linkedMacs.join")
        }

        if !links.comparisonWords.isEmpty {
            VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                Text("Compare on both Macs")
                    .font(.body.weight(.medium))
                Text(links.comparisonWords.joined(separator: " · "))
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .accessibilityIdentifier("settings.linkedMacs.comparisonWords")
                Text("Approve only if every word matches on both screens.")
                    .font(.callout)
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: Spectrum.Space.sm) {
                    Button("Words match — approve") { links.confirmPairing() }
                        .accessibilityIdentifier("settings.linkedMacs.approve")
                    Button("Words do not match", role: .destructive) { cancelPairing() }
                        .accessibilityIdentifier("settings.linkedMacs.decline")
                }
            }
            .padding(.vertical, Spectrum.Space.sm)
        }

        if links.pairingCode != nil || joinRequested {
            Button("Cancel pairing") { cancelPairing() }
                .accessibilityIdentifier("settings.linkedMacs.cancelPairing")
        }
    }
#endif

    @ViewBuilder
    private var interruptedDeliveryControls: some View {
        if links.canResolveInterruptedDelivery {
            Text("An earlier message or reply could not be confirmed. Refresh to continue without sending it again.")
                .font(.callout)
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Refresh linked chats") { links.resolveInterruptedDelivery() }
                .accessibilityIdentifier("settings.linkedMacs.resolveInterruptedDelivery")
        }
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    @ViewBuilder
    private var pairedControls: some View {
        LabeledContent("Paired Mac", value: links.peerName ?? "Linked Mac")
            .accessibilityIdentifier("settings.linkedMacs.peer")

        interruptedDeliveryControls

        if links.projects.isEmpty {
            Text("No projects are available to share with the other Mac.")
                .font(.callout)
                .foregroundStyle(Spectrum.secondary)
        } else {
            Text("Share projects with \(links.peerName ?? "the other Mac")")
                .font(.body.weight(.medium))
            ForEach(links.projects, id: \.id) { project in
                Toggle(project.title, isOn: Binding(
                    get: { links.projects.first { $0.id == project.id }?.isShared == true },
                    set: { links.setShared($0, projectID: project.id) }
                ))
                .accessibilityIdentifier("settings.linkedMacs.project.\(project.id.uuidString.lowercased())")
            }
        }

        if links.homeNetworkApprovedByPairing {
            DisclosureGroup("Connection") {
                Toggle("Use home network", isOn: Binding(
                    get: { links.usesHomeNetwork },
                    set: { links.setHomeNetwork($0) }
                ))
                .accessibilityIdentifier("settings.linkedMacs.useHomeNetwork")
                if let notice = links.homeNetworkOffNotice {
                    Text(notice).foregroundStyle(Spectrum.secondary)
                    Button("Try again") { links.setHomeNetwork(false) }
                        .accessibilityIdentifier("settings.linkedMacs.retryHomeNetworkOff")
                }
                fusionWebControls
            }
        } else if links.canEnableDirect || links.directState != nil {
            directControls
        }
        if links.canEnableWeb {
            Text("Fusion Web fallback is separate from Direct connection and needs approval on both Macs.")
                .font(.callout)
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Enable Fusion Web fallback") { links.enableWebFallback() }
                .accessibilityIdentifier("settings.linkedMacs.enableWeb")
        }

        unpairButton
    }

    @ViewBuilder
    private var fusionWebControls: some View {
        Toggle("Use Fusion Web on this Mac", isOn: Binding(
            get: { links.usesFusionWeb },
            set: { links.setFusionWeb($0) }
        ))
        .accessibilityIdentifier("settings.linkedMacs.useFusionWeb")
        if let notice = links.fusionWebOffNotice {
            Text(notice).foregroundStyle(Spectrum.secondary)
            Button("Try again") { Task { await links.retryFusionWebPause() } }
                .accessibilityIdentifier("settings.linkedMacs.retryWebPause")
        } else if links.webPausedByPeer {
            Text("Paused by the other Mac")
                .foregroundStyle(Spectrum.secondary)
        } else if links.canResumeWebLocally {
            Button("Resume Fusion Web on this Mac") { links.setFusionWeb(true) }
                .accessibilityIdentifier("settings.linkedMacs.resumeWeb")
        }
    }
#endif

    private var unpairButton: some View {
        Button("Unpair Mac…", role: .destructive) { pendingUnpair = links.unpairTarget }
            .disabled(links.unpairTarget == nil)
            .accessibilityIdentifier("settings.linkedMacs.unpair")
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    @ViewBuilder
    private var directControls: some View {
        Text("Direct connection")
            .font(.body.weight(.medium))
        if let state = links.directState {
            Text(directStatus(for: state))
                .font(.callout)
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("settings.linkedMacs.directStatus")
            switch state {
            case .off, .turnedOff:
                if links.canEnableDirect {
                    Button("Enable Direct connection") { links.enableDirect() }
                        .accessibilityIdentifier("settings.linkedMacs.enableDirect")
                }
            case .ready, .declined, .fallback:
                Button("Request Direct connection") { links.requestDirect() }
                    .accessibilityIdentifier("settings.linkedMacs.requestDirect")
                Button("Turn off Direct connection") { links.disableDirect() }
                    .accessibilityIdentifier("settings.linkedMacs.disableDirect")
            case .request:
                Text("Allowing shares this Mac’s local network address with the paired Mac.")
                    .font(.callout)
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: Spectrum.Space.sm) {
                    Button("Decline") { links.declineDirect() }
                        .accessibilityIdentifier("settings.linkedMacs.declineDirect")
                    Button("Allow Direct connection") { links.approveDirect() }
                        .accessibilityIdentifier("settings.linkedMacs.approveDirect")
                }
            case .asking, .connecting, .connected:
                Button("Turn off Direct connection") { links.disableDirect() }
                    .accessibilityIdentifier("settings.linkedMacs.disableDirect")
            }
        } else if links.canEnableDirect {
            Text("Enable Direct on each Mac, then request a connection on one Mac and allow it on the other.")
                .font(.callout)
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Enable Direct connection") { links.enableDirect() }
                .accessibilityIdentifier("settings.linkedMacs.enableDirect")
        }
    }

    private func directStatus(for state: NativeMacPeerDirectConsent.State) -> String {
        switch state {
        case .off, .turnedOff: "Direct connection is off. The Macs remain linked."
        case .ready: "Ready to request Direct connection from the paired Mac."
        case .asking: "Waiting for the paired Mac to allow Direct connection."
        case .request: "The paired Mac requests a Direct connection."
        case .connecting: "Connecting directly to the paired Mac."
        case .declined: "Direct connection was declined. A new request needs approval again."
        case .connected: "The Macs are connected directly."
        case .fallback: "Direct connection ended. You can request it again."
        }
    }

    private func joinWithCode() {
        guard links.canJoinPairing, !trimmedCode.isEmpty else { return }
        joinRequested = true
        links.joinPairing(code: trimmedCode)
    }

    private func cancelPairing() {
        joinRequested = false
        links.cancelPairing()
    }
#endif
}
#endif
