import FusionCore
import SwiftUI

struct NativeSkillEditor: View {
    let project: NativeChatProjectReference?
    let existing: [NativeExtensionSkill]
    let onSave: @MainActor (NativeExtensionSkill) async throws -> Void
    let onCancel: () -> Void

    @State private var draft: NativeExtensionSkill
    @State private var baseline: NativeExtensionSkill?
    @State private var saving = false
    @State private var error: String?
    @State private var status: String?

    init(skill: NativeExtensionSkill?, project: NativeChatProjectReference?,
         existing: [NativeExtensionSkill],
         onSave: @escaping @MainActor (NativeExtensionSkill) async throws -> Void,
         onCancel: @escaping () -> Void) {
        self.project = project
        self.existing = existing
        self.onSave = onSave
        self.onCancel = onCancel
        _draft = State(initialValue: skill ?? NativeExtensionSkill(
            name: "", description: "", instructions: "", enabledProjectKeys: []))
        _baseline = State(initialValue: skill)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(baseline == nil ? "New skill" : "Edit skill").font(.title2.bold())
            Text("Reusable guidance for the agent. Skills are enabled per project.")
                .foregroundStyle(.secondary)
            Form {
                TextField("Skill ID", text: Binding(
                    get: { draft.name },
                    set: { draft.name = NativeExtensionValidation.slugifiedNameInput($0) }))
                    .help("Lowercase letters, numbers, and single hyphens; up to 64 characters.")
                TextField("When to use it", text: $draft.description)
                if let project {
                    Toggle("Enabled for \(project.displayName)", isOn: enabledForProject(project.key))
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("Instructions")
                    TextEditor(text: $draft.instructions)
                        .frame(minHeight: 210)
                        .accessibilityLabel("Skill instructions")
                    Text("Markdown, up to 20,000 characters. Fusion safety and the current request remain higher priority.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(error ?? status ?? "Changes are saved to this identity's skill library.")
                .font(.caption)
                .foregroundColor(error == nil ? .secondary : .red)
            HStack {
                Button("Cancel", action: onCancel).disabled(saving)
                Spacer()
                Button(saving ? "Saving…" : "Save skill", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(saving || baseline == draft)
            }
        }
        .padding(20)
        .frame(minWidth: 540, minHeight: 440)
    }

    private func enabledForProject(_ projectKey: String) -> Binding<Bool> {
        Binding(
            get: { draft.enabledProjectKeys.contains(projectKey) },
            set: { enabled in
                draft.enabledProjectKeys.removeAll { $0 == projectKey }
                if enabled { draft.enabledProjectKeys.append(projectKey) }
                draft.enabledProjectKeys.sort()
            })
    }

    private func save() {
        guard !saving else { return }
        saving = true
        error = nil
        status = nil
        Task { @MainActor in
            do {
                let saved = try NativeExtensionValidation.normalizedSkill(draft, in: existing)
                try await onSave(saved)
                draft = saved
                baseline = saved
                status = "Skill saved."
            } catch {
                self.error = error.localizedDescription
            }
            saving = false
        }
    }
}
