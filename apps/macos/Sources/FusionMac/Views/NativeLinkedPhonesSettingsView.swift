import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

struct NativeLinkedPhonesSettingsView: View {
    private static let fullAccessDescription = "Full computer access (elevated risk). Phones can use it only when you choose it here."

    let host: NativeDeviceLinkHost
    var canEnableLinking = true
    var canOpenFolder = false
    var onOpenFolder: (() -> Void)? = nil
    @State private var showsPairing = false
    @State private var pairingCompleted = false
    @State private var showsFullAccessConfirmation = false

    var body: some View {
        Group {
            Section("Linked phones") {
                Toggle("Allow linked phones", isOn: Binding(get: { host.isEnabled }, set: { host.setEnabled($0) }))
                    .disabled(host.isEnabling || !canEnableLinking)
                    .accessibilityIdentifier("settings.linkedPhones.allow")
                if host.isEnabling {
                    ProgressView("Requesting consent…")
                        .controlSize(.small)
                } else if host.needsLinkConsent {
                    Button("Reconnect linked phones") { host.setEnabled(true) }
                        .accessibilityIdentifier("settings.linkedPhones.reconnect")
                }
                if let message = host.statusMessage {
                    Text(message)
                        .foregroundStyle(Spectrum.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings.linkedPhones.status")
                }
                Button("Link a phone…", systemImage: "iphone") {
                    pairingCompleted = false
                    host.beginPairing()
                    showsPairing = true
                }
                .disabled(!host.isEnabled || !canEnableLinking)
                .accessibilityIdentifier("settings.linkedPhones.pair")
            }
            .sheet(isPresented: $showsPairing, onDismiss: {
                if !pairingCompleted { host.cancelPairing() }
            }) {
                NativeLinkedPhonePairingSheet(host: host)
            }
            .onChange(of: host.isEnabled) { _, enabled in
                if !enabled { showsPairing = false }
            }
            .onChange(of: host.phones.map(\.id)) { prior, current in
                if showsPairing && current.contains(where: { !prior.contains($0) }) {
                    pairingCompleted = true
                    showsPairing = false
                }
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
                    Button("Open folder…", systemImage: "folder.badge.plus") {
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
            }

            Section("Phones linked to this Mac") {
                if host.phones.isEmpty {
                    Text("No phones linked.")
                        .foregroundStyle(Spectrum.secondary)
                }
                ForEach(host.phones, id: \.id) { phone in
                    NativeLinkedPhoneRow(name: phone.name, linkedAt: phone.linkedAt, status: phone.status,
                        onRename: { host.renamePhone(phone.id, name: $0) },
                        onUnlink: { host.unlink(phone.id) })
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

private struct NativeLinkedPhoneRow: View {
    let name: String
    let linkedAt: Date
    let status: String?
    let onRename: (String) -> Void
    let onUnlink: () -> Void
    @State private var editingName: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
            HStack(spacing: Spectrum.Space.sm) {
                Label(name, systemImage: "iphone")
                    .lineLimit(1)
                Spacer(minLength: Spectrum.Space.sm)
                Button("Rename…") { editingName = name }
                    .accessibilityLabel("Rename \(name)")
                Button("Unlink", role: .destructive, action: onUnlink)
                    .accessibilityLabel("Unlink \(name)")
            }
            LabeledContent("Date linked") {
                Text(linkedAt, format: .dateTime.day().month(.abbreviated).year())
            }
            .font(.caption)
            .foregroundStyle(Spectrum.secondary)

            if let status {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(Spectrum.secondary)
            }

            if let editingName {
                HStack(spacing: Spectrum.Space.sm) {
                    TextField("Name on this Mac", text: Binding(get: { self.editingName ?? "" },
                                                               set: { self.editingName = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { saveName() }
                    Button("Cancel") { self.editingName = nil }
                    Button("Save") { saveName() }
                        .disabled(editingName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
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
    @Environment(\.dismiss) private var dismiss
    @State private var confirmedOffer: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.lg) {
            Text("Link a phone")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            if let offer = host.pairing {
                if offer.isLockedOut {
                    Label("Too many failed attempts.", systemImage: "lock.shield")
                        .foregroundStyle(Spectrum.warning)
                    Button("Restart pairing") { host.beginPairing() }
                        .accessibilityIdentifier("settings.linkedPhones.restart")
                } else if offer.words.count == 4 {
                    NativeLinkedPhoneCheckWordsView(words: offer.words, isConfirmed: confirmedOffer == offer.id,
                        onMatch: {
                            confirmedOffer = offer.id
                            host.confirmWords(true)
                        },
                        onMismatch: { host.confirmWords(false) }, expiresAt: offer.expiresAt)
                } else {
                    NativeLinkedPhonePairingOfferView(qrImage: Self.renderQR(offer.qrPayload),
                        code: offer.code, offerSuffix: String(offer.id.suffix(6)), expiresAt: offer.expiresAt)
                }
            } else {
                ProgressView("Preparing an offer…")
            }
            if let message = host.statusMessage {
                Text(message)
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(Spectrum.Space.xl)
        .frame(width: 440)
        .accessibilityIdentifier("settings.linkedPhones.pairingSheet")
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
    let code: String?
    let offerSuffix: String
    let expiresAt: Date?

    var body: some View {
        if let expiresAt {
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                if timeline.date < expiresAt {
                    VStack(alignment: .leading, spacing: Spectrum.Space.md) {
                        offerContent
                        NativeLinkedPhoneCountdown(remaining: expiresAt.timeIntervalSince(timeline.date))
                    }
                } else {
                    Text("This offer expired. Waiting for a new one…")
                        .foregroundStyle(Spectrum.secondary)
                }
            }
        } else {
            offerContent
        }
    }

    private var offerContent: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.md) {
            if let qrImage {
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
                    .accessibilityLabel("Phone pairing QR code")
                    .accessibilityIdentifier("settings.linkedPhones.qr")
            } else if code != nil {
                Label("Scan code unavailable", systemImage: "qrcode")
                    .foregroundStyle(Spectrum.secondary)
            } else {
                ProgressView("Waiting for your phone…")
                    .controlSize(.small)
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
                    Text("These words expired. Waiting for a new offer…")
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
                    .buttonStyle(.borderedProminent)
                    .disabled(isConfirmed)
                    .accessibilityIdentifier("settings.linkedPhones.wordsMatch")
            }
        }
    }
}
