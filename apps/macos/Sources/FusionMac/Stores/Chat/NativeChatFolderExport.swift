import Darwin
import Foundation
import FusionCore

/// A reviewed export keeps only positions and a redacted sample in memory.
/// Every position is bound to the owner, thread revision and reader lifecycle.
@MainActor
struct NativeChatFolderExport {
    let title: String
    let count: Int
    let sourceCount: Int
    let sample: [NativeChatPortableConversation.Message]
    private let owner: LocalProfileID
    private let threadID: UUID
    private let revision: UInt64
    private let updatedAt: Date
    private let positions: [NativeChatLogicalHistoryPageCursor?]
    private let selected: Set<UUID>?

    static func capture(in library: NativeChatLibraryService, threadID: UUID,
                        selected: Set<UUID>? = nil) async throws -> Self {
        guard library.usesFolderStorage, let thread = library.thread(id: threadID) else {
            throw NativeChatLibraryError.threadNotFound
        }
        var positions: [NativeChatLogicalHistoryPageCursor?] = []
        var cursor: NativeChatLogicalHistoryPageCursor?
        var sourceCount = 0
        var count = 0
        var sample: [NativeChatPortableConversation.Message] = []
        repeat {
            let page = try await library.readOnlyArchivePage(threadID: threadID, before: cursor)
            let included = page.chunk.messages.filter { selected?.contains($0.id) ?? true }
            if sample.isEmpty { sample = try included.suffix(3).map(NativeChatPortableConversation.portableMessage) }
            positions.append(cursor)
            count += included.count
            sourceCount += page.chunk.messages.count
            cursor = page.earlier
        } while cursor != nil
        guard count > 0, selected.map({ $0.count == count }) ?? true,
              library.isReady, library.thread(id: threadID)?.revision == thread.revision,
              library.folderMessageCount(threadID: threadID) == sourceCount else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        return Self(title: NativeChatPortableConversation.sanitize(thread.title), count: count,
            sourceCount: sourceCount, sample: sample,
            owner: library.ownerID, threadID: threadID, revision: thread.revision, updatedAt: thread.updatedAt,
            positions: positions, selected: selected)
    }

    func save(in library: NativeChatLibraryService, to url: URL, markdown: Bool) async throws {
        try validate(in: library)
        guard url.isFileURL, !url.lastPathComponent.isEmpty else { throw POSIXError(.EINVAL) }
        let parent = try AgentWorkspaceRoot.openAbsoluteDirectory(url.deletingLastPathComponent().path)
        let temporary = ".fusion-export-\(UUID().uuidString)"
        let fd = openat(parent.value, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NativeChatLibraryError.unavailable }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var published = false
        defer {
            try? output.close()
            if !published { _ = unlinkat(parent.value, temporary, 0) }
        }
        let date = ISO8601DateFormatter()
        date.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let exportedAt = date.string(from: Date())
        let sourceUpdatedAt = date.string(from: updatedAt)
        let sourceID = threadID.uuidString.lowercased()
        let encoder = JSONEncoder()
        if markdown {
            try output.write(contentsOf: Data(NativeChatPortableConversation.markdownHeader(
                title: title, threadId: sourceID, sourceUpdatedAt: sourceUpdatedAt, exportedAt: exportedAt).utf8))
        } else {
            let header = Header(threadId: sourceID, title: title, sourceUpdatedAt: sourceUpdatedAt, exportedAt: exportedAt)
            let prefix = try encoder.encode(header)
            try output.write(contentsOf: prefix.dropLast())
            try output.write(contentsOf: Data(",\"messages\":[".utf8))
        }
        var written = 0
        for cursor in positions.reversed() {
            let page = try await library.readOnlyArchivePage(threadID: threadID, before: cursor)
            try validate(in: library)
            for record in page.chunk.messages where selected?.contains(record.id) ?? true {
                let message = try NativeChatPortableConversation.portableMessage(record)
                if written > 0 {
                    try output.write(contentsOf: Data((markdown ? "\n\n---\n\n" : ",").utf8))
                }
                let encoded = markdown ? Data(NativeChatPortableConversation.markdownMessage(message).utf8)
                    : try encoder.encode(message)
                try output.write(contentsOf: encoded)
                written += 1
            }
        }
        try output.write(contentsOf: Data((markdown ? "\n" : "]}\n").utf8))
        try output.synchronize()
        try validate(in: library)
        guard written == count,
              renameatx_np(parent.value, temporary, parent.value, url.lastPathComponent,
                UInt32(RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)) == 0 else {
            throw NativeChatLibraryError.unavailable
        }
        published = true
    }

    private func validate(in library: NativeChatLibraryService) throws {
        try Task.checkCancellation()
        guard library.isReady, library.ownerID == owner, library.usesFolderStorage,
              library.thread(id: threadID)?.revision == revision else {
            throw NativeChatLibraryServiceError.staleSelection
        }
    }

    private struct Header: Encodable {
        let schema = "fusion.conversation"
        let version = 1
        let threadId: String
        let title: String
        let sourceUpdatedAt: String
        let exportedAt: String
    }
}
