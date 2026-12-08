import Darwin
import Foundation
import SwiftUI

struct NativeSSHHelperHostCard: View {
    private let host: NativeSSHHost?
    private let origin: ProjectFileOrigin
    private let container: NativeContainerWorkspace?
    private let containerClient: NativeSSHHelper?
    private let containerArchitecture: NativeSSHHelperArchitecture?
    private let lastFile: String?
    private let openedFile: (String) -> Void
    private let selectCodingProject: ((NativeSSHReviewedProject) -> Void)?
    let busy: Bool
    let isHostCurrent: () -> Bool
    let begin: (@escaping @MainActor () async throws -> Void) -> Void

    init(host: NativeSSHHost, busy: Bool, isHostCurrent: @escaping () -> Bool,
         selectCodingProject: ((NativeSSHReviewedProject) -> Void)? = nil,
         begin: @escaping (@escaping @MainActor () async throws -> Void) -> Void) {
        self.host = host
        origin = .ssh(host.name)
        container = nil
        containerClient = nil
        containerArchitecture = nil
        lastFile = nil
        openedFile = { _ in }
        self.selectCodingProject = selectCodingProject
        self.busy = busy
        self.isHostCurrent = isHostCurrent
        self.begin = begin
    }

    init(container: NativeContainerWorkspace, transport: NativeContainerTransport, architecture: NativeSSHHelperArchitecture,
         lastFile: String?, openedFile: @escaping (String) -> Void, busy: Bool, isCurrent: @escaping () -> Bool,
         begin: @escaping (@escaping @MainActor () async throws -> Void) -> Void) {
        host = nil
        self.container = container
        origin = .container(container.scopeLabel)
        containerClient = NativeSSHHelper(container: container, transport: transport)
        containerArchitecture = architecture
        self.lastFile = lastFile
        self.openedFile = openedFile
        selectCodingProject = nil
        self.busy = busy
        isHostCurrent = isCurrent
        self.begin = begin
        _root = State(initialValue: container.root)
    }

    private enum NameAction {
        case create(NativeSSHHelperWire.Entry.Kind)
        case rename(String)

        var title: String {
            switch self {
            case .create(.directory): "Create a remote folder"
            case .create: "Create a remote file"
            case .rename: "Rename a remote item"
            }
        }
    }

    @State private var status: NativeSSHHelper.Status?
    @State private var approvedPin: NativeSSHHelperPin?
    @State private var confirmUpload = false
    @State private var confirmUninstall = false
    @State private var root = ""
    @State private var approvedRoot: String?
    @State private var path = ""
    @State private var entries: [NativeSSHHelperWire.Entry] = []
    @State private var preview: String?
    @State private var editorKey: NativeSSHRemoteDraftStore.Key?
    @State private var trashEntries: [NativeSSHHelperWire.TrashEntry]?
    @State private var checkpointScope: UUID?
    @State private var referencedTrashIDs: Set<String> = []
    @State private var notice: String?

    @State private var names: NameAction = .create(.file)
    @State private var enteredName = ""
    @State private var showName = false
    @State private var pendingTrash: String?
    @State private var confirmTrash = false
    @State private var pendingEmptyIDs: [String] = []
    @State private var confirmEmpty = false

