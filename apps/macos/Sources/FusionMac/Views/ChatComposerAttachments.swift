import FusionCore
import SwiftUI
import UniformTypeIdentifiers

struct NativeComposerAttachmentPicker: View {
    let chat: NativeChatPaneStore
    let ownerID: LocalProfileID
    let workspace: WorkspaceStore
    let paneID: UUID
    let canUseFileAssistance: Bool
    let manageSkills: () -> Void
    @State private var showsPicker = false
    @State private var pickingFolder = false
    @State private var pickerGeneration: UInt64?
    @State private var showsMemory = false
    @State private var notePath = ""
    @State private var issue: String?
    @State private var loading = false
    @State private var hovered = false

    private var disabled: Bool { chat.isRunning || workspace.isInputFrozen || chat.state == .closed }
    private var hasOpenProject: Bool { workspace.projects?.selection != nil }
    private var projectItemsDisabled: Bool { disabled || workspace.hasPendingConfirmation || !canUseFileAssistance }
    private var projectHelp: String {
        workspace.chatProjectMatchesSelection(paneID: paneID)
            && workspace.agentAccess(for: paneID).isEnabled(for: workspace.projects?.selection)
            ? "Attach one file for proposal mode instead of project tools."
            : "Only attached text is shared; attaching does not enable project tools."
    }

    var body: some View {
        let menuDisabled = disabled || (loading && (!hasOpenProject || projectItemsDisabled))
        Menu {
            Button("Attach Files or Images…") {
                pickerGeneration = chat.selectionGeneration
                pickingFolder = false
                showsPicker = true
            }
            .disabled(disabled || loading)
            Button("Attach Folder…") {
                pickerGeneration = chat.selectionGeneration
                pickingFolder = true
                showsPicker = true
            }
            .disabled(disabled || loading)
            if chat.composerMemoryVaultAccess.available(ownerID) {
                Button("Attach Memory Note…") {
                    pickerGeneration = chat.selectionGeneration
                    notePath = ""
                    showsMemory = true
                }
                .disabled(disabled || loading)
            }
            NativeSkillMenu(chat: chat, manage: manageSkills)
                .disabled(disabled)
            if hasOpenProject {
                Divider()
                Section("Project") {
                    let targets = workspace.fileAssistanceTargets
                    ForEach(targets.filter(\.hasSelectedFile)) { target in
                        Button("Use \(target.title) in Chat") {
                            workspace.useFileInChat(chatPaneID: paneID, editorPaneID: target.id)
                        }
                        .disabled(projectItemsDisabled)
                        .help(projectHelp)
                    }
                    if targets.count > 1 {
                        Menu("Ask for a New File") {
                            ForEach(targets) { target in
                                Button("Open draft beside \(target.title)") {
                                    workspace.askForNewFile(chatPaneID: paneID, editorPaneID: target.id)
                                }
                                .help(projectHelp)
                            }
                        }
                        .disabled(projectItemsDisabled)
                        .help(projectHelp)
                    } else {
                        Button("Ask for a New File") { workspace.askForNewFile(chatPaneID: paneID) }
                            .disabled(projectItemsDisabled)
                            .help(projectHelp)
                    }
                }
            }
        } label: {
            Image(systemName: "plus")
                .foregroundStyle(Spectrum.secondary)
                .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
                .background(hovered && !menuDisabled ? Spectrum.composerControlHover : .clear, in: Circle())
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovered = $0 }
        .accessibilityLabel("Attach context")
        .accessibilityIdentifier("chat.composer.attach")
        .disabled(menuDisabled)
        .fileImporter(isPresented: $showsPicker, allowedContentTypes: pickingFolder ? [.folder] : [.data],
                      allowsMultipleSelection: !pickingFolder) { result in
            switch result {
            case .success(let urls): readFiles(urls, includeFolders: pickingFolder)
            case .failure: issue = pickingFolder ? "The selected folder could not be opened." : "The file selection could not be opened."
            }
        }
        .sheet(isPresented: $showsMemory) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Attach a Memory Note").font(.headline)
                Text("Enter the note’s relative path in the current vault. This adds a copy of the note to this request.")
                TextField("Note path", text: $notePath)
                HStack {
                    Button("Cancel", role: .cancel) { showsMemory = false }
                    Spacer()
                    Button("Attach Note") { attachNote() }
                        .disabled(notePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || loading)
                }
            }
            .padding(20)
            .frame(width: 390)
        }
        .alert("Couldn’t Attach Context", isPresented: Binding(
            get: { issue != nil }, set: { if !$0 { issue = nil } }
        )) {
            Button("OK") { issue = nil }
        } message: {
            Text(issue ?? "")
        }
    }

    private func readFiles(_ urls: [URL], includeFolders: Bool) {
        guard let generation = pickerGeneration, generation == chat.selectionGeneration else { return }
        let existing = chat.composerAttachments
        loading = true
        Task {
            defer { loading = false }
            do {
                let result = try await Task.detached(priority: .utility) {
                    try NativeComposerAttachment.admittingPickerSelection(urls, existing: existing, includeFolders: includeFolders)
                }.value
                guard chat.composerAttachments == existing else { return }
                chat.replaceComposerAttachments(result, generation: generation)
            } catch {
                if chat.selectionGeneration == generation {
                    issue = error.localizedDescription
                }
            }
        }
    }

    private func attachNote() {
        let access = chat.composerMemoryVaultAccess
        guard let selection = access.grant(ownerID) else {
            showsMemory = false
            issue = "Choose a Memory vault first."
            return
        }
        let path = notePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let generation = pickerGeneration, generation == chat.selectionGeneration else { return }
        let existing = chat.composerAttachments
        loading = true
        Task {
            defer { loading = false }
            do {
                let vault = try await access.vault(ownerID, matching: selection)
                let document = try await vault.read(path)
                try access.bookmarks.requireCurrent(selection, profile: ownerID)
                guard chat.selectionGeneration == generation, chat.composerAttachments == existing else { return }
                let result = try NativeComposerAttachment.admittingMemoryNote(document, ownerID: ownerID,
                    vaultID: selection.id, existing: existing)
                chat.replaceComposerAttachments(result, generation: generation)
                showsMemory = false
            } catch {
                if chat.selectionGeneration == generation {
                    showsMemory = false
                    issue = (error as? NativeComposerAttachment.AdmissionError)?.localizedDescription
                        ?? "The note is unavailable in the current vault."
                }
            }
        }
    }
}

