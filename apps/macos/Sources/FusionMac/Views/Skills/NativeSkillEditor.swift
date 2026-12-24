import FusionCore
import SwiftUI

struct NativeSkillEditor: View {
    let original: NativeSkill?
    let projects: [NativeChatProjectReference]
    let onSave: @MainActor (NativeSkill) async throws -> Void
    let onCancel: () -> Void
    /// Set for a draft from a chat: finds the skill that has the name already, and saves over it.
    let existing: ((String) -> NativeSkill?)?
    let onReplace: (@MainActor (NativeSkill, NativeSkill) async throws -> Void)?
    private let isDraft: Bool
    @State private var draft: NativeSkill
    @State private var showsFieldProblems: Bool
    @State private var taken: NativeSkill?
    @State private var saving = false
    @State private var problem: String?

    init(original: NativeSkill?, draft: NativeSkill? = nil, projects: [NativeChatProjectReference],
         existing: ((String) -> NativeSkill?)? = nil,
         onReplace: (@MainActor (NativeSkill, NativeSkill) async throws -> Void)? = nil,
         onSave: @escaping @MainActor (NativeSkill) async throws -> Void, onCancel: @escaping () -> Void) {
        self.existing = existing
        self.onReplace = onReplace
        isDraft = draft != nil
        self.original = original
        self.projects = projects
        self.onSave = onSave
        self.onCancel = onCancel
        _draft = State(initialValue: draft ?? original ?? NativeSkill())
        _showsFieldProblems = State(initialValue: draft != nil)
    }

    static func title(_ use: NativeSkill.Use) -> String {
        switch use {
        case .picked: "Only when I pick it"
        case .helpful: "When the model thinks it helps"
        case .always: "Always"
        }
    }

    /// What the choice costs in every message.
    static func cost(_ skill: NativeSkill) -> String {
        let tokens = skill.estimatedTokens.formatted()
        return switch skill.use {
        case .picked: "Adds about \(tokens) tokens to a message when you pick it."
        case .helpful: "Adds its name and description to each message, and about \(tokens) tokens when the model loads it."
        case .always: "Adds about \(tokens) tokens to every message."
        }
    }

    /// Nothing is saved for chats the skill can never reach.
    static func missingPlace(_ skill: NativeSkill) -> Bool {
        skill.use != .picked && !skill.everywhere && skill.projectKeys.isEmpty
    }

