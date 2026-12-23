import FusionCore
import SwiftUI

struct NativeExtensionsSettingsView: View {
    let store: NativeExtensionsStore?
    let project: NativeChatProjectReference?
    @State private var editor: Editor?
    @State private var pendingDelete: NativeExtensionsStore.Deletion?
    @State private var activity: UUID?
    @State private var message: String?

    private enum Editor: Identifiable {
        case server(NativeMCPServer?), skill(NativeExtensionSkill?), runbook(NativeExtensionRunbook?)
        var id: String {
            switch self {
            case .server(let value): "server:" + (value?.id.uuidString ?? "new")
            case .skill(let value): "skill:" + (value?.id.uuidString ?? "new")
            case .runbook(let value): "runbook:" + (value?.id.uuidString ?? "new")
            }
        }
    }

    var body: some View {
        Form {
            Section("Skills, tools & workflows") {
                Text("Local and API chats use these MCP tools and skills. Codex and Claude manage their own MCP servers and skills.")
                    .foregroundStyle(.secondary)
                if let project { Text("Current project: \(project.displayName)") }
                else { Text("Open a project to enable extensions for it.").foregroundStyle(.secondary) }
                if let message = message ?? store?.errorMessage { Text(message).foregroundStyle(.secondary) }
            }
            NativeSettingSection("MCP servers", .mcpServers) {
                if let store {
                    ForEach(store.catalog.servers) { server in serverRow(server, store: store) }
                }
                Button("Add MCP server…") { editor = .server(nil) }.disabled(store?.isReady != true)
            }
            NativeSettingSection("Skills", .skills) {
                if let store {
                    ForEach(store.catalog.skills) { skill in
                        VStack(alignment: .leading) {
                            Text(skill.name).font(.headline)
                            Text(skill.description).foregroundStyle(.secondary)
                            if let project {
                                Toggle("Enable \(skill.name) for \(project.displayName)", isOn: Binding(
                                    get: { skill.enabledProjectKeys.contains(project.key) },
                                    set: { enabled in perform(skill.id) {
                                        var changed = skill
                                        changed.enabledProjectKeys = toggled(skill.enabledProjectKeys, key: project.key, enabled: enabled)
                                        try await store.save(changed)
                                    } }))
                            }
                            actions(name: skill.name, edit: { editor = .skill(skill) }, remove: { pendingDelete = .skill(skill) })
                        }
                    }
                }
                Button("Add skill…") { editor = .skill(nil) }.disabled(store?.isReady != true)
            }
            NativeSettingSection("Runbooks", .runbooks) {
                if let store {
                    ForEach(store.catalog.runbooks) { runbook in
                        VStack(alignment: .leading) {
                            Text(runbook.name).font(.headline)
                            Text(runbook.description).foregroundStyle(.secondary)
                            if let project {
                                Toggle("Enable \(runbook.name) for \(project.displayName)", isOn: Binding(
                                    get: { runbook.enabledProjectKeys.contains(project.key) },
                                    set: { enabled in perform(runbook.id) {
                                        var changed = runbook
                                        changed.enabledProjectKeys = toggled(runbook.enabledProjectKeys, key: project.key, enabled: enabled)
                                        try await store.save(changed)
                                    } }))
                            }
                            actions(name: runbook.name, edit: { editor = .runbook(runbook) }, remove: { pendingDelete = .runbook(runbook) })
                        }
                    }
                }
                Button("Add runbook…") { editor = .runbook(nil) }.disabled(store?.isReady != true)
            }
        }
        .formStyle(.grouped)
        .accessibilityIdentifier("settings.extensions")
        .disabled(activity != nil || store?.isSaving == true)
        .sheet(item: $editor) { selection in
            if let store { editorView(selection, store: store) }
        }
        .confirmationDialog("Remove \(pendingDelete?.name ?? "extension")?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible, presenting: pendingDelete) { item in
                Button("Remove", role: .destructive) {
                    guard let store else { return }
                    pendingDelete = nil
                    perform(UUID()) { try await store.delete(item) }
                }
                Button("Cancel", role: .cancel) { pendingDelete = nil }
            }
    }

    private func serverRow(_ server: NativeMCPServer, store: NativeExtensionsStore) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(server.name).font(.headline)
            if !server.description.isEmpty { Text(server.description).foregroundStyle(.secondary) }
            if let project {
                Toggle("Enable \(server.name) for \(project.displayName)", isOn: Binding(
                    get: { server.enabledWorkspaceKeys.contains(project.key) },
                    set: { enabled in perform(server.id) {
                        try await store.editServer(server) { value in
                            value.enabledWorkspaceKeys = toggled(value.enabledWorkspaceKeys, key: project.key, enabled: enabled)
                        }
                    } }))
            }
            HStack {
                Button("Test & discover") { perform(server.id) {
                    try await store.discover(server)
                    message = "Discovery complete for \(server.name)."
                } }
                .accessibilityLabel("Test & discover \(server.name)")
                actions(name: server.name, edit: { editor = .server(server) }, remove: { pendingDelete = .server(server) })
            }
            ForEach(server.discoveredTools) { tool in
                VStack(alignment: .leading, spacing: 2) {
                    Toggle("Allow \(tool.name)", isOn: Binding(
                        get: { server.allowedToolNames.contains(tool.name) },
                        set: { enabled in perform(server.id) {
                            try await store.editServer(server) { value in
                                value.allowedToolNames = toggled(value.allowedToolNames, key: tool.name, enabled: enabled)
                            }
                        } }))
                    .disabled(!tool.available && !server.allowedToolNames.contains(tool.name))
                    Text(tool.available ? tool.description : "Missing from the server")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 6)
    }

