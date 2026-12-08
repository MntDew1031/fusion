import Darwin
import FusionCore
import SwiftUI
import UniformTypeIdentifiers

struct NativeProjectFileActionsSheet: View {
    enum Action {
        case create(directory: Bool), rename(ProjectEntry), trash(ProjectEntry), importCopy, exportCopy(ProjectEntry)

        var title: String {
            switch self {
            case .create(let directory): directory ? "New Folder" : "New File"
            case .rename: "Rename"
            case .trash: "Move to Trash"
            case .importCopy: "Import Copy"
            case .exportCopy: "Export Copy"
            }
        }

        var entry: ProjectEntry? {
            switch self {
            case .rename(let entry), .trash(let entry), .exportCopy(let entry): entry
            case .create, .importCopy: nil
            }
        }

        var success: String {
            switch self {
            case .create(let directory): directory ? "Folder created." : "File created."
            case .rename: "Item renamed."
            case .trash: "Item moved to Trash."
            case .importCopy: "Copy imported."
            case .exportCopy: "Copy exported."
            }
        }
    }

    struct Presentation: Identifiable {
        let id = UUID()
        let selection: ProjectSelectionContext
        let action: Action
    }

    @Environment(NativeProjectServices.self) private var projectServices
    @Environment(\.dismiss) private var dismiss
    let workspace: WorkspaceStore
    let presentation: Presentation
    @State private var active = true
    @State private var session: NativeProjectCheckpointSession?
    @State private var pickerVisible = false
    @State private var pickImportFolder = false
    @State private var name: String
    @State private var preview: NativeProjectCheckpointSession.FilePlan?
    @State private var work: Task<Void, Never>?
    @State private var status: String?
    @State private var completed = false

