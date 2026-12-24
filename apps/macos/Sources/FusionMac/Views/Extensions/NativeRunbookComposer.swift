import FusionCore
import SwiftUI

/// Set for the row under the message box when Code is open beside a narrow chat.
/// Words that can be read in a tooltip then give their room to the name of the model.
enum ComposerRowIsNarrow {
    /// Below this, "Runbooks" and a model name cannot both be read.
    static let width: CGFloat = 380
}

extension EnvironmentValues {
    @Entry var composerRowIsNarrow = false
}

struct NativeRunbookComposer: View {
    let chat: NativeChatPaneStore
    let workspace: WorkspaceStore
    @State private var selection: Selection?
    @State private var objective = ""
    @State private var error: String?
    @State private var hovered = false
    @Environment(\.composerRowIsNarrow) private var isNarrow

    private struct Selection: Identifiable {
        let runbook: NativeExtensionRunbook
        let project: NativeChatProjectReference
        let draftRevision: UUID
        let threadID: UUID?
        var id: UUID { runbook.id }
    }

    private var project: NativeChatProjectReference? {
        chat.selectedThreadID == nil ? workspace.selectedChatProject : chat.threadProject
    }

    private func menu(_ store: NativeExtensionsStore, _ project: NativeChatProjectReference,
                      @ViewBuilder label: () -> some View) -> some View {
        Menu {
            ForEach(store.runbooks(for: project)) { runbook in
                Button(runbook.name) {
                    objective = ""; error = nil
                    selection = .init(runbook: runbook, project: project, draftRevision: chat.draftRevision,
                                      threadID: chat.selectedThreadID)
                }
            }
        } label: { label() }
    }

    var body: some View {
        if let store = chat.extensions, let project, !store.runbooks(for: project).isEmpty {
            // A container of its own, so an open review sheet survives when the row changes width.
            ZStack {
                if isNarrow {
                    // An icon the size of the plus button beside it.
                    menu(store, project) {
                        Image(systemName: "list.bullet.clipboard")
                            .font(.system(size: 14))
                            .foregroundStyle(hovered ? Spectrum.text : Spectrum.secondary)
                            .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
                            .background(hovered ? Spectrum.composerControlHover : .clear,
                                        in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                    .fixedSize()
                    .onHover { hovered = $0 }
                } else {
                    menu(store, project) { Text("Runbooks") }
                }
            }
            .help("Runbooks: load saved steps into your message")
            .accessibilityLabel("Runbooks")
            .disabled(chat.isRunning || workspace.isInputFrozen)
            .accessibilityIdentifier("chat.composer.runbooks")
            .sheet(item: $selection) { reviewed in
                VStack(alignment: .leading, spacing: 12) {
                    Text(reviewed.runbook.name).font(.headline)
                    TextField("Objective", text: $objective, axis: .vertical).lineLimit(2...5)
                    if let error { Text(error).foregroundStyle(.secondary) }
                    HStack {
                        Button("Cancel") { selection = nil }
                        Spacer()
                        Button("Load into draft") {
                            do {
                                guard self.project == reviewed.project,
                                      chat.selectedThreadID == reviewed.threadID,
                                      chat.draftRevision == reviewed.draftRevision,
                                      !chat.isRunning, !workspace.isInputFrozen
                                else { throw NativeExtensionsError.changed }
                                chat.draft = try store.compile(reviewed.runbook, project: reviewed.project, objective: objective)
                                selection = nil
                            } catch {
                                self.error = (error as? LocalizedError)?.errorDescription ?? "The runbook could not be loaded."
                            }
                        }.buttonStyle(.fusionProminent)
                    }
                }
                .padding(20).frame(width: 460)
            }
        }
    }
}
