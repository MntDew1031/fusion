import CryptoKit
import Darwin
import Foundation
import FusionCore

/// Binds one local chat library to one hosted owner. A failed request keeps
/// its original bytes and receipt ID until the server confirms the outcome.
actor NativeChatSyncCoordinator {
    struct Binding: Codable, Equatable, Sendable {
        let issuer: String
        let owner: String
        let profile: LocalProfileID

        init(key: NativeAccountKey, profile: LocalProfileID) {
            issuer = key.issuer.rawValue; owner = key.ownerId; self.profile = profile
        }

        static func == (lhs: Binding, rhs: Binding) -> Bool {
            lhs.issuer == rhs.issuer && lhs.profile == rhs.profile && lhs.owner.utf8.elementsEqual(rhs.owner.utf8)
        }

        fileprivate var issuerStorageSuffix: String {
            SHA256.hash(data: Data(issuer.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        func deviceID(for raw: String, namespace: String) -> UUID {
            if let conventional = UUID(uuidString: raw) { return conventional }
            let key = "\(issuer)\0\(owner)\0\(namespace)\0\(raw)"
            let digest = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
            return UUID(uuid: (digest[0],digest[1],digest[2],digest[3],digest[4],digest[5],digest[6],digest[7],
                              digest[8],digest[9],digest[10],digest[11],digest[12],digest[13],digest[14],digest[15]))
        }
    }

    private struct ThreadState: Codable, Sendable {
        var chat: NativeHostedChatSyncChat?
        var tombstone: NativeHostedChatSyncTombstone?
        var messageIDs: Set<String> = []
        var conflict = false
    }

    private struct Journal: Codable, Sendable {
        let schema: Int
        let binding: Binding
        var backup: String
        var enabled = true
        var cursor: String?
        var pending: NativeChatSyncPrepared?
        var lastSync: Date?
        var threads: [String: ThreadState] = [:]
        var localConflictCopies: Set<UUID> = []
    }

    struct Status: Sendable {
        let enabled: Bool
        let lastSync: Date?
        let conflicts: Int
        let trashed: [NativeChatSyncTombstone]
    }

    private struct OperationBody: Decodable {
        let operationId: String
        let changes: [NativeChatSyncWrite]
    }

    private static let journalName = "chat-sync-v1.json"
    private static let maximumJournalBytes = 180 * 1024 * 1024
    private static let placeholderRevision = String(repeating: "0", count: 64)
    private let storage: NativeChatFolderThreadStorage
    private let root: URL
    private var busy = false
    private var journalNames: [String: String] = [:]

    init(storage: NativeChatFolderThreadStorage) {
        self.storage = storage
        root = storage.syncRootURL
    }

    func status(for binding: Binding) async throws -> Status {
        guard let state = try read(binding) else { return .init(enabled: false, lastSync: nil, conflicts: 0, trashed: []) }
        return try await status(state)
    }

    /// An existing installation may have no available account session. Its enabled
    /// legacy journal is evidence of the old server, never authority to transfer data.
    func enrolledLegacyIssuer(profile: LocalProfileID) throws -> NativeIssuer? {
        try withJournalRoot { root in
            guard let state = try readJournal(Self.journalName, root: root),
                  state.enabled, state.binding.profile == profile else { return nil }
            return try NativeIssuer(state.binding.issuer)
        }
    }

    func setEnabled(_ enabled: Bool, binding: Binding, authorize: @Sendable () throws -> Void,
                    selection: NativeMemoryVault.Lease? = nil, freshOptIn: Bool = false) async throws -> Status {
        guard !busy else { throw NativeChatSyncError.unavailable }
        busy = true; defer { busy = false }
        var state: Journal
        if let previous = try read(binding) {
            state = previous
            state.enabled = enabled
            if enabled {
                try authorize()
                if freshOptIn { state.backup = try await createBackup(allowEnrolled: true, authorize: authorize) }
            }
        } else {
            guard enabled else { return .init(enabled: false, lastSync: nil, conflicts: 0, trashed: []) }
            try authorize()
            let scoped = journalNames[binding.issuer] != Self.journalName
            let backup = try await createBackup(allowEnrolled: scoped || freshOptIn, authorize: authorize)
            state = Journal(schema: 1, binding: binding, backup: backup)
        }
        // The journal is the commit point. A revoked selection cannot publish it.
        if enabled, let selection {
            try selection.active {
                try authorize()
                try save(state)
            }
        } else {
            try save(state)
        }
        if enabled {
            try authorize()
            try await storage.setSyncEnrollmentMarker()
        }
        return try await status(state)
    }

    private func createBackup(allowEnrolled: Bool, authorize: @Sendable () throws -> Void) async throws -> String {
        try authorize()
        let backup = "chat-sync-backup-\(UUID().uuidString)"
        try await storage.createPreOptInSyncBackup(destination: root.appendingPathComponent(backup, isDirectory: true),
                                                  allowEnrolled: allowEnrolled)
        try authorize()
        return backup
    }

    func synchronize(binding: Binding, client: NativeChatSyncClient) async throws -> Status {
        guard !busy else { throw NativeChatSyncError.unavailable }
        guard Binding(key: client.grant.session.key, profile: binding.profile) == binding else {
            throw NativeChatSyncError.wrongAccount
        }
        busy = true; defer { busy = false }
        try client.authorize()
        guard var state = try read(binding), state.enabled else { throw NativeChatSyncError.unauthorized }
        try await storage.setSyncEnrollmentMarker()
        if let pending = state.pending { try await finish(pending, state: &state, client: client) }
        if var cursor = state.cursor {
            do {
                repeat {
                    let page = try await client.feed(cursor: cursor)
                    try validate(page, after: cursor)
                    try await apply(page.changes.map(\.entry), state: &state, client: client)
                    state.cursor = page.cursor
                    try save(state)
                    cursor = page.cursor
                    if !page.hasMore { break }
                } while !Task.isCancelled
            } catch NativeChatSyncError.fullResync {
                try await captureSnapshot(state: &state, client: client)
            }
        } else {
            try await captureSnapshot(state: &state, client: client)
        }
        try await publishLocal(state: &state, client: client)
        try client.authorize()
        state.lastSync = .now
        try save(state)
        return try await status(state)
    }

    func undo(_ tombstone: NativeChatSyncTombstone, binding: Binding, client: NativeChatSyncClient) async throws {
        guard Binding(key: client.grant.session.key, profile: binding.profile) == binding else {
            throw NativeChatSyncError.wrongAccount
        }
        guard !busy, let state = try read(binding), state.enabled else { throw NativeChatSyncError.unavailable }
        busy = true; defer { busy = false }
        try client.authorize()
        try await storage.syncRestore(threadID: tombstone.chatId,
            expectedTombstoneRevision: tombstone.revision, authorize: client.authorize, publication: client.publication)
    }

    private func status(_ state: Journal) async throws -> Status {
        let floor = Int64(Date.now.timeIntervalSince1970 * 1000) - 30 * 86400 * 1000
        return .init(enabled: state.enabled, lastSync: state.lastSync,
                     conflicts: state.threads.values.filter(\.conflict).count,
                     trashed: try await storage.syncTombstones().filter { $0.deletedAt >= floor })
    }

    private func withJournalRoot<T>(_ action: (Int32) throws -> T) throws -> T {
        let fd = try NativeChatFolderIO.parent(root, create: false)
        defer { close(fd) }
        let lock = try NativeChatFolderIO.file(fd, ".chat-sync.lock", create: true)
        defer { close(lock) }
        try NativeChatFolderIO.lock(lock)
        return try action(fd)
    }

    private func read(_ binding: Binding) throws -> Journal? {
        try withJournalRoot { root in
            let location = try journalLocation(binding, root: root)
            journalNames[binding.issuer] = location.name
            return location.state
        }
    }

    private func readJournal(_ name: String, root: Int32) throws -> Journal? {
        var info = stat()
        if fstatat(root, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw NativeChatFolderIO.fail()
        }
        let file = try NativeChatFolderIO.file(root, name)
        defer { close(file) }
        let size = try NativeChatFolderIO.info(file).st_size
        guard size <= Self.maximumJournalBytes else { throw NativeChatSyncError.limit }
        let state = try JSONDecoder().decode(Journal.self,
            from: NativeChatFolderIO.read(file, offset: 0, count: Int(size)))
        guard state.schema == 1 else { throw NativeChatSyncError.wrongAccount }
        _ = try NativeIssuer(state.binding.issuer)
        return state
    }

    private func journalLocation(_ binding: Binding, root: Int32) throws -> (name: String, state: Journal?) {
        let legacy = try readJournal(Self.journalName, root: root)
        if let legacy, legacy.binding.issuer == binding.issuer {
            guard legacy.binding == binding else { throw NativeChatSyncError.wrongAccount }
            return (Self.journalName, legacy)
        }
        let name = "chat-sync-v1-\(binding.issuerStorageSuffix).json"
        if let scoped = try readJournal(name, root: root) {
            guard scoped.binding == binding else { throw NativeChatSyncError.wrongAccount }
            return (name, scoped)
        }
        // The first server retains the old filename and format. Additional servers
        // never replace its binding, pending request, or cursor.
        return (legacy == nil ? Self.journalName : name, nil)
    }

    private func save(_ state: Journal) throws {
        let bytes = try JSONEncoder().encode(state)
        guard bytes.count <= Self.maximumJournalBytes else { throw NativeChatSyncError.limit }
        // Read once when the operation begins, then keep its exact destination.
        // Large journals must not be decoded again for every uploaded message batch.
        guard let name = journalNames[state.binding.issuer] else { throw NativeChatSyncError.wrongAccount }
        try withJournalRoot { try NativeChatFolderIO.atomic($0, name: name, data: bytes) }
    }

    private func validate(_ page: NativeChatSyncFeed, after cursor: String) throws {
        let start = cursor.split(separator: ":")
        let end = page.cursor.split(separator: ":")
        guard start.count == 2, end.count == 2, start.first == end.first,
              let previous = Int(start[1]), let next = Int(end[1]),
              (0...9_007_199_254_740_991).contains(previous), (0...9_007_199_254_740_991).contains(next),
              next - previous == page.changes.count, page.changes.count <= 100,
              !page.hasMore || !page.changes.isEmpty,
              page.changes.enumerated().allSatisfy({ $0.element.sequence == previous + $0.offset + 1 })
        else { throw NativeChatSyncError.invalidResponse }
    }

    private func captureSnapshot(state: inout Journal, client: NativeChatSyncClient) async throws {
        let scoped = journalNames[state.binding.issuer] != Self.journalName
        let directoryName = scoped ? ".chat-sync-snapshot-\(state.binding.issuerStorageSuffix)" : ".chat-sync-snapshot"
        let staged = try NativeChatSyncSnapshotStaging(root: root, binding: state.binding, sourceCursor: state.cursor,
                                                     directoryName: directoryName)
        var restarted = false
        while staged.cursor == nil {
            try Task.checkCancellation()
            do {
                try staged.append(await client.snapshot(pageToken: staged.pageToken))
            } catch NativeChatSyncError.snapshotInvalid where !restarted {
                try staged.reset()
                restarted = true
            } catch {
                if Self.terminalSnapshotError(error) { try staged.reset() }
                throw error
            }
        }
        // Validate the complete owner before publishing any part of a downloaded snapshot.
        var context = try await applyContext(state)
        do {
            for raw in staged.rows.keys.sorted() {
                try Task.checkCancellation()
                try client.authorize()
                try validateSnapshotRows(staged.entries(for: raw), binding: state.binding,
                                         wireIDs: &context.wireIDs)
            }
        } catch {
            if Self.terminalSnapshotError(error) { try staged.reset() }
            throw error
        }
        for raw in staged.rows.keys.sorted() {
            try Task.checkCancellation()
            try await apply(staged.entries(for: raw), state: &state, client: client, context: &context)
        }
        try client.authorize()
        state.cursor = staged.cursor
        try save(state)
        try staged.reset()
    }

    private static func terminalSnapshotError(_ error: Error) -> Bool {
        switch error {
        case NativeChatSyncError.invalidResponse, NativeChatSyncError.limit,
             NativeChatSyncError.ownerLimit, NativeChatSyncError.snapshotInvalid,
             NativeChatLibraryError.invalidMessage, NativeChatLibraryError.documentTooLarge:
            return true
        default: return false
        }
    }

    private struct ApplyContext {
        var wireIDs: [UUID: String]
        let tombstones: [UUID: NativeChatSyncTombstone]
    }

    private func applyContext(_ state: Journal) async throws -> ApplyContext {
        var wireIDs: [UUID: String] = [:]
        for raw in state.threads.keys {
            let id = state.binding.deviceID(for: raw, namespace: "chat")
            guard wireIDs.updateValue(raw, forKey: id) == nil else { throw NativeChatSyncError.invalidResponse }
        }
        return ApplyContext(wireIDs: wireIDs,
            tombstones: Dictionary(uniqueKeysWithValues: try await storage.syncTombstones().map { ($0.chatId, $0) }))
    }

    private static func nativeMessage(_ message: NativeHostedChatSyncMessage, raw: String,
                                      binding: Binding) -> NativeChatSyncMessage {
        NativeChatSyncMessage(chatId: binding.deviceID(for: raw, namespace: "chat"),
            messageId: binding.deviceID(for: message.messageId, namespace: raw), createdAt: message.createdAt,
            role: message.role, text: message.text, reasoningSummary: message.reasoningSummary,
            citations: message.citations, toolSummaries: message.toolSummaries, attachments: message.attachments,
            status: message.status, attachmentDetailsUnavailable: message.attachmentDetailsUnavailable)
    }

    private func validateSnapshotRows(_ rows: [NativeChatSyncEntry], binding: Binding,
                                      wireIDs: inout [UUID: String]) throws {
        guard let raw = rows.first?.chatID else { throw NativeChatSyncError.invalidResponse }
        let id = binding.deviceID(for: raw, namespace: "chat")
        guard wireIDs[id] == nil || wireIDs[id] == raw else { throw NativeChatSyncError.invalidResponse }
        wireIDs[id] = raw
        var headers = 0
        var chat: NativeHostedChatSyncChat?
        var messages: [NativeChatSyncMessage] = []
        var messageIDs = Set<String>()
        for row in rows {
            switch row {
            case .chat(let value): headers += 1; chat = value
            case .tombstone: headers += 1
            case .message(let value):
                guard messageIDs.insert(value.messageId).inserted else { throw NativeChatSyncError.invalidResponse }
                messages.append(Self.nativeMessage(value, raw: raw, binding: binding))
            }
        }
        guard headers == 1, Set(messages.map(\.messageId)).count == messages.count else {
            throw NativeChatSyncError.invalidResponse
        }
        if let chat {
            let summary = chat.summary.map { NativeChatSyncSummary(text: $0.text,
                throughMessageId: binding.deviceID(for: $0.throughMessageId, namespace: raw), createdAt: $0.createdAt) }
            try NativeChatSyncSnapshot(chat: .init(chatId: id, revision: 1, title: chat.title,
                createdAt: chat.createdAt,
                updatedAt: messages.reduce(max(chat.createdAt, chat.updatedAt)) { max($0, $1.createdAt) },
                pinned: chat.pinned, archived: chat.archived, summary: summary), messages: messages).validate()
        }
    }

    private func local(_ id: UUID) async throws -> NativeChatSyncSnapshot? {
        do { return try await storage.syncSnapshot(threadID: id) }
        catch NativeChatLibraryError.threadNotFound { return nil }
    }

    private func apply(_ entries: [NativeChatSyncEntry], state: inout Journal, client: NativeChatSyncClient) async throws {
        var context = try await applyContext(state)
        try await apply(entries, state: &state, client: client, context: &context)
    }

    private func apply(_ entries: [NativeChatSyncEntry], state: inout Journal, client: NativeChatSyncClient,
                       context: inout ApplyContext) async throws {
        let groups = Dictionary(grouping: entries, by: \.chatID)
        for raw in groups.keys.sorted() {
            try client.authorize()
            let id = state.binding.deviceID(for: raw, namespace: "chat")
            guard context.wireIDs[id] == nil || context.wireIDs[id] == raw else {
                throw NativeChatSyncError.invalidResponse
            }
            context.wireIDs[id] = raw
            var prior = state.threads[raw] ?? ThreadState()
            let rows = groups[raw] ?? []
            let newest = rows.reversed().first {
                if case .message = $0 { return false }
                return true
            }
            if case .tombstone(let tombstone) = newest {
                if prior.tombstone?.revision != tombstone.revision, let original = try await local(id) {
                    _ = try await storage.syncTrash(threadID: id, expectedRevision: original.chat.revision,
                        deletedAt: tombstone.deletedAt, authorize: client.authorize, publication: client.publication)
                }
                prior.tombstone = tombstone
                state.threads[raw] = prior
                continue
            }
            let remote: NativeHostedChatSyncChat?
            if case .chat(let chat) = newest { remote = chat } else { remote = prior.chat }
            guard let remote else { throw NativeChatSyncError.fullResync }
            if let tombstone = context.tombstones[id] {
                // An undeleted server chat is not authority to restore an independently
                // deleted Mac chat. Restore only a tombstone that the server superseded.
                if prior.tombstone != nil && newest != nil {
                    try await storage.syncRestore(threadID: id, expectedTombstoneRevision: tombstone.revision,
                        authorize: client.authorize, publication: client.publication)
                } else {
                    prior.conflict = true
                    prior.chat = remote
                    state.threads[raw] = prior
                    continue
                }
            }

            let previousLocal = try await local(id)
            var incoming = [UUID: NativeChatSyncMessage]()
            var ordered = [UUID]()
            for row in rows {
                guard case .message(let message) = row else { continue }
                let nativeID = state.binding.deviceID(for: message.messageId, namespace: raw)
                let value = Self.nativeMessage(message, raw: raw, binding: state.binding)
                if let old = incoming.updateValue(value, forKey: nativeID) {
                    if old != value { throw NativeChatSyncError.invalidResponse }
                } else {
                    ordered.append(nativeID)
                }
                prior.messageIDs.insert(message.messageId)
            }
            let previous = Dictionary(uniqueKeysWithValues: (previousLocal?.messages ?? []).map { ($0.messageId, $0) })
            var summary: NativeChatSyncSummary?
            if let saved = remote.summary {
                let through = state.binding.deviceID(for: saved.throughMessageId, namespace: raw)
                if incoming[through] == nil, let original = previous[through] {
                    incoming[through] = original
                    ordered.insert(through, at: 0)
                }
                summary = .init(text: saved.text, throughMessageId: through, createdAt: saved.createdAt)
            }

            let remoteChanged = prior.chat.map { !$0.detailsMatch(remote) } ?? true
            let localDiffers = previousLocal.map {
                let original = Self.wireChat($0.chat, raw: raw, messageIDs: prior.messageIDs, binding: state.binding)
                return !(prior.chat ?? remote).detailsMatch(original)
            } ?? false
            if remoteChanged && localDiffers { prior.conflict = true }
            let keepLocal = localDiffers ? previousLocal?.chat : nil
            let latestMessageAt = incoming.values.reduce(max(remote.createdAt, remote.updatedAt)) { max($0, $1.createdAt) }
            let proposed = NativeChatSyncChat(chatId: id, revision: max(1, previousLocal?.chat.revision ?? 0),
                title: keepLocal?.title ?? remote.title, createdAt: keepLocal?.createdAt ?? remote.createdAt,
                updatedAt: max(latestMessageAt, keepLocal?.updatedAt ?? remote.updatedAt),
                pinned: keepLocal?.pinned ?? remote.pinned, archived: keepLocal?.archived ?? remote.archived,
                summary: summary)
            let result = try await storage.mergeSyncSnapshot(.init(chat: proposed,
                messages: ordered.compactMap { incoming[$0] }),
                expectedLocalRevision: previousLocal?.chat.revision, preferRemoteMetadata: keepLocal == nil,
                refreshPresentation: false,
                authorize: client.authorize, publication: client.publication)
            if case .conflictedCopy(let copyID) = result {
                prior.conflict = true
                state.localConflictCopies.insert(copyID)
            }
            prior.chat = remote
            prior.tombstone = nil
            state.threads[raw] = prior
        }
    }

    private static func wireChat(_ chat: NativeChatSyncChat, raw: String, messageIDs: Set<String>,
                                 binding: Binding) -> NativeHostedChatSyncChat {
        let summary = chat.summary.map { summary in
            let messageID = messageIDs.first { binding.deviceID(for: $0, namespace: raw) == summary.throughMessageId }
                ?? summary.throughMessageId.uuidString.lowercased()
            return NativeHostedChatSyncSummary(text: summary.text, throughMessageId: messageID, createdAt: summary.createdAt)
        }
        return .init(chatId: raw, revision: placeholderRevision, title: chat.title, createdAt: chat.createdAt,
                     updatedAt: chat.updatedAt, pinned: chat.pinned, archived: chat.archived, summary: summary)
    }

    private func publishLocal(state: inout Journal, client: NativeChatSyncClient) async throws {
        let document = try await storage.load(ownerID: state.binding.profile)
        var wireIDs: [UUID: String] = [:]
        for raw in state.threads.keys {
            let id = state.binding.deviceID(for: raw, namespace: "chat")
            guard wireIDs.updateValue(raw, forKey: id) == nil else { throw NativeChatSyncError.invalidResponse }
        }
        for tombstone in try await storage.syncTombstones() {
            guard let raw = wireIDs[tombstone.chatId], let prior = state.threads[raw],
                  !prior.conflict, prior.tombstone == nil, let chat = prior.chat else { continue }
            try await write([.init(kind: .delete, chatId: raw, expectedRevision: chat.revision)], state: &state, client: client)
        }
        for thread in document.threads {
            try client.authorize()
            guard !state.localConflictCopies.contains(thread.id) else { continue }
            let raw = wireIDs[thread.id] ?? thread.id.uuidString.lowercased()
            var prior = state.threads[raw] ?? ThreadState()
            guard !prior.conflict, let local = try await local(thread.id) else { continue }
            if let tombstone = prior.tombstone {
                try await write([.init(kind: .undo, chatId: raw, expectedRevision: tombstone.revision)], state: &state, client: client)
                continue
            }
            let details = Self.wireChat(local.chat, raw: raw, messageIDs: prior.messageIDs, binding: state.binding)
            if prior.chat == nil {
                try await write([.init(entry: .chat(details), expectedRevision: nil)], state: &state, client: client)
                prior = state.threads[raw] ?? ThreadState()
            }
            if prior.conflict { continue }
            var writes: [NativeChatSyncWrite] = []
            let knownIDs = Set(prior.messageIDs.map { state.binding.deviceID(for: $0, namespace: raw) })
            for message in local.messages {
                if knownIDs.contains(message.messageId) { continue }
                let value: NativeChatSyncEntry = .message(.init(chatId: raw, messageId: message.messageId.uuidString.lowercased(),
                    createdAt: message.createdAt, role: message.role, text: message.text, reasoningSummary: message.reasoningSummary,
                    citations: message.citations, toolSummaries: message.toolSummaries, attachments: message.attachments,
                    status: message.status, attachmentDetailsUnavailable: message.attachmentDetailsUnavailable))
                try value.validate()
                writes.append(.init(entry: value, expectedRevision: nil))
                if writes.count == 3 {
                    try await write(writes, state: &state, client: client)
                    writes.removeAll(keepingCapacity: true)
                    if state.threads[raw]?.conflict == true { break }
                }
            }
            if !writes.isEmpty { try await write(writes, state: &state, client: client) }
            if let current = state.threads[raw], !current.conflict, let remote = current.chat,
               !remote.detailsMatch(details) {
                try await write([.init(entry: .chat(details), expectedRevision: remote.revision)], state: &state, client: client)
            }
        }
    }

    private func write(_ changes: [NativeChatSyncWrite], state: inout Journal, client: NativeChatSyncClient) async throws {
        try client.authorize()
        let operation = try NativeChatSyncPrepared(changes)
        state.pending = operation
        try save(state)
        try await finish(operation, state: &state, client: client, justPrepared: true)
    }

    private func finish(_ operation: NativeChatSyncPrepared, state: inout Journal, client: NativeChatSyncClient,
                        justPrepared: Bool = false) async throws {
        let stored = try JSONDecoder().decode(OperationBody.self, from: operation.bytes)
        guard stored.operationId == operation.operationId else { throw NativeChatSyncError.invalidResponse }
        let receipt = justPrepared ? nil : try await client.receipt(operation)
        let outcome: NativeChatSyncOutcome
        if let receipt { outcome = receipt } else { outcome = try await client.dispatch(operation) }
        try client.authorize()
        guard outcome.results.count == stored.changes.count else { throw NativeChatSyncError.invalidResponse }
        for (change, result) in zip(stored.changes, outcome.results) {
            guard let raw = change.entry?.chatID ?? change.chatId, raw == result.chatId else { throw NativeChatSyncError.invalidResponse }
            var known = state.threads[raw] ?? ThreadState()
            if result.status == .conflict {
                known.conflict = true
            } else {
                switch change.entry {
                case .chat(let write):
                    guard let revision = result.revision, NativeChatSyncEntry.revision(revision) else { throw NativeChatSyncError.invalidResponse }
                    known.chat = .init(chatId: raw, revision: revision, title: write.title, createdAt: write.createdAt,
                        updatedAt: write.updatedAt, pinned: write.pinned, archived: write.archived, summary: write.summary)
                case .message(let message):
                    guard result.messageId == message.messageId else { throw NativeChatSyncError.invalidResponse }
                    known.messageIDs.insert(message.messageId)
                default:
                    guard let revision = result.revision, NativeChatSyncEntry.revision(revision) else { throw NativeChatSyncError.invalidResponse }
                    if change.kind == .delete {
                        known.tombstone = .init(chatId: raw, revision: revision, deletedAt: Int64(Date.now.timeIntervalSince1970 * 1000))
                    } else if change.kind == .undo {
                        // The next feed supplies the restored metadata and exact revision.
                        known.tombstone = nil
                    }
                }
            }
            state.threads[raw] = known
        }
        state.pending = nil
        try save(state)
    }
}