    private func actions(name: String, edit: @escaping () -> Void, remove: @escaping () -> Void) -> some View {
        HStack {
            Button("Edit…", action: edit).accessibilityLabel("Edit \(name)")
            Button("Remove…", role: .destructive, action: remove).accessibilityLabel("Remove \(name)")
        }
        .buttonStyle(.borderless)
    }

    @ViewBuilder private func editorView(_ selection: Editor, store: NativeExtensionsStore) -> some View {
        switch selection {
        case .server(let server):
            NativeMCPServerEditor(server: server, onSave: { value, secret in
                try await store.save(value, replacing: server, secret: secret)
                editor = nil
            }, onCancel: { editor = nil })
        case .skill(let skill):
            NativeSkillEditor(skill: skill, project: project, existing: store.catalog.skills, onSave: { value in
                try await store.save(value)
                editor = nil
            }, onCancel: { editor = nil })
        case .runbook(let runbook):
            NativeRunbookEditor(runbook: runbook, project: project, existing: store.catalog.runbooks, onSave: { value in
                try await store.save(value)
                editor = nil
            }, onCancel: { editor = nil })
        }
    }

    private func toggled(_ values: [String], key: String, enabled: Bool) -> [String] {
        let remainder = values.filter { $0 != key }
        return (enabled ? remainder + [key] : remainder).sorted()
    }

    private func perform(_ id: UUID, _ operation: @escaping @MainActor () async throws -> Void) {
        guard activity == nil else { return }
        activity = id
        message = nil
        Task {
            defer { activity = nil }
            do { try await operation() }
            catch { message = (error as? LocalizedError)?.errorDescription ?? "The extension could not be updated." }
        }
    }
}

struct NativeMCPServerEditor: View {
    @State private var draft: NativeMCPServer
    @State private var secret = ""
    @State private var header: String
    @State private var saving = false
    @State private var error: String?
    let onSave: @MainActor (NativeMCPServer, String?) async throws -> Void
    let onCancel: () -> Void

    init(server: NativeMCPServer?, onSave: @escaping @MainActor (NativeMCPServer, String?) async throws -> Void,
         onCancel: @escaping () -> Void) {
        _draft = State(initialValue: server ?? .init(name: "", url: ""))
        _header = State(initialValue: server?.headerName ?? "")
        self.onSave = onSave; self.onCancel = onCancel
    }

    var body: some View {
        let savedName = NativeMCPValidation.normalizedServerName(draft.name)
        VStack(alignment: .leading, spacing: 12) {
            Text("MCP server").font(.title2.bold())
            Form {
                TextField("Server name", text: Binding(get: { draft.name }, set: { value in
                    draft.name = NativeMCPValidation.editingServerName(value)
                }))
                .accessibilityIdentifier("mcp.serverNameInput")
                Text(savedName.isEmpty ? "Use lowercase letters, numbers, and dashes." : "Saved name: \(savedName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("mcp.serverNamePreview")
                TextField("Description", text: $draft.description)
                TextField("Server URL", text: $draft.url)
                Text("Use HTTPS, or HTTP for a loopback server.").foregroundStyle(.secondary)
                Picker("Authentication", selection: $draft.authType) {
                    Text("None").tag(NativeMCPAuthType.none)
                    Text("Bearer token").tag(NativeMCPAuthType.bearer)
                    Text("API-key header").tag(NativeMCPAuthType.header)
                }
                if draft.authType == .header { TextField("Header name", text: $header) }
                if draft.authType != .none {
                    SecureField(draft.hasCredential ? "New credential (optional)" : "Credential", text: $secret)
                        .accessibilityIdentifier("mcp.credentialInput")
                }
            }
            if let error { Text(error).foregroundStyle(Spectrum.danger).accessibilityIdentifier("mcp.saveError") }
            HStack {
                Button("Cancel", action: onCancel)
                Spacer()
                Button("Save server") { save() }.buttonStyle(.fusionProminent)
            }.disabled(saving)
        }.padding(20).frame(width: 510)
    }

    private func save() {
        draft.name = NativeMCPValidation.normalizedServerName(draft.name)
        draft.description = draft.description.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.url = draft.url.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.headerName = draft.authType == .header ? header.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() : nil
        let value = draft, entered = draft.authType == .none || secret.isEmpty ? nil : secret
        saving = true
        Task {
            defer { saving = false }
            do { try await onSave(value, entered); secret = "" }
            catch { self.error = (error as? LocalizedError)?.errorDescription ?? "The server could not be saved." }
        }
    }
}