struct NativeComposerAttachmentList: View {
    let chat: NativeChatPaneStore
    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var previousCount = 0
    @State private var attachmentViewportWidth: CGFloat = 200

    var body: some View {
        let ids = chat.composerAttachments.map(\.id)
        FusionMotionPresence(isPresented: !ids.isEmpty) {
            VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                ScrollView(.horizontal) {
                    HStack(spacing: Spectrum.Space.sm) {
                        ForEach(chat.composerAttachments) { attachment in
                            HStack(spacing: Spectrum.Space.xs) {
                                let name = attachment.memory?.path ?? attachment.name
                                Label(name, systemImage: attachment.isImage ? "photo" : attachment.memory == nil ? "doc" : "bookmark")
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(name)
                                Button("Remove \(attachment.name)", systemImage: "xmark.circle") {
                                    chat.replaceComposerAttachments(
                                        chat.composerAttachments.filter { $0.id != attachment.id },
                                        generation: chat.selectionGeneration)
                                }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                                .fixedSize()
                                .layoutPriority(1)
                                .disabled(chat.isRunning)
                            }
                            .padding(.horizontal, Spectrum.Space.sm)
                            .padding(.vertical, Spectrum.Space.xs)
                            .frame(maxWidth: attachmentViewportWidth, alignment: .leading)
                            .background(Spectrum.raised, in: Capsule())
                            .transition(reduceMotion ? .identity : FusionMotion.reveal)
                        }
                    }
                }
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width in
                    if width > 0 { attachmentViewportWidth = width }
                }
                if chat.draft.isEmpty {
                    Text("An empty prompt sends “Review the attached context.”")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .animation(FusionMotion.animation(entering: ids.count >= previousCount, reduceMotion: reduceMotion),
                       value: ids)
        }
        .onChange(of: ids.count, initial: true) { _, count in previousCount = count }
    }
}

