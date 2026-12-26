import FusionCore
import SwiftUI

/// Shows everything an import would save, before it is saved.
struct NativeSkillImportReview: View {
    let request: NativeSkillFiles.Import
    let existing: (String) -> NativeSkill?
    /// Saves the skill. The second value is the skill it replaces.
    let onImport: @MainActor (NativeSkill, NativeSkill?) async throws -> Void
    let onCancel: () -> Void
    @State private var skill: NativeSkill
    @State private var taken: NativeSkill?
    @State private var saving = false
    @State private var problem: String?

    init(request: NativeSkillFiles.Import, existing: @escaping (String) -> NativeSkill?,
         onImport: @escaping @MainActor (NativeSkill, NativeSkill?) async throws -> Void, onCancel: @escaping () -> Void) {
        self.request = request
        self.existing = existing
        self.onImport = onImport
        self.onCancel = onCancel
        _skill = State(initialValue: request.skill)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.md) {
            VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                Text("Import skill").font(.title2.bold())
                Text("Read the text before you import it. The skill starts turned off, and it cannot give itself tools or permissions.")
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Form {
                TextField("Name", text: Binding(get: { skill.name },
                    set: { skill.name = NativeExtensionValidation.slugifiedNameInput($0) }), prompt: Text("release-notes"))
                fieldProblem(.name)
                TextField("When to use it", text: $skill.description, prompt: Text("Writing the notes for a release"), axis: .vertical)
                    .lineLimit(1...3)
                fieldProblem(.description)
            }
            VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                Text(NativeSkillFiles.fileName).foregroundStyle(Spectrum.secondary)
                ScrollView {
                    Text(verbatim: request.shownText)
                        .font(.system(size: Spectrum.TypeSize.small, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Spectrum.Space.sm)
                }
                .frame(minHeight: 160, idealHeight: 220)
                .background(Spectrum.field, in: RoundedRectangle(cornerRadius: Spectrum.Radius.sm, style: .continuous))
                .accessibilityLabel("Text of the skill")
                if request.hiddenCount > 0 {
                    note(request.hiddenCount == 1
                        ? "The import contains 1 invisible character, shown as a mark such as ⟦U+200B⟧."
                        : "The import contains \(request.hiddenCount.formatted()) invisible characters, shown as marks such as ⟦U+200B⟧.")
                }
            }
            if request.selectedFile || !request.leftOut.isEmpty || !request.ignoredKeys.isEmpty || !request.mentioned.isEmpty { leftOut }
            if let taken {
                NativeSkillConflictView(skill: taken, isBusy: saving) {
                    var replacement = skill
                    replacement.id = taken.id
                    save(replacement, over: taken)
                }
            }
            if let problem {
                NativeDismissibleNoticeStrip(identity: problem, onDismiss: { self.problem = nil }) {
                    Text(problem).foregroundStyle(Spectrum.danger).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button(saving ? "Importing…" : "Import") { save(skill, over: nil) }
                    .buttonStyle(.fusionProminent)
                    .disabled(!NativeSkillCatalog.textProblems(skill).isEmpty)
            }
            .disabled(saving)
        }
        .font(.system(size: Spectrum.TypeSize.control))
        .padding(Spectrum.Space.xl)
        .frame(width: 560)
        .accessibilityIdentifier("settings.skills.import")
        .onChange(of: skill.name) { taken = nil }
    }

    private var leftOut: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            Text("Left out").foregroundStyle(Spectrum.secondary)
            if request.selectedFile {
                note("Only SKILL.md was selected. Choose the skill folder to see which other files would be left out.")
            }
            if !request.leftOut.isEmpty {
                ScrollView {
                    Text(verbatim: request.leftOut.map { NativeSkillHiddenText.revealed($0).text }.joined(separator: "\n")
                        + (request.hasMoreLeftOut ? "\nand more files" : ""))
                        .font(.system(size: Spectrum.TypeSize.small, design: .monospaced))
                        .foregroundStyle(Spectrum.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: request.leftOut.count > 4 ? 72 : nil)
                .fixedSize(horizontal: false, vertical: request.leftOut.count <= 4)
                .accessibilityLabel("Files that are left out")
            }
            if !request.ignoredKeys.isEmpty {
                Text(verbatim: "Settings in the file: " + request.ignoredKeys.joined(separator: ", "))
                    .font(.system(size: Spectrum.TypeSize.small))
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !request.mentioned.isEmpty {
                note("The text refers to files that are left out, such as \(NativeSkillHiddenText.revealed(request.mentioned[0]).text). Those steps may not work.")
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: Spectrum.TypeSize.small))
            .foregroundStyle(Spectrum.warning)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func fieldProblem(_ kind: NativeSkillCatalog.Problem) -> some View {
        if NativeSkillCatalog.textProblems(skill).contains(kind) {
            Text(kind.localizedDescription)
                .font(.system(size: Spectrum.TypeSize.small))
                .foregroundStyle(Spectrum.danger)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func save(_ skill: NativeSkill, over old: NativeSkill?) {
        guard !saving else { return }
        saving = true
        problem = nil
        Task { @MainActor in
            defer { saving = false }
            do { try await onImport(skill, old) }
            catch NativeSkillCatalog.Problem.nameTaken(let name) where existing(name) != nil { taken = existing(name) }
            catch { problem = (error as? LocalizedError)?.errorDescription ?? "The skill could not be saved." }
        }
    }
}
