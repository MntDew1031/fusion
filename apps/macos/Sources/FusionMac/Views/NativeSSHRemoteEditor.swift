import Foundation
import SwiftUI

struct NativeSSHRemoteEditor: View {
    let key: NativeSSHRemoteDraftStore.Key
    let origin: ProjectFileOrigin
    let helper: NativeSSHHelper
    let pin: NativeSSHHelperPin
    let busy: Bool
    let begin: (@escaping @MainActor () async throws -> Void) -> Void
    let close: () -> Void
    let blocked: (Error) -> Void

    private struct FileVersion {
        let text: String
        let token: String

        init(_ read: NativeSSHHelperWire.Read) throws {
            guard let token = read.revision, let text = String(data: read.data, encoding: .utf8),
                  !text.utf8.contains(0) else { throw NativeSSHRemoteDraftStore.Failure.invalid }
            self.text = text
            self.token = token
        }

        init(text: String, token: String) { self.text = text; self.token = token }
    }

    private let drafts = NativeSSHRemoteDraftStore()
    @State private var text = ""
    @State private var original: FileVersion?
    @State private var draft: NativeSSHRemoteDraftStore.Draft?
    @State private var conflict: FileVersion?
    @State private var notice: String?
    @State private var recoveryID: String?
    @State private var recoveryText: String?
    @State private var confirmOverwrite = false
    @State private var confirmDiscard = false
    @State private var showSaveAs = false
    @State private var newName = ""
    @State private var ready = false
    @State private var gitConflict = false
    @State private var selectedConflict = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(verbatim: key.path).font(.headline).accessibilityIdentifier("ssh.editor.path")
                Spacer()
                Button("Close Editor", action: close)
            }
            ProjectFileOriginLabel(origin, showsDetail: true)
            if ready {
                TextEditor(text: Binding(get: { text }, set: edit))
                    .font(.system(.body, design: .monospaced))
                    .frame(height: 138)
                    .accessibilityLabel("Remote file text")
                    .accessibilityIdentifier("ssh.editor.text")
                if gitConflict { conflictChoices }
                HStack {
                    Button("Save") { save() }.disabled(draft == nil || conflict != nil)
                    Button("Save as a New File…") { showSaveAs = true }.disabled(draft == nil)
                    Button("Discard Draft…") { confirmDiscard = true }.disabled(draft == nil)
                    if gitConflict {
                        Button("Mark Resolved", action: markResolved)
                            .disabled(draft != nil || conflict != nil || original == nil || NativeGitConflictDocument.hasMarkers(text))
                            .accessibilityIdentifier("ssh.editor.markResolved")
                    }
                }
            } else {
                Button("Read File", action: open)
            }
            if let conflict {
                Text("Remote file changed").font(.headline).accessibilityIdentifier("ssh.editor.conflict")
                Text("Your local draft is above. The verified remote version is below.")
                    .font(.caption).foregroundStyle(.secondary)
                textPreview(conflict.text, label: "Remote version")
                HStack {
                    Button("Keep Mine…") { confirmOverwrite = true }
                    Button("Take Theirs…") { confirmDiscard = true }
                }
            }
            if let notice {
                Text(notice).font(.caption).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("ssh.editor.notice")
            }
            if let recoveryID {
                Button("Open Preserved Version") { openRecovery(recoveryID) }
                    .accessibilityIdentifier("ssh.editor.openRecovery")
            }
            if let recoveryText { textPreview(recoveryText, label: "Preserved version") }
        }
        .disabled(busy)
        .onAppear(perform: open)
        .alert("Keep your draft and replace the remote version?", isPresented: $confirmOverwrite) {
            Button("Keep Mine", role: .destructive) {
                if let conflict { save(overwrite: conflict.token) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Fusion checks that the displayed remote version is still current and preserves the previous inode in Trash.")
        }
        .alert(conflict == nil ? "Discard the local draft?" : "Take the displayed remote version?",
               isPresented: $confirmDiscard) {
            Button(conflict == nil ? "Discard Draft" : "Take Theirs", role: .destructive, action: discard)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes only your private draft for this file.")
        }
        .alert("Save as a new file", isPresented: $showSaveAs) {
            TextField("New filename", text: $newName)
            Button("Save New File", action: saveAs).disabled(!NativeSSHHelperWire.validComponent(newName))
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The new file is created in the current folder. Existing files are kept.")
        }
    }

    private func textPreview(_ value: String, label: String) -> some View {
        ScrollView {
            Text(verbatim: value).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 68)
        .accessibilityLabel(label)
    }

    @ViewBuilder private var conflictChoices: some View {
        if let document = NativeGitConflictDocument(text) {
            let index = min(selectedConflict, document.regions.count - 1)
            let region = document.regions[index]
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Merge conflict \(index + 1) of \(document.regions.count)").font(.caption.weight(.semibold))
                    Spacer()
                    Button("Previous") { selectedConflict = max(0, index - 1) }.disabled(index == 0)
                    Button("Next") { selectedConflict = min(document.regions.count - 1, index + 1) }
                        .disabled(index + 1 == document.regions.count)
                }
                HStack(alignment: .top, spacing: 8) {
                    conflictRegion("Ours", lines: region.ours)
                    conflictRegion("Theirs", lines: region.theirs)
                }
                HStack {
                    Button("Accept Ours") { accept(.ours, document: document, index: index) }
                    Button("Accept Theirs") { accept(.theirs, document: document, index: index) }
                    Button("Accept Both") { accept(.both, document: document, index: index) }
                    Spacer()
                    Text("Save before marking resolved").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .accessibilityIdentifier("ssh.editor.gitConflict")
        } else if NativeGitConflictDocument.hasMarkers(text) {
            Text("Conflict markers are incomplete. Edit the file manually, then save before marking resolved.")
                .font(.caption)
        }
    }

    private func conflictRegion(_ title: String, lines: Range<Int>) -> some View {
        let values = text.components(separatedBy: "\n")
        return VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption.weight(.semibold))
            Text(values[lines].joined(separator: "\n"))
                .font(.system(.caption, design: .monospaced))
                .lineLimit(1...6).frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
        .padding(6).background(.quaternary).cornerRadius(4)
    }

    private func accept(_ choice: NativeGitConflictDocument.Choice,
                        document: NativeGitConflictDocument, index: Int) {
        if let replacement = document.accept(choice, region: index) { edit(replacement) }
    }

    private func open() {
        do {
            if let stored = try drafts.load(key) {
                draft = stored
                text = stored.text
                ready = true
                notice = "Local draft restored."
            }
        } catch {
            fail(error)
            return
        }
        begin {
            do {
                let remote = try await FileVersion(helper.read(pin: pin, root: key.root, path: key.path))
                try Task.checkCancellation()
                original = remote
                if let draft {
                    if draft.expected != remote.token { conflict = remote }
                } else {
                    text = remote.text
                }
                ready = true
                if case .ssh = origin {
                    gitConflict = (try? await helper.gitConflict(pin: pin, root: key.root, path: key.path)) ?? false
                }
            } catch { fail(error); throw error }
        }
    }

    private func edit(_ change: String) {
        guard !change.utf8.elementsEqual(text.utf8), let expected = draft?.expected ?? original?.token else { return }
        do {
            let updated = try drafts.save(key, expected: expected, bytes: Data(change.utf8), replacing: draft?.id)
            draft = updated
            text = change
            notice = "Local draft saved on this Mac."
        } catch { fail(error) }
    }

    private func save(overwrite: String? = nil) {
        guard let draft else { return }
        publish(draft, path: key.path, expected: overwrite ?? draft.expected, savingCopy: false)
    }

    private func markResolved() {
        guard gitConflict, draft == nil, conflict == nil, let original,
              !NativeGitConflictDocument.hasMarkers(text) else { return }
        begin {
            do {
                try await helper.gitResolve(pin: pin, root: key.root, path: key.path, expected: original.token)
                try Task.checkCancellation()
                gitConflict = false
                notice = "Marked resolved. Only this saved file was staged."
            } catch { fail(error); throw error }
        }
    }

    private func saveAs() {
        guard let draft else { return }
        let name = newName
        guard NativeSSHHelperWire.validComponent(name), !name.hasPrefix(".fusion-") else {
            notice = "Enter a new filename without path separators."
            return
        }
        newName = ""
        let parent = key.path.split(separator: "/").dropLast().joined(separator: "/")
        let destination = parent.isEmpty ? name : parent + "/" + name
        publish(draft, path: destination, expected: NativeSSHHelperWire.missingRevision, savingCopy: true)
    }

    private func publish(_ draft: NativeSSHRemoteDraftStore.Draft, path: String, expected: String, savingCopy: Bool) {
        begin {
            do {
                try drafts.requireCurrent(key, id: draft.id)
                let receipt = try await helper.write(pin: pin, root: key.root, path: path, expected: expected, data: draft.bytes)
                try Task.checkCancellation()
                recoveryID = receipt.recoveryId
                recoveryText = nil
                let message: String
                if savingCopy {
                    message = "Saved as \(path)."
                } else if receipt.outcome == .displaced, let id = receipt.recoveryId {
                    message = "Your version was saved. The concurrent version is preserved in Trash as \(id)."
                } else if let id = receipt.recoveryId {
                    message = "Saved. The previous version remains in Trash as \(id)."
                } else {
                    message = "Saved."
                }
                do { try drafts.remove(key, id: draft.id) }
                catch {
                    notice = message + " The private draft could not be cleared."
                    blocked(error)
                    return
                }
                self.draft = nil
                if savingCopy {
                    original = conflict ?? original
                    text = original?.text ?? ""
                    ready = original != nil
                } else {
                    original = FileVersion(text: draft.text, token: receipt.revision)
                }
                conflict = nil
                notice = message
            } catch let error as NativeSSHHelperError where error == .conflict && !savingCopy {
                do {
                    let remote = try await FileVersion(helper.read(pin: pin, root: key.root, path: key.path))
                    try Task.checkCancellation()
                    conflict = remote
                    notice = "The original revision changed. Your local draft is preserved."
                } catch { fail(error); throw error }
            } catch { fail(error); throw error }
        }
    }

    private func discard() {
        guard let draft else { return }
        do {
            try drafts.remove(key, id: draft.id)
            self.draft = nil
            original = conflict ?? original
            conflict = nil
            text = original?.text ?? ""
            ready = original != nil
            notice = "Local draft discarded."
        } catch { fail(error) }
    }

    private func openRecovery(_ id: String) {
        begin {
            do {
                let result = try await helper.readRecovery(pin: pin, root: key.root, id: id)
                try Task.checkCancellation()
                recoveryText = String(data: result.data, encoding: .utf8) ?? "This preserved file is not UTF-8 text."
            } catch { fail(error); throw error }
        }
    }

    private func fail(_ error: Error) {
        if let helperError = error as? NativeSSHHelperError {
            switch helperError {
            case .uncertain(let id), .checkpointUncertain(_, let id): recoveryID = id
            default: break
            }
        }
        notice = (error as? LocalizedError)?.errorDescription ?? "The remote file operation could not complete."
        blocked(error)
    }
}
