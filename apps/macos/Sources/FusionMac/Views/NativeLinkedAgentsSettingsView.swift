import AppKit
import SwiftUI

struct NativeLinkedAgentsSettingsView: View {
    let controller: NativeRavenController
    var canLinkRaven = true
    var accountRavenAvailable = false
    var showsAccountDiagnostics = false
    var lastRavenError: NativeAccountRavenController.FailedRun?
    @State private var showsPairing = false
    @State private var showsForgetConfirmation = false
    @FocusState private var isForgetFocused: Bool

    var body: some View {
        NativeSettingSection("Linked agents", .linkedAgents) {
            if !accountRavenAvailable {
                Toggle(
                    "Show Raven in sidebar",
                    isOn: Binding(get: { controller.showRaven }, set: { controller.showRaven = $0 })
                )
                .disabled(!canLinkRaven && !controller.isLinked)
                .accessibilityIdentifier("settings.linkedAgents.showRaven")
            }

            if controller.isAuthorizing {
                ProgressView("Requesting consent…")
                    .controlSize(.small)
                    .accessibilityIdentifier("settings.linkedAgents.authorizing")
            }

            if let agent = controller.linkedAgent, agent.confirmed {
                HStack(spacing: Spectrum.Space.md) {
                    RavenMark(size: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: Spectrum.Space.xs) {
                            Text(accountRavenAvailable ? "Paired the older way" : "Raven")
                                .font(.body.weight(.medium))
                                .foregroundStyle(Spectrum.text)
                            RavenStatusIndicator(status: controller.presenceStatus)
                        }
                        Text(controller.needsPairing ? "Pair again. Forget this link, then link Raven again."
                            : "Linked \(agent.linkedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(Spectrum.secondary)
                    }
                    Spacer()
                    Button("Forget", role: .destructive) {
                        showsForgetConfirmation = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .foregroundStyle(Spectrum.danger)
                    .focusEffectDisabled()
                    .focused($isForgetFocused)
                    .fusionKeyboardFocusRing(isFocused: isForgetFocused, cornerRadius: Spectrum.Radius.sm)
                    .accessibilityLabel("Forget Raven")
                    .accessibilityIdentifier("settings.linkedAgents.forget")
                    .popover(isPresented: $showsForgetConfirmation, arrowEdge: .bottom) {
                        NativeForgetDevicePopover(
                            title: "Forget Raven?",
                            message: "This revokes the link on the relay and clears its keys from this Mac. You can pair again later.",
                            confirmLabel: "Forget Raven",
                            onCancel: { showsForgetConfirmation = false },
                            onConfirm: {
                                showsForgetConfirmation = false
                                controller.forget()
                            }
                        )
                    }
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("settings.linkedAgents.ravenRow")
            } else if !accountRavenAvailable {
                Text("Pair this Mac with Raven to start runs, switch models, and approve actions from the sidebar.")
                    .font(.callout)
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    if controller.needsLinkConsent {
                        controller.requestLinkConsentAndBeginPairing()
                    } else {
                        controller.beginPairing()
                    }
                    showsPairing = true
                } label: {
                    HStack(spacing: 6) {
                        RavenMark(size: 14)
                        Text("Link Raven…")
                    }
                }
                .disabled(!canLinkRaven || controller.isAuthorizing)
                .accessibilityIdentifier("settings.linkedAgents.linkRaven")
            }

            if showsAccountDiagnostics {
                VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                    HStack {
                        Text("Last Raven error")
                        Spacer()
                        if let details = lastRavenError?.details {
                            Button("Copy") {
                                Self.copyRavenError(details, to: .general)
                            }
                            .accessibilityLabel("Copy last Raven error")
                            .accessibilityIdentifier("settings.linkedAgents.lastRavenError.copy")
                        }
                    }
                    Text(lastRavenError?.details ?? "No failed Raven runs in this session.")
                        .font(.callout)
                        .foregroundStyle(Spectrum.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings.linkedAgents.lastRavenError.details")
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("settings.linkedAgents.lastRavenError")
            }

            if let message = controller.statusMessage {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.linkedAgents.status")
            }
        }
        .sheet(isPresented: $showsPairing, onDismiss: {
            if case .linked = controller.pairingState { return }
            controller.cancelPairing()
        }) {
            NativeRavenPairingSheet(controller: controller)
        }
    }

    static func copyRavenError(_ details: String, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.setString(details, forType: .string)
    }
}

struct NativeRavenPairingSheet: View {
    let controller: NativeRavenController
    var onClose: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var codeInput = ""
    @State private var qrInput = ""
    @State private var selectedOfferID: String?
    @State private var errorShakeCount = 0
    @FocusState private var focusedField: Field?

    private enum Field: Hashable { case code, qr }

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.lg) {
            header

            Group {
                switch controller.pairingState {
                case .idle:
                    enteringBody(offers: [], isLoadingOffers: false)
                case .entering(let offers, let isLoadingOffers):
                    enteringBody(offers: offers, isLoadingOffers: isLoadingOffers)
                case .claiming:
                    workingBody(title: "Connecting to Raven…", detail: "Claiming the pairing offer.")
                case .waitingForWords:
                    workingBody(title: "Waiting for verification words…", detail: "Confirming the handshake with Raven.")
                case .comparing(let words, _, let expiresAt):
                    comparingBody(words: words, expiresAt: expiresAt)
                case .waitingForRaven(_, let expiresAt):
                    workingBody(
                        title: "Waiting for Raven to confirm…",
                        detail: "Finish confirming on Raven if prompted.",
                        expiresAt: expiresAt
                    )
                case .linked:
                    linkedBody
                case .failed(let failure):
                    failedBody(failure: failure)
                }
            }
            .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: controller.pairingState)

            footer
        }
        .padding(Spectrum.Space.xl)
        .frame(width: 440)
        .background(Spectrum.canvas)
        .onExitCommand { close() }
        .onChange(of: controller.pairingState) { _, next in
            if case .failed = next {
                errorShakeCount += 1
            } else if case .entering = next {
                codeInput = ""
                qrInput = ""
                selectedOfferID = nil
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("raven.pairing.sheet")
    }

    private var header: some View {
        HStack(spacing: Spectrum.Space.md) {
            ZStack {
                RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous)
                    .fill(Spectrum.raised)
                    .overlay(
                        RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous)
                            .strokeBorder(Spectrum.separator, lineWidth: 0.5)
                    )
                RavenMark(size: 20)
            }
            .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 2) {
                Text("Link Raven")
                    .font(.system(size: Spectrum.TypeSize.heading - 3, weight: .semibold))
                    .foregroundStyle(Spectrum.text)
                Text("Connect this Mac to your Raven instance.")
                    .font(.callout)
                    .foregroundStyle(Spectrum.secondary)
            }
        }
    }

    private func enteringBody(offers: [NativeDeviceLinkOffer], isLoadingOffers: Bool) -> some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.lg) {
            VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                HStack {
                    Text("6-character code")
                        .font(.system(size: Spectrum.TypeSize.control, weight: .medium))
                        .foregroundStyle(Spectrum.text)
                    Spacer()
                    if isLoadingOffers {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("Checking offers…")
                                .font(.caption)
                                .foregroundStyle(Spectrum.secondary)
                        }
                    } else if offers.isEmpty {
                        Button("Refresh") { controller.beginPairing() }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .foregroundStyle(Spectrum.accent)
                            .accessibilityIdentifier("raven.pairing.refreshOffers")
                    } else {
                        Text(offers.count == 1 ? "1 active offer" : "\(offers.count) active offers")
                            .font(.caption)
                            .foregroundStyle(Spectrum.success)
                            .monospacedDigit()
                    }
                }

                if offers.count > 1 {
                    Picker("Offer", selection: Binding(
                        get: { selectedOfferID ?? offers.first?.linkID ?? "" },
                        set: { selectedOfferID = $0 }
                    )) {
                        ForEach(Array(offers.enumerated()), id: \.element.linkID) { index, offer in
                            Text("Raven offer \(index + 1) · expires \(offer.expiresAt.formatted(date: .omitted, time: .shortened))")
                                .tag(offer.linkID)
                        }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("raven.pairing.offerPicker")
                }

                HStack(spacing: Spectrum.Space.sm) {
                    TextField("ABC123", text: $codeInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 16, weight: .medium, design: .monospaced))
                        .tracking(2)
                        .padding(.horizontal, Spectrum.Space.md)
                        .padding(.vertical, Spectrum.Space.sm)
                        .background(Spectrum.field, in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous)
                                .strokeBorder(Spectrum.separator, lineWidth: 0.75)
                        )
                        .focused($focusedField, equals: .code)
                        .fusionKeyboardFocusRing(isFocused: focusedField == .code, cornerRadius: Spectrum.Radius.md)
                        .onChange(of: codeInput) { _, value in
                            let filtered = value.uppercased().filter { !$0.isWhitespace }
                            if filtered.count > 7 {
                                codeInput = String(filtered.prefix(7))
                            } else if filtered != value {
                                codeInput = filtered
                            }
                        }
                        .onSubmit { submitCode(offers: offers) }
                        .accessibilityIdentifier("raven.pairing.codeField")

                    Button("Continue") { submitCode(offers: offers) }
                        .buttonStyle(.fusionProminent)
                        .disabled(NativeRavenControllerCrypto.normalizedCode(codeInput) == nil)
                        .accessibilityIdentifier("raven.pairing.submitCode")
                }

                if !isLoadingOffers && offers.isEmpty {
                    Text("Start pairing in Raven first, or paste the QR text below.")
                        .font(.caption)
                        .foregroundStyle(Spectrum.secondary)
                }
            }

            Divider().overlay(Spectrum.subtleSeparator)

            VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                HStack {
                    Text("Or paste QR text")
                        .font(.system(size: Spectrum.TypeSize.control, weight: .medium))
                        .foregroundStyle(Spectrum.text)
                    Spacer()
                    Button("Paste from clipboard") {
                        if let text = NSPasteboard.general.string(forType: .string) {
                            qrInput = text
                        }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(Spectrum.accent)
                    .accessibilityIdentifier("raven.pairing.pasteQR")
                }

                HStack(spacing: Spectrum.Space.sm) {
                    TextField("{\"version\":1,\"mode\":\"qr\",…}", text: $qrInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: Spectrum.TypeSize.small, design: .monospaced))
                        .padding(.horizontal, Spectrum.Space.md)
                        .padding(.vertical, Spectrum.Space.sm)
                        .background(Spectrum.field, in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous)
                                .strokeBorder(Spectrum.separator, lineWidth: 0.75)
                        )
                        .focused($focusedField, equals: .qr)
                        .fusionKeyboardFocusRing(isFocused: focusedField == .qr, cornerRadius: Spectrum.Radius.md)
                        .onSubmit { submitQR() }
                        .accessibilityIdentifier("raven.pairing.qrField")

                    Button("Link") { submitQR() }
                        .buttonStyle(.bordered)
                        .disabled(qrInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("raven.pairing.submitQR")
                }
            }
        }
        .accessibilityIdentifier("raven.pairing.state.entering")
    }

    private func workingBody(title: String, detail: String, expiresAt: Date? = nil) -> some View {
        HStack(spacing: Spectrum.Space.md) {
            ProgressView()
                .controlSize(.regular)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(Spectrum.text)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(Spectrum.secondary)
                if let expiresAt {
                    countdownText(until: expiresAt)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(Spectrum.Space.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Spectrum.Radius.lg, style: .continuous)
                .strokeBorder(Spectrum.separator, lineWidth: 0.5)
        )
        .accessibilityIdentifier("raven.pairing.state.working")
    }

    private func comparingBody(words: [String], expiresAt: Date) -> some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.md) {
            Text("Check that these four words match Raven exactly:")
                .font(.callout)
                .foregroundStyle(Spectrum.secondary)

            LazyVGrid(columns: [GridItem(.flexible(), spacing: Spectrum.Space.sm), GridItem(.flexible(), spacing: Spectrum.Space.sm)],
                      spacing: Spectrum.Space.sm) {
                ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                    HStack(spacing: 6) {
                        Text("\(index + 1)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Spectrum.tertiary)
                        Text(word)
                            .font(.system(size: 15, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Spectrum.text)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, Spectrum.Space.md)
                    .padding(.vertical, 10)
                    .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous)
                            .strokeBorder(Spectrum.separator, lineWidth: 0.5)
                    )
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Verification words: \(words.joined(separator: ", "))")
            .accessibilityIdentifier("raven.pairing.words")

            countdownText(until: expiresAt)
        }
        .accessibilityIdentifier("raven.pairing.state.comparing")
    }

    private var linkedBody: some View {
        HStack(spacing: Spectrum.Space.md) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 24))
                .foregroundStyle(Spectrum.success)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Raven is linked")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Spectrum.text)
                Text("Raven now appears directly under New chat in your sidebar.")
                    .font(.callout)
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(Spectrum.Space.lg)
        .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Spectrum.Radius.lg, style: .continuous)
                .strokeBorder(Spectrum.separator, lineWidth: 0.5)
        )
        .accessibilityIdentifier("raven.pairing.state.linked")
    }

    private func failedBody(failure: NativeRavenController.PairingFailure) -> some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.md) {
            HStack(alignment: .top, spacing: Spectrum.Space.md) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Spectrum.warning)
                    .accessibilityHidden(true)
                Text(failure.message)
                    .font(.callout)
                    .foregroundStyle(Spectrum.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Spectrum.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.lg, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Spectrum.Radius.lg, style: .continuous)
                    .strokeBorder(Spectrum.separator, lineWidth: 0.5)
            )
            .fusionErrorShake(trigger: errorShakeCount)
        }
        .accessibilityIdentifier("raven.pairing.state.failed")
    }

    private var footer: some View {
        HStack(spacing: Spectrum.Space.sm) {
            if case .comparing = controller.pairingState {
                Button("They don't match") {
                    controller.confirmWords(matches: false)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("raven.pairing.wordsMismatch")
            }

            Spacer()

            switch controller.pairingState {
            case .linked:
                Button("Done") { close() }
                    .buttonStyle(.fusionProminent)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("raven.pairing.done")
            case .comparing:
                Button("Cancel", role: .cancel) {
                    controller.cancelPairing()
                    close()
                }
                .accessibilityIdentifier("raven.pairing.cancel")
                Button("Words match") {
                    controller.confirmWords(matches: true)
                }
                .buttonStyle(.fusionProminent)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("raven.pairing.wordsMatch")
            case .failed:
                Button("Cancel", role: .cancel) {
                    controller.cancelPairing()
                    close()
                }
                .accessibilityIdentifier("raven.pairing.cancel")
                Button("Start again") {
                    controller.startAgain()
                }
                .buttonStyle(.fusionProminent)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("raven.pairing.startAgain")
            default:
                Button("Cancel", role: .cancel) {
                    controller.cancelPairing()
                    close()
                }
                .accessibilityIdentifier("raven.pairing.cancel")
            }
        }
    }

    private func countdownText(until deadline: Date) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = max(0, Int(deadline.timeIntervalSince(context.date).rounded(.up)))
            let minutes = remaining / 60
            let seconds = remaining % 60
            Text(remaining > 0 ? String(format: "Expires in %d:%02d", minutes, seconds) : "Offer expired")
                .font(.caption.monospacedDigit())
                .foregroundStyle(remaining <= 30 ? Spectrum.warning : Spectrum.tertiary)
        }
    }

    private func submitCode(offers: [NativeDeviceLinkOffer]) {
        guard NativeRavenControllerCrypto.normalizedCode(codeInput) != nil else { return }
        let target = selectedOfferID ?? (offers.count == 1 ? offers.first?.linkID : nil)
        controller.submitCode(codeInput, offerID: target)
    }

    private func submitQR() {
        let trimmed = qrInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        controller.submitQRText(trimmed)
    }

    private func close() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }
}
