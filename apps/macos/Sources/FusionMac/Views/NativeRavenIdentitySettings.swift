import AppKit
import FusionCore
import SwiftUI
import UniformTypeIdentifiers

struct NativeRavenIdentityAvatar: View {
    var identity: NativeRavenIdentityPresentation
    let size: CGFloat

    var body: some View {
        Group {
            if let picture = identity.picture {
                Image(decorative: picture, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .clipShape(Circle())
            } else {
                RavenMark(size: size)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct NativeRavenIdentitySettings: View {
    var store: NativeAccountRavenIdentityStore
    var credential: NativeCredentialKey
    @State private var draft: String?
    @State private var draftVersion: String?
    @State private var pictureVersion: String?
    @State private var choosingPicture = false
    @State private var notice: Notice?

    private struct Notice {
        let text: String
        let isError: Bool
    }

    private var identity: NativeAccountRavenIdentity? { store.identity }
    private var display: NativeRavenIdentityPresentation { store.presentation(for: credential) }
    private var canEdit: Bool { store.isOnline && identity != nil && !store.isSaving }
    private var name: Binding<String> {
        Binding(get: { draft ?? display.name }, set: { value in
            if draft == nil { draftVersion = identity?.version }
            draft = value
            notice = nil
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
            HStack(alignment: .center, spacing: Spectrum.Space.sm) {
                NativeRavenIdentityAvatar(identity: display, size: 40)
                Text("Name").accessibilityHidden(true)
                TextField("Name", text: name)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("settings.ravenIdentity.name")
                    .disabled(!canEdit)
                Button("Save Name", action: saveName)
                    .accessibilityIdentifier("settings.ravenIdentity.save")
                    .disabled(!canEdit || draft == nil || draft == display.name)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spectrum.Space.sm) { pictureControls }
                VStack(alignment: .leading, spacing: Spectrum.Space.sm) { pictureControls }
            }
            Text("Raven’s name is sent to the model that replies, including models outside your network. An older Node may still call itself Raven.")
                .font(.caption)
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if store.isSaving {
                ProgressView("Saving Raven’s identity…").controlSize(.small)
            } else if identity == nil {
                Text("Waiting for Raven’s identity from your server.").foregroundStyle(Spectrum.secondary)
            } else if !store.isOnline {
                Text("Showing the last known identity. Reconnect to make changes.").foregroundStyle(Spectrum.secondary)
            }
            if let notice {
                NativeDismissibleNoticeStrip(identity: notice.text, onDismiss: { self.notice = nil }) {
                    Text(verbatim: notice.text)
                        .foregroundStyle(notice.isError ? Spectrum.warning : Spectrum.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityIdentifier("settings.ravenIdentity.notice")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.ravenIdentity.controls")
        .onChange(of: identity?.version) {
            if draft != nil, draftVersion != identity?.version, !store.isSaving {
                notice = .init(text: "Raven is now “\(display.isolatedName)” on another device. Your edit is still here.", isError: true)
            }
        }
        .fileImporter(isPresented: $choosingPicture, allowedContentTypes: [.png, .jpeg, .webP]) { result in
            guard let version = pictureVersion else { return }
            pictureVersion = nil
            switch result {
            case .success(let url):
                perform(success: "Picture updated.") { try await store.upload(url, expecting: version) }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError {
                    notice = .init(text: NativeRavenIdentityError.invalidPicture.localizedDescription, isError: true)
                }
            }
        }
    }

    @ViewBuilder
    private var pictureControls: some View {
        if identity?.pictureUpload == true {
            Button("Choose Picture…") {
                pictureVersion = identity?.version
                choosingPicture = true
            }
            .accessibilityIdentifier("settings.ravenIdentity.choosePicture")
            .disabled(!canEdit)
        }
        if identity?.picture != nil {
            Button("Remove Picture") { change(.removePicture, success: "Picture removed.") }
                .accessibilityIdentifier("settings.ravenIdentity.removePicture")
                .disabled(!canEdit)
        }
        if identity?.name != nil || identity?.picture != nil {
            Button("Reset to Raven") { change(.reset, success: "Raven’s default name and picture are back.", clearsDraft: true) }
                .accessibilityIdentifier("settings.ravenIdentity.reset")
                .disabled(!canEdit)
        }
    }

    private func saveName() {
        guard let draft, let current = identity?.version else { return }
        guard let normalized = NativeAccountRavenIdentity.normalizedName(draft) else {
            notice = .init(text: NativeRavenIdentityError.invalidName.localizedDescription, isError: true)
            return
        }
        if draftVersion != current {
            remindAboutNameChange()
            return
        }
        perform(success: "Name saved.", clearsDraft: true, isRename: true) {
            try await store.change(.rename(normalized), expecting: current)
        }
    }

    private func remindAboutNameChange() {
        draftVersion = identity?.version
        notice = .init(text: "Raven is now “\(display.isolatedName)” on another device. Save Name again to use your edit.", isError: true)
    }

    private func change(_ action: NativeRavenIdentityChange, success: String, clearsDraft: Bool = false) {
        guard let version = identity?.version else { return }
        perform(success: success, clearsDraft: clearsDraft) { try await store.change(action, expecting: version) }
    }

    private func perform(success: String, clearsDraft: Bool = false, isRename: Bool = false,
                         action: @escaping @MainActor () async throws -> Void) {
        notice = nil
        Task { @MainActor in
            do {
                try await action()
                if clearsDraft { draft = nil; draftVersion = nil }
                notice = .init(text: success, isError: false)
            } catch is CancellationError {
                return
            } catch NativeRavenIdentityError.changedElsewhere where isRename {
                remindAboutNameChange()
            } catch let error as NativeRavenIdentityError {
                notice = .init(text: error.localizedDescription, isError: true)
            } catch {
                notice = .init(text: "Raven’s identity couldn’t be saved. Check your connection and try again.", isError: true)
            }
        }
    }
}
