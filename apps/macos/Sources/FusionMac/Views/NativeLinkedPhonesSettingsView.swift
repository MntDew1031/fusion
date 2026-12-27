import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

struct NativeLinkedPhonesSettingsView: View {
    private static let fullAccessDescription = "Full computer access (elevated risk). Phones can use it only when you choose it here."

    let host: NativeDeviceLinkHost
    var canEnableLinking = true
    var canOpenFolder = false
    var onOpenFolder: (() -> Void)? = nil
#if !FUSION_RELEASE_BUILD && (FUSION_VISUAL_QA_PROFILE || DEBUG)
    var initialConfirmingPhoneID: String? = nil
#endif
    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var showsPairing = false
    @State private var replacingPhoneName: String?
    @State private var showsFullAccessConfirmation = false

    var body: some View {
        Group {
            Section("Linked phones") {
                Toggle("Allow linked phones", isOn: Binding(get: { host.isEnabled }, set: { host.setEnabled($0) }))
                    .disabled(host.isEnabling || !canEnableLinking)
                    .accessibilityIdentifier("settings.linkedPhones.allow")
                    .settingsAnchor(.linkedPhones)
                if host.isEnabling {
                    ProgressView("Requesting consent…")
                        .controlSize(.small)
                } else if host.needsLinkConsent {
                    Text("Linked phones need your permission again after signing in.")
                        .foregroundStyle(Spectrum.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings.linkedPhones.permissionMissing")
                    Button("Reconnect linked phones") { host.setEnabled(true) }
                        .accessibilityIdentifier("settings.linkedPhones.reconnect")
                }
                if host.pendingUnlinkCount > 0 {
                    Text(host.needsLinkConsent
                         ? "Unlinking is waiting for your permission to reconnect."
                         : "Unlinking is waiting for a connection to Fusion.")
                        .foregroundStyle(Spectrum.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings.linkedPhones.unlinkWaiting")
                }
                if let message = host.statusMessage {
                    Text(message)
                        .foregroundStyle(Spectrum.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings.linkedPhones.status")
                }
                Button("Link a phone…", systemImage: "iphone") {
                    replacingPhoneName = nil
                    host.beginPairing()
                    showsPairing = true
                }
                .disabled(!host.isEnabled || !canEnableLinking || host.isEnabling || host.isRequestingPairingConsent)
                .accessibilityIdentifier("settings.linkedPhones.pair")
            }
            .sheet(isPresented: $showsPairing, onDismiss: {
                if case .linked = host.pairingState {
                    replacingPhoneName = nil
                    return
                }
                host.cancelPairing()
                replacingPhoneName = nil
            }) {
                NativeLinkedPhonePairingSheet(host: host, replacingPhoneName: replacingPhoneName)
            }
            .onChange(of: host.isEnabled) { _, enabled in
                if !enabled { showsPairing = false }
            }

            Section("Highest mode a phone may choose") {
                ceilingRow(.askForApproval, title: "Ask for approval",
                           description: "Review tool requests before they run.", symbol: "hand.raised")
                ceilingRow(.approveForMe, title: "Approve for me",
                           description: "Fusion approves eligible actions under its local policy.", symbol: "shield")
                ceilingRow(.fullAccessV2, title: "Full access",
                           description: Self.fullAccessDescription,
                           symbol: "exclamationmark.shield", warns: true)
            }
            .sheet(isPresented: $showsFullAccessConfirmation) {
                fullAccessConfirmation
            }

            Section("Projects phones can use") {
                if host.availableProjects.isEmpty {
                    Text("Remember a project with agent access to add it here.")
                        .foregroundStyle(Spectrum.secondary)
                    Button("Open a Project", systemImage: "folder.badge.plus") {
                        onOpenFolder?()
                    }
                    .disabled(!canOpenFolder || onOpenFolder == nil)
                    .accessibilityIdentifier("settings.linkedPhones.openFolder")
                }
                ForEach(host.availableProjects, id: \.id) { project in
                    Toggle(project.name, isOn: Binding(get: {
                        host.availableProjects.first { $0.id == project.id }?.isAllowed == true
                    }, set: {
                        host.setProjectAllowed(project.id, allowed: $0)
                    }))
                }
                if let snapshot = host.projectSharingSnapshot() {
                    ForEach(host.unavailableSharedProjects) { project in
                        LabeledContent("\(project.name) (unavailable)") {
                            Button("Stop sharing") {
                                _ = try? host.revokeSavedProjectShares([project.id], matching: snapshot)
                            }
                            .accessibilityLabel("Stop sharing \(project.name)")
                        }
                        .accessibilityHint("This saved project is currently unavailable for linked devices.")
                        .help("This saved project is currently unavailable for linked devices.")
                    }
                }
            }

            Section("Phones linked to this Mac") {
                FusionMotionPresence(isPresented: host.relinkNotice != nil, style: .toast) {
                    if let notice = host.relinkNotice {
                        HStack(spacing: Spectrum.Space.sm) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(Spectrum.success)
                                .accessibilityHidden(true)
                            Text(notice)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Spectrum.text)
                            Spacer(minLength: 0)
                            Button("Dismiss", systemImage: "xmark") {
                                host.dismissRelinkNotice()
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Spectrum.secondary)
                        }
                        .padding(.horizontal, Spectrum.Space.md)
                        .padding(.vertical, Spectrum.Space.sm)
                        .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous)
                                .strokeBorder(Spectrum.success.opacity(0.35), lineWidth: 0.75)
                        )
                        .accessibilityIdentifier("settings.linkedPhones.relinkNotice")
                    }
                }

                if host.phones.isEmpty {
                    VStack(spacing: Spectrum.Space.xs) {
                        Image(systemName: "iphone")
                            .font(.system(size: 20, weight: .regular))
                            .foregroundStyle(Spectrum.tertiary)
                            .accessibilityHidden(true)
                        Text("No phones linked")
                            .font(.body.weight(.medium))
                            .foregroundStyle(Spectrum.text)
                        Text("Choose Link a phone… above to start runs and approve actions from your phone.")
                            .font(.caption)
                            .foregroundStyle(Spectrum.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Spectrum.Space.md)
                    .transition(FusionMotion.rowCollapse(reduceMotion: reduceMotion))
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("settings.linkedPhones.empty")
                } else {
                    VStack(spacing: Spectrum.Space.sm) {
                        ForEach(host.phones, id: \.id) { phone in
                            NativeLinkedPhoneRow(
                                id: phone.id,
                                name: phone.name,
                                displayName: phone.displayName,
                                linkedAt: phone.linkedAt,
                                lastSeenAt: phone.lastSeenAt,
                                connectionStatus: phone.connectionStatus,
                                initiallyConfirmingForget: {
#if !FUSION_RELEASE_BUILD && (FUSION_VISUAL_QA_PROFILE || DEBUG)
                                    return initialConfirmingPhoneID == phone.id
#else
                                    return false
#endif
                                }(),
                                onRename: { host.renamePhone(phone.id, name: $0) },
                                canPairAgain: host.canPairAgain(phone.id),
                                onPairAgain: {
                                    guard host.beginPairing(replacing: phone.id) else { return }
                                    replacingPhoneName = phone.displayName
                                    showsPairing = true
                                },
                                onForget: { host.forgetPhone(phone.id) }
                            )
                            .transition(FusionMotion.rowCollapse(reduceMotion: reduceMotion))
                        }
                    }
                    .clipped()
                    .animation(FusionMotion.animation(entering: false, reduceMotion: reduceMotion),
                               value: host.phones.map(\.id))
                }
            }
        }
    }

