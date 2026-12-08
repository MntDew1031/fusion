import FusionCore
import SwiftUI

struct NativeRunbookComposer: View {
    let chat: NativeChatPaneStore
    let workspace: WorkspaceStore
    @State private var selection: Selection?
    @State private var objective = ""
    @State private var error: String?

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

    var body: some View {
        if let store = chat.extensions, let project, !store.runbooks(for: project).isEmpty {
            Menu("Runbooks") {
                ForEach(store.runbooks(for: project)) { runbook in
                    Button(runbook.name) {
                        objective = ""; error = nil
                        selection = .init(runbook: runbook, project: project, draftRevision: chat.draftRevision,
                                          threadID: chat.selectedThreadID)
                    }
                }
            }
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
                        }.buttonStyle(.borderedProminent)
                    }
                }
                .padding(20).frame(width: 460)
            }
        }
    }
}