    init(workspace: WorkspaceStore, presentation: Presentation) {
        self.workspace = workspace
        self.presentation = presentation
        if case .rename(let entry) = presentation.action {
            _name = State(initialValue: String(data: entry.name.bytes, encoding: .utf8) ?? "")
        } else {
            _name = State(initialValue: "")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(action.title).font(.headline)
            ProjectFileOriginLabel(.thisMac, showsDetail: true)
            if completed {
                Text(action.success).accessibilityIdentifier("project-file-action-status")
            } else if current {
                Group {
                    if let preview {
                        Text("Review \(action.title)").font(.subheadline.weight(.semibold))
                        ScrollView {
                            Text(preview.summary).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityIdentifier("project-file-action-preview")
                        }.frame(height: 100)
                        HStack {
                            Button("Back") { self.preview = nil; status = nil }
                            Button(action.title, role: confirmationRole) {
                                guard let session else { return }
                                operate { try await apply(preview, in: session, confirmed: true) }
                            }
                        }
                    } else if session == nil {
                        Text("Choose the selected project folder to authorize this action.")
                        Text(selection.capturedRootDisplayPath ?? selection.displayName)
                            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        Button("Confirm Project Folder…") { pickerVisible = true }
                    } else {
                        actionControls
                    }
                }.disabled(work != nil)
            }
            if work != nil { ProgressView("Working…").controlSize(.small) }
            if let status {
                Text(status).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("project-file-action-status")
            }
            HStack {
                Spacer()
                Button(completed || !current ? "Done" : "Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(work != nil)
            }
        }
        .padding(20).frame(width: 470)
        .interactiveDismissDisabled(work != nil)
        .fileImporter(isPresented: $pickerVisible, allowedContentTypes: pickerTypes, allowsMultipleSelection: false) {
            result in operate { try await acceptPicker(result.get()) }
        }
        .onChange(of: workspace.projects?.selection) { _, value in
            guard value != selection else { return }
            revoke()
            if !completed { status = "The selected project changed. Open the action from the current project." }
        }
        .onDisappear { revoke() }
    }

    private var action: Action { presentation.action }
    private var selection: ProjectSelectionContext { presentation.selection }
    private var current: Bool { active && workspace.projects?.selection == selection }

    private var pickerTypes: [UTType] {
        if session != nil, case .importCopy = action { return pickImportFolder ? [.folder] : [.item] }
        return [.folder]
    }

    private var confirmationRole: ButtonRole? {
        if case .trash = action { return .destructive }
        return nil
    }

    @ViewBuilder private var actionControls: some View {
        if let entry = action.entry {
            Text(entry.id.relativePath.checkpointDisplayPath).textSelection(.enabled)
        }
        switch action {
        case .create(let directory):
            Text("Create an empty item at the top level of \(selection.displayName).")
            let label = directory ? "Folder name" : "File name"
            TextField(label, text: $name).accessibilityLabel(label)
            Button(directory ? "Create Folder" : "Create File") { prepareInput() }
                .disabled(name.isEmpty)
        case .rename:
            TextField("New name", text: $name).accessibilityLabel("New name")
            Button("Review Rename") { prepareInput() }.disabled(name.isEmpty)
        case .trash:
            Button("Review Move to Trash") { prepareInput() }
        case .importCopy:
            Text("Choose one file or folder to copy into \(selection.displayName).")
            HStack {
                Button("Choose File…") { pickImportFolder = false; pickerVisible = true }
                Button("Choose Folder…") { pickImportFolder = true; pickerVisible = true }
            }
        case .exportCopy:
            Text("Choose an external folder for a copy of the item as it exists on disk.")
            Button("Choose Export Folder…") { pickerVisible = true }
        }
    }

    private func prepareInput() {
        operate {
            switch action {
            case .create(let directory):
                let path = try ProjectRelativePath.root.appending(ProjectRawName(bytes: Data(name.utf8)))
                try await prepare(.create(path: path, directory: directory))
            case .rename(let entry):
                let path = entry.id.relativePath
                guard let parent = path.parent, let identity = entry.fileIdentity else { throw ProjectError.invalidEntry }
                let destination = try parent.appending(ProjectRawName(bytes: Data(name.utf8)))
                try await prepare(.rename(path: path, identity: identity, destination: destination))
            case .trash(let entry):
                guard let identity = entry.fileIdentity else { throw ProjectError.invalidEntry }
                try await prepare(.trash(path: entry.id.relativePath, identity: identity))
            case .importCopy, .exportCopy:
                return
            }
        }
    }

    private func acceptPicker(_ urls: [URL]) async throws {
        guard current, urls.count == 1, let url = urls.first else { throw ProjectAccessError.grantUnavailable }
        if session == nil {
            session = try NativeProjectCheckpointSession(url: url, selection: selection, store: workspace.projectCheckpoints)
            return
        }
        switch action {
        case .importCopy:
            let basename = url.withUnsafeFileSystemRepresentation { path -> Data? in
                guard let path else { return nil }
                return Data(bytes: path, count: strlen(path)).split(separator: 47).last
            }
            guard let basename else { throw ProjectError.invalidName }
            let destination = try ProjectRelativePath.root.appending(ProjectRawName(bytes: basename))
            try await prepare(.importCopy(source: url, destination: destination))
        case .exportCopy(let entry):
            guard let identity = entry.fileIdentity else { throw ProjectError.invalidEntry }
            try await prepare(.exportCopy(path: entry.id.relativePath, identity: identity, directory: url))
        case .create, .rename, .trash:
            return
        }
    }

    private func prepare(_ action: NativeProjectCheckpointSession.FileAction) async throws {
        guard current, let session else { throw ProjectAccessError.staleSelection }
        let plan = try await session.plan(action)
        guard current else { throw ProjectAccessError.staleSelection }
        if plan.needsConfirmation { preview = plan }
        else { try await apply(plan, in: session, confirmed: false) }
    }

    private func apply(_ plan: NativeProjectCheckpointSession.FilePlan,
                       in session: NativeProjectCheckpointSession, confirmed: Bool) async throws {
        guard current else { throw ProjectAccessError.staleSelection }
        let hold = plan.changesProject ? try projectServices.acquireAgentCommand(selection: selection) : nil
        defer {
            if let hold {
                hold.release()
                NativeGitSession.workingTreeChanged(root: selection.rootIdentity)
                let parent = action.entry?.id.relativePath.parent ?? .root
                Task { await refreshExplorer(parent) }
            }
        }
        try await session.apply(plan, confirmed: confirmed)
        guard current else { throw ProjectAccessError.staleSelection }
        session.fence.revoke()
        self.session = nil
        preview = nil
        completed = true
    }

    private func refreshExplorer(_ parent: ProjectRelativePath) async {
        guard let projects = workspace.projects, projects.selection == selection else { return }
        let trees = Array(projects.trees.values)
        for tree in trees {
            guard projects.selection == selection else { return }
            await tree.refresh(parent)
        }
    }

    private func operate(_ operation: @escaping @MainActor () async throws -> Void) {
        guard current, work == nil else { return }
        status = nil
        work = Task {
            defer { work = nil }
            do { try await operation() }
            catch { if current { status = message(for: error) } }
        }
    }

    private func revoke() {
        active = false
        session?.fence.revoke()
        session = nil
        preview = nil
        work?.cancel()
    }

    private func message(for error: Error) -> String? {
        switch error {
        case NativeAgentEditorMutationError.openCommandFiles:
            "Close open source tabs in all Fusion windows before changing project files. Save or export any unsaved changes first."
        case NativeAgentEditorMutationError.busy:
            "Finish the current project or editor operation, then try again."
        case ProjectAccessError.staleSelection:
            session == nil ? "Choose the folder currently open in Explorer." : "Reopen the project and try again."
        case ProjectError.invalidName, ProjectError.nameByteLimit, ProjectError.pathByteLimit, ProjectError.pathDepthLimit:
            "Enter a single valid file or folder name within the supported length."
        case NativeProjectCheckpointFiles.Failure.reservedPath:
            "This path is reserved for project or Fusion metadata. Choose a different item or name."
        case NativeProjectCheckpointFiles.Failure.unsupportedMetadata:
            "This item uses a link, file type, or metadata Fusion cannot preserve. Choose a regular file or folder."
        case NativeProjectCheckpointFiles.Failure.tooLarge:
            "This item exceeds the size or file count Fusion can process safely. Choose a smaller item."
        case NativeProjectCheckpointFiles.Failure.changed:
            "An item changed after it was selected or reviewed. Refresh the project and review the action again."
        case NativeProjectCheckpointFiles.Failure.diskFull:
            "There is not enough free space to finish this action."
        case NativeProjectCheckpointFiles.Failure.permissionDenied:
            "macOS denied access. Confirm the selected folder and check its permissions."
        case NativeProjectCheckpointFiles.Failure.publicationUnknown(let path):
            "Fusion could not verify the result. Review Project Checkpoints and recovery evidence at \(path.checkpointDisplayPath) before retrying."
        case NativeProjectCheckpointFiles.Failure.stagingPreserved(let path, let reason):
            "\(reason) The destination was kept unchanged. Fusion kept the staged folder at \(path.checkpointDisplayPath)."
        case let error as NativeProjectCheckpointSession.FileActionFailure:
            error.errorDescription
        case let error as NativeProjectCheckpointStore.Failure:
            error.errorDescription
        case is CancellationError, CocoaError.userCancelled:
            nil
        default:
            "Fusion could not finish this action. Check the selected item and folder permissions."
        }
    }
}