    private var fullAccessConfirmation: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.lg) {
            HStack(alignment: .top, spacing: Spectrum.Space.md) {
                Image(systemName: "exclamationmark.shield")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Spectrum.warning)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                    Text("Allow linked phones to choose Full access?")
                        .font(.headline)
                        .foregroundStyle(Spectrum.text)
                    Text(Self.fullAccessDescription)
                        .foregroundStyle(Spectrum.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: Spectrum.Space.md) {
                Spacer()
                Button("Cancel", role: .cancel) { showsFullAccessConfirmation = false }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("settings.linkedPhones.fullAccessConfirm.cancel")
                Button("Allow Full access") {
                    host.setCeiling(.fullAccessV2)
                    showsFullAccessConfirmation = false
                }
                .tint(Spectrum.warning)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("settings.linkedPhones.fullAccessConfirm.confirm")
            }
        }
        .padding(Spectrum.Space.xl)
        .frame(width: 460)
        .onExitCommand { showsFullAccessConfirmation = false }
    }

    private func ceilingRow(
        _ mode: NativeDeviceLinkMode, title: String, description: String, symbol: String, warns: Bool = false
    ) -> some View {
        let selected = host.ceiling == mode
        let accent = warns ? Spectrum.warning : Spectrum.accent
        return Button {
            guard host.ceiling != mode else { return }
            if mode == .fullAccessV2 {
                showsFullAccessConfirmation = true
            } else {
                host.setCeiling(mode)
            }
        } label: {
            HStack(alignment: .top, spacing: Spectrum.Space.md) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(accent)
                    .frame(width: Spectrum.Space.xl)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                    Text(title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(warns ? Spectrum.warning : Spectrum.text)
                    Text(description)
                        .font(.callout)
                        .foregroundStyle(warns ? Spectrum.warning : Spectrum.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Spectrum.Space.sm)
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(accent)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spectrum.Space.sm)
            .background(selected ? Spectrum.selection : Spectrum.raised,
                        in: RoundedRectangle(cornerRadius: Spectrum.Radius.md))
            .overlay {
                RoundedRectangle(cornerRadius: Spectrum.Radius.md)
                    .strokeBorder(selected ? accent : Spectrum.subtleSeparator)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("settings.linkedPhones.ceiling.\(mode.rawValue)")
    }
}

struct NativeForgetDevicePopover: View {
    let title: String
    let message: String
    let confirmLabel: String
    let onCancel: () -> Void
    let onConfirm: () -> Void

    @Environment(\.fusionReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var appeared = false
    @FocusState private var focusedButton: ButtonKind?

    private enum ButtonKind: Hashable { case cancel, confirm }

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.md) {
            HStack(alignment: .top, spacing: Spectrum.Space.sm) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(Spectrum.danger)
                    .padding(.top, 1)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: Spectrum.TypeSize.control, weight: .semibold))
                        .foregroundStyle(Spectrum.text)
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(Spectrum.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: Spectrum.Space.sm) {
                Spacer(minLength: 0)
                Button("Cancel", role: .cancel, action: onCancel)
                    .controlSize(.small)
                    .focusEffectDisabled()
                    .focused($focusedButton, equals: .cancel)
                    .fusionKeyboardFocusRing(isFocused: focusedButton == .cancel, cornerRadius: Spectrum.Radius.sm)
                    .accessibilityIdentifier("settings.forgetConfirm.cancel")

                Button(role: .destructive, action: onConfirm) {
                    Text(confirmLabel)
                        .font(.system(size: Spectrum.TypeSize.small, weight: .medium))
                        .foregroundStyle(colorScheme == .dark ? Spectrum.primaryButtonText : Color.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Spectrum.danger, in: RoundedRectangle(cornerRadius: Spectrum.Radius.sm, style: .continuous))
                }
                .buttonStyle(FusionInteractiveSurfaceButtonStyle(
                    cornerRadius: Spectrum.Radius.sm,
                    hoverColor: Spectrum.danger.opacity(0.85),
                    pressedScale: 0.97
                ))
                .focusEffectDisabled()
                .focused($focusedButton, equals: .confirm)
                .fusionKeyboardFocusRing(isFocused: focusedButton == .confirm, cornerRadius: Spectrum.Radius.sm)
                .accessibilityIdentifier("settings.forgetConfirm.confirm")
            }
        }
        .padding(Spectrum.Space.md)
        .frame(width: 288)
        .background(Spectrum.menu)
        .scaleEffect(appeared || reduceMotion ? 1 : 0.92, anchor: .top)
        .opacity(appeared || reduceMotion ? 1 : 0)
        .onAppear {
            if reduceMotion {
                appeared = true
            } else {
                withAnimation(FusionMotion.spring(reduceMotion: false)) {
                    appeared = true
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.forgetConfirm.popover")
    }
}

private struct NativeLinkedPhoneRow: View {
    let id: String
    let name: String
    let displayName: String
    let linkedAt: Date
    let lastSeenAt: Date?
    let connectionStatus: NativeDeviceLinkHost.Phone.ConnectionStatus
    var initiallyConfirmingForget = false
    let onRename: (String) -> Void
    let canPairAgain: Bool
    let onPairAgain: () -> Void
    let onForget: () -> Void

    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var editingName: String?
    @State private var showsForgetConfirm = false
    @FocusState private var focusedControl: Control?

    private enum Control: Hashable { case pairAgain, rename, forget, nameField, cancelRename, saveRename }

    private var statusColor: Color {
        switch connectionStatus {
        case .online: Spectrum.success
        case .offline: Spectrum.tertiary
        case .needsPairing: Spectrum.warning
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
            HStack(alignment: .center, spacing: Spectrum.Space.sm) {
                Image(systemName: "iphone")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Spectrum.secondary)
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(displayName)
                        .font(.system(size: Spectrum.TypeSize.control, weight: .medium))
                        .foregroundStyle(Spectrum.text)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text(connectionStatus.label)
                            .id(connectionStatus.label)
                            .transition(FusionMotion.textBlurSwap(reduceMotion: reduceMotion))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(connectionStatus == .needsPairing ? Spectrum.warning : Spectrum.secondary)
                            .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: connectionStatus)
                        Text("·")
                            .font(.caption)
                            .foregroundStyle(Spectrum.tertiary)
                            .accessibilityHidden(true)
                        lastSeenText
                    }
                }

                Spacer(minLength: Spectrum.Space.sm)

                if canPairAgain {
                    Button("Pair again", action: onPairAgain)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .focusEffectDisabled()
                        .focused($focusedControl, equals: .pairAgain)
                        .fusionKeyboardFocusRing(isFocused: focusedControl == .pairAgain, cornerRadius: Spectrum.Radius.sm)
                        .accessibilityLabel("Pair again with \(displayName)")
                        .accessibilityIdentifier("settings.linkedPhones.pairAgain.\(id)")
                }

                Button("Rename") { editingName = name }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .focusEffectDisabled()
                    .focused($focusedControl, equals: .rename)
                    .fusionKeyboardFocusRing(isFocused: focusedControl == .rename, cornerRadius: Spectrum.Radius.sm)
                    .accessibilityLabel("Rename \(displayName)")
                    .accessibilityIdentifier("settings.linkedPhones.rename.\(id)")

                Button("Forget this phone", role: .destructive) { showsForgetConfirm = true }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .foregroundStyle(Spectrum.danger)
                    .focusEffectDisabled()
                    .focused($focusedControl, equals: .forget)
                    .fusionKeyboardFocusRing(isFocused: focusedControl == .forget, cornerRadius: Spectrum.Radius.sm)
                    .accessibilityLabel("Forget \(displayName)")
                    .accessibilityIdentifier("settings.linkedPhones.forget.\(id)")
                    .popover(isPresented: $showsForgetConfirm, arrowEdge: .bottom) {
                        NativeForgetDevicePopover(
                            title: "Forget \(displayName)?",
                            message: "This revokes the link on the relay and clears its keys from this Mac. You can pair again later.",
                            confirmLabel: "Forget this phone",
                            onCancel: { showsForgetConfirm = false },
                            onConfirm: {
                                showsForgetConfirm = false
                                onForget()
                            }
                        )
                    }
            }

            if let editingName {
                HStack(spacing: Spectrum.Space.sm) {
                    TextField("Name on this Mac", text: Binding(get: { self.editingName ?? "" },
                                                               set: { self.editingName = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .focusEffectDisabled()
                        .focused($focusedControl, equals: .nameField)
                        .fusionKeyboardFocusRing(isFocused: focusedControl == .nameField, cornerRadius: Spectrum.Radius.sm)
                        .onSubmit { saveName() }
                    Button("Cancel") { self.editingName = nil }
                        .controlSize(.small)
                        .focusEffectDisabled()
                        .focused($focusedControl, equals: .cancelRename)
                        .fusionKeyboardFocusRing(isFocused: focusedControl == .cancelRename, cornerRadius: Spectrum.Radius.sm)
                    Button("Save") { saveName() }
                        .buttonStyle(.fusionProminent)
                        .controlSize(.small)
                        .disabled(editingName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .focusEffectDisabled()
                        .focused($focusedControl, equals: .saveRename)
                        .fusionKeyboardFocusRing(isFocused: focusedControl == .saveRename, cornerRadius: Spectrum.Radius.sm)
                }
                .padding(.top, 2)
                .transition(FusionMotion.menuGrow(anchor: .top, reduceMotion: reduceMotion))
            }
        }
        .padding(.horizontal, Spectrum.Space.md)
        .padding(.vertical, 10)
        .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous)
                .strokeBorder(Spectrum.separator, lineWidth: 0.5)
        )
        .onAppear {
            if initiallyConfirmingForget {
                showsForgetConfirm = true
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.linkedPhones.row.\(id)")
    }

    @ViewBuilder
    private var lastSeenText: some View {
        if let lastSeenAt {
            Text("Last seen \(lastSeenAt.formatted(.relative(presentation: .named)))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(Spectrum.secondary)
                .lineLimit(1)
        } else {
            Text("Linked \(linkedAt.formatted(date: .abbreviated, time: .omitted))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(Spectrum.secondary)
                .lineLimit(1)
        }
    }

    private func saveName() {
        guard let trimmed = editingName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return }
        onRename(trimmed)
        editingName = nil
    }
}

struct NativeLinkedPhonePairingSheet: View {
    @MainActor private static let qrContext = CIContext()
    let host: NativeDeviceLinkHost
    var replacingPhoneName: String? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var confirmedOffer: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.lg) {
            Text("Link a phone")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            if let replacingPhoneName {
                Text("Pairing again with \(replacingPhoneName). Finish pairing to replace this phone’s link.")
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.linkedPhones.pairing.replacingPhone")
            }
            if let offerID {
                NativeLinkedLibraryPairingText(host: host, offerID: offerID)
            }
            pairingContent
            HStack {
                Spacer()
                Button(isLinked ? "Done" : "Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier(isLinked ? "settings.linkedPhones.done" : "settings.linkedPhones.close")
            }
        }
        .padding(Spectrum.Space.xl)
        .frame(width: 440)
        .accessibilityIdentifier("settings.linkedPhones.pairingSheet")
    }

    private var offerID: String? {
        switch host.pairingState {
        case .offer(let offer), .comparing(let offer): offer.id
        default: nil
        }
    }

    private var isLinked: Bool {
        if case .linked = host.pairingState { return true }
        return false
    }

    @ViewBuilder private var pairingContent: some View {
        switch host.pairingState {
        case .idle, .preparing:
            ProgressView(host.isRequestingPairingConsent ? "Approve linked phones in your browser…" : "Preparing an offer…")
                .controlSize(.small)
                .accessibilityIdentifier("settings.linkedPhones.pairing.preparing")
        case .offer(let offer):
            NativeLinkedPhonePairingOfferView(qrImage: Self.renderQR(offer.qrPayload),
                identityQRImage: Self.renderQR(offer.identityQRPayload),
                code: offer.code, offerSuffix: String(offer.id.suffix(6)), expiresAt: offer.expiresAt,
                offerID: offer.id)
                .accessibilityIdentifier("settings.linkedPhones.pairing.offer")
        case .comparing(let offer):
            NativeLinkedPhoneCheckWordsView(words: offer.words,
                isConfirmed: confirmedOffer == offer.id || offer.wordsConfirmed,
                onMatch: {
                    confirmedOffer = offer.id
                    host.confirmWords(true)
                },
                onMismatch: { host.confirmWords(false) }, expiresAt: offer.expiresAt)
                .accessibilityIdentifier("settings.linkedPhones.pairing.comparing")
        case .waitingForPhone:
            VStack(alignment: .leading, spacing: Spectrum.Space.md) {
                ProgressView("Waiting for your phone to finish…")
                    .controlSize(.small)
                Text("Finish linking on your phone. Keep this window open until it completes.")
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityIdentifier("settings.linkedPhones.pairing.waiting")
        case .linked:
            Label(host.relinkNotice ?? "Phone linked", systemImage: "checkmark.circle.fill")
                .foregroundStyle(Spectrum.success)
                .accessibilityIdentifier("settings.linkedPhones.pairing.linked")
        case .failed(let failure):
            VStack(alignment: .leading, spacing: Spectrum.Space.md) {
                Label(failure.message, systemImage: "exclamationmark.circle")
                    .foregroundStyle(Spectrum.warning)
                    .fixedSize(horizontal: false, vertical: true)
                if case .limit = failure {
                    Button("Cancel others") { host.cancelOtherPairingAttempts() }
                        .accessibilityIdentifier("settings.linkedPhones.cancelOtherPairingAttempts")
                }
                Button("Try again") {
                    confirmedOffer = nil
                    host.restartPairing()
                }
                .accessibilityIdentifier("settings.linkedPhones.restart")
            }
            .accessibilityIdentifier("settings.linkedPhones.pairing.failed")
        }
    }

    @MainActor private static func renderQR(_ payload: String?) -> Image? {
        guard let payload else { return nil }
        let generator = CIFilter.qrCodeGenerator()
        generator.message = Data(payload.utf8)
        generator.correctionLevel = "M"
        guard let output = generator.outputImage,
              let raster = qrContext.createCGImage(output, from: output.extent.integral) else { return nil }
        return Image(raster, scale: 1, label: Text("Phone pairing QR code"))
    }
}

struct NativeLinkedPhonePairingOfferView: View {
    let qrImage: Image?
    var identityQRImage: Image? = nil
    let code: String?
    let offerSuffix: String
    let expiresAt: Date?
    var offerID: String? = nil
    @State private var showsIdentityQR = false

    var body: some View {
        if let expiresAt {
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                if timeline.date < expiresAt {
                    VStack(alignment: .leading, spacing: Spectrum.Space.md) {
                        offerContent
                        NativeLinkedPhoneCountdown(remaining: expiresAt.timeIntervalSince(timeline.date))
                    }
                } else {
                    Text("That code expired. Start again.")
                        .foregroundStyle(Spectrum.secondary)
                }
            }
        } else {
            offerContent
        }
    }

    private var offerContent: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.md) {
            if let qrImage = showsIdentityQR ? identityQRImage : qrImage {
                Text("Open Fusion on your phone and scan this code.")
                    .foregroundStyle(Spectrum.secondary)
                qrImage
                    .interpolation(.none)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 224, height: 224)
                    .padding(Spectrum.Space.md)
                    .background(.white, in: RoundedRectangle(cornerRadius: Spectrum.Radius.md))
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel(showsIdentityQR ? "Computer identity pairing QR code" : "Phone pairing QR code")
                    .accessibilityIdentifier("settings.linkedPhones.qr")
            } else if code != nil {
                Label("Scan code unavailable", systemImage: "qrcode")
                    .foregroundStyle(Spectrum.secondary)
            } else {
                ProgressView("Waiting for your phone…")
                    .controlSize(.small)
            }

            if identityQRImage != nil {
                Button(showsIdentityQR ? "Show standard QR" : "Show identity QR") {
                    showsIdentityQR.toggle()
                }
                .controlSize(.small)
                .accessibilityIdentifier("settings.linkedPhones.toggleIdentityQR")
                Text("Use the identity QR with phones that support computer identity.")
                    .font(.caption)
                    .foregroundStyle(Spectrum.secondary)
            }

            if let code {
                LabeledContent("Backup code") {
                    Text(code)
                        .font(.system(.title2, design: .monospaced).weight(.semibold))
                        .accessibilityIdentifier("settings.linkedPhones.code")
                }
            }
            LabeledContent("Offer suffix") {
                Text(offerSuffix)
                    .font(.system(.body, design: .monospaced))
            }
        }
        .onChange(of: offerID) { _, _ in showsIdentityQR = false }
    }
}

