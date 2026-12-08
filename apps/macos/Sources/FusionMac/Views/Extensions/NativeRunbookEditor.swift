import FusionCore
import SwiftUI

struct NativeRunbookEditor: View {
    let project: NativeChatProjectReference?
    let existing: [NativeExtensionRunbook]
    let onSave: @MainActor (NativeExtensionRunbook) async throws -> Void
    let onCancel: () -> Void

    @State private var draft: NativeExtensionRunbook
    @State private var baseline: NativeExtensionRunbook?
    @State private var saving = false
    @State private var error: String?
    @State private var status: String?

    init(runbook: NativeExtensionRunbook?, project: NativeChatProjectReference?,
         existing: [NativeExtensionRunbook],
         onSave: @escaping @MainActor (NativeExtensionRunbook) async throws -> Void,
         onCancel: @escaping () -> Void) {
        self.project = project
        self.existing = existing
        self.onSave = onSave
        self.onCancel = onCancel
        _draft = State(initialValue: runbook ?? NativeExtensionRunbook(
            name: "", description: "", steps: [NativeExtensionRunbookStep(title: "Understand the task", instructions: "")],
            enabledProjectKeys: []))
        _baseline = State(initialValue: runbook)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(baseline == nil ? "New runbook" : "Edit runbook").font(.title2.bold())
            Text("Define ordered steps. The compiled prompt can be reviewed in the composer before sending.")
                .foregroundStyle(.secondary)
            Form {
                TextField("Runbook ID", text: Binding(
                    get: { draft.name },
                    set: { draft.name = NativeExtensionValidation.slugifiedNameInput($0) }))
                    .help("Lowercase letters, numbers, and single hyphens; up to 64 characters.")
                TextField("Purpose", text: $draft.description)
                if let project {
                    Toggle("Enabled for \(project.displayName)", isOn: enabledForProject(project.key))
                }
                Section("Ordered steps (\(draft.steps.count) of 6)") {
                    ForEach($draft.steps) { $step in
                        let index = draft.steps.firstIndex(where: { $0.id == step.id }) ?? 0
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Step \(index + 1)").font(.headline)
                                Spacer()
                                Button { move(step.id, by: -1) } label: {
                                    Label("Move up", systemImage: "arrow.up")
                                }
                                    .disabled(index == 0)
                                Button { move(step.id, by: 1) } label: {
                                    Label("Move down", systemImage: "arrow.down")
                                }
                                    .disabled(index == draft.steps.count - 1)
                                Button(role: .destructive) {
                                    draft.steps.removeAll { $0.id == step.id }
                                } label: { Label("Remove", systemImage: "trash") }
                                    .disabled(draft.steps.count == 1)
                            }
                            TextField("Title", text: $step.title)
                            TextEditor(text: $step.instructions)
                                .frame(minHeight: 105)
                                .accessibilityLabel("Instructions for step \(index + 1)")
                            Text("Title: 80 characters · Instructions: 4,000 characters")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                    }
                    Button {
                        draft.steps.append(NativeExtensionRunbookStep(title: "Next step", instructions: ""))
                    } label: { Label("Add step", systemImage: "plus") }
                        .disabled(draft.steps.count >= NativeExtensionValidation.stepLimit)
                }
            }
            Text(error ?? status ?? "Save the runbook before loading it into the composer.")
                .font(.caption)
                .foregroundColor(error == nil ? .secondary : .red)
            HStack {
                Button("Cancel", action: onCancel).disabled(saving)
                Spacer()
                Button(saving ? "Saving…" : "Save runbook", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(saving || baseline == draft)
            }
        }
        .padding(20)
        .frame(minWidth: 620, minHeight: 560)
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

    private func move(_ id: UUID, by offset: Int) {
        guard let index = draft.steps.firstIndex(where: { $0.id == id }),
              draft.steps.indices.contains(index + offset) else { return }
        draft.steps.swapAt(index, index + offset)
    }

    private func save() {
        guard !saving else { return }
        saving = true
        error = nil
        status = nil
        Task { @MainActor in
            do {
                let saved = try NativeExtensionValidation.normalizedRunbook(draft, in: existing)
                try await onSave(saved)
                draft = saved
                baseline = saved
                status = "Runbook saved."
            } catch {
                self.error = error.localizedDescription
            }
            saving = false
        }
    }
}