struct NativeComposerContextInspector: View {
    let chat: NativeChatPaneStore
    let preview: NativeComposerContextPreview

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Selected context").font(.headline)
            NativeComposerContextPreviewRow(preview: preview, compact: nil)
            LabeledContent("Prompt", value: preview.prompt.formatted())
            LabeledContent("Attachments", value: preview.attachments.formatted())
            if preview.skills > 0 { LabeledContent("Skills", value: preview.skills.formatted()) }
            LabeledContent("History", value: preview.history?.formatted() ?? "Unavailable")
            if let bytes = preview.toolDefinitionBytes, let tokens = preview.toolsAndFraming {
                LabeledContent("Tool definitions", value: "\(bytes.formatted()) bytes · \(tokens.formatted()) estimated tokens")
            } else {
                LabeledContent("Tools and framing reserve", value: preview.toolsAndFraming?.formatted() ?? "Provider-managed")
            }
            if preview.outputReserve > 0 {
                LabeledContent("Output reserve", value: preview.outputReserve.formatted())
            }
            if !chat.composerPrompt.isEmpty {
                DisclosureGroup("Prompt") { Text(chat.composerPrompt).textSelection(.enabled) }
            }
            ForEach(chat.composerAttachments) { attachment in
                DisclosureGroup(attachment.memory?.path ?? attachment.name) {
                    if let selection = attachment.memory,
                       chat.composerMemoryVaultAccess.grant(selection.ownerID)?.id != selection.vaultID {
                        Text("This note belongs to a previous vault selection. Remove it and select it again.")
                            .foregroundStyle(.secondary)
                    } else if case .text(let text) = attachment.content {
                        Text(text).textSelection(.enabled)
                    } else {
                        Text("\(attachment.mediaType), \(attachment.byteCount.formatted()) bytes")
                    }
                }
            }
            if !chat.projectChatContext.items.isEmpty {
                Text("Project references remain in the context list until you insert them into the prompt.")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .accessibilityIdentifier("chat.composer.contextInspector")
    }
}

struct NativeComposerContextPreviewRow: View {
    let preview: NativeComposerContextPreview
    let compact: (() -> Void)?
    var compactTitle = "Compact"
    @Environment(\.fusionReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: Spectrum.Space.xs) {
            if preview.needsCompaction {
                Text("Conversation context may exceed this model’s input budget.")
                    .foregroundStyle(Spectrum.warning)
                if let compact {
                    Button(compactTitle, action: compact)
                        .buttonStyle(.link)
                        .accessibilityIdentifier("chat.composer.compact")
                }
            } else if let input = preview.estimatedInput {
                if let capacity = preview.capacity {
                    estimateText("Estimated context · \(input.formatted()) / \(capacity.formatted()) tokens", input: input)
                } else {
                    estimateText("Estimated input · \(input.formatted()) tokens · Provider-managed window", input: input)
                }
            } else {
                Text("Context estimate unavailable")
            }
        }
        .font(.caption)
        .foregroundStyle(Spectrum.secondary)
        .accessibilityIdentifier("chat.composer.contextPreview")
    }

    private func estimateText(_ label: String, input: Int) -> some View {
        Text(label)
            .monospacedDigit()
            .contentTransition(reduceMotion ? .identity : .numericText())
            .animation(FusionMotion.animation(entering: true, reduceMotion: reduceMotion), value: input)
    }
}
