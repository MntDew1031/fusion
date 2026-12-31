import CryptoKit
import Darwin
import Foundation
import FusionCore

/// Binds one local chat library to one hosted owner. A failed request keeps
/// its original bytes and receipt ID until the server confirms the outcome.
actor NativeChatSyncCoordinator {
    enum SkipReason: String, Codable, Sendable {
        case unreadableLocal = "unreadable-local"
        case hostedWireLimit = "hosted-wire-limit"
        case legacyUnknown = "legacy-unknown"
    }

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

    enum ConflictReason: String, Codable, Sendable {
        case differingMessages, messageRefused, newerCloudMessages, deletionNeedsReview, writeRefused
    }

    struct ConflictReview: Identifiable, Sendable {
        let id: UUID
        let title: String
        let reason: ConflictReason
        let copyID: UUID?
    }

    private struct ThreadState: Codable, Sendable {
        var chat: NativeHostedChatSyncChat?
        var tombstone: NativeHostedChatSyncTombstone?
        var messageIDs: Set<String> = []
        var conflict = false
        var conflictReason: ConflictReason?
        var reviewCopy: UUID?
        var refusedMessageIDs: Set<String>?
        var needsConflictSnapshot: Bool?
        var waitingForLiveHeader: Bool?
        var requiresExplicitDeletion: Bool?
        var reconcilingDeletion: Bool?

        var needsConflictReview: Bool {
            deferredOnChat == nil && (needsConflictSnapshot == true || (conflict && conflictReason == nil))
        }
        // Older known headers can still be in the feed after a write receipt advances the head.
        var supersededChatRevisions: Set<String>?
        // Persist with the feed cursor, so a skipped inbound change can be recovered.
        var deferredOnChat: UUID?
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
        var skipped: [UUID: String]?
        var skippedReasons: [UUID: SkipReason]?
    }

    struct Status: Sendable {
        let enabled: Bool
        let lastSync: Date?
        let conflicts: Int
        let trashed: [NativeChatSyncTombstone]
        var skipped: [UUID: String] = [:]
        var skippedReasons: [UUID: SkipReason] = [:]
        var conflictReviews: [ConflictReview] = []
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
        guard binding.profile == storage.owner else { throw NativeChatSyncError.wrongAccount }
        guard let state = try read(binding) else { return .init(enabled: false, lastSync: nil, conflicts: 0, trashed: []) }
        return try await status(state)
    }

    func hasEnabledIntent(for binding: Binding) throws -> Bool {
        guard binding.profile == storage.owner else { throw NativeChatSyncError.wrongAccount }
        return try read(binding)?.enabled == true
    }

    /// An existing installation may have no available account session. Its enabled
    /// legacy journal is evidence of the old server, never authority to transfer data.
    func enrolledLegacyIssuer(profile: LocalProfileID) throws -> NativeIssuer? {
        guard profile == storage.owner else { return nil }
        return try withJournalRoot { root in
            guard let state = try readJournal(Self.journalName, root: root),
                  state.enabled, state.binding.profile == profile else { return nil }
            return try NativeIssuer(state.binding.issuer)
        }
    }

    func setEnabled(_ enabled: Bool, binding: Binding, authorize: @Sendable () throws -> Void,
                    selection: NativeMemoryVault.Lease? = nil, freshOptIn: Bool = false) async throws -> Status {
        guard binding.profile == storage.owner else { throw NativeChatSyncError.wrongAccount }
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
        guard binding.profile == storage.owner else { throw NativeChatSyncError.wrongAccount }
        guard !busy else { throw NativeChatSyncError.unavailable }
        guard Binding(key: client.grant.session.key, profile: binding.profile) == binding else {
            throw NativeChatSyncError.wrongAccount
        }
        busy = true; defer { busy = false }
        try client.authorize()
        guard var state = try read(binding), state.enabled else { throw NativeChatSyncError.unauthorized }
        try await storage.acquireSyncSession()
        try await storage.setSyncEnrollmentMarker()
        if let pending = state.pending { try await finish(pending, state: &state, client: client) }
        var repaired = Set<String>()
        for (raw, thread) in state.threads {
            guard let blockedID = thread.deferredOnChat else { continue }
            try client.authorize()
            if case .unreadable = try await storage.inspectChatForSync(threadID: blockedID) { continue }
            repaired.insert(raw)
        }
        if !repaired.isEmpty || state.threads.values.contains(where: \.needsConflictReview) {
            try await captureSnapshot(state: &state, client: client, repaired: repaired)
        } else {
            try await pullChanges(state: &state, client: client)
        }
        try await publishLocal(state: &state, client: client)
        try client.authorize()
        state.lastSync = .now
        try save(state)
        return try await status(state)
    }

    private func pullChanges(state: inout Journal, client: NativeChatSyncClient) async throws {
        guard var cursor = state.cursor else {
            try await captureSnapshot(state: &state, client: client)
            return
        }
        var wireIDs = try wireIDs(state)
        var localHeaders: [String: NativeHostedChatSyncChat] = [:]
        do {
            repeat {
                let page = try await client.feed(cursor: cursor)
                try validate(page, after: cursor)
                try await apply(page.changes.map(\.entry), state: &state, client: client,
                    wireIDs: &wireIDs, localHeaders: &localHeaders)
                state.cursor = page.cursor
                try save(state)
                cursor = page.cursor
                if !page.hasMore { break }
            } while !Task.isCancelled
        } catch NativeChatSyncError.fullResync {
            try await captureSnapshot(state: &state, client: client)
        }
    }

    func deleteReviewed(_ tombstones: [NativeChatSyncTombstone], binding: Binding,
                        client: NativeChatSyncClient) async throws -> Status {
        guard binding.profile == storage.owner,
              Binding(key: client.grant.session.key, profile: binding.profile) == binding else {
            throw NativeChatSyncError.wrongAccount
        }
        guard !busy, var state = try read(binding), state.enabled, state.pending == nil else {
            throw NativeChatSyncError.unavailable
        }
        busy = true; defer { busy = false }
        try client.authorize()
        try await storage.acquireSyncSession()
        let chosenIDs = Set(tombstones.map(\.chatId))
        guard !chosenIDs.isEmpty, chosenIDs.count == tombstones.count else { throw NativeChatLibraryError.staleThread }

        let rawIDs = try wireIDs(state)
        var selected: [UUID: NativeChatSyncTombstone] = [:]
        for tombstone in tombstones {
            guard let raw = rawIDs[tombstone.chatId], let review = state.threads[raw],
                  review.conflict, review.conflictReason == .deletionNeedsReview, review.tombstone == nil,
                  case .removed(let retained, _) = try await storage.inspectChatForSync(threadID: tombstone.chatId),
                  retained == tombstone else { throw NativeChatLibraryError.staleThread }
            selected[tombstone.chatId] = tombstone
        }

        // The explicit choice applies only to the selected retained records, without renewing their
        // Trash dates or granting permission to other chats on a later background sync.
        let headers = try await captureSnapshot(state: &state, client: client, checkingDeletions: selected)
        var changes: [NativeChatSyncWrite] = []
        for tombstone in tombstones {
            guard let remote = headers[tombstone.chatId],
                  case .removed(let retained, _) = try await storage.inspectChatForSync(threadID: tombstone.chatId),
                  retained == tombstone else { continue }
            changes.append(.init(kind: .delete, chatId: remote.chatId, expectedRevision: remote.revision))
            if changes.count == NativeChatSyncPrepared.maximumChanges {
                try await write(changes, state: &state, client: client)
                changes.removeAll(keepingCapacity: true)
            }
        }
        if !changes.isEmpty { try await write(changes, state: &state, client: client) }
        return try await status(state)
    }

    func undo(_ tombstone: NativeChatSyncTombstone, binding: Binding, client: NativeChatSyncClient) async throws {
        guard binding.profile == storage.owner else { throw NativeChatSyncError.wrongAccount }
        guard Binding(key: client.grant.session.key, profile: binding.profile) == binding else {
            throw NativeChatSyncError.wrongAccount
        }
        guard !busy, let state = try read(binding), state.enabled else { throw NativeChatSyncError.unavailable }
        busy = true; defer { busy = false }
        try client.authorize()
        guard case .removed(let original, _) = try await storage.inspectChatForSync(threadID: tombstone.chatId),
              original == tombstone else { throw NativeChatLibraryError.staleThread }
        try await storage.syncRestore(threadID: tombstone.chatId,
            expectedTombstoneRevision: tombstone.revision, refreshPresentation: false,
            authorize: client.authorize, publication: client.publication)
    }

    private func status(_ state: Journal) async throws -> Status {
        let skipped = state.skipped ?? [:]
        let reviews = state.threads.compactMap { raw, thread -> ConflictReview? in
            guard thread.conflict else { return nil }
            let id = state.binding.deviceID(for: raw, namespace: "chat")
            return .init(id: id, title: thread.chat?.title ?? "Chat \(id.uuidString.lowercased())",
                         reason: thread.conflictReason ?? .writeRefused, copyID: thread.reviewCopy)
        }.sorted { ($0.title, $0.id.uuidString) < ($1.title, $1.id.uuidString) }
        return .init(enabled: state.enabled, lastSync: state.lastSync,
                     conflicts: state.threads.values.filter(\.conflict).count,
                     trashed: try await storage.syncTombstones(excluding: Set(skipped.keys)),
                     skipped: skipped,
                     skippedReasons: Dictionary(uniqueKeysWithValues: skipped.keys.map {
                         ($0, state.skippedReasons?[$0] ?? .legacyUnknown)
                     }), conflictReviews: reviews)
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

    @discardableResult
    private func captureSnapshot(state: inout Journal, client: NativeChatSyncClient,
                                 repaired: Set<String> = [],
                                 checkingDeletions: [UUID: NativeChatSyncTombstone] = [:]) async throws -> [UUID: NativeHostedChatSyncChat] {
        let scoped = journalNames[state.binding.issuer] != Self.journalName
        let directoryName = scoped ? ".chat-sync-snapshot-\(state.binding.issuerStorageSuffix)" : ".chat-sync-snapshot"
        let staged = try NativeChatSyncSnapshotStaging(root: root, binding: state.binding, sourceCursor: state.cursor,
                                                     directoryName: directoryName)
        if !checkingDeletions.isEmpty { try staged.reset() }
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
        var wireIDs = try wireIDs(state)
        do {
            for raw in staged.rows.keys.sorted() {
                try Task.checkCancellation()
                try client.authorize()
                try validateSnapshotRows(staged.entries(for: raw), binding: state.binding,
                                         wireIDs: &wireIDs)
            }
        } catch {
            if Self.terminalSnapshotError(error) { try staged.reset() }
            throw error
        }
        var confirmedForDeletion: [UUID: NativeHostedChatSyncChat] = [:]
        for raw in staged.rows.keys.sorted() {
            try Task.checkCancellation()
            let entries = try staged.entries(for: raw)
            var localHeaders: [String: NativeHostedChatSyncChat] = [:]
            try await apply(entries, state: &state, client: client, wireIDs: &wireIDs,
                            localHeaders: &localHeaders, fromSnapshot: true)
            let id = state.binding.deviceID(for: raw, namespace: "chat")
            if let intent = checkingDeletions[id] {
                switch try await deletionHeader(for: intent, entries: entries, binding: state.binding) {
                case .confirmed(let header): confirmedForDeletion[id] = header
                case .unknownMessages:
                    state.threads[raw]?.conflict = true
                    state.threads[raw]?.conflictReason = .newerCloudMessages
                case .unavailable: break
                }
            }
        }
        try client.authorize()
        for raw in repaired where staged.rows[raw] == nil { state.threads[raw]?.deferredOnChat = nil }
        for raw in Array(state.threads.keys) where state.threads[raw]?.needsConflictReview == true {
            state.threads[raw]?.needsConflictSnapshot = nil
            state.threads[raw]?.reconcilingDeletion = nil
            if state.threads[raw]?.conflict == true, state.threads[raw]?.conflictReason == nil {
                state.threads[raw]?.conflictReason = .writeRefused
            }
        }
        state.cursor = staged.cursor
        try save(state)
        try staged.reset()
        return confirmedForDeletion
    }

    private enum DeletionHeader {
        case confirmed(NativeHostedChatSyncChat), unknownMessages, unavailable
    }

    private func deletionHeader(for intent: NativeChatSyncTombstone, entries: [NativeChatSyncEntry],
                                binding: Binding) async throws -> DeletionHeader {
        guard case .removed(let original, let retained) = try await storage.inspectChatForSync(threadID: intent.chatId),
              original == intent, let header = entries.first(where: { if case .chat = $0 { return true }; return false }),
              case .chat(let cloud) = header, cloud.createdAt == retained.chat.createdAt else { return .unavailable }
        let known = Dictionary(uniqueKeysWithValues: retained.messages.map { ($0.messageId, $0) })
        for entry in entries {
            guard case .message(let row) = entry else { continue }
            let message = Self.nativeMessage(row, raw: row.chatId, binding: binding)
            guard let local = known[message.messageId], local.role == message.role,
                  local.createdAt == message.createdAt, local.hostedText.utf8.elementsEqual(message.hostedText.utf8),
                  (local.reasoningSummary ?? "").utf8.elementsEqual((message.reasoningSummary ?? "").utf8),
                  message.citations == nil || local.citations == message.citations,
                  message.toolSummaries == nil || local.toolSummaries == message.toolSummaries,
                  message.attachments == nil || local.attachments == message.attachments,
                  (local.status ?? .completed) == (message.status ?? .completed),
                  (local.attachmentDetailsUnavailable ?? false) == (message.attachmentDetailsUnavailable ?? false)
            else { return .unknownMessages }
        }
        return .confirmed(cloud)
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

    private func wireIDs(_ state: Journal) throws -> [UUID: String] {
        var wireIDs: [UUID: String] = [:]
        for raw in state.threads.keys {
            let id = state.binding.deviceID(for: raw, namespace: "chat")
            guard wireIDs.updateValue(raw, forKey: id) == nil else { throw NativeChatSyncError.invalidResponse }
        }
        return wireIDs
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

    private func apply(_ entries: [NativeChatSyncEntry], state: inout Journal, client: NativeChatSyncClient,
                       wireIDs: inout [UUID: String], localHeaders: inout [String: NativeHostedChatSyncChat],
                       fromSnapshot: Bool = false) async throws {
        let groups = Dictionary(grouping: entries, by: \.chatID)
        for raw in groups.keys.sorted() {
            try client.authorize()
            let id = state.binding.deviceID(for: raw, namespace: "chat")
            guard wireIDs[id] == nil || wireIDs[id] == raw else {
                throw NativeChatSyncError.invalidResponse
            }
            wireIDs[id] = raw
            var prior = state.threads[raw] ?? ThreadState()
            let rows = groups[raw] ?? []
            let superseded = fromSnapshot ? [] : (prior.supersededChatRevisions ?? [])
            let newest = rows.reversed().first {
                if case .message = $0 { return false }
                if case .chat(let chat) = $0, superseded.contains(chat.revision) { return false }
                return true
            }
            var incoming = [UUID: NativeChatSyncMessage]()
            var ordered = [UUID]()
            var incomingMessageIDs = Set<String>()
            for row in rows {
                guard case .message(let message) = row else { continue }
                let value = Self.nativeMessage(message, raw: raw, binding: state.binding)
                if let old = incoming.updateValue(value, forKey: value.messageId) {
                    if old != value { throw NativeChatSyncError.invalidResponse }
                } else {
                    ordered.append(value.messageId)
                }
                incomingMessageIDs.insert(message.messageId)
            }
            if prior.deferredOnChat != nil && !fromSnapshot { continue }
            var local = try await storage.inspectChatForSync(threadID: id)
            if case .unreadable(let title) = local {
                Self.deferChat(raw, untilReadable: id, title: title, state: &state)
                continue
            }
            prior.deferredOnChat = nil
            if fromSnapshot || rows.contains(where: { entry in
                if case .chat(let chat) = entry { return chat.revision == prior.chat?.revision }
                return false
            }) {
                // A revision can occur in several pages when only updatedAt changes.
                // Retire older revisions only after the feed reaches the known head.
                prior.supersededChatRevisions = nil
            }
            if case .tombstone(let tombstone) = newest {
                if let original = local.snapshot {
                    if prior.reconcilingDeletion == true {
                        // A locally restored chat is the newer choice. Keep it and
                        // reconcile that choice against the observed Cloud tombstone.
                        prior.conflict = original.chat.createdAt != prior.chat?.createdAt
                        prior.conflictReason = prior.conflict ? .deletionNeedsReview : nil
                    } else if !prior.conflict, prior.tombstone?.revision != tombstone.revision {
                        _ = try await storage.syncTrash(threadID: id, expectedRevision: original.chat.revision,
                            deletedAt: tombstone.deletedAt, refreshPresentation: false,
                            authorize: client.authorize, publication: client.publication)
                    }
                } else if case .removed(_, let retained) = local, prior.conflictReason == .deletionNeedsReview,
                          prior.chat?.createdAt == retained.chat.createdAt {
                    // Cloud already completed this exact chat's removal. Keep the local
                    // retained copy for Undo and retire the resolved review.
                    prior.conflict = false
                    prior.conflictReason = nil
                }
                prior.tombstone = tombstone
                state.threads[raw] = prior
                continue
            }
            let remote: NativeHostedChatSyncChat?
            if case .chat(let chat) = newest { remote = chat } else { remote = prior.chat }
            guard let remote else { throw NativeChatSyncError.fullResync }
            if case .chat = newest { prior.waitingForLiveHeader = nil }
            if case .removed(let tombstone, _) = local {
                let echoesOnly = rows.allSatisfy { entry in
                    switch entry {
                    case .chat(let chat):
                        if let known = prior.chat, chat.revision == known.revision {
                            return known.detailsMatch(chat)
                        }
                        return superseded.contains(chat.revision)
                    case .message(let message):
                        return prior.messageIDs.contains(message.messageId)
                    case .tombstone(let seen):
                        return seen.revision == prior.tombstone?.revision
                    }
                }
                // An undeleted server chat is not authority to restore an independently
                // deleted Mac chat. A confirmed Cloud tombstone can be superseded by
                // a current live snapshot or a new live header, but not a feed echo.
                if !prior.conflict, prior.tombstone != nil && newest != nil && (fromSnapshot || !echoesOnly) {
                    try await storage.syncRestore(threadID: id, expectedTombstoneRevision: tombstone.revision,
                        refreshPresentation: false, authorize: client.authorize, publication: client.publication)
                    local = try await storage.inspectChatForSync(threadID: id)
                    guard local.snapshot != nil else { throw NativeChatLibraryError.staleThread }
                } else {
                    if !echoesOnly {
                        prior.conflict = true
                        prior.chat = remote
                    }
                    if prior.conflict {
                        if !incomingMessageIDs.isSubset(of: prior.messageIDs) {
                            prior.conflictReason = .newerCloudMessages
                        } else if prior.conflictReason == nil {
                            prior.conflictReason = .deletionNeedsReview
                        }
                    }
                    state.threads[raw] = prior
                    continue
                }
            }

            let previousLocal = local.snapshot
            prior.messageIDs.formUnion(incomingMessageIDs)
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
            let keepLocal: Bool
            var metadataTime = remote.updatedAt
            if let previousLocal {
                let current = Self.wireChat(previousLocal.chat, raw: raw, messageIDs: prior.messageIDs, binding: state.binding)
                let observed = localHeaders[raw].flatMap { $0.detailsMatch(current) ? $0 : nil } ?? current
                let localDiffers = !(prior.chat ?? remote).detailsMatch(current)
                keepLocal = localDiffers && (!remoteChanged || observed.updatedAt > remote.updatedAt)
                // The Cloud can echo unchanged metadata with a newer clock.
                // Only changed metadata or a newer message should advance the local head.
                if keepLocal || current.detailsMatch(remote) { metadataTime = current.updatedAt }
                // A message-only feed page can advance local updatedAt even when
                // the person made no new metadata change during this pull.
                localHeaders[raw] = keepLocal ? observed : nil
            } else { keepLocal = false }

            let latestMessageAt = incoming.values.reduce(max(remote.createdAt, metadataTime)) { max($0, $1.createdAt) }
            let proposed = NativeChatSyncChat(chatId: id, revision: max(1, previousLocal?.chat.revision ?? 0),
                title: remote.title, createdAt: remote.createdAt, updatedAt: latestMessageAt,
                pinned: remote.pinned, archived: remote.archived, summary: summary)
            let replaceSummary = !keepLocal && prior.chat?.summary != remote.summary
            let result = try await storage.mergeSyncSnapshot(.init(chat: proposed,
                messages: ordered.compactMap { incoming[$0] }),
                expectedLocalRevision: previousLocal?.chat.revision, preferRemoteMetadata: !keepLocal,
                replaceSummary: replaceSummary, refreshPresentation: false,
                authorize: client.authorize, publication: client.publication)
            switch result {
            case .conflictedCopy(let copyID):
                prior.conflict = true
                prior.conflictReason = .differingMessages
                prior.reviewCopy = copyID
                state.localConflictCopies.insert(copyID)
            case .unreadableConflictCopy(let copyID, let title):
                Self.deferChat(raw, untilReadable: copyID, title: title, state: &state)
                state.localConflictCopies.insert(copyID)
                continue
            case .applied, .unchanged:
                if fromSnapshot, prior.conflict, prior.conflictReason == nil,
                   previousLocal?.chat.createdAt == remote.createdAt {
                    prior.conflict = false
                    prior.requiresExplicitDeletion = true
                }
            }
            prior.chat = remote
            prior.tombstone = nil
            state.threads[raw] = prior
        }
    }

    private static func deferChat(_ raw: String, untilReadable id: UUID, title: String, state: inout Journal) {
        state.threads[raw, default: ThreadState()].deferredOnChat = id
        state.skipped = state.skipped ?? [:]
        state.skipped?[id] = title
        state.skippedReasons = state.skippedReasons ?? [:]
        state.skippedReasons?[id] = .unreadableLocal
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

    private func publishMetadata(_ requested: NativeHostedChatSyncChat, id: UUID, retries: inout Int,
                                 state: inout Journal, client: NativeChatSyncClient) async throws {
        let raw = requested.chatId
        var details = requested
        while true {
            let known = state.threads[raw] ?? ThreadState()
            guard !known.conflict, known.tombstone == nil, known.deferredOnChat == nil else { return }
            let previous = known.chat
            guard previous?.detailsMatch(details) != true else { return }
            let result = try await write([.init(entry: .chat(details), expectedRevision: previous?.revision)],
                                         state: &state, client: client)
            guard let receipt = result.results.first else { return }
            let staleRevision = receipt.status == .conflict && receipt.code == "revision_conflict"
            let unknownHead = receipt.status == .unchanged && receipt.revision != previous?.revision
            guard staleRevision || unknownHead else { return }
            try await pullChanges(state: &state, client: client)
            if state.threads[raw]?.tombstone == nil, state.threads[raw]?.chat?.revision == previous?.revision {
                try await captureSnapshot(state: &state, client: client)
            }
            guard staleRevision, retries > 0 else { return }
            retries -= 1
            guard case .active(let snapshot) = try await storage.inspectChatForSync(threadID: id) else { return }
            details = Self.wireChat(snapshot.chat, raw: raw, messageIDs: state.threads[raw]?.messageIDs ?? [],
                                    binding: state.binding)
            guard (try? NativeChatSyncEntry.chat(details).validate()) != nil else { return }
        }
    }

    private func publishLocal(state: inout Journal, client: NativeChatSyncClient) async throws {
        let wireIDs = try wireIDs(state)
        var skipped = [UUID: String]()
        var skippedReasons = [UUID: SkipReason]()
        for id in try await storage.syncThreadIDs() {
            try client.authorize()
            let raw = wireIDs[id] ?? id.uuidString.lowercased()
            var prior = state.threads[raw] ?? ThreadState()
            let inspected = try await storage.inspectChatForSync(threadID: id)
            if case .unreadable(let title) = inspected {
                skipped[id] = title
                skippedReasons[id] = .unreadableLocal
                continue
            }
            if let blockedID = prior.deferredOnChat {
                // A repair after the inbound pass still needs its snapshot before any writes.
                if let title = state.skipped?[blockedID] {
                    skipped[blockedID] = title
                    skippedReasons[blockedID] = state.skippedReasons?[blockedID] ?? .legacyUnknown
                }
                continue
            }
            guard !state.localConflictCopies.contains(id) else { continue }
            if case .removed(let intent, _) = inspected {
                guard prior.tombstone == nil else { continue }
                let remote: NativeHostedChatSyncChat?
                if prior.conflict || prior.requiresExplicitDeletion == true {
                    // An automatic or legacy Trash entry cannot gain deletion authority through healing.
                    guard intent.requestedByPerson == true else { continue }
                    let confirmations = try await captureSnapshot(state: &state, client: client, checkingDeletions: [id: intent])
                    remote = confirmations[id]
                } else {
                    remote = prior.chat
                }
                if let remote,
                   case .removed(let stillRequested, _) = try await storage.inspectChatForSync(threadID: id),
                   stillRequested == intent {
                    try await write([.init(kind: .delete, chatId: raw, expectedRevision: remote.revision)],
                                    state: &state, client: client)
                }
                continue
            }
            guard let local = inspected.snapshot else { continue }
            let details = Self.wireChat(local.chat, raw: raw, messageIDs: prior.messageIDs, binding: state.binding)
            let detailsAreValid = (try? NativeChatSyncEntry.chat(details).validate()) != nil
            let (messages, hasInvalidMessage) = Self.outboundMessages(local.messages,
                known: prior.messageIDs.union(prior.refusedMessageIDs ?? []), raw: raw, binding: state.binding)
            if !detailsAreValid || hasInvalidMessage {
                skipped[id] = details.title.isEmpty ? "Chat \(id.uuidString.lowercased())" : details.title
                skippedReasons[id] = .hostedWireLimit
                // Keep a new chat complete. After it exists in Cloud, later
                // valid messages can sync past a locally oversized one.
                if prior.chat == nil { continue }
            }
            if let tombstone = prior.tombstone {
                guard !prior.conflict else { continue }
                try await write([.init(kind: .undo, chatId: raw, expectedRevision: tombstone.revision)],
                                state: &state, client: client)
                continue
            }
            var retries = 2
            let needsCreation = prior.chat == nil
            if needsCreation {
                try await publishMetadata(details, id: id, retries: &retries, state: &state, client: client)
                prior = state.threads[raw] ?? ThreadState()
            }
            guard prior.chat?.createdAt == local.chat.createdAt, prior.tombstone == nil,
                  prior.waitingForLiveHeader != true else { continue }
            for offset in stride(from: 0, to: messages.count, by: 3) {
                try await write(Array(messages[offset..<min(offset + 3, messages.count)]),
                                state: &state, client: client)
                if state.threads[raw]?.waitingForLiveHeader == true { break }
            }
            if !needsCreation, detailsAreValid {
                try await publishMetadata(details, id: id, retries: &retries, state: &state, client: client)
            }
        }
        state.skipped = skipped.isEmpty ? nil : skipped
        state.skippedReasons = skippedReasons.isEmpty ? nil : skippedReasons
        if state.threads.values.contains(where: { $0.needsConflictSnapshot == true && $0.deferredOnChat == nil }) {
            try await captureSnapshot(state: &state, client: client)
        }
    }

    private static func outboundMessages(_ messages: [NativeChatSyncMessage], known: Set<String>,
                                         raw: String, binding: Binding) -> ([NativeChatSyncWrite], Bool) {
        let knownIDs = Set(known.map { binding.deviceID(for: $0, namespace: raw) })
        var changes = [NativeChatSyncWrite]()
        var hasInvalidMessage = false
        for message in messages where !knownIDs.contains(message.messageId) {
            let value: NativeChatSyncEntry = .message(.init(chatId: raw, messageId: message.messageId.uuidString.lowercased(),
                createdAt: message.createdAt, role: message.role, text: message.hostedText, reasoningSummary: message.reasoningSummary,
                citations: message.citations, toolSummaries: message.toolSummaries, attachments: message.attachments,
                status: message.status, attachmentDetailsUnavailable: message.attachmentDetailsUnavailable))
            do {
                try value.validate()
                changes.append(.init(entry: value, expectedRevision: nil))
            } catch {
                hasInvalidMessage = true
            }
        }
        return (changes, hasInvalidMessage)
    }

    @discardableResult
    private func write(_ changes: [NativeChatSyncWrite], state: inout Journal,
                       client: NativeChatSyncClient) async throws -> NativeChatSyncOutcome {
        try client.authorize()
        let operation = try NativeChatSyncPrepared(changes)
        state.pending = operation
        try save(state)
        return try await finish(operation, state: &state, client: client, justPrepared: true)
    }

    @discardableResult
    private func finish(_ operation: NativeChatSyncPrepared, state: inout Journal, client: NativeChatSyncClient,
                        justPrepared: Bool = false) async throws -> NativeChatSyncOutcome {
        let stored = try JSONDecoder().decode(OperationBody.self, from: operation.bytes)
        guard stored.operationId == operation.operationId else { throw NativeChatSyncError.invalidResponse }
        let isDeletion = stored.changes.allSatisfy { $0.kind == .delete }
        let receipt: NativeChatSyncOutcome?
        do {
            receipt = justPrepared ? nil : try await client.receipt(operation)
        } catch NativeChatSyncError.operationExpired where isDeletion {
            receipt = nil
        }
        if !justPrepared, receipt == nil, isDeletion {
            // A missing or expired receipt cannot authorize replay of an old
            // Trash request. Observe Cloud and the current local intent.
            try client.authorize()
            for change in stored.changes {
                guard let raw = change.chatId else { throw NativeChatSyncError.invalidResponse }
                state.threads[raw, default: ThreadState()].needsConflictSnapshot = true
                state.threads[raw]?.requiresExplicitDeletion = true
                state.threads[raw]?.reconcilingDeletion = true
            }
            state.pending = nil
            try save(state)
            return .init(results: [])
        }
        let outcome: NativeChatSyncOutcome
        if let receipt { outcome = receipt } else { outcome = try await client.dispatch(operation) }
        try client.authorize()
        guard outcome.results.count == stored.changes.count else { throw NativeChatSyncError.invalidResponse }
        for (change, result) in zip(stored.changes, outcome.results) {
            guard let raw = change.entry?.chatID ?? change.chatId, raw == result.chatId else { throw NativeChatSyncError.invalidResponse }
            var known = state.threads[raw] ?? ThreadState()
            if result.status == .conflict {
                if case .chat = change.entry, result.code == "revision_conflict" { continue }
                known.conflict = true
                if case .message(let message) = change.entry {
                    guard result.messageId == nil || result.messageId == message.messageId else {
                        throw NativeChatSyncError.invalidResponse
                    }
                    if result.code == "chat_unavailable" {
                        known.conflict = state.threads[raw]?.conflict == true
                        known.waitingForLiveHeader = true
                        known.needsConflictSnapshot = true
                    } else if result.code == "message_id_conflict" || result.code == "unsafe_message_text" {
                        known.refusedMessageIDs = (known.refusedMessageIDs ?? []).union([message.messageId])
                        if result.code == "message_id_conflict" { known.needsConflictSnapshot = true }
                        if known.conflictReason == nil { known.conflictReason = .messageRefused }
                    } else if known.conflictReason == nil {
                        known.conflictReason = .writeRefused
                    }
                } else if known.conflictReason == nil {
                    known.conflictReason = change.kind == .delete ? .deletionNeedsReview : .writeRefused
                }
            } else {
                switch change.entry {
                case .chat(let write):
                    guard let revision = result.revision, NativeChatSyncEntry.revision(revision) else { throw NativeChatSyncError.invalidResponse }
                    // A placeholder write can be acknowledged without changing the
                    // server title. Its returned revision does not vouch for our body.
                    guard result.status == .applied else { continue }
                    if let previous = known.chat?.revision, previous != revision {
                        known.supersededChatRevisions = (known.supersededChatRevisions ?? []).union([previous])
                    }
                    known.chat = .init(chatId: raw, revision: revision, title: write.title, createdAt: write.createdAt,
                        updatedAt: write.updatedAt, pinned: write.pinned, archived: write.archived, summary: write.summary)
                case .message(let message):
                    guard result.messageId == message.messageId else { throw NativeChatSyncError.invalidResponse }
                    known.messageIDs.insert(message.messageId)
                default:
                    guard let revision = result.revision, NativeChatSyncEntry.revision(revision) else { throw NativeChatSyncError.invalidResponse }
                    if change.kind == .delete {
                        known.conflict = false
                        known.conflictReason = nil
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
        return outcome
    }
}
