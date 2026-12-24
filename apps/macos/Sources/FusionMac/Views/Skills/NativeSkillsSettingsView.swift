import AppKit
import FusionCore
import SwiftUI

/// Settings > Skills.
struct NativeSkillsSettingsView: View {
    let store: NativeExtensionsStore?
    /// Projects a skill can be limited to.
    var projects: [NativeChatProjectReference] = []
    /// Opens a new chat with "Create a skill" picked. Nil when no window can take one.
    var createInChat: ((NativeSkill) -> Void)? = nil
    @State private var search = ""
    @State private var editor: Editor?
    @State private var importing: NativeSkillFiles.Import?
    @State private var pendingDelete: NativeSkill?
    @State private var problem: String?

    private struct Editor: Identifiable {
        let id = UUID()
        let original: NativeSkill?
    }

    static func found(_ search: String, in skills: [NativeSkill]) -> [NativeSkill] {
        let words = search.split(whereSeparator: \.isWhitespace)
        return skills.filter { skill in
            words.allSatisfy { skill.name.localizedStandardContains($0) || skill.description.localizedStandardContains($0) }
        }
    }

    /// When a chat gets the skill, in the words of the editor.
    static func whenUsed(_ skill: NativeSkill) -> String {
        guard skill.isOn else { return "Off" }
        let place = skill.everywhere ? "everywhere"
            : skill.projectKeys.count == 1 ? "in 1 Project" : "in \(skill.projectKeys.count) Projects"
        return switch skill.use {
        case .picked: "When you pick it"
        case .helpful: "When it helps, \(place)"
        case .always: "Always, \(place)"
        }
    }

    static func origin(_ skill: NativeSkill) -> String? {
        if skill.isBuiltIn { return "Built in" }
        return switch skill.source {
        case .written: nil
        case .imported: "Imported"
        case .created: "Made in a chat"
        }
    }

    var body: some View {
        Form {
            NativeSettingSection("Skills", .skills) {
                Text("Saved instructions for work you repeat. Type / in a chat to use one.")
                    .foregroundStyle(.secondary)
                if let notice = problem ?? store?.skillsMessage { banner(notice) }
                HStack(spacing: Spectrum.Space.sm) {
                    TextField("Search skills", text: $search, prompt: Text("Search skills"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Search skills")
                    Menu("New Skill") {
                        Button("Create with Fusion") { if let store { createInChat?(store.creator) } }
                            .disabled(createInChat == nil || store?.creator.isOn != true)
                            .help("Opens a new chat with \(NativeSkill.creatorName) picked")
                        Button("Write It Myself…") { editor = .init(original: nil) }
                        Button("Import…", action: chooseImport)
                    }
                    .fixedSize()
                    .settingsAnchor(.newSkill)
                }
                .disabled(store?.skillsAreReady != true)
            }
            if let store, store.skillsAreReady {
                Section {
                    let found = Self.found(search, in: store.allSkills)
                    if store.skills.isEmpty, search.isEmpty {
                        Text("No skills of your own yet. Choose New Skill to make your first one.").foregroundStyle(.secondary)
                    } else if found.isEmpty {
                        Text("No skill matches “\(search)”.").foregroundStyle(.secondary)
                    }
                    ForEach(found) { row($0, store: store) }
                }
            }
        }
        .formStyle(.grouped)
        .accessibilityIdentifier("settings.skills")
        .sheet(item: $editor) { selection in
            if let store {
                NativeSkillEditor(original: selection.original, projects: projects) {
                    try await store.save($0, replacing: selection.original)
                    editor = nil
                } onCancel: { editor = nil }
            }
        }
        .sheet(item: $importing) { request in
            if let store {
                NativeSkillImportReview(request: request, existing: { name in store.skills.first { $0.name == name } }) {
                    try await store.save($0, replacing: $1)
                    importing = nil
                } onCancel: { importing = nil }
            }
        }
        .confirmationDialog("Delete \(pendingDelete?.name ?? "this skill")?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible, presenting: pendingDelete) { skill in
                Button("Delete", role: .destructive) {
                    pendingDelete = nil
                    perform { try await $0.delete(skill) }
                }
                Button("Cancel", role: .cancel) { pendingDelete = nil }
            } message: { _ in Text("You can’t undo this.") }
    }

    private func banner(_ text: String) -> some View {
        NativeDismissibleNoticeStrip(identity: text, onDismiss: {
            if problem == nil { Task { await store?.dismissSkillsMessage() } } else { problem = nil }
        }) {
            Text(text)
                .foregroundStyle(Spectrum.warning)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ skill: NativeSkill, store: NativeExtensionsStore) -> some View {
        HStack(alignment: .center, spacing: Spectrum.Space.md) {
            VStack(alignment: .leading, spacing: 2) {
                Text(skill.name).foregroundStyle(Spectrum.text)
                Text(skill.description)
                    .foregroundStyle(Spectrum.secondary)
                    .lineLimit(2)
                Text([Self.whenUsed(skill), Self.origin(skill)].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: Spectrum.TypeSize.small))
                    .foregroundStyle(Spectrum.subtleText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Toggle("Use \(skill.name)", isOn: Binding(get: { skill.isOn }, set: { isOn in
                if skill.isBuiltIn { perform { try await $0.setCreator(isOn: isOn) }; return }
                var changed = skill
                changed.isOn = isOn
                perform { try await $0.save(changed, replacing: skill) }
            }))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .help(skill.isOn ? "Turn off \(skill.name)" : "Turn on \(skill.name)")
            Menu { actions(skill) } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More actions for \(skill.name)")
                .accessibilityLabel("More actions for \(skill.name)")
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .contextMenu { actions(skill) }
        .disabled(store.isSaving)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.skills.\(skill.name)")
    }

    @ViewBuilder private func actions(_ skill: NativeSkill) -> some View {
        if !skill.isBuiltIn { Button("Edit…") { editor = .init(original: skill) } }
        Button("Duplicate") { perform { _ = try await $0.duplicate(skill) } }
        if !skill.isBuiltIn {
            Button("Export…") { export(skill) }
            Divider()
            Button("Delete…", role: .destructive) { pendingDelete = skill }
        }
    }

    private func chooseImport() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.message = "Choose a skill folder or its SKILL.md file."
        panel.prompt = "Review"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            perform { _ in importing = try await Task.detached { try NativeSkillFiles.read(url) }.value }
        }
    }

    private func export(_ skill: NativeSkill) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = "Choose where to put the folder “\(skill.name)”."
        panel.prompt = "Export"
        panel.begin { response in
            guard response == .OK, let folder = panel.url else { return }
            perform { _ in
                let made = try await Task.detached { try NativeSkillFiles.export(skill, to: folder) }.value
                NSWorkspace.shared.activateFileViewerSelecting([made])
            }
        }
    }

    private func perform(_ operation: @escaping @MainActor (NativeExtensionsStore) async throws -> Void) {
        guard let store else { return }
        problem = nil
        Task {
            do { try await operation(store) }
            catch { problem = (error as? LocalizedError)?.errorDescription ?? "The skill could not be saved." }
        }
    }
}
