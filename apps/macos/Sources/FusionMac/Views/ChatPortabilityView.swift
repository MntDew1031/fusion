import AppKit
import Foundation
import FusionCore
import SwiftUI
import UniformTypeIdentifiers

enum NativeChatPortableTransferError: LocalizedError {
    case exportLimit, importLimit

    var errorDescription: String? {
        switch self {
        case .exportLimit: "This chat exceeds the 512 KB or 2,000-message export limit. Nothing was exported."
        case .importLimit: "This chat has more messages than can be imported into one local thread. Nothing was imported."
        }
    }
}

struct ChatPortabilityView: View {
    enum Request: Identifiable {
        case export(UUID)
        case restore

        var id: String {
            switch self {
            case .export(let id): id.uuidString
            case .restore: "import"
            }
        }
    }

    let request: Request
    @Environment(NativeChatLibraryService.self) private var chats
    @Environment(NativeConnectionStore.self) private var connection
    @State private var sharePresentation: SharePresentation?
    private struct SharePresentation: Identifiable {
        let id = UUID()
        let review: NativeShareReview
        let hosted: NativeHostedSession
        let access: NativeHostedSession.ShareAccess
        let owner: LocalProfileID
    }
    @Environment(\.dismiss) private var dismiss
    let onImported: (UUID) -> Void
    @State private var thread: NativeChatThreadRecord?
    @State private var source: [NativeChatMessageRecord] = []
    @State private var selected: Set<UUID> = []
    @State private var archive: NativeChatPortableConversation?
    @State private var folderExport: NativeChatFolderExport?
    @State private var importedThread: NativeChatThreadRecord?
    @State private var owner: LocalProfileID?
    @State private var error: String?
    @State private var isChoosingFile = false
    @State private var isWorking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.id == "import" ? "Import chat" : "Export chat").font(.headline)
            switch request {
            case .export:
                Text("Export a text-only copy. Review the text for private information before sharing it.")
                    .foregroundStyle(.secondary)
                if let folderExport {
                    Text(folderExport.title).font(.subheadline)
                    Text("\(folderExport.count) of \(folderExport.sourceCount) saved messages. The sample shows the latest included text after redaction.")
                        .foregroundStyle(.secondary)
                    ForEach(folderExport.sample, id: \.id) { message in
                        Text(verbatim: message.text)
                            .lineLimit(3)
                            .textSelection(.enabled)
                    }
                } else if archive == nil {
                    if let thread {
                        Text(thread.title).font(.subheadline)
                        exportSelection
                    } else if error == nil {
                        ProgressView("Reading saved messages…")
                    }
                }
            case .restore:
                if archive == nil {
                    Button("Choose a Fusion JSON export…") { isChoosingFile = true }
                }
            }
            if let archive {
                review(archive)
                if case .export = request, connection.hostedSession?.hasCurrentShareConsent != true {
                    NativeShareAvailabilityView()
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }.disabled(isWorking)
                Spacer()
                buttons
            }
        }
        .padding(20)
        .frame(minHeight: 260)
        .frame(width: 580)
        .sheet(item: $sharePresentation) { presentation in
            NativeShareReviewSheet(review: presentation.review, hosted: presentation.hosted,
                                   access: presentation.access, owner: presentation.owner)
        }
        .fileImporter(isPresented: $isChoosingFile, allowedContentTypes: [.json]) { result in
            do { readImport(try result.get()) }
            catch { self.error = error.localizedDescription }
        }
        .task {
            owner = chats.ownerID
            guard case .export(let id) = request else { return }
            await loadExport(id)
        }
    }

    private var exportSelection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("\(selected.count) of \(source.count) messages")
                Spacer()
                Button("Select all") { selected = Set(source.map(\.id)) }
                Button("Clear") { selected.removeAll() }
            }
            List(source) { message in
                Toggle(isOn: Binding(get: { selected.contains(message.id) }, set: { include in
                    if include { selected.insert(message.id) } else { selected.remove(message.id) }
                })) {
                    Text("\(message.role == .user ? "You" : "Fusion"): \(String(message.content.prefix(100)))")
                        .lineLimit(2)
                }
            }
            .frame(height: 210)
            Text("Exports include durable messages only. An answer still streaming stays in this chat.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func review(_ archive: NativeChatPortableConversation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(archive.title).font(.subheadline.weight(.medium))
            if case .restore = request {
                Text("Import creates a separate local chat. Existing chats and their settings are preserved.")
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(archive.messages.enumerated()), id: \.offset) { _, message in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(message.role.rawValue.capitalized).font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: message.text).textSelection(.enabled)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }.frame(height: 240)
        }
    }

    @ViewBuilder private var buttons: some View {
        switch request {
        case .export:
            if let folderExport {
                if !source.isEmpty {
                    Button("Edit selection") { self.folderExport = nil }.disabled(isWorking)
                }
                Button("Save Markdown…") { saveFolder(folderExport, markdown: true) }.disabled(isWorking)
                Button("Save JSON…") { saveFolder(folderExport, markdown: false) }
                    .buttonStyle(.borderedProminent).disabled(isWorking)
            } else if let archive {
                Button("Edit selection") { self.archive = nil }
                if connection.hostedSession?.advertisesSharing == true,
                   connection.hostedSession?.hasCurrentShareConsent == true {
                    Button("Share link…") {
                        guard chats.isReady, let owner, owner == chats.ownerID,
                              let hosted = connection.hostedSession, let access = hosted.shareAccess() else { return }
                        do {
                            sharePresentation = SharePresentation(review: try NativeShareReview(archive: archive),
                                                                  hosted: hosted, access: access, owner: owner)
                            error = nil
                        } catch { self.error = error.localizedDescription }
                    }
                }
                Button("Save Markdown…") { save(archive, markdown: true) }
                Button("Save JSON…") { save(archive, markdown: false) }.buttonStyle(.borderedProminent)
            } else {
                Button("Review export") { reviewExport() }.disabled(selected.isEmpty || isWorking)
            }
        case .restore:
            if let importedThread, archive != nil {
                Button("Import as New Chat") { applyImport(importedThread) }
                    .buttonStyle(.borderedProminent).disabled(isWorking)
            }
        }
    }

    private func loadExport(_ id: UUID) async {
        do {
            if chats.usesFolderStorage, (chats.folderMessageCount(threadID: id) ?? 0) > 2_000 {
                folderExport = try await NativeChatFolderExport.capture(in: chats, threadID: id)
                return
            }
            do {
                let (thread, messages) = try await chats.portableTranscript(threadID: id)
                if chats.usesFolderStorage, messages.reduce(0, { $0 + $1.content.utf8.count }) > 512_000 {
                    throw NativeChatPortableTransferError.exportLimit
                }
                self.thread = thread
                source = messages
                selected = Set(messages.map(\.id))
            } catch NativeChatPortableTransferError.exportLimit where chats.usesFolderStorage {
                folderExport = try await NativeChatFolderExport.capture(in: chats, threadID: id)
            }
        } catch is CancellationError {
            return
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func saveFolder(_ reviewed: NativeChatFolderExport, markdown: Bool) {
        guard chats.isReady, owner == chats.ownerID, !isWorking else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = markdown ? [UTType(filenameExtension: "md") ?? .plainText] : [.json]
        panel.nameFieldStringValue = markdown ? "fusion-chat.md" : "fusion-chat.json"
        panel.prompt = "Export"
        isWorking = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { isWorking = false; return }
            Task { @MainActor in
                defer { isWorking = false }
                let scope = url.startAccessingSecurityScopedResource()
                defer { if scope { url.stopAccessingSecurityScopedResource() } }
                do {
                    try await reviewed.save(in: chats, to: url, markdown: markdown)
                    dismiss()
                } catch {
                    self.error = "Fusion could not save this export. The chat may have changed since review."
                }
            }
        }
    }

    private func reviewExport() {
        guard let thread, owner == chats.ownerID else { return }
        do {
            archive = try NativeChatPortableConversation.export(threadID: thread.id, title: thread.title,
                updatedAt: thread.updatedAt, messages: source, selectedMessageIDs: selected)
            error = nil
        } catch NativeChatPortableConversationError.tooLarge where chats.usesFolderStorage {
            let reviewedSelection = selected
            isWorking = true
            Task { @MainActor in
                defer { isWorking = false }
                do {
                    folderExport = try await NativeChatFolderExport.capture(in: chats, threadID: thread.id,
                        selected: reviewedSelection)
                    self.error = nil
                } catch {
                    self.error = error.localizedDescription
                }
            }
        } catch { self.error = error.localizedDescription }
    }

    private func save(_ archive: NativeChatPortableConversation, markdown: Bool) {
        guard chats.isReady, owner == chats.ownerID else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = markdown ? [UTType(filenameExtension: "md") ?? .plainText] : [.json]
        panel.nameFieldStringValue = markdown ? "fusion-chat.md" : "fusion-chat.json"
        panel.prompt = "Export"
        panel.begin { response in
            guard response == .OK, let url = panel.url, chats.isReady, owner == chats.ownerID else { return }
            do {
                let bytes = markdown ? Data(archive.markdown().utf8) : try archive.encodedJSON()
                let scope = url.startAccessingSecurityScopedResource()
                defer { if scope { url.stopAccessingSecurityScopedResource() } }
                try bytes.write(to: url, options: .atomic)
                dismiss()
            } catch { self.error = "Fusion could not save the export to that destination." }
        }
    }

    private func readImport(_ url: URL) {
        guard !isWorking, owner == chats.ownerID else { return }
        defer { isWorking = false }
        isWorking = true
        do {
            let scope = url.startAccessingSecurityScopedResource()
            defer { if scope { url.stopAccessingSecurityScopedResource() } }
            let root = try AgentWorkspaceRoot(url: url.deletingLastPathComponent())
            let bytes = try root.read(path: url.lastPathComponent, maximumBytes: 512_000).bytes
            let parsed = try NativeChatPortableConversation.parse(bytes)
            importedThread = try Self.makeImportedThread(parsed, now: Date())
            error = nil
            archive = parsed
        } catch {
            archive = nil
            importedThread = nil
            self.error = error.localizedDescription
        }
    }

    static func makeImportedThread(_ archive: NativeChatPortableConversation, now: Date) throws -> NativeChatThreadRecord {
        guard archive.messages.count <= NativeChatLibraryLimits.maximumMessagesPerThread else {
            throw NativeChatPortableTransferError.importLimit
        }
        let messages = try archive.messages.map { message in
            let content: String
            switch message.role {
            case .system: content = "Imported system note:\n" + message.text
            case .user, .assistant:
                content = message.text.isEmpty ? "[No portable message text]" : message.text
            }
            return try NativeChatMessageRecord(role: message.role == .user ? .user : .assistant,
                                               content: content, createdAt: now)
        }
        return try NativeChatThreadRecord(title: archive.title, titleIsUserDefined: true,
                                          createdAt: now, messages: messages)
    }

    private func applyImport(_ thread: NativeChatThreadRecord) {
        guard let owner, !isWorking else { return }
        isWorking = true
        Task { @MainActor in
            defer { isWorking = false }
            do {
                let result = try await chats.importPortableThread(thread, reviewedOwner: owner)
                onImported(result.id)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
