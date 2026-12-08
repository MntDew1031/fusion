import SwiftUI

@MainActor
struct NativeLocalChatTrashView: View {
    let chats: NativeChatLibraryService
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [NativeLocalChatTrashEntry]?
    @State private var issue: String?
    @State private var isWorking = false
    @State private var reviewedForEmpty: [NativeLocalChatTrashEntry] = []
    @State private var confirmingEmpty = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Local Chat Trash").font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Refresh") { Task { await refresh() } }
                    .disabled(isWorking)
                Button("Close") { dismiss() }
                    .disabled(isWorking)
            }
            Text("Chats on this Mac can be restored for 30 days after deletion. Empty Trash permanently removes only the listed local chats you confirm.")
                .font(.callout).foregroundStyle(.secondary)

            List {
                if let entries {
                    if entries.isEmpty {
                        Text("Local Chat Trash is empty.").foregroundStyle(.secondary)
                    }
                    ForEach(entries) { entry in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.title).lineLimit(2)
                                Text("Deleted \(Date(timeIntervalSince1970: Double(entry.tombstone.deletedAt) / 1_000).formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if entry.canRestore(at: Date()) {
                                Button("Restore") { run { try await chats.restoreLocalTrash(entry) } }
                                    .disabled(isWorking || issue != nil || !chats.canMutate)
                                    .accessibilityLabel("Restore \(entry.title) from local Chat Trash")
                            } else {
                                Text("Restore period ended").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } else if issue == nil {
                    ProgressView("Loading local Chat Trash…")
                }
            }
            .listStyle(.plain)

            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(Spectrum.danger)
                    .accessibilityIdentifier("chat.localTrash.issue")
            }
            HStack {
                Text("\(entries?.count ?? 0) local \((entries?.count ?? 0) == 1 ? "chat" : "chats")")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Empty Trash…", role: .destructive) {
                    reviewedForEmpty = entries ?? []
                    confirmingEmpty = true
                }
                .disabled(isWorking || issue != nil || entries?.isEmpty != false || !chats.canMutate)
                .accessibilityIdentifier("chat.localTrash.empty")
            }
        }
        .padding(20)
        .frame(minWidth: 500, minHeight: 340)
        .task { await refresh() }
        .confirmationDialog("Permanently delete \(reviewedForEmpty.count) local \(reviewedForEmpty.count == 1 ? "chat" : "chats")?",
                            isPresented: $confirmingEmpty, titleVisibility: .visible) {
            Button("Empty Local Chat Trash", role: .destructive) {
                let reviewed = reviewedForEmpty
                reviewedForEmpty = []
                run { try await chats.emptyLocalTrash(reviewed) }
            }
            Button("Cancel", role: .cancel) { reviewedForEmpty = [] }
        } message: {
            Text("Only the \(reviewedForEmpty.count) local chats listed when you chose Empty Trash will be removed. This cannot be undone.")
        }
    }

    private func refresh() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            entries = try await chats.localTrash()
            issue = nil
        } catch {
            issue = error.localizedDescription
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !isWorking else { return }
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                try await operation()
                entries = try await chats.localTrash()
                issue = nil
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}
