import Darwin
import Foundation
import FusionCore

/// A private, durable download checkpoint. Only offsets and identifiers remain in RAM.
/// The lease cursor is never copied to the sync journal until every row is validated and applied.
final class NativeChatSyncSnapshotStaging {
    private typealias IO = NativeChatFolderIO
    private struct Checkpoint: Codable {
        let binding: NativeChatSyncCoordinator.Binding
        let sourceCursor: String?
        var snapshotID: UUID?
        var capturedAt: Int64?
        var expiresAt: Int64?
        var nextPageToken: String?
        var cursor: String?
        var committedBytes: Int64 = 0
    }
    struct Row {
        let offset: Int64
        let count: Int
    }
    private let directory: Int32
    private let lock: Int32
    private let file: Int32
    private let sourceCursor: String?
    private var checkpoint: Checkpoint
    private(set) var rows: [String: [Row]] = [:]
    private var chatBytes: [String: Int] = [:]
    private var chatMessages: [String: Int] = [:]
    private(set) var entryBytes = 0
    private(set) var chatCount = 0
    private(set) var messageCount = 0
    var pageToken: String? { checkpoint.nextPageToken }
    var cursor: String? { checkpoint.cursor }

    init(root: URL, binding: NativeChatSyncCoordinator.Binding, sourceCursor: String? = nil,
         directoryName: String = ".chat-sync-snapshot") throws {
        let parent = try IO.parent(root, create: false)
        defer { close(parent) }
        let directory = try IO.directory(parent, directoryName, create: true)
        var lock: Int32 = -1, file: Int32 = -1
        do {
            lock = try IO.file(directory, ".lock", create: true)
            try IO.lock(lock)
            file = try IO.file(directory, "entries.jsonl", create: true)
            var info = stat()
            let saved: Checkpoint
            if fstatat(directory, "checkpoint.json", &info, AT_SYMLINK_NOFOLLOW) == 0 {
                let fd = try IO.file(directory, "checkpoint.json")
                defer { close(fd) }
                let size = try IO.info(fd).st_size
                guard size <= NativeChatSyncClient.maximumBytes else { throw NativeChatSyncError.limit }
                saved = try JSONDecoder().decode(Checkpoint.self, from: IO.read(fd, offset: 0, count: Int(size)))
                guard saved.binding == binding else { throw NativeChatSyncError.wrongAccount }
            } else {
                guard errno == ENOENT else { throw IO.fail() }
                saved = Checkpoint(binding: binding, sourceCursor: sourceCursor)
            }
            let size = try IO.info(file).st_size
            let maximum = NativeChatSyncLimits.maxOwnerBytes + NativeChatSyncLimits.maxChats + NativeChatSyncLimits.maxMessages
            guard saved.committedBytes >= 0, saved.committedBytes <= maximum,
                  size >= saved.committedBytes else { throw NativeChatSyncError.invalidResponse }
            // A crash may leave an appended page whose token was never committed.
            guard ftruncate(file, off_t(saved.committedBytes)) == 0 else { throw IO.fail() }
            self.directory = directory; self.lock = lock; self.file = file
            self.sourceCursor = sourceCursor; checkpoint = saved
        } catch {
            if file >= 0 { close(file) }; if lock >= 0 { close(lock) }; close(directory)
            throw error
        }
        if checkpoint.sourceCursor != sourceCursor || (checkpoint.cursor != nil && checkpoint.cursor == sourceCursor) {
            // Journal publication may have succeeded before cleanup was interrupted.
            try reset()
        } else {
            try rebuildIndex()
        }
    }

    deinit { close(file); close(lock); close(directory) }

    func reset() throws {
        // Commit the empty boundary first, so a crash cannot resurrect an old lease.
        checkpoint = Checkpoint(binding: checkpoint.binding, sourceCursor: sourceCursor)
        try persist()
        guard ftruncate(file, 0) == 0 else { throw IO.fail() }
        try IO.durableFile(file)
        rows.removeAll(); chatBytes.removeAll(); chatMessages.removeAll()
        entryBytes = 0; chatCount = 0; messageCount = 0
    }

