import SwiftUI

struct NativeContainerWorkspaceSheet: View {
    let workspace: WorkspaceStore
    let paneID: UUID

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = NativeContainerWorkspaceStore.shared
    @State private var selection: UUID?
    @State private var kind = NativeContainerWorkspace.Kind.docker
    @State private var contexts: [String] = []
    @State private var containers: [String] = []
    @State private var context = ""
    @State private var namespace = "default"
    @State private var pod = ""
    @State private var container = ""
    @State private var root = ""
    @State private var task: Task<Void, Never>?
    @State private var notice: String?
    @State private var removing: NativeContainerWorkspaceStore.Entry?
    @State private var confirmRemoval = false

    private let transport = NativeContainerTransport()

    private var selected: NativeContainerWorkspaceStore.Entry? {
        store.entries.first { $0.id == selection }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Container Workspaces").font(.headline)
                Spacer()
                Button("Done") { dismiss() }
            }
            Picker("Saved workspace", selection: $selection) {
                Text("Add a workspace").tag(UUID?.none)
                ForEach(store.entries) { entry in
                    Text(verbatim: entry.workspace.scopeLabel).tag(Optional(entry.id))
                }
            }
            .accessibilityIdentifier("container.workspace.selection")
            .disabled(task != nil)
            if let entry = selected {
                saved(entry)
            } else {
                enrollment.disabled(task != nil || store.loadFailed)
            }
            if store.loadFailed { Text("Saved container workspaces could not be read.").font(.callout) }
            if let notice { Text(notice).accessibilityIdentifier("container.workspace.status") }
            if let task {
                Button("Cancel Container Check") { task.cancel() }
            }
        }
        .padding(20)
        .frame(width: 540)
        .onAppear { selection = store.entries.first?.id }
        .onDisappear { task?.cancel() }
        .onChange(of: selection) { _, _ in notice = nil }
        .alert("Remove this workspace?", isPresented: $confirmRemoval, presenting: removing) { entry in
            Button("Remove Workspace", role: .destructive) {
                do { try store.remove(id: entry.id); selection = nil }
                catch { show(error) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text(verbatim: entry.workspace.scopeLabel + "\nFusion keeps local draft files.")
        }
    }

    private var enrollment: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Workspace type", selection: $kind) {
                Text("Docker container").tag(NativeContainerWorkspace.Kind.docker)
                Text("Kubernetes pod").tag(NativeContainerWorkspace.Kind.kubernetes)
            }
            .accessibilityIdentifier("container.workspace.kind")
            .onChange(of: kind) { _, _ in
                contexts = []
                containers = []
                context = ""
                container = ""
            }
            HStack {
                Picker("Context", selection: $context) {
                    Text("Choose a context").tag("")
                    ForEach(contexts, id: \.self) { Text(verbatim: $0).tag($0) }
                }
                .accessibilityIdentifier("container.workspace.context")
                .onChange(of: context) { _, _ in containers = []; container = "" }
                Button("List Contexts") {
                    let selectedKind = kind
                    begin {
                        let names = try await transport.contexts(kind: selectedKind)
                        try Task.checkCancellation()
                        contexts = names
                    }
                }
            }
            if kind == .docker {
                HStack {
                    Picker("Running container", selection: $container) {
                        Text("Choose a container").tag("")
                        ForEach(containers, id: \.self) { Text(verbatim: $0).tag($0) }
                    }
                    .accessibilityIdentifier("container.workspace.container")
                    Button("List Running Containers") {
                        let selectedContext = context
                        begin {
                            let names = try await transport.runningDockerContainers(context: selectedContext)
                            try Task.checkCancellation()
                            containers = names
                        }
                    }
                    .disabled(context.isEmpty)
                }
            } else {
                TextField("Namespace", text: $namespace).accessibilityIdentifier("container.workspace.namespace")
                TextField("Pod", text: $pod).accessibilityIdentifier("container.workspace.pod")
                TextField("Container", text: $container).accessibilityIdentifier("container.workspace.containerName")
            }
            TextField("Container folder", text: $root).accessibilityIdentifier("container.workspace.root")
            Button("Add Workspace", action: enroll)
                .disabled(context.isEmpty || container.isEmpty || !NativeSSHHelperWire.validRoot(root) ||
                          (kind == .kubernetes && (namespace.isEmpty || pod.isEmpty)))
        }
    }

    private func saved(_ entry: NativeContainerWorkspaceStore.Entry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let name = entry.architecture, let architecture = NativeSSHHelperArchitecture(rawValue: name) {
                NativeSSHHelperHostCard(container: entry.workspace, transport: transport, architecture: architecture,
                    lastFile: entry.lastFile, openedFile: { file in
                        do { try store.open(file, in: entry.id) } catch { show(error) }
                    }, busy: task != nil, isCurrent: { selected?.workspace == entry.workspace }, begin: begin)
                    .id(entry.id)
            } else {
                ProjectFileOriginLabel(.container(entry.workspace.scopeLabel), showsDetail: true)
                Button("Verify Saved Workspace") {
                    begin {
                        let pin = try await NativeSSHHelper(container: entry.workspace, transport: transport).pin()
                        try Task.checkCancellation()
                        try store.approveArchitecture(pin.architecture, for: entry.workspace)
                    }
                }
                .disabled(task != nil)
            }
            Button("Remove Workspace…") {
                removing = entry
                confirmRemoval = true
            }
            .disabled(task != nil)
        }
    }

    private func enroll() {
        let unbound = NativeContainerWorkspace(kind: kind, context: context, namespace: kind == .kubernetes ? namespace : nil,
            pod: kind == .kubernetes ? pod : nil, container: container, root: root)
        begin {
            let bound = try await transport.enroll(unbound)
            let pin = try await NativeSSHHelper(container: bound, transport: transport).pin()
            try Task.checkCancellation()
            try store.add(bound, architecture: pin.architecture)
            selection = bound.id
        }
    }

    private func begin(_ action: @escaping @MainActor () async throws -> Void) {
        guard task == nil else { return }
        notice = nil
        task = workspace.beginSSHCheck(paneID: paneID) {
            defer { task = nil }
            do { try await action() }
            catch { show(error) }
        }
        if task == nil { notice = "This terminal pane is unavailable." }
    }

    private func show(_ error: Error) {
        notice = (error as? LocalizedError)?.errorDescription ?? "Fusion could not complete this container action."
    }
}