    private var canWrite: Bool { status == .installed && approvedPin != nil }
    private var needsReinstall: Bool { status == .mismatch || status == .updateRequired }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if checkpointScope == nil && editorKey == nil {
                    ProjectFileOriginLabel(origin, showsDetail: true)
                }
                if let container {
                    Text(verbatim: container.root).font(.caption)
                    Button("Verify Image and Browse") { browse(root: container.root, path: "") }
                        .accessibilityIdentifier("container.workspace.browse")
                    if let lastFile {
                        Button("Open Last File") { openLastFile(lastFile, workspace: container) }
                            .accessibilityIdentifier("container.workspace.reopen")
                    }
                } else {
                    sshControls
                }
                if let approvedRoot {
                    if let scope = checkpointScope, let pin = approvedPin, canWrite {
                        NativeSSHCheckpointPanel(origin: origin, scopeLabel: scopeLabel, root: approvedRoot, helper: helper, pin: pin,
                            referencedTrashIDs: referencedTrashIDs,
                            isCurrent: {
                                checkpointScope == scope && approvedPin == pin && scopeIsCurrent(approvedRoot)
                            },
                            begin: begin, blocked: handleHelperError, close: { closeCheckpoints(approvedRoot) })
                            .id(scope)
                    } else if let editorKey, let pin = approvedPin, canWrite || container != nil {
                        NativeSSHRemoteEditor(key: editorKey, origin: origin, helper: helper, pin: pin, busy: busy,
                            begin: begin, close: { self.editorKey = nil; refresh(approvedRoot) }, blocked: handleHelperError)
                            .id(editorKey.filename)
                    } else if let trashEntries, canWrite {
                        trash(root: approvedRoot, items: trashEntries)
                    } else if status != .mismatch {
                        explorer(root: approvedRoot)
                    }
                }
                if let notice {
                    Text(notice).font(.caption).accessibilityIdentifier("ssh.helper.notice")
                }
            }
            .disabled(busy)
        }
        .onDisappear { checkpointScope = nil }
        .alert("Upload Fusion helper?", isPresented: $confirmUpload) {
            Button(needsReinstall ? "Reinstall Helper" : "Install Helper") { upload() }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let host, let pin = approvedPin {
                Text(verbatim: "\(host.name) · Linux \(pin.architecture.rawValue)\n\(pin.destination)\n\(pin.bytes) bytes\nSHA256: \(pin.digest)")
            }
        }
        .confirmationDialog("Uninstall this Fusion helper version?", isPresented: $confirmUninstall,
                            titleVisibility: .visible) {
            Button("Uninstall Helper", role: .destructive, action: uninstall)
            Button("Cancel", role: .cancel) {}
        } message: {
            if let pin = approvedPin { Text(verbatim: pin.destination) }
        }
        .alert(names.title, isPresented: $showName) {
            TextField("Name", text: $enteredName)
            Button("Continue", action: applyName).disabled(!usableName)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: "\(origin.title)\n\(origin.detail)")
        }
        .confirmationDialog("Move this item to remote Trash?", isPresented: $confirmTrash,
                            titleVisibility: .visible) {
            Button("Move to Trash", role: .destructive, action: moveToTrash)
            Button("Cancel", role: .cancel) {}
        } message: {
            if let pendingTrash { Text(verbatim: pendingTrash) }
        }
        .alert("Permanently delete \(pendingEmptyIDs.count) remote Trash items?", isPresented: $confirmEmpty) {
            Button("Empty Trash", role: .destructive, action: emptyTrash)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Fusion permanently removes only these reviewed Trash items. This cannot be undone.")
        }
    }

    @ViewBuilder
    private var sshControls: some View {
        Text(status == .installed ? "Fusion helper: installed v\(approvedPin?.releaseVersion ?? NativeSSHHelperPin.version)" :
            status?.label ?? "Fusion helper: status unchecked")
            .accessibilityIdentifier("ssh.helper.status")
        Text("Trusted remote user mode. A process running as this SSH user can bypass helper verification.")
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        helperControls
        if !canWrite {
            Text("Remote editing and checkpoints require a verified Fusion helper.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if status != .mismatch {
            if !canWrite {
                Text("Read-only SFTP checks paths before access. A server-side rename or symbolic link change can race those checks.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextField("Remote folder path", text: $root)
                .accessibilityIdentifier("ssh.helper.root")
                .onChange(of: Data(root.utf8)) { _, _ in clearBrowse() }
            Button(canWrite ? "Approve Folder and Browse" : "Approve Folder and Browse via SFTP") {
                browse(root: root, path: "")
            }
            .disabled(!NativeSSHHelperWire.validRoot(root))
        }
    }

    private var helperControls: some View {
        HStack {
            Button("Check Helper Status", action: check)
            if !canWrite || approvedPin?.supportsGroupedEdits == false {
                Button(needsReinstall || canWrite ? "Reinstall Helper…" : "Install Helper…", action: prepareUpload)
            }
            if status == .installed || status == .mismatch {
                Button("Uninstall Helper…") { confirmUninstall = true }
            }
        }
    }

    private func explorer(root: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: path.isEmpty ? root : root + "/" + path)
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !path.isEmpty {
                    Button("Parent Folder") {
                        browse(root: root, path: path.split(separator: "/").dropLast().joined(separator: "/"))
                    }
                }
                Button("Refresh") { refresh(root) }
            }
            if let selectCodingProject, let host, let pin = approvedPin, canWrite {
                Button("Use Folder for Coding") {
                    guard scopeIsCurrent(root) else { return }
                    selectCodingProject(.init(host: host, pin: pin, root: root))
                }
                .accessibilityIdentifier("ssh.helper.useForCoding")
                if !pin.supportsGroupedEdits {
                    Text("Grouped apply needs remote helper 1.5").font(.caption)
                }
            }
            if canWrite {
                HStack {
                    Button("New File…") { enterName(.create(.file)) }
                    Button("New Folder…") { enterName(.create(.directory)) }
                    Button("Trash") { openTrash(root) }
                    openCheckpointsButton(root)
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if entries.isEmpty { Text("Folder is empty.") }
                    ForEach(entries) { entry in
                        entryRow(entry, root: root)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 125)
            .accessibilityIdentifier("ssh.helper.entries")
            if let preview { previewText(preview) }
        }
    }

    private func entryRow(_ entry: NativeSSHHelperWire.Entry, root: String) -> some View {
        HStack {
            switch entry.kind {
            case .directory:
                Button { browse(root: root, path: child(entry.name)) } label: { Text(verbatim: entry.name) }
            case .file:
                Button { openFile(root: root, path: child(entry.name)) } label: { Text(verbatim: entry.name) }
            case .symlink:
                Text(verbatim: entry.name + " (symbolic link)").foregroundStyle(.secondary)
            case .other:
                Text(verbatim: entry.name + " (unsupported type)").foregroundStyle(.secondary)
            }
            if canWrite && (entry.kind == .file || entry.kind == .directory) {
                Spacer()
                Menu("Actions for \(entry.name)") {
                    Button("Rename…") { enterName(.rename(child(entry.name)), value: entry.name) }
                    Button("Move to Trash…") {
                        pendingTrash = child(entry.name)
                        confirmTrash = true
                    }
                }
                .fixedSize()
            }
        }
    }

    private func trash(root: String, items: [NativeSSHHelperWire.TrashEntry]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Remote Trash").font(.headline).accessibilityIdentifier("ssh.trash.heading")
                Spacer()
                Button("Back to Files") { browse(root: root, path: path) }
                openCheckpointsButton(root)
                Button("Empty Trash…") {
                    pendingEmptyIDs = items.map(\.id)
                    confirmEmpty = true
                }
                .disabled(items.isEmpty)
            }
            Text("\(items.count) items").accessibilityIdentifier("ssh.trash.count")
            if !referencedTrashIDs.isEmpty {
                Text("Open Checkpoints to review the records protecting these Trash items.")
                    .font(.caption)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 7) {
                    ForEach(items, id: \.id) { item in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(verbatim: item.path)
                                Text(verbatim: "\(item.reason.capitalized) · \(item.id)")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if item.kind == .file {
                                Button("Open Preserved File") { readTrash(root: root, id: item.id) }
                            }
                            Button("Restore") { restore(root: root, id: item.id) }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 138)
            if let preview { previewText(preview) }
        }
    }

    private func previewText(_ preview: String) -> some View {
        ScrollView {
            Text(verbatim: preview).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 88)
        .accessibilityIdentifier("ssh.helper.preview")
    }

    private func openCheckpointsButton(_ root: String) -> some View {
        Button("Checkpoints") {
            guard scopeIsCurrent(root) else { return }
            checkpointScope = UUID()
        }
        .accessibilityIdentifier("ssh.helper.checkpoints")
    }

    private func closeCheckpoints(_ root: String) {
        guard scopeIsCurrent(root) else { return }
        checkpointScope = nil
        if trashEntries != nil { openTrash(root) } else { refresh(root) }
    }

    private func scopeIsCurrent(_ root: String) -> Bool {
        isHostCurrent() && canWrite && approvedRoot?.utf8.elementsEqual(root.utf8) == true &&
            self.root.utf8.elementsEqual(root.utf8)
    }

    private func requireScope(_ root: String, pin: NativeSSHHelperPin) throws {
        try Task.checkCancellation()
        guard scopeIsCurrent(root), approvedPin == pin else { throw CancellationError() }
    }

    private var scopeLabel: String {
        if let host { return "\(host.name) · \(host.user)@\(host.hostname):\(host.port)" }
        if let container { return container.scopeLabel }
        return "Remote workspace"
    }

    private var helper: NativeSSHHelper {
        if let containerClient { return containerClient }
        // The initializers admit exactly one transport.
        guard let host else { preconditionFailure("Missing remote transport") }
        let socket = if case .agent = host.authentication {
            getenv("SSH_AUTH_SOCK").flatMap { String(validatingCString: $0) }
        } else { Optional<String>.none }
        return NativeSSHHelper(host: host, agentSocket: socket)
    }

    private func openLastFile(_ file: String, workspace: NativeContainerWorkspace) {
        guard isHostCurrent(), let containerArchitecture else { return }
        do {
            let pin = try NativeSSHHelperRelease().pin(for: containerArchitecture)
            let key = try NativeSSHRemoteDraftStore.Key(hostID: workspace.id, root: workspace.root, path: file)
            approvedRoot = workspace.root
            approvedPin = pin
            editorKey = key
            checkpointScope = nil
            trashEntries = nil
        } catch { notice = (error as? LocalizedError)?.errorDescription ?? "The saved file is unavailable." }
    }

    private var usableName: Bool {
        NativeSSHHelperWire.validComponent(enteredName) && !enteredName.hasPrefix(".fusion-")
    }

    private func child(_ name: String) -> String { path.isEmpty ? name : path + "/" + name }

    private func check() {
        begin {
            let pin = try await helper.pin()
            let observed = try await helper.status(pin: pin)
            try Task.checkCancellation()
            if observed == .updateRequired {
                let previous = try NativeSSHHelperPin.previous(for: pin.architecture)
                if try await helper.status(pin: previous) == .installed {
                    try Task.checkCancellation()
                    apply(.installed, pin: previous)
                    return
                }
            }
            apply(observed, pin: pin)
        }
    }

    private func apply(_ observed: NativeSSHHelper.Status, pin: NativeSSHHelperPin) {
        if approvedPin != pin { checkpointScope = nil }
        status = observed
        approvedPin = pin
        if observed != .installed { clearBrowse() }
    }

    private func prepareUpload() {
        begin {
            let pin = try await helper.pin()
            let observed = try await helper.status(pin: pin)
            try Task.checkCancellation()
            apply(observed, pin: pin)
            confirmUpload = observed != .installed
        }
    }

    private func upload() {
        guard let pin = approvedPin, let status, status != .installed else { return }
        begin {
            try await helper.install(pin: pin, replacing: status == .mismatch)
            try Task.checkCancellation()
            apply(.installed, pin: pin)
        }
    }

    private func uninstall() {
        guard let pin = approvedPin else { return }
        begin {
            let observed = try await helper.uninstall(pin: pin)
            try Task.checkCancellation()
            apply(observed, pin: pin)
        }
    }

    private func refresh(_ root: String) { browse(root: root, path: path) }

    private func browse(root: String, path: String) {
        guard status != .mismatch, isHostCurrent(), self.root.utf8.elementsEqual(root.utf8) else { return }
        let pin = approvedPin
        begin {
            do {
                try Task.checkCancellation()
                guard isHostCurrent(), self.root.utf8.elementsEqual(root.utf8) else { throw CancellationError() }
                let result: NativeSSHHelperWire.List
                if let containerArchitecture, container != nil {
                    let localPin = try NativeSSHHelperRelease().pin(for: containerArchitecture)
                    result = try await helper.list(pin: localPin, root: root, path: path)
                    try Task.checkCancellation()
                    guard isHostCurrent(), self.root.utf8.elementsEqual(root.utf8) else { throw CancellationError() }
                    apply(.installed, pin: localPin)
                } else if canWrite, let pin {
                    if path.isEmpty, pin.supportsGroupedEdits {
                        do {
                            let recovered = try await helper.recoverTransactions(pin: pin, root: root)
                            if recovered.contains(where: { $0.state == .uncertain }) {
                                notice = "A grouped apply needs recovery. File changes are blocked until its state is resolved."
                            } else if !recovered.isEmpty {
                                let rolledBack = recovered.filter { $0.state == .rolledBack }.count
                                let committed = recovered.filter { $0.state == .committed && $0.undoAvailable }.count
                                let undone = recovered.filter { $0.state == .undone }.count
                                notice = "Grouped changes: \(committed) applied, \(rolledBack) rolled back, \(undone) undone."
                            }
                        } catch NativeSSHHelperError.uncertain {
                            notice = "A remote apply needs recovery. Read-only browsing remains available."
                        }
                    }
                    result = try await helper.list(pin: pin, root: root, path: path)
                } else if let host {
                    result = try await NativeSSHSFTPReadOnly(host: host, agentSocket: helper.agentSocket)
                        .list(root: root, path: path, cursor: nil)
                } else { throw NativeSSHHelperError.invalidRoot }
                try Task.checkCancellation()
                guard isHostCurrent(), self.root.utf8.elementsEqual(root.utf8) else { throw CancellationError() }
                approvedRoot = root
                self.path = path
                entries = result.entries
                preview = nil
                trashEntries = nil
                editorKey = nil
                checkpointScope = nil
            } catch {
                try Task.checkCancellation()
                guard isHostCurrent(), self.root.utf8.elementsEqual(root.utf8) else { throw CancellationError() }
                handleHelperError(error)
                throw error
            }
        }
    }

    private func openFile(root: String, path: String) {
        if canWrite, let ownerID = host?.id ?? container?.id {
            do {
                editorKey = try NativeSSHRemoteDraftStore.Key(hostID: ownerID, root: root, path: path)
                openedFile(path)
            } catch { notice = error.localizedDescription }
        } else if let host, status != .mismatch {
            begin {
                let result = try await NativeSSHSFTPReadOnly(host: host, agentSocket: helper.agentSocket)
                    .read(root: root, path: path)
                try Task.checkCancellation()
                preview = String(data: result.data, encoding: .utf8) ?? "This file is not UTF-8 text."
            }
        }
    }

    private func enterName(_ action: NameAction, value: String = "") {
        names = action
        enteredName = value
        showName = true
    }

    private func applyName() {
        guard usableName, let root = approvedRoot else { return }
        let destination = child(enteredName)
        let action = names
        mutate(root) { pin in
            switch action {
            case .create(let kind):
                try await helper.create(pin: pin, root: root, path: destination, kind: kind)
                return "Created \(destination)."
            case .rename(let source):
                try await helper.rename(pin: pin, root: root, path: source, destination: destination)
                return "Renamed to \(destination)."
            }
        }
    }

    private func moveToTrash() {
        guard let root = approvedRoot, let pendingTrash else { return }
        self.pendingTrash = nil
        mutate(root) { pin in
            _ = try await helper.moveToTrash(pin: pin, root: root, path: pendingTrash)
            return "Moved \(pendingTrash) to remote Trash."
        }
    }

    private func restore(root: String, id: String) {
        mutate(root, trashIDs: [id]) { pin in
            try await helper.restore(pin: pin, root: root, id: id)
            return "Restored item from remote Trash."
        }
    }

    private func emptyTrash() {
        let ids = pendingEmptyIDs
        guard let root = approvedRoot, scopeIsCurrent(root), !ids.isEmpty else { return }
        mutate(root, trashIDs: ids) { pin in
            let count = try await helper.emptyTrash(pin: pin, root: root, ids: ids)
            return "Permanently deleted \(count) remote Trash items."
        }
    }

    private func mutate(_ root: String, trashIDs: [String] = [],
                        operation: @escaping (NativeSSHHelperPin) async throws -> String) {
        guard scopeIsCurrent(root), let pin = approvedPin else { return }
        let folder = path
        begin {
            do {
                try requireScope(root, pin: pin)
                let message = try await operation(pin)
                try requireScope(root, pin: pin)
                notice = message
                preview = nil
                if !trashIDs.isEmpty {
                    referencedTrashIDs.subtract(trashIDs)
                    let fresh = try await helper.trash(pin: pin, root: root)
                    try requireScope(root, pin: pin)
                    trashEntries = fresh
                } else {
                    let fresh = try await helper.list(pin: pin, root: root, path: folder)
                    try requireScope(root, pin: pin)
                    entries = fresh.entries
                }
            } catch {
                try requireScope(root, pin: pin)
                if error as? NativeSSHHelperError == .checkpointReferenced {
                    referencedTrashIDs = Set(trashIDs)
                }
                handleHelperError(error)
                throw error
            }
        }
    }

    private func openTrash(_ root: String) {
        guard scopeIsCurrent(root), let pin = approvedPin else { return }
        begin {
            do {
                try requireScope(root, pin: pin)
                let result = try await helper.trash(pin: pin, root: root)
                try requireScope(root, pin: pin)
                trashEntries = result
                editorKey = nil
                preview = nil
            } catch {
                try requireScope(root, pin: pin)
                handleHelperError(error)
                throw error
            }
        }
    }

    private func readTrash(root: String, id: String) {
        guard canWrite, let pin = approvedPin else { return }
        begin {
            do {
                let result = try await helper.readRecovery(pin: pin, root: root, id: id)
                try Task.checkCancellation()
                preview = String(data: result.data, encoding: .utf8) ?? "This preserved file is not UTF-8 text."
            } catch { handleHelperError(error); throw error }
        }
    }

    private func handleHelperError(_ error: Error) {
        guard let failure = error as? NativeSSHHelperError else { return }
        if failure == .mismatch { status = .mismatch }
        if failure == .missing || failure == .updateRequired { status = nil }
        if !canWrite { checkpointScope = nil }
    }

    private func clearBrowse() {
        approvedRoot = nil
        path = ""
        entries = []
        preview = nil
        editorKey = nil
        trashEntries = nil
        checkpointScope = nil
        referencedTrashIDs = []
        pendingEmptyIDs = []
        confirmEmpty = false
        notice = nil
    }
}