    func append(_ page: NativeChatSyncSnapshotPage) throws {
        guard checkpoint.cursor == nil,
              checkpoint.snapshotID == nil || checkpoint.snapshotID == page.snapshotId &&
                checkpoint.capturedAt == page.capturedAt && checkpoint.expiresAt == page.expiresAt,
              page.capturedAt >= 0, page.expiresAt >= page.capturedAt,
              page.expiresAt - page.capturedAt == 15 * 60 * 1_000,
              page.entries.count <= 100, page.hasMore == (page.nextPageToken != nil),
              page.hasMore == (page.cursor == nil),
              !page.hasMore || (page.nextPageToken != checkpoint.nextPageToken && !page.entries.isEmpty) else {
            throw NativeChatSyncError.invalidResponse
        }
        if let cursor = page.cursor {
            let parts = cursor.split(separator: ":")
            guard parts.count == 2, UUID(uuidString: String(parts[0])) != nil,
                  let sequence = Int64(parts[1]), (0...9_007_199_254_740_991).contains(sequence) else {
                throw NativeChatSyncError.invalidResponse
            }
        }
        let encoder = NativeChatSyncLimits.encoder()
        var offset = checkpoint.committedBytes
        for entry in page.entries {
            let bytes = try encoder.encode(entry)
            try index(entry, row: Row(offset: offset, count: bytes.count))
            try IO.write(file, bytes, offset: offset)
            try IO.write(file, Data([10]), offset: offset + Int64(bytes.count))
            offset += Int64(bytes.count + 1)
        }
        try IO.durableFile(file)
        checkpoint.snapshotID = page.snapshotId; checkpoint.capturedAt = page.capturedAt
        checkpoint.expiresAt = page.expiresAt; checkpoint.nextPageToken = page.nextPageToken
        checkpoint.cursor = page.cursor; checkpoint.committedBytes = offset
        try persist()
    }

    func entries(for chat: String) throws -> [NativeChatSyncEntry] {
        try (rows[chat] ?? []).map { row in
            try JSONDecoder().decode(NativeChatSyncEntry.self,
                from: IO.read(file, offset: row.offset, count: row.count))
        }
    }

    private func persist() throws {
        try IO.atomic(directory, name: "checkpoint.json", data: JSONEncoder().encode(checkpoint))
    }

    private func index(_ entry: NativeChatSyncEntry, row: Row) throws {
        switch entry {
        case .chat, .tombstone: chatCount += 1
        case .message: messageCount += 1
        }
        entryBytes += row.count
        guard entryBytes <= NativeChatSyncLimits.maxOwnerBytes,
              chatCount <= NativeChatSyncLimits.maxChats,
              messageCount <= NativeChatSyncLimits.maxMessages else { throw NativeChatSyncError.limit }
        chatBytes[entry.chatID, default: 0] += row.count
        if case .message = entry { chatMessages[entry.chatID, default: 0] += 1 }
        // Keep the established per-conversation storage bounds before allocating its payload.
        guard chatBytes[entry.chatID, default: 0] <= NativeChatFolderStore.maximumSyncSnapshotBytes,
              chatMessages[entry.chatID, default: 0] <= NativeChatFolderStore.maximumSyncSnapshotMessages else {
            throw NativeChatLibraryError.documentTooLarge
        }
        rows[entry.chatID, default: []].append(row)
    }

    private func rebuildIndex() throws {
        var offset: Int64 = 0, lineStart: Int64 = 0
        var pending = Data()
        while offset < checkpoint.committedBytes {
            let count = Int(min(1_000_000, checkpoint.committedBytes - offset))
            pending.append(try IO.read(file, offset: offset, count: count)); offset += Int64(count)
            var consumed = pending.startIndex
            while let newline = pending[consumed...].firstIndex(of: 10) {
                let line = pending[consumed..<newline]
                guard line.count <= NativeChatSyncClient.maximumBytes else { throw NativeChatSyncError.limit }
                let entry = try JSONDecoder().decode(NativeChatSyncEntry.self, from: line)
                try index(entry, row: Row(offset: lineStart, count: line.count))
                lineStart += Int64(line.count + 1)
                consumed = pending.index(after: newline)
            }
            pending.removeSubrange(pending.startIndex..<consumed)
            guard pending.count <= NativeChatSyncClient.maximumBytes else { throw NativeChatSyncError.limit }
        }
        guard pending.isEmpty else { throw NativeChatSyncError.invalidResponse }
    }
}