    /// Chosen Projects that Fusion has no name for stay chosen.
    private var unnamedCount: Int { draft.projectKeys.filter { key in !projects.contains { $0.key == key } }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.md) {
            Text(isDraft ? "Review skill" : original == nil ? "New skill" : "Edit skill").font(.title2.bold())
            Form {
                TextField("Name", text: Binding(get: { draft.name },
                    set: { draft.name = NativeExtensionValidation.slugifiedNameInput($0) }), prompt: Text("release-notes"))
                    .help("Lowercase letters, numbers and single hyphens, up to 64 characters")
                fieldProblem(.name)
                TextField("When to use it", text: $draft.description, prompt: Text("Writing the notes for a release"), axis: .vertical)
                    .lineLimit(1...3)
                fieldProblem(.description)
                LabeledContent("Instructions") {
                    TextEditor(text: $draft.instructions)
                        .font(.system(size: Spectrum.TypeSize.control))
                        .scrollContentBackground(.hidden)
                        .padding(Spectrum.Space.xs)
                        .frame(minHeight: 180)
                        .background(Spectrum.field, in: RoundedRectangle(cornerRadius: Spectrum.Radius.sm, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: Spectrum.Radius.sm, style: .continuous)
                                .strokeBorder(Spectrum.separator, lineWidth: 1).allowsHitTesting(false)
                        }
                        .accessibilityLabel("Instructions")
                }
                fieldProblem(.instructions)
                Picker("Use it", selection: $draft.use) {
                    ForEach(NativeSkill.Use.allCases, id: \.self) { Text(Self.title($0)).tag($0) }
                }
                if draft.use != .picked { places }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.cost(draft)).monospacedDigit()
                if draft.use != .picked {
                    Text(draft.use == .helpful
                        ? "ChatGPT and Claude chats, and models without tools, use this skill only when you pick it."
                        : "ChatGPT and Claude chats use a skill only when you pick it.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.system(size: Spectrum.TypeSize.small))
            .foregroundStyle(Spectrum.secondary)
            if isDraft, hiddenCount > 0 {
                Text(hiddenCount == 1 ? "The draft holds 1 character that cannot be seen."
                    : "The draft holds \(hiddenCount.formatted()) characters that cannot be seen.")
                    .font(.system(size: Spectrum.TypeSize.small))
                    .foregroundStyle(Spectrum.warning)
            }
            if let taken { conflict(taken) }
            if let problem {
                NativeDismissibleNoticeStrip(identity: problem, onDismiss: { self.problem = nil }) {
                    Text(problem).foregroundStyle(Spectrum.danger).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button(saving ? "Saving…" : "Save") { save(onSave) }
                    .buttonStyle(.fusionProminent)
                    .disabled(draft == original)
            }
            .disabled(saving)
        }
        .padding(Spectrum.Space.xl)
        .frame(width: 560)
        .frame(minHeight: 460)
        .accessibilityIdentifier("settings.skills.editor")
        .onChange(of: draft.name) { taken = nil }
    }

    private var hiddenCount: Int {
        [draft.description, draft.instructions].reduce(0) { $0 + NativeSkillHiddenText.revealed($1).count }
    }

    @ViewBuilder private func fieldProblem(_ kind: NativeSkillCatalog.Problem) -> some View {
        if showsFieldProblems, NativeSkillCatalog.textProblems(draft).contains(kind) {
            Text(kind.localizedDescription)
                .font(.system(size: Spectrum.TypeSize.small))
                .foregroundStyle(Spectrum.danger)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The text of the skill that has the name, beside the draft above.
    private func conflict(_ skill: NativeSkill) -> some View {
        NativeSkillConflictView(skill: skill, isBusy: saving) {
            save { draft in
                var replacement = draft
                replacement.id = skill.id
                try await onReplace?(replacement, skill)
            }
        }
    }

    @ViewBuilder private var places: some View {
        Picker("Where", selection: $draft.everywhere) {
            Text("Everywhere").tag(true)
            Text("Chosen Projects").tag(false)
        }
        .pickerStyle(.radioGroup)
        if !draft.everywhere {
            // No label of its own: the choices belong to "Chosen Projects" right above.
            LabeledContent {
                if projects.count > 5 {
                    ScrollView { projectChoices }.frame(height: 124)
                } else {
                    projectChoices
                }
            } label: { EmptyView() }
            .accessibilityLabel("Projects")
        }
    }

    private var projectChoices: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            if projects.isEmpty, unnamedCount == 0 {
                Text("Open a Project first, then choose it here.").foregroundStyle(Spectrum.secondary)
            }
            ForEach(projects, id: \.key) { project in
                Toggle(project.displayName, isOn: chosen(project.key)).toggleStyle(.checkbox)
            }
            if unnamedCount > 0 {
                Text(unnamedCount == 1 ? "And 1 Project with no chats" : "And \(unnamedCount) Projects with no chats")
                    .foregroundStyle(Spectrum.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, Spectrum.Space.lg)
    }

    private func chosen(_ key: String) -> Binding<Bool> {
        Binding(get: { draft.projectKeys.contains(key) }, set: { isChosen in
            draft.projectKeys.removeAll { $0 == key }
            if isChosen { draft.projectKeys = (draft.projectKeys + [key]).sorted() }
        })
    }

    private func save(_ operation: @escaping @MainActor (NativeSkill) async throws -> Void) {
        guard !saving else { return }
        showsFieldProblems = true
        guard NativeSkillCatalog.textProblems(draft).isEmpty else { return }
        guard !Self.missingPlace(draft) else { problem = "Choose a Project, or choose Everywhere."; return }
        saving = true
        problem = nil
        Task {
            defer { saving = false }
            do { try await operation(draft) }
            catch NativeSkillCatalog.Problem.nameTaken(let name) where onReplace != nil && existing?(name) != nil {
                taken = existing?(name)
            } catch { problem = (error as? LocalizedError)?.errorDescription ?? "The skill could not be saved." }
        }
    }
}

/// Shown when a draft or an import has the name of a saved skill. Both texts can be read before one replaces the other.
struct NativeSkillConflictView: View {
    let skill: NativeSkill
    let isBusy: Bool
    let replace: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
            Text("You already have a skill named \(skill.name). Use another name, or replace it. This is its text now:")
                .foregroundStyle(Spectrum.warning)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(skill.description + "\n\n" + skill.instructions)
                    .font(.system(size: Spectrum.TypeSize.small, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Spectrum.Space.sm)
            }
            .frame(height: 96)
            .background(Spectrum.field, in: RoundedRectangle(cornerRadius: Spectrum.Radius.sm, style: .continuous))
            Button("Replace \(skill.name)", action: replace).disabled(isBusy)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.skills.conflict")
    }
}