private struct NativeLinkedPhoneCountdown: View {
    let remaining: TimeInterval

    var body: some View {
        LabeledContent("Time remaining") {
            Text(Duration.seconds(max(0, Int(ceil(remaining)))), format: .time(pattern: .minuteSecond))
                .monospacedDigit()
        }
    }
}

struct NativeLinkedPhoneCheckWordsView: View {
    let words: [String]
    let isConfirmed: Bool
    let onMatch: () -> Void
    let onMismatch: () -> Void
    var expiresAt: Date? = nil

    var body: some View {
        if let expiresAt {
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                if timeline.date < expiresAt {
                    VStack(alignment: .leading, spacing: Spectrum.Space.md) {
                        comparison
                        NativeLinkedPhoneCountdown(remaining: expiresAt.timeIntervalSince(timeline.date))
                    }
                } else {
                    Text("That code expired. Start again.")
                        .foregroundStyle(Spectrum.secondary)
                }
            }
        } else {
            comparison
        }
    }

    private var comparison: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.md) {
            Text("Check these four words")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text("Compare each word with the one in the same position on your phone.")
                .foregroundStyle(Spectrum.secondary)
            VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                    HStack(spacing: Spectrum.Space.sm) {
                        Text((index + 1).formatted())
                            .monospacedDigit()
                            .foregroundStyle(Spectrum.secondary)
                            .frame(width: Spectrum.Space.lg, alignment: .leading)
                        Text(word)
                            .font(.system(.body, design: .monospaced).weight(.semibold))
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .accessibilityIdentifier("settings.linkedPhones.checkWords")
            if isConfirmed {
                ProgressView("Waiting for your phone…")
                    .controlSize(.small)
            }
            HStack {
                Button("They don’t match", role: .cancel, action: onMismatch)
                    .accessibilityIdentifier("settings.linkedPhones.wordsMismatch")
                Button("They match", action: onMatch)
                    .buttonStyle(.fusionProminent)
                    .disabled(isConfirmed)
                    .accessibilityIdentifier("settings.linkedPhones.wordsMatch")
            }
        }
    }
}
