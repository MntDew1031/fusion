import CryptoKit
import Darwin
import Foundation
import FusionCore

struct NativeChatSyncUnexpectedItem: Error {
    let displayName: String?

    init(_ name: String) {
        // Other names can contain credentials or personal data even when they are ASCII.
        let knownNames = [".DS_Store", ".localized", "Thumbs.db", "desktop.ini", ".legacy-detached.json"]
        displayName = knownNames.contains(name) ? name : nil
    }
}

struct NativeChatFolderMetadata: Codable, Equatable, Sendable, Identifiable {
    var schemaVersion = 1
    let ownerID: LocalProfileID
    let id: UUID
    var revision: UInt64
    private var legacyTitle: String
    private var wideTitle: String?
    var title: String {
        get { wideTitle ?? legacyTitle }
        set {
            let wide = newValue.utf8.count > NativeChatLibraryLimits.maximumTitleBytes || !Self.canDisplay(newValue)
            legacyTitle = wide ? Self.wideTitleNotice : newValue
            wideTitle = wide ? newValue : nil
        }
    }
    var displayTitle: String { Self.canDisplay(title) ? title : "Untitled chat" }

    private static func canDisplay(_ title: String) -> Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !title.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) ||
                $0.properties.generalCategory == .format }
    }

    private static let wideTitleNotice = "Open this chat title in a newer version of Fusion"
    private enum CodingKeys: String, CodingKey {
        case schemaVersion, ownerID, id, revision, legacyTitle = "title", wideTitle, titleIsUserDefined
        case pinned, archived, createdAtMilliseconds, updatedAtMilliseconds, project, lineage
        case inheritedResponseContexts, messageCount, committedBytes, operationID, operationDigest
        case madeElsewhere
    }
    var titleIsUserDefined: Bool
    var pinned: Bool
    var archived: Bool
    let createdAtMilliseconds: Int64
    var updatedAtMilliseconds: Int64
    var project: NativeChatProjectReference?
    var lineage: NativeChatThreadLineage?
    var inheritedResponseContexts: [NativeChatInheritedResponseContext]
    var messageCount: Int
    var committedBytes: Int64
    var operationID: UUID?
    var operationDigest: Data?
    /// True for a chat that came from another device through account sync, false for one made on this Mac.
    /// Nil means unknown: a chat from before this mark, or one that an older version has saved since.
    var madeElsewhere: Bool?

    init(ownerID: LocalProfileID, id: UUID = UUID(), revision: UInt64 = 1,
         title: String = "New Chat", titleIsUserDefined: Bool = false, pinned: Bool = false, archived: Bool = false,
         createdAtMilliseconds: Int64, updatedAtMilliseconds: Int64? = nil,
         project: NativeChatProjectReference? = nil, lineage: NativeChatThreadLineage? = nil,
         inheritedResponseContexts: [NativeChatInheritedResponseContext] = [], operationID: UUID? = nil) {
        self.ownerID = ownerID; self.id = id; self.revision = revision
        let wide = title.utf8.count > NativeChatLibraryLimits.maximumTitleBytes || !Self.canDisplay(title)
        legacyTitle = wide ? Self.wideTitleNotice : title
        wideTitle = wide ? title : nil
        self.titleIsUserDefined = titleIsUserDefined
        self.pinned = pinned; self.archived = archived
        self.createdAtMilliseconds = createdAtMilliseconds
        self.updatedAtMilliseconds = updatedAtMilliseconds ?? createdAtMilliseconds
        self.project = project; self.lineage = lineage
        self.inheritedResponseContexts = inheritedResponseContexts
        messageCount = 0; committedBytes = 0
        self.operationID = operationID; operationDigest = nil
    }

    init(ownerID: LocalProfileID, thread: NativeChatThreadRecord) {
        self.init(ownerID: ownerID, id: thread.id, revision: thread.revision,
                  title: thread.title, titleIsUserDefined: thread.titleIsUserDefined,
                  createdAtMilliseconds: thread.createdAtMilliseconds,
                  updatedAtMilliseconds: thread.updatedAtMilliseconds,
                  project: thread.project, lineage: thread.lineage,
                  inheritedResponseContexts: thread.inheritedResponseContexts)
    }
}

/// One atomic JSONL transaction. Messages append; execution, response and tool
/// records are upserts. The adapter applies those existing models' transition rules.
struct NativeChatFolderTransaction: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    private let legacyMessages: [NativeChatMessageRecord]
    private let wideMessages: [NativeChatMessageRecord]?
    private let localTaskHandoffs: [UUID: NativeChatLocalTaskHandoff]?
    var messages: [NativeChatMessageRecord] {
        let messages = wideMessages.map { wide in
            legacyMessages.map { legacy in wide.first { $0.id == legacy.id } ?? legacy }
        } ?? legacyMessages
        guard let localTaskHandoffs else { return messages }
        return messages.map { $0.attachingLocalTaskHandoff(localTaskHandoffs[$0.id]) }
    }

    var hasValidWideProjection: Bool {
        guard let wideMessages else { return legacyMessages.allSatisfy { !$0.isHostedWide } }
        return !wideMessages.isEmpty &&
            Set(wideMessages.map(\.id)).count == wideMessages.count &&
            legacyMessages.allSatisfy { !$0.isHostedWide } &&
            wideMessages.allSatisfy { $0.isHostedWide && legacyMessages.contains($0.legacyHostedProjection) }
    }
    let executions: [NativeChatExecutionRecord]
    let responseStates: [NativeChatResponseState]
    let toolRecords: [NativeChatToolRecord]
    let updatedAtMilliseconds: Int64
    let automaticTitle: String?
    let runReceipt: NativeChatMutationReceipt?
    let runRequestDigest: Data?
    let toolHistoryVersion: Int?
    let syncAttachmentsByMessageID: [UUID: [NativeChatSyncAttachment]]?
    let linkedPhoneOrigin: NativeLinkedPhoneOrigin?

    private enum CodingKeys: String, CodingKey {
        case id, legacyMessages = "messages", wideMessages, executions, responseStates, toolRecords
        case updatedAtMilliseconds, automaticTitle, runReceipt, runRequestDigest, toolHistoryVersion
        case syncAttachmentsByMessageID, linkedPhoneOrigin, localTaskHandoffs
    }

    init(id: UUID = UUID(), messages: [NativeChatMessageRecord] = [],
         executions: [NativeChatExecutionRecord] = [], responseStates: [NativeChatResponseState] = [],
         toolRecords: [NativeChatToolRecord] = [], updatedAtMilliseconds: Int64, automaticTitle: String? = nil,
         runReceipt: NativeChatMutationReceipt? = nil, runRequestDigest: Data? = nil,
         toolHistoryVersion: Int? = nil,
         syncAttachmentsByMessageID: [UUID: [NativeChatSyncAttachment]]? = nil,
         linkedPhoneOrigin: NativeLinkedPhoneOrigin? = nil) {
        self.id = id
        let wide = messages.filter(\.isHostedWide)
        wideMessages = wide.isEmpty ? nil : wide
        legacyMessages = wide.isEmpty ? messages : messages.map(\.legacyHostedProjection)
        let notes = messages.compactMap { message in message.localTaskHandoff.map { (message.id, $0) } }
        localTaskHandoffs = notes.isEmpty ? nil : Dictionary(notes, uniquingKeysWith: { first, _ in first })
        self.executions = executions
        self.responseStates = responseStates; self.toolRecords = toolRecords
        self.updatedAtMilliseconds = updatedAtMilliseconds; self.automaticTitle = automaticTitle
        self.runReceipt = runReceipt; self.runRequestDigest = runRequestDigest
        self.toolHistoryVersion = toolHistoryVersion
        self.syncAttachmentsByMessageID = syncAttachmentsByMessageID
        self.linkedPhoneOrigin = linkedPhoneOrigin
    }
}

struct NativeChatFolderPage: Equatable, Sendable {
    /// Newest transaction first; messages within a transaction retain their order.
    let records: [NativeChatFolderTransaction]
    /// Exclusive end byte offset for the next older page; nil means the beginning.
    let nextBefore: Int64?
}

/// The next unread message, including a position inside a multi-message transaction.
struct NativeChatFolderContextCursor: Codable, Equatable, Sendable {
    let byteOffset: Int64
    let messageIndex: Int
    let messageCount: Int

    static let beginning = Self(byteOffset: 0, messageIndex: 0, messageCount: 0)
}

struct NativeChatFolderRollingCheckpoint: Codable, Equatable, Sendable {
    let id: UUID
    let threadID: UUID
    let sourceThreadRevision: UInt64
    let throughMessageID: UUID
    let throughMessageCreatedAtMilliseconds: Int64
    let sourceDigest: Data
    let summary: String
    let createdAtMilliseconds: Int64
    let cursor: NativeChatFolderContextCursor
    fileprivate let anchor: NativeChatFolderContextAnchor
    fileprivate let logDevice: UInt64
    fileprivate let logInode: UInt64
    fileprivate var integritySHA256 = Data()
}

fileprivate struct NativeChatFolderContextAnchor: Codable, Equatable, Sendable {
    let byteOffset: Int64
    let nextByteOffset: Int64
    let messageIndex: Int
    let digest: Data
}

struct NativeChatFolderContextCapture: Equatable, Sendable {
    let ownerID: LocalProfileID
    let threadID: UUID
    let sourceThreadRevision: UInt64
    let priorCheckpoint: NativeChatFolderRollingCheckpoint?
    let messages: [NativeChatMessageRecord]
    let contextThread: NativeChatThreadRecord
    let startCursor: NativeChatFolderContextCursor
    let endCursor: NativeChatFolderContextCursor
    let totalMessageCount: Int
    var uncoveredMessageCount: Int { totalMessageCount - startCursor.messageCount }
    var remainingMessageCount: Int { totalMessageCount - endCursor.messageCount }
    var hasMore: Bool { remainingMessageCount > 0 }
    fileprivate let maximumMessages: Int
    fileprivate let maximumUTF8Bytes: Int
    fileprivate let anchor: NativeChatFolderContextAnchor?
    fileprivate let logDevice: UInt64
    fileprivate let logInode: UInt64
}

struct NativeChatFolderPublicationUncertain: Error {
    let underlying: any Error
}

struct NativeChatFolderSnapshot: Equatable, Sendable {
    let metadata: NativeChatFolderMetadata
    let page: NativeChatFolderPage
}

/// Standalone chat storage. No canonical document, archive, profile allocator or
/// total-library message budget is involved. The root flock spans all mutations,
/// including rename-delete, so independent app processes cannot split ownership.
actor NativeChatFolderStore {
    static let maximumMessagesPerChat = 100_000
    static let maximumRecordBytes = 8 * 1_024 * 1_024
    static let maximumMetadataBytes = 1_024 * 1_024
    static let maximumSyncSnapshotBytes = 64 * 1_024 * 1_024
    static let maximumSyncSnapshotMessages = 10_000
    static let recentRecordLimit = 32

    enum Phase: Equatable, Sendable {
        case logSynced, metadataPublished, stagingSynced, chatPublished, deletionRenamed, contextPublished, contextQuarantined
        case branchRepairSwapped
    }
    private let rootURL: URL
    private let ownerID: LocalProfileID
    private let checkpoint: @Sendable (Phase) throws -> Void
    private let appendCheckpoint: @Sendable (Phase, NativeChatFolderTransaction) throws -> Void
    private var prepared = false
    private var indexes: [UUID: Index] = [:]
    private var indexUseOrder: [UUID] = []
    private struct UnacknowledgedBranchRepair {
        let before: NativeChatFolderMetadata
        let after: NativeChatFolderMetadata
        let stagedName: String
        let originalNames: [String]
        let originalFingerprint: String
    }
    private var unacknowledgedRepairs: [UUID: UnacknowledgedBranchRepair] = [:]
    private var sessionDescriptor: Int32?
    private typealias IO = NativeChatFolderIO

    private struct Envelope: Codable {
        let schemaVersion: Int
        let ownerID: LocalProfileID
        let threadID: UUID
        let revision: UInt64
        let transaction: NativeChatFolderTransaction
    }
    private struct PublicationIntent: Encodable {
        let kind: String
        let metadata: NativeChatFolderMetadata
        var sourceThreadID: UUID? = nil
        var sourceRevision: UInt64? = nil
        var target: NativeChatMessageRecord? = nil
        var submitted: NativeChatMessageRecord? = nil
        var preservingSourceHistory: Bool? = nil
    }
    private struct Owner: Codable { let schemaVersion: Int; let ownerID: LocalProfileID }
    private struct SyncEnrollment: Codable { let schemaVersion: Int; let ownerID: LocalProfileID }
    private struct ContextFile: Codable {
        let schemaVersion: Int
        let ownerID: LocalProfileID
        let threadID: UUID
        let data: Data
        var rolling: NativeChatFolderRollingCheckpoint?
        private(set) var malformedRolling = false

        enum CodingKeys: String, CodingKey { case schemaVersion, ownerID, threadID, data, rolling }

        init(schemaVersion: Int, ownerID: LocalProfileID, threadID: UUID, data: Data,
             rolling: NativeChatFolderRollingCheckpoint? = nil) {
            self.schemaVersion = schemaVersion; self.ownerID = ownerID; self.threadID = threadID
            self.data = data; self.rolling = rolling
        }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            schemaVersion = try fields.decode(Int.self, forKey: .schemaVersion)
            ownerID = try fields.decode(LocalProfileID.self, forKey: .ownerID)
            threadID = try fields.decode(UUID.self, forKey: .threadID)
            data = try fields.decode(Data.self, forKey: .data)
            do { rolling = try fields.decodeIfPresent(NativeChatFolderRollingCheckpoint.self, forKey: .rolling) }
            catch is DecodingError { malformedRolling = true }
        }
    }
    private struct InvalidSavedContext: Error {}
    private struct Index {
        var bytes: Int64 = 0
        var inode: UInt64 = 0
        var records: [UUID: (digest: Data, offset: Int64)] = [:]
        var messages: Set<UUID> = []
    }

    init(rootURL: URL, ownerID: LocalProfileID,
         appendCheckpoint: @escaping @Sendable (Phase, NativeChatFolderTransaction) throws -> Void = { _, _ in },
         checkpoint: @escaping @Sendable (Phase) throws -> Void = { _ in }) {
        self.rootURL = rootURL; self.ownerID = ownerID; self.checkpoint = checkpoint
        self.appendCheckpoint = appendCheckpoint
    }

    deinit {
        if let sessionDescriptor { Darwin.close(sessionDescriptor) }
    }

    /// Optional app-lifetime ownership. Acquire before loading/reconciling runs;
    /// direct store fixtures can continue to exercise independent mutation CAS.
    func acquireSession() throws {
        try withRoot(prepare: false) { root in
            if let sessionDescriptor {
                _ = try IO.info(sessionDescriptor)
                try IO.matches(sessionDescriptor, root, ".session.lock")
                return
            }
            let fd = try IO.file(root, ".session.lock", create: true)
            var retained = false
            defer { if !retained { Darwin.close(fd) } }
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                if errno == EINTR { continue }
                if errno == EWOULDBLOCK { throw NativeChatLibraryError.lockTimedOut }
                throw IO.fail()
            }
            try IO.matches(fd, root, ".session.lock")
            try IO.durableFile(fd); try IO.sync(root)
            sessionDescriptor = fd
            retained = true
        }
    }

    func usesRecoverableSyncTrash() throws -> Bool { try withRoot { try syncEnrolled($0) } }

    func prepare() throws { try withRoot { _ in } }

    func list() throws -> [NativeChatFolderMetadata] {
        try withRoot { root in try list(root, excluding: [], keepUnreadable: false).heads }
    }

    func presentationHeads(excluding excluded: Set<UUID>, hydratedRevisions: [UUID: UInt64]) throws
        -> (heads: [NativeChatFolderMetadata], unreadable: Set<UUID>, tails: [UUID: NativeChatFolderPage]) {
        try withRoot { root in
            let keepUnreadable = try syncEnrolled(root)
            var (heads, unreadable) = try list(root, excluding: excluded, keepUnreadable: keepUnreadable)
            var tails: [UUID: NativeChatFolderPage] = [:]
            // Read changed, already-open tails under the same folder lock as their heads.
            // Cold rows stay cheap, and a live execution is never mistaken for an abandoned one.
            for head in heads {
                guard let revision = hydratedRevisions[head.id], revision != head.revision else { continue }
                do {
                    tails[head.id] = try withChat(root, head.id) { chat in
                        let log = try IO.file(chat, "messages.jsonl"); defer { Darwin.close(log) }
                        return try snapshot(log, head).page
                    }
                } catch where keepUnreadable && Self.isUnreadableChat(error) {
                    unreadable.insert(head.id)
                }
            }
            heads.removeAll { unreadable.contains($0.id) }
            return (heads, unreadable, tails)
        }
    }

    private func list(_ root: Int32, excluding excluded: Set<UUID>, keepUnreadable: Bool) throws
        -> (heads: [NativeChatFolderMetadata], unreadable: Set<UUID>) {
        var unreadable = excluded
        let heads: [NativeChatFolderMetadata] = try IO.names(root).compactMap { name in
            guard let id = UUID(uuidString: name), id.uuidString == name,
                  !excluded.contains(id) else { return nil }
            return try withChat(root, id) { chat in
                guard try !hasFile(chat, "tombstone.json") else { return nil }
                do {
                    if keepUnreadable {
                        guard try hasFile(chat, "meta.json"), try hasFile(chat, "messages.jsonl") else {
                            throw NativeChatLibraryError.corrupt
                        }
                    }
                    return try readHead(chat, id)
                } catch where keepUnreadable && Self.isUnreadableChat(error) {
                    unreadable.insert(id)
                    return nil
                }
            }
        }.sorted {
            if $0.updatedAtMilliseconds == $1.updatedAtMilliseconds { return $0.id.uuidString < $1.id.uuidString }
            return $0.updatedAtMilliseconds > $1.updatedAtMilliseconds
        }
        return (heads, unreadable)
    }

    func metadata(threadID: UUID) throws -> NativeChatFolderMetadata {
        try withRoot { root in try withChat(root, threadID) { try readHead($0, threadID) } }
    }

    func page(threadID: UUID, before: Int64? = nil, limit: Int = recentRecordLimit) throws -> NativeChatFolderPage {
        try withRoot { root in
            try withChat(root, threadID) { chat in
                let current = try readHead(chat, threadID)
                let log = try IO.file(chat, "messages.jsonl"); defer { Darwin.close(log) }
                return try readPage(log, metadata: current, before: before, limit: limit)
            }
        }
    }

    /// Remote history never repairs the journal or follows workspace files.
    func linkedHistoryPage(threadID: UUID, revision: UInt64, before: Int64?) throws -> NativeChatFolderPage {
        try withRoot(readOnly: true) { root in
            try withChat(root, threadID) { chat in
                let head = try state(chat, threadID, repair: false, inspectOnly: true).metadata
                guard head.revision == revision else { throw NativeChatLibraryError.staleThread }
                let log = try IO.file(chat, "messages.jsonl"); defer { Darwin.close(log) }
                return try readPage(log, metadata: head, before: before, limit: 20, maximumScanBytes: 4_194_304)
            }
        }
    }

    func snapshot(threadID: UUID) throws -> NativeChatFolderSnapshot {
        try withRoot { root in
            try withChat(root, threadID) { chat in
                let metadata = try readHead(chat, threadID)
                let log = try IO.file(chat, "messages.jsonl"); defer { Darwin.close(log) }
                return try snapshot(log, metadata)
            }
        }
    }

    func archivedRetryPrompt(threadID: UUID, revision: UInt64, promptID: UUID) throws -> NativeChatMessageRecord {
        try withRoot { root in
            try withChat(root, threadID) { chat in
                let current = try state(chat, threadID).metadata
                guard current.revision == revision else { throw NativeChatLibraryError.staleThread }
                let log = try IO.file(chat, "messages.jsonl"); defer { Darwin.close(log) }
                cacheIndex(try loadIndex(log, current), for: threadID)
                return try archivedRetryPrompt(log, metadata: current, promptID: promptID)
            }
        }
    }

    func transaction(threadID: UUID, id: UUID) throws -> NativeChatFolderTransaction? {
        try withRoot { root in
            try withChat(root, threadID) { chat in
                let metadata = try readHead(chat, threadID)
                let log = try IO.file(chat, "messages.jsonl"); defer { Darwin.close(log) }
                let index = try loadIndex(log, metadata)
                cacheIndex(index, for: threadID)
                guard let entry = index.records[id] else { return nil }
                let (data, _) = try forwardLine(log, at: entry.offset, end: metadata.committedBytes)
                return try decode(data, id: threadID).transaction
            }
        }
    }

    func reviewStorageIdentity(threadID: UUID) throws -> Data {
        try withRoot { root in
            try withChat(root, threadID) { chat in
                _ = try state(chat, threadID)
                var info = stat()
                guard fstat(root, &info) == 0 else { throw IO.fail() }
                return Data(SHA256.hash(data: Data("Fusion.folder-review.v1\0\(rootURL.standardizedFileURL.path)\0\(info.st_dev):\(info.st_ino)".utf8)))
            }
        }
    }

    func create(metadata: NativeChatFolderMetadata,
                initialRecords: [NativeChatFolderTransaction] = [],
                operationID: UUID? = nil) throws -> NativeChatFolderSnapshot {
        let bound = try bindPublication(metadata, operationID: operationID,
            intent: PublicationIntent(kind: "create", metadata: unbound(metadata)), records: initialRecords)
        return try withRoot { root in
            if let replay = try publicationReplay(root, metadata: bound) { return replay }
            var records = initialRecords.makeIterator()
            return try publish(root, metadata: bound) { records.next() }
        }
    }

    /// Streams the source prefix into an unpublished directory. The existing
    /// branch contract carries text only, never source execution authority.
    func clonePrefix(sourceThreadID: UUID, target: NativeChatMessageRecord,
                     expectedSourceRevision: UInt64, metadata: NativeChatFolderMetadata,
                     submitted: NativeChatMessageRecord, operationID: UUID? = nil) throws -> NativeChatFolderSnapshot {
        var bound = try bindPublication(metadata, operationID: operationID,
            intent: PublicationIntent(kind: "clone", metadata: unbound(metadata), sourceThreadID: sourceThreadID,
                sourceRevision: expectedSourceRevision, target: target, submitted: submitted))
        return try withRoot { root in
            if let replay = try publicationReplay(root, metadata: bound) { return replay }
            return try withChat(root, sourceThreadID) { source in
                let current = try state(source, sourceThreadID).metadata
                guard current.revision == expectedSourceRevision else { throw NativeChatLibraryError.staleThread }
                guard metadata.id != sourceThreadID else { throw NativeChatLibraryError.duplicateThreadID }
                bound.madeElsewhere = current.madeElsewhere
                let log = try IO.file(source, "messages.jsonl"); defer { Darwin.close(log) }
                var cursor: Int64 = 0
                var pending: [NativeChatMessageRecord] = []
                var found = false
                return try publish(root, metadata: bound, maximumCount: Self.maximumMessagesPerChat - 1,
                    validatingBranch: true) {
                    if found { return nil }
                    while pending.isEmpty, cursor < current.committedBytes {
                        let (data, next) = try self.forwardLine(log, at: cursor, end: current.committedBytes)
                        pending = try self.decode(data, id: sourceThreadID).transaction.messages
                        cursor = next
                    }
                    guard !pending.isEmpty else { throw NativeChatLibraryError.staleThread }
                    let message = pending.removeFirst()
                    if message.id == target.id {
                        guard try self.encode(message) == self.encode(target) else { throw NativeChatLibraryError.staleThread }
                        found = true
                        return NativeChatFolderTransaction(messages: [submitted], updatedAtMilliseconds: metadata.updatedAtMilliseconds)
                    }
                    let clone = try NativeChatMessageRecord(id: UUID(), role: message.role, content: message.content,
                        createdAtMilliseconds: metadata.createdAtMilliseconds)
                    return NativeChatFolderTransaction(messages: [clone], updatedAtMilliseconds: metadata.updatedAtMilliseconds)
                }
            }
        }
    }

    /// Copy a transcript through a selected message, or keep a Side Chat from its exact source head.
    func clonePrefixThroughMessage(sourceThreadID: UUID, target: NativeChatMessageRecord,
                                   expectedSourceRevision: UInt64, metadata: NativeChatFolderMetadata,
                                   operationID: UUID, appending messages: [NativeChatMessageRecord] = [],
                                   preservingSourceHistory: Bool = false) throws
        -> NativeChatFolderSnapshot {
        let additions = messages.map { NativeChatFolderTransaction(id: $0.id, messages: [$0],
            updatedAtMilliseconds: max($0.createdAtMilliseconds, metadata.updatedAtMilliseconds)) }
        var bound = try bindPublication(metadata, operationID: operationID,
            intent: PublicationIntent(kind: "clone-through-message", metadata: unbound(metadata),
                sourceThreadID: sourceThreadID, sourceRevision: expectedSourceRevision, target: target,
                preservingSourceHistory: preservingSourceHistory ? true : nil),
            records: additions)
        return try withRoot { root in
            if let replay = try publicationReplay(root, metadata: bound) { return replay }
            return try withChat(root, sourceThreadID) { source in
                let current = try state(source, sourceThreadID).metadata
                guard current.revision == expectedSourceRevision else { throw NativeChatLibraryError.staleThread }
                guard metadata.id != sourceThreadID else { throw NativeChatLibraryError.duplicateThreadID }
                bound.madeElsewhere = current.madeElsewhere
                let log = try IO.file(source, "messages.jsonl"); defer { Darwin.close(log) }
                let sourceRolling = try contextFile(source, log: log, metadata: current)?.rolling
                // A retried prompt is sent separately and must not also be in its summary.
                let rolling = metadata.lineage?.kind == .retry && sourceRolling?.throughMessageID == target.id
                    ? nil : sourceRolling
                var cursor: Int64 = 0
                var appended = additions.makeIterator()
                if preservingSourceHistory {
                    var lastMessage: NativeChatMessageRecord?
                    return try publish(root, metadata: bound, rolling: rolling, cancelBeforePublication: true,
                        validatingBranch: true) {
                        try Task.checkCancellation()
                        guard cursor < current.committedBytes else {
                            guard let lastMessage, try self.encode(lastMessage) == self.encode(target) else {
                                throw NativeChatLibraryError.staleThread
                            }
                            return appended.next()
                        }
                        let (data, next) = try self.forwardLine(log, at: cursor, end: current.committedBytes)
                        cursor = next
                        let record = try self.decode(data, id: sourceThreadID).transaction
                        lastMessage = record.messages.last ?? lastMessage
                        // Tool outcomes are historical. A review is bound to the
                        // original chat and its file access, and cannot move to the child.
                        let tools = try record.toolRecords.map { tool in
                            guard tool.review != nil else { return tool }
                            return try NativeChatToolRecord(executionID: tool.executionID, callID: tool.callID,
                                sequence: tool.sequence, toolName: tool.toolName, relativePath: tool.relativePath,
                                requestedAtMilliseconds: tool.requestedAtMilliseconds,
                                outcome: tool.outcome, delivery: tool.delivery)
                        }
                        // Terminal response text was visible in the source, but
                        // its mutation receipt and any unfinished reasoning are
                        // source-owned. Preserve that public text as an ordinary
                        // assistant row at its original position in the journal.
                        let partials = try record.responseStates.compactMap { state -> NativeChatMessageRecord? in
                            guard state.sequence > 0, let receipt = state.lastMutationReceipt,
                                  receipt.kind == .terminalExecution || receipt.kind == .interruptExecution else {
                                return nil
                            }
                            guard receipt.threadID == sourceThreadID,
                                  let execution = record.executions.first(where: { $0.executionID == state.executionID }),
                                  [.cancelled, .error, .interrupted].contains(execution.status),
                                  let completedAt = execution.completedAtMilliseconds else {
                                throw NativeChatLibraryError.invalidExecution
                            }
                            let publicText = NativeChatReasoningContent(state.content,
                                reasoning: execution.unfinishedReasoning, isStreaming: true,
                                canContainUntaggedReasoning: execution.providerKind == NativeLocalProviderKind.litellm.rawValue &&
                                    NativeLiteLLMQwenFamily.matching(execution.modelID) == .qwen38).answer
                            guard !publicText.isEmpty else { return nil }
                            return try NativeChatMessageRecord(
                                id: Self.partialSyncMessageID(chatID: metadata.id, executionID: state.executionID),
                                role: .assistant, content: publicText, createdAtMilliseconds: completedAt)
                        }
                        let executions = try record.executions.map { execution in
                            guard execution.unfinishedReasoning != nil else { return execution }
                            return try NativeChatExecutionRecord(executionID: execution.executionID,
                                userMessageID: execution.userMessageID,
                                assistantMessageID: execution.assistantMessageID,
                                startedAtMilliseconds: execution.startedAtMilliseconds,
                                completedAtMilliseconds: execution.completedAtMilliseconds,
                                providerKind: execution.providerKind, providerID: execution.providerID,
                                modelID: execution.modelID, status: execution.status,
                                finishReason: execution.finishReason, failureCode: execution.failureCode,
                                tokenUsage: execution.tokenUsage, failureDiagnostic: execution.failureDiagnostic)
                        }
                        return NativeChatFolderTransaction(id: record.id,
                            messages: record.messages.map { $0.attachingLocalTaskHandoff(nil) } + partials,
                            executions: executions, responseStates: [],
                            toolRecords: tools, updatedAtMilliseconds: record.updatedAtMilliseconds,
                            toolHistoryVersion: record.toolHistoryVersion,
                            syncAttachmentsByMessageID: record.syncAttachmentsByMessageID)
                    }
                }
                var pending: [NativeChatMessageRecord] = []
                var found = false
                return try publish(root, metadata: bound, rolling: rolling,
                    cancelBeforePublication: true, validatingBranch: true) {
                    try Task.checkCancellation()
                    if found { return appended.next() }
                    while pending.isEmpty, cursor < current.committedBytes {
                        let (data, next) = try self.forwardLine(log, at: cursor, end: current.committedBytes)
                        pending = try self.decode(data, id: sourceThreadID).transaction.messages
                        cursor = next
                    }
                    guard !pending.isEmpty else { throw NativeChatLibraryError.staleThread }
                    let message = pending.removeFirst()
                    if message.id == target.id {
                        guard try self.encode(message) == self.encode(target) else {
                            throw NativeChatLibraryError.staleThread
                        }
                        found = true
                    }
                    // Inert branches omit executions and receipts. A retry link may
                    // rely on that omitted evidence to validate its predecessor.
                    let copied = try message.withoutRetryPredecessor().attachingLocalTaskHandoff(nil)
                    return NativeChatFolderTransaction(messages: [copied],
                        updatedAtMilliseconds: metadata.updatedAtMilliseconds)
                }
            }
        }
    }

    private func unbound(_ metadata: NativeChatFolderMetadata) -> NativeChatFolderMetadata {
        var copy = metadata; copy.operationID = nil; copy.operationDigest = nil
        // The mark says where a chat came from. It is not part of what an operation asked for.
        copy.madeElsewhere = nil
        return copy
    }

    private func bindPublication(_ metadata: NativeChatFolderMetadata, operationID: UUID?,
                                 intent: PublicationIntent,
                                 records: [NativeChatFolderTransaction] = []) throws -> NativeChatFolderMetadata {
        if let operationID, let existing = metadata.operationID, operationID != existing {
            throw NativeChatLibraryError.staleThread
        }
        var bound = metadata
        bound.operationID = operationID ?? metadata.operationID
        guard bound.operationID != nil else {
            guard metadata.operationDigest == nil else { throw NativeChatLibraryError.corrupt }
            return bound
        }
        var hash = SHA256()
        hash.update(data: try encode(intent))
        for record in records {
            hash.update(data: Data([0]))
            hash.update(data: try encode(record))
        }
        bound.operationDigest = Data(hash.finalize())
        if let previous = metadata.operationDigest, previous != bound.operationDigest {
            throw NativeChatLibraryError.staleThread
        }
        return bound
    }

    private func publicationReplay(_ root: Int32, metadata: NativeChatFolderMetadata) throws -> NativeChatFolderSnapshot? {
        try validate(metadata)
        var existing = stat()
        guard fstatat(root, metadata.id.uuidString, &existing, AT_SYMLINK_NOFOLLOW) == 0 else {
            guard errno == ENOENT else { throw IO.fail() }
            return nil
        }
        guard let operationID = metadata.operationID, let digest = metadata.operationDigest else {
            throw NativeChatLibraryError.duplicateThreadID
        }
        return try withChat(root, metadata.id) { chat in
            let current = try state(chat, metadata.id).metadata
            guard current.operationID == operationID, current.operationDigest == digest else {
                throw NativeChatLibraryError.staleThread
            }
            let log = try IO.file(chat, "messages.jsonl"); defer { Darwin.close(log) }
            return try snapshot(log, current)
        }
    }

    private func publish(_ root: Int32, metadata: NativeChatFolderMetadata,
                         maximumCount: Int = maximumMessagesPerChat,
                         rolling: NativeChatFolderRollingCheckpoint? = nil,
                         syncSnapshot: NativeChatSyncSnapshot? = nil,
                         authorizePublication: (@Sendable () throws -> Void)? = nil,
                         syncPublication: NativeMemoryVault.ImportPublication? = nil,
                         cancelBeforePublication: Bool = false,
                         validatingBranch: Bool = false,
                         nextRecord: () throws -> NativeChatFolderTransaction?) throws -> NativeChatFolderSnapshot {
        try validate(metadata)
        guard metadata.messageCount == 0, metadata.committedBytes == 0 else { throw NativeChatLibraryError.corrupt }
        var existing = stat()
        guard fstatat(root, metadata.id.uuidString, &existing, AT_SYMLINK_NOFOLLOW) != 0 else {
            throw NativeChatLibraryError.duplicateThreadID
        }
        guard errno == ENOENT else { throw IO.fail() }
        let staging = try IO.directory(root, ".staging", create: true); defer { Darwin.close(staging) }
        let name = UUID().uuidString
        guard mkdirat(staging, name, 0o700) == 0 else { throw IO.fail() }
        let chat = try IO.directory(staging, name); defer { Darwin.close(chat) }
        // A branch refusal removes its exact unpublished directory.
        defer {
            if validatingBranch, (try? IO.matches(chat, staging, name)) != nil {
                try? IO.removeChat(staging, name: name)
            }
        }
        let log = try IO.file(chat, "messages.jsonl", create: true); defer { Darwin.close(log) }
        var result = metadata
        var index = Index()
        while let record = try nextRecord() {
            let bytes = try encoded(record, metadata: result)
            try admit(record, index: index, count: result.messageCount)
            guard result.messageCount <= maximumCount - record.messages.count else { throw NativeChatLibraryError.messageLimit }
            try IO.write(log, bytes, offset: result.committedBytes)
            advance(&result, record, bytes: bytes.count)
            index.records[record.id] = (try digest(record), result.committedBytes - Int64(bytes.count))
            index.messages.formUnion(record.messages.map(\.id))
        }
        let validatedBranch = try validatingBranch ? validateCompleteBranch(log, metadata: result) : nil
        if let syncSnapshot, let summary = syncSnapshot.chat.summary {
            _ = try writeImportedSyncRolling(summary, messages: syncSnapshot.messages,
                chat: chat, log: log, metadata: result)
        } else if let rolling, rolling.cursor.messageCount <= result.messageCount {
            try writeClonedRolling(rolling, chat: chat, log: log, metadata: result)
        }
        try IO.durableFile(log)
        try writeMetadata(chat, result)
        if let syncSnapshot { try IO.atomic(chat, name: "sync.json", data: encode(syncSnapshot)) }
        try IO.sync(chat); try IO.sync(staging)
        try checkpoint(.stagingSynced)
        if cancelBeforePublication { try Task.checkCancellation() }
        try authorizePublication?()
        try Self.syncPublication(syncPublication) {
            guard renameatx_np(staging, name, root, metadata.id.uuidString, UInt32(RENAME_EXCL)) == 0 else { throw IO.fail() }
        }
        try IO.sync(root); try IO.sync(staging)
        try checkpoint(.chatPublished)
        index.bytes = result.committedBytes; index.inode = UInt64(try IO.info(log).st_ino)
        cacheIndex(index, for: result.id)
        if let validatedBranch { return validatedBranch }
        return try snapshot(log, result)
    }

    /// Check every page and its chronological boundary before publication, using
    /// the same projection that opens a saved folder for the user.
    private func validateCompleteBranch(_ log: Int32, metadata: NativeChatFolderMetadata) throws
        -> NativeChatFolderSnapshot {
        let result = try snapshot(log, metadata)
        var page = result.page
        var newerStart = metadata.updatedAtMilliseconds
        var messages = Set<UUID>()
        while true {
            try Task.checkCancellation()
            let projected = try NativeChatFolderThreadStorage.project(metadata, page.records)
            for record in page.records {
                guard record.toolRecords.allSatisfy({ ($0.review?.binding.threadID ?? metadata.id) == metadata.id }) else {
                    throw NativeChatLibraryError.invalidExecution
                }
                for message in record.messages {
                    guard messages.insert(message.id).inserted else { throw NativeChatLibraryError.duplicateMessageID }
                }
            }
            if let oldest = projected.messages.first, let newest = projected.messages.last {
                guard newest.createdAtMilliseconds <= newerStart else { throw NativeChatLibraryError.invalidTimestamp }
                newerStart = oldest.createdAtMilliseconds
            }
            guard let before = page.nextBefore else { break }
            page = try readPage(log, metadata: metadata, before: before, limit: Self.recentRecordLimit)
        }
        guard messages.count == metadata.messageCount else { throw NativeChatLibraryError.corrupt }
        return result
    }

    private func writeClonedRolling(_ source: NativeChatFolderRollingCheckpoint,
                                    chat: Int32, log: Int32, metadata: NativeChatFolderMetadata,
                                    checkpointData: Data? = nil) throws {
        var offset: Int64 = 0
        var count = 0
        while offset < metadata.committedBytes {
            try Task.checkCancellation()
            let (data, next) = try forwardLine(log, at: offset, end: metadata.committedBytes)
            let messages = try decode(data, id: metadata.id).transaction.messages
            for index in messages.indices {
                count += 1
                guard count == source.cursor.messageCount else { continue }
                let message = messages[index]
                guard message.id == source.throughMessageID,
                      message.createdAtMilliseconds == source.throughMessageCreatedAtMilliseconds else {
                    throw NativeChatLibraryError.corrupt
                }
                let following = index + 1
                let info = try IO.info(log)
                var copied = NativeChatFolderRollingCheckpoint(id: UUID(), threadID: metadata.id,
                    sourceThreadRevision: metadata.revision, throughMessageID: message.id,
                    throughMessageCreatedAtMilliseconds: message.createdAtMilliseconds,
                    sourceDigest: source.sourceDigest, summary: source.summary,
                    createdAtMilliseconds: source.createdAtMilliseconds,
                    cursor: .init(byteOffset: following == messages.count ? next : offset,
                                  messageIndex: following == messages.count ? 0 : following,
                                  messageCount: count),
                    anchor: .init(byteOffset: offset, nextByteOffset: next, messageIndex: index,
                                  digest: Data(SHA256.hash(data: data))),
                    logDevice: UInt64(info.st_dev), logInode: UInt64(info.st_ino))
                copied.integritySHA256 = try rollingIntegrity(copied)
                try validateRolling(copied, log: log, metadata: metadata)
                let data: Data
                if let checkpointData { data = checkpointData }
                else { data = try NativeChatFolderCheckpointCodec.encode(.init(threads: [:])) }
                try writeContextFile(chat, ContextFile(schemaVersion: 1, ownerID: ownerID,
                    threadID: metadata.id, data: data, rolling: copied))
                return
            }
            offset = next
        }
        throw NativeChatLibraryError.corrupt
    }

    private func writeImportedSyncRolling(_ summary: NativeChatSyncSummary,
                                          messages: [NativeChatSyncMessage],
                                          chat: Int32, log: Int32, metadata: NativeChatFolderMetadata,
                                          checkpointData: Data? = nil) throws -> Bool {
        guard !summary.text.isEmpty,
              let index = messages.firstIndex(where: { $0.messageId == summary.throughMessageId }) else { return false }
        var count = 0, offset: Int64 = 0
        var anchored: NativeChatMessageRecord?
        while offset < metadata.committedBytes && anchored == nil {
            let (data, next) = try forwardLine(log, at: offset, end: metadata.committedBytes)
            for message in try decode(data, id: metadata.id).transaction.messages {
                count += 1
                if message.id == summary.throughMessageId { anchored = message; break }
            }
            offset = next
        }
        guard let anchored else { return false }
        guard anchored.createdAtMilliseconds == messages[index].createdAt else {
            throw NativeChatLibraryError.corrupt
        }
        // Imported text is orientation only; the local anchor is rebuilt from this log.
        let digest = Data(SHA256.hash(data: Data("fusion.imported-sync-summary.v1\0\(metadata.id.uuidString)\0\(summary.throughMessageId.uuidString)\0\(summary.text)".utf8)))
        let source = NativeChatFolderRollingCheckpoint(id: UUID(), threadID: metadata.id,
            sourceThreadRevision: metadata.revision, throughMessageID: summary.throughMessageId,
            throughMessageCreatedAtMilliseconds: messages[index].createdAt,
            sourceDigest: digest, summary: summary.text, createdAtMilliseconds: summary.createdAt,
            cursor: .init(byteOffset: 0, messageIndex: 0, messageCount: count),
            anchor: .init(byteOffset: 0, nextByteOffset: 0, messageIndex: 0, digest: Data()),
            logDevice: 0, logInode: 0)
        try writeClonedRolling(source, chat: chat, log: log, metadata: metadata,
            checkpointData: checkpointData)
        return true
    }

    func updateMetadata(_ proposed: NativeChatFolderMetadata,
                        expectedRevision: UInt64) throws -> NativeChatFolderMetadata {
        try withRoot { root in
            try withChat(root, proposed.id) { chat in
                let current = try state(chat, proposed.id).metadata
                guard current.revision == expectedRevision else { throw NativeChatLibraryError.staleThread }
                try validate(proposed)
                guard proposed.createdAtMilliseconds == current.createdAtMilliseconds,
                      proposed.messageCount == current.messageCount, proposed.committedBytes == current.committedBytes,
                      proposed.revision == current.revision, proposed.updatedAtMilliseconds >= current.updatedAtMilliseconds,
                      proposed.operationID == current.operationID, proposed.operationDigest == current.operationDigest,
                      current.revision < UInt64.max else { throw NativeChatLibraryError.staleThread }
                var next = proposed; next.revision += 1
                try writeMetadata(chat, next)
                return next
            }
        }
    }

    func append(threadID: UUID, transaction: NativeChatFolderTransaction, expectedRevision: UInt64,
                authorization: NativeChatCompletionAuthorization? = nil,
                publicationFence: NativeWorkspacePublicationFence? = nil) throws -> NativeChatFolderSnapshot {
        try withRoot { root in
            try withChat(root, threadID) { chat in
                var current = try state(chat, threadID).metadata
                let log = try IO.file(chat, "messages.jsonl"); defer { Darwin.close(log) }
                var index = try loadIndex(log, current)
                let transactionDigest = try digest(transaction)
                if let prior = index.records[transaction.id] {
                    guard prior.digest == transactionDigest else { throw NativeChatLibraryError.staleThread }
                    cacheIndex(index, for: threadID)
                    return try snapshot(log, current)
                }
                guard current.revision == expectedRevision else { throw NativeChatLibraryError.staleThread }
                try admit(transaction, index: index, count: current.messageCount)
                var retrySources = Set<UUID>()
                for message in transaction.messages {
                    guard let sourceID = message.previousAttemptMessageID else { continue }
                    guard retrySources.insert(sourceID).inserted else { throw NativeChatLibraryError.invalidExecution }
                    let source = try archivedRetryPrompt(log, metadata: current, promptID: sourceID)
                    guard source.content.utf8.elementsEqual(message.content.utf8) else {
                        throw NativeChatLibraryError.invalidExecution
                    }
                }
                let bytes = try encoded(transaction, metadata: current)
                var publicationAttempted = false
                do {
                    // The final newline publishes the complete logical transaction. For
                    // multipart records it closes the commit trailer; uncommitted
                    // parts are ignored and repaired as one suffix on reopening.
                    guard ftruncate(log, off_t(current.committedBytes)) == 0 else { throw IO.fail() }
                    try IO.write(log, Data(bytes.dropLast()), offset: current.committedBytes)
                    let publish = {
                        publicationAttempted = true
                        try IO.write(log, Data([10]), offset: current.committedBytes + Int64(bytes.count - 1))
                    }
                    if let authorization { try authorization.performCommit(publish) }
                    else if let publicationFence {
                        try publicationFence.performAuthorized(grantID: publicationFence.grantID, operation: publish)
                    } else { try publish() }
                    try IO.durableFile(log)
                    try checkpoint(.logSynced)
                    try appendCheckpoint(.logSynced, transaction)
                    advance(&current, transaction, bytes: bytes.count)
                    try writeMetadata(chat, current)
                    try checkpoint(.metadataPublished)
                    index.records[transaction.id] = (transactionDigest, current.committedBytes - Int64(bytes.count))
                    index.messages.formUnion(transaction.messages.map(\.id)); index.bytes = current.committedBytes
                    cacheIndex(index, for: threadID)
                    return try snapshot(log, current)
                } catch {
                    if publicationAttempted, transaction.runReceipt != nil {
                        throw NativeChatFolderPublicationUncertain(underlying: error)
                    }
                    throw error
                }
            }
        }
    }

    func delete(threadID: UUID, expectedRevision: UInt64, operationID: UUID? = nil, requestedByPerson: Bool = false) throws {
        try withRoot { root in
            let localOnly = try !syncEnrolled(root)
            let trashName = localOnly ? ".local-trash" : ".sync-trash"
            let trash = try IO.directory(root, trashName, create: true); defer { Darwin.close(trash) }
            if try IO.names(trash).contains(threadID.uuidString) {
                if localOnly && operationID == nil { throw NativeChatLibraryError.threadNotFound }
                let saved = try readSyncTombstone(trash, threadID, localOnly: localOnly)
                guard operationID != nil, expectedRevision < UInt64.max,
                      saved.revision == expectedRevision + 1 else {
                    throw NativeChatLibraryError.staleThread
                }
                return
            }
            do {
                try withChat(root, threadID) { chat in
                    let current = try state(chat, threadID).metadata
                    guard current.revision == expectedRevision, current.revision < UInt64.max else {
                        throw NativeChatLibraryError.staleThread
                    }
                    let tombstone = NativeChatSyncTombstone(chatId: threadID,
                        revision: current.revision + 1,
                        deletedAt: try NativeChatMessageRecord.milliseconds(Date()),
                        localOnly: localOnly ? true : nil,
                        requestedByPerson: !localOnly && requestedByPerson ? true : nil)
                    try IO.atomic(chat, name: "tombstone.json", data: encode(tombstone))
                    try IO.matches(chat, root, threadID.uuidString)
                    guard renameatx_np(root, threadID.uuidString, trash, threadID.uuidString,
                                       UInt32(RENAME_EXCL)) == 0 else { throw IO.fail() }
                    try IO.sync(root); try IO.sync(trash)
                    _ = takeIndex(threadID)
                    if localOnly { try checkpoint(.deletionRenamed) }
                }
            } catch NativeChatLibraryError.threadNotFound where localOnly && operationID != nil && expectedRevision > 0 {
                return
            }
        }
    }

    func setSyncEnrollmentMarker() throws {
        try withRoot { root in
            guard try !syncEnrolled(root) else { return }
            try IO.atomic(root, name: ".sync-enrolled.json",
                data: encode(SyncEnrollment(schemaVersion: 1, ownerID: ownerID)))
        }
    }

    private func syncEnrolled(_ root: Int32) throws -> Bool {
        guard try hasFile(root, ".sync-enrolled.json") else { return false }
        let file = try IO.file(root, ".sync-enrolled.json"); defer { Darwin.close(file) }
        let size = try IO.info(file).st_size
        guard size <= 4_096 else { throw NativeChatLibraryError.corrupt }
        let marker = try JSONDecoder().decode(SyncEnrollment.self,
            from: IO.read(file, offset: 0, count: Int(size)))
        guard marker.schemaVersion == 1, marker.ownerID == ownerID else {
            throw NativeChatLibraryError.wrongOwner
        }
        return true
    }

    /// An exact local chats-v2 copy. Re-enrollment explicitly permits a validated
    /// existing marker and preserves it in the new backup.
    func createPreOptInSyncBackup(destination: URL, allowEnrolled: Bool = false) throws {
        guard destination.isFileURL, (destination.host ?? "").isEmpty,
              destination.query == nil, destination.fragment == nil,
              !destination.lastPathComponent.isEmpty,
              destination.lastPathComponent != ".", destination.lastPathComponent != ".." else {
            throw NativeChatLibraryError.unsafeStorage
        }
        let storagePath = rootURL.appendingPathComponent("chats-v2", isDirectory: true).standardizedFileURL.path
        let destinationPath = destination.standardizedFileURL.path
        guard destinationPath != storagePath, !destinationPath.hasPrefix(storagePath + "/") else {
            throw NativeChatLibraryError.unsafeStorage
        }
        try withRoot { root in
            let enrolled = try syncEnrolled(root)
            guard allowEnrolled || !enrolled else { throw NativeChatLibraryError.staleThread }
            let parentURL = destination.deletingLastPathComponent()
            let parent = try IO.parent(parentURL, create: false); defer { Darwin.close(parent) }
            let name = destination.lastPathComponent
            var existing = stat()
            guard fstatat(parent, name, &existing, AT_SYMLINK_NOFOLLOW) != 0,
                  errno == ENOENT else { throw NativeChatLibraryError.unsafeStorage }
            let temporary = ".sync-backup-\(UUID().uuidString).tmp"
            guard mkdirat(parent, temporary, 0o700) == 0 else { throw IO.fail() }
            let staged = try IO.directory(parent, temporary); defer { Darwin.close(staged) }
            let backup = try IO.directory(staged, "chats-v2", create: true); defer { Darwin.close(backup) }
            do {
                try copySyncNamedFile(".owner.json", from: root, into: backup)
                for entry in try IO.names(root) {
                    if entry == ".sync-enrolled.json", allowEnrolled, enrolled {
                        try copySyncNamedFile(entry, from: root, into: backup, maximumBytes: 4_096)
                    } else if entry == ".legacy-detached.json" {
                        // The retired migration marker carries no authority. Preserve its exact bytes.
                        try copySyncNamedFile(entry, from: root, into: backup, maximumBytes: 4_096)
                    } else if entry == ".sync-trash" || entry == ".local-trash" {
                        let source = try IO.directory(root, entry); defer { Darwin.close(source) }
                        let target = try IO.directory(backup, entry, create: true); defer { Darwin.close(target) }
                        for name in try IO.names(source) {
                            guard let id = UUID(uuidString: name), id.uuidString == name else {
                                throw NativeChatSyncUnexpectedItem(name)
                            }
                            _ = try readSyncTombstone(source, id, localOnly: entry == ".local-trash")
                            try copySyncChat(name, from: source, into: target)
                        }
                    } else if let id = UUID(uuidString: entry), id.uuidString == entry {
                        let chat = try IO.directory(root, entry); defer { Darwin.close(chat) }
                        _ = try readHead(chat, id)
                        try copySyncChat(entry, from: root, into: backup)
                    } else if ![".owner.json", ".lock", ".session.lock", ".trash", ".staging"].contains(entry) &&
                              !(entry.hasPrefix(".meta-") && entry.hasSuffix(".tmp")) {
                        throw NativeChatSyncUnexpectedItem(entry)
                    }
                }
                try IO.sync(backup); try IO.sync(staged)
                guard renameatx_np(parent, temporary, parent, name, UInt32(RENAME_EXCL)) == 0 else {
                    throw IO.fail()
                }
                try IO.sync(parent)
            } catch {
                try? FileManager.default.removeItem(at: parentURL.appendingPathComponent(temporary))
                throw error
            }
        }
    }

    private func copySyncChat(_ name: String, from source: Int32, into target: Int32) throws {
        let original = try IO.directory(source, name); defer { Darwin.close(original) }
        let copy = try IO.directory(target, name, create: true); defer { Darwin.close(copy) }
        for file in try IO.names(original) {
            guard ["meta.json", "messages.jsonl", "context.json", "sync.json", "tombstone.json"].contains(file) else {
                throw NativeChatSyncUnexpectedItem(file)
            }
            try copySyncNamedFile(file, from: original, into: copy)
        }
        try IO.sync(copy)
    }

    private func copySyncNamedFile(_ name: String, from source: Int32, into target: Int32,
                                   maximumBytes: Int64 = .max) throws {
        let original = try IO.file(source, name); defer { Darwin.close(original) }
        let size = try IO.info(original).st_size
        guard size <= maximumBytes else { throw NativeChatLibraryError.documentTooLarge }
        let copy = try IO.file(target, name, create: true); defer { Darwin.close(copy) }
        try copySyncFile(original, into: copy, bytes: size)
        try IO.durableFile(copy)
    }

    func syncSnapshot(threadID: UUID) throws -> NativeChatSyncSnapshot {
        try withRoot { root in
            try withChat(root, threadID) { chat in
                guard try !hasFile(chat, "tombstone.json") else { throw NativeChatLibraryError.threadNotFound }
                let head = try readHead(chat, threadID)
                return try syncSnapshot(chat: chat, metadata: head)
            }
        }
    }

    func syncThreadIDs() throws -> [UUID] {
        try withRoot { root in
            let trash = try IO.directory(root, ".sync-trash", create: true); defer { Darwin.close(trash) }
            let removed = try IO.names(trash).map { name in
                guard let id = UUID(uuidString: name), id.uuidString == name else {
                    throw NativeChatSyncUnexpectedItem(name)
                }
                return id
            }
            let active = try IO.names(root).compactMap { name -> UUID? in
                guard let id = UUID(uuidString: name), id.uuidString == name else { return nil }
                return id
            }
            return Set(active + removed).sorted { $0.uuidString < $1.uuidString }
        }
    }

    func inspectChatForSync(threadID id: UUID) throws -> NativeChatSyncLocalChat {
        try withRoot { root in
            do {
                return try withChat(root, id) { try inspectChatForSync($0, id: id, removed: false) }
            } catch NativeChatLibraryError.threadNotFound {
                let trash = try IO.directory(root, ".sync-trash", create: true); defer { Darwin.close(trash) }
                do { return try withChat(trash, id) { try inspectChatForSync($0, id: id, removed: true) } }
                catch NativeChatLibraryError.threadNotFound { return .absent }
            }
        }
    }

    private func inspectChatForSync(_ chat: Int32, id: UUID, removed: Bool) throws -> NativeChatSyncLocalChat {
        var title: String?
        do {
            guard try hasFile(chat, "meta.json"), try hasFile(chat, "messages.jsonl") else {
                throw NativeChatLibraryError.corrupt
            }
            let saved = try readMetadata(chat, id)
            title = saved.title
            let head = try state(chat, id, inspectOnly: true, savedMetadata: saved).metadata
            let hasTombstone = try hasFile(chat, "tombstone.json")
            if removed || hasTombstone {
                guard hasTombstone else { throw NativeChatLibraryError.corrupt }
                let tombstone = try readTombstone(chat, id, localOnly: removed ? false : nil)
                if tombstone.localOnly == true { return .absent }
                return .removed(tombstone, try syncSnapshot(chat: chat, metadata: head))
            }
            return .active(try syncSnapshot(chat: chat, metadata: head))
        } catch where Self.isUnreadableChat(error) {
            if let title, (try? validateTitle(title)) != nil { return .unreadable(title) }
            return .unreadable("Chat \(id.uuidString.lowercased())")
        }
    }

    func syncTombstones(excluding excluded: Set<UUID>) throws -> [NativeChatSyncTombstone] {
        try withRoot { root in
            let trash = try IO.directory(root, ".sync-trash", create: true); defer { Darwin.close(trash) }
            return try IO.names(trash).compactMap { name in
                guard let id = UUID(uuidString: name), id.uuidString == name else {
                    throw NativeChatSyncUnexpectedItem(name)
                }
                guard !excluded.contains(id) else { return nil }
                return try withChat(trash, id) { chat in
                    do {
                        guard try hasFile(chat, "tombstone.json") else { return nil }
                        return try readTombstone(chat, id, localOnly: false)
                    } catch where Self.isUnreadableChat(error) { return nil }
                }
            }
        }
    }

    private static func isUnreadableChat(_ error: Error) -> Bool {
        switch error {
        case NativeChatLibraryError.corrupt, NativeChatLibraryError.invalidMessage,
             NativeChatLibraryError.invalidTitle, NativeChatLibraryError.invalidTimestamp,
             NativeChatLibraryError.documentTooLarge, NativeChatLibraryError.duplicateMessageID,
             NativeChatLibraryError.invalidExecution, NativeChatLibraryError.unsupportedSchema,
             is DecodingError:
            return true
        default:
            return false
        }
    }

    func mergeSyncSnapshot(_ incoming: NativeChatSyncSnapshot,
                           expectedLocalRevision: UInt64?, preferRemoteMetadata: Bool = false,
                           replaceSummary: Bool = false, authorize: @escaping @Sendable () throws -> Void = {},
                           publication: NativeMemoryVault.ImportPublication? = nil) throws -> NativeChatSyncMergeResult {
        try incoming.validate()
        guard try encode(incoming).count <= Self.maximumSyncSnapshotBytes else {
            throw NativeChatLibraryError.documentTooLarge
        }
        return try withRoot { root in
            var info = stat()
            let exists = fstatat(root, incoming.chat.chatId.uuidString, &info, AT_SYMLINK_NOFOLLOW) == 0
            if !exists, errno != ENOENT { throw IO.fail() }
            if !exists {
                guard expectedLocalRevision == nil else { throw NativeChatLibraryError.staleThread }
                var head = NativeChatFolderMetadata(ownerID: ownerID, id: incoming.chat.chatId,
                    title: incoming.chat.title, titleIsUserDefined: true, pinned: incoming.chat.pinned,
                    archived: incoming.chat.archived, createdAtMilliseconds: incoming.chat.createdAt,
                    updatedAtMilliseconds: incoming.chat.updatedAt)
                head.madeElsewhere = true
                var records = try syncTransactions(incoming.messages, updatedAt: incoming.chat.updatedAt).makeIterator()
                _ = try publish(root, metadata: head, syncSnapshot: incoming,
                    authorizePublication: authorize, syncPublication: publication) { records.next() }
                return .applied(head.id)
            }
            return try withChat(root, incoming.chat.chatId) { chat in
                guard try !hasFile(chat, "tombstone.json") else { throw NativeChatLibraryError.staleThread }
                let head = try state(chat, incoming.chat.chatId).metadata
                guard expectedLocalRevision == head.revision else { throw NativeChatLibraryError.staleThread }
                let local = try syncSnapshot(chat: chat, metadata: head)
                let localByID = Dictionary(uniqueKeysWithValues: local.messages.map { ($0.messageId, $0) })
                let incomingByID = Dictionary(uniqueKeysWithValues: incoming.messages.map { ($0.messageId, $0) })
                let latestLocalMessageAt = local.messages.map(\.createdAt).max() ?? 0
                let differentIdentity = local.chat.createdAt != incoming.chat.createdAt
                let divergent = differentIdentity || incoming.messages.contains { remote in
                    guard let saved = localByID[remote.messageId] else {
                        return remote.createdAt < latestLocalMessageAt
                    }
                    return saved.role != remote.role || saved.createdAt != remote.createdAt ||
                        !saved.hostedText.utf8.elementsEqual(remote.hostedText.utf8) ||
                        Data((saved.reasoningSummary ?? "").utf8) != Data((remote.reasoningSummary ?? "").utf8) ||
                        (saved.citations != nil && remote.citations != nil && saved.citations != remote.citations) ||
                        (saved.toolSummaries != nil && remote.toolSummaries != nil && saved.toolSummaries != remote.toolSummaries) ||
                        (saved.attachments != nil && remote.attachments != nil && saved.attachments != remote.attachments) ||
                        (saved.status != nil && remote.status != nil &&
                         (saved.status == .completed ? nil : saved.status) !=
                         (remote.status == .completed ? nil : remote.status)) ||
                        (saved.attachmentDetailsUnavailable != nil && remote.attachmentDetailsUnavailable != nil &&
                         saved.attachmentDetailsUnavailable != remote.attachmentDetailsUnavailable)
                }
                if divergent {
                    let copyID = try conflictCopyID(localID: head.id, incoming: incoming,
                                                    differentIdentity: differentIdentity)
                    let title = NativeChatThreadRecord.derivedTitle(from: "Conflicted copy of \(incoming.chat.title)")
                    let copy = NativeChatSyncSnapshot(chat: .init(chatId: copyID, revision: 1,
                        title: title, createdAt: incoming.chat.createdAt, updatedAt: incoming.chat.updatedAt,
                        pinned: incoming.chat.pinned, archived: incoming.chat.archived, summary: incoming.chat.summary),
                        messages: incoming.messages.map { $0.rebound(to: copyID) })
                    var head = NativeChatFolderMetadata(ownerID: ownerID, id: copyID,
                        title: title, titleIsUserDefined: true, pinned: incoming.chat.pinned,
                        archived: incoming.chat.archived, createdAtMilliseconds: incoming.chat.createdAt,
                        updatedAtMilliseconds: incoming.chat.updatedAt)
                    head.madeElsewhere = true
                    var copyInfo = stat()
                    if fstatat(root, copyID.uuidString, &copyInfo, AT_SYMLINK_NOFOLLOW) == 0 {
                        let saved = try withChat(root, copyID) {
                            try inspectChatForSync($0, id: copyID, removed: false)
                        }
                        if case .unreadable(let savedTitle) = saved {
                            return .unreadableConflictCopy(copyID, savedTitle)
                        }
                        guard let prior = saved.snapshot, prior.chat.createdAt == copy.chat.createdAt,
                              prior.messages == copy.messages else { throw NativeChatLibraryError.staleThread }
                        return .conflictedCopy(copyID)
                    }
                    guard errno == ENOENT else { throw IO.fail() }
                    let trash = try IO.directory(root, ".sync-trash", create: true)
                    defer { Darwin.close(trash) }
                    guard fstatat(trash, copyID.uuidString, &copyInfo, AT_SYMLINK_NOFOLLOW) != 0,
                          errno == ENOENT else { throw NativeChatLibraryError.staleThread }
                    var records = try syncTransactions(copy.messages, updatedAt: copy.chat.updatedAt).makeIterator()
                    _ = try publish(root, metadata: head, syncSnapshot: copy,
                        authorizePublication: authorize, syncPublication: publication) { records.next() }
                    return .conflictedCopy(copyID)
                }
                let newMessages = incoming.messages.filter { localByID[$0.messageId] == nil }
                let preferRemote = preferRemoteMetadata
                let combined = local.messages.map { saved in
                    guard let remote = incomingByID[saved.messageId] else { return saved }
                    return NativeChatSyncMessage(chatId: head.id, messageId: saved.messageId,
                        createdAt: saved.createdAt, role: saved.role, text: saved.text,
                        reasoningSummary: saved.reasoningSummary,
                        citations: remote.citations ?? saved.citations,
                        toolSummaries: remote.toolSummaries ?? saved.toolSummaries,
                        attachments: remote.attachments ?? saved.attachments,
                        status: remote.status ?? saved.status,
                        attachmentDetailsUnavailable: remote.attachmentDetailsUnavailable ?? saved.attachmentDetailsUnavailable)
                } + newMessages
                let replacesLocalSummary = preferRemote && replaceSummary
                var suppressedThrough = local.localSummarySuppressedThrough
                if replacesLocalSummary, let previous = local.chat.summary {
                    suppressedThrough = max(suppressedThrough ?? 0, previous.createdAt)
                }
                let summary = replacesLocalSummary ? incoming.chat.summary
                    : (preferRemote ? incoming.chat.summary ?? local.chat.summary : local.chat.summary ?? incoming.chat.summary)
                let proposed = NativeChatSyncSnapshot(chat: .init(chatId: head.id, revision: head.revision,
                    title: preferRemote ? incoming.chat.title : local.chat.title,
                    createdAt: head.createdAtMilliseconds,
                    updatedAt: max(head.updatedAtMilliseconds, incoming.chat.updatedAt),
                    pinned: preferRemote ? incoming.chat.pinned : local.chat.pinned,
                    archived: preferRemote ? incoming.chat.archived : local.chat.archived,
                    summary: summary), messages: combined, localSummarySuppressedThrough: suppressedThrough)
                try proposed.validate()
                guard proposed != local else { return .unchanged }
                try stageSyncMerge(root: root, chat: chat, metadata: head, snapshot: proposed,
                    newMessages: newMessages, authorize: authorize, publication: publication)
                return .applied(head.id)
            }
        }
    }

    private func syncTransactions(_ messages: [NativeChatSyncMessage], updatedAt: Int64) throws
        -> [NativeChatFolderTransaction] {
        var transactions: [NativeChatFolderTransaction] = []
        for start in stride(from: 0, to: messages.count, by: 2) {
            let records = try messages[start..<min(start + 2, messages.count)].map { try $0.nativeRecord() }
            transactions.append(.init(messages: records,
                updatedAtMilliseconds: max(updatedAt, records.map(\.createdAtMilliseconds).max() ?? 0)))
        }
        return transactions
    }

    private func conflictCopyID(localID: UUID, incoming: NativeChatSyncSnapshot,
                                differentIdentity: Bool) throws -> UUID {
        var source = Data("fusion.sync-conflict.v1\0".utf8)
        source.append(Data(localID.uuidString.utf8))
        source.append(Data(incoming.chat.chatId.uuidString.utf8))
        if differentIdentity { source.append(Data("\0\(incoming.chat.createdAt)\0".utf8)) }
        source.append(try encode(incoming.messages))
        var digest = Array(SHA256.hash(data: source).prefix(16))
        digest[6] = (digest[6] & 0x0f) | 0x50
        digest[8] = (digest[8] & 0x3f) | 0x80
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        guard let id = UUID(uuidString: "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20))") else {
            throw NativeChatLibraryError.corrupt
        }
        return id
    }

    private func stageSyncMerge(root: Int32, chat: Int32, metadata head: NativeChatFolderMetadata,
                                snapshot: NativeChatSyncSnapshot,
                                newMessages: [NativeChatSyncMessage],
                                authorize: @Sendable () throws -> Void,
                                publication: NativeMemoryVault.ImportPublication?) throws {
        let staging = try IO.directory(root, ".staging", create: true); defer { Darwin.close(staging) }
        let name = UUID().uuidString
        guard mkdirat(staging, name, 0o700) == 0 else { throw IO.fail() }
        defer { try? IO.removeChat(staging, name: name) }
        let staged = try IO.directory(staging, name); defer { Darwin.close(staged) }
        let source = try IO.file(chat, "messages.jsonl"); defer { Darwin.close(source) }
        let log = try IO.file(staged, "messages.jsonl", create: true); defer { Darwin.close(log) }
        let priorContext = try contextFile(chat, log: source, metadata: head, forSync: true)
        try copySyncFile(source, into: log, bytes: head.committedBytes)
        var next = head
        for transaction in try syncTransactions(newMessages, updatedAt: snapshot.chat.updatedAt) {
            let bytes = try encoded(transaction, metadata: next)
            try IO.write(log, bytes, offset: next.committedBytes)
            advance(&next, transaction, bytes: bytes.count)
        }
        if newMessages.isEmpty {
            guard next.revision < UInt64.max else { throw NativeChatLibraryError.revisionOverflow }
            next.revision += 1
        }
        next.title = snapshot.chat.title
        next.titleIsUserDefined = true
        next.pinned = snapshot.chat.pinned; next.archived = snapshot.chat.archived
        next.updatedAtMilliseconds = max(next.updatedAtMilliseconds, snapshot.chat.updatedAt)
        let importedRolling: Bool
        if let summary = snapshot.chat.summary,
           summary.createdAt > (priorContext?.rolling?.createdAtMilliseconds ?? -1) {
            importedRolling = try writeImportedSyncRolling(summary, messages: snapshot.messages,
                chat: staged, log: log, metadata: next, checkpointData: priorContext?.data)
        } else { importedRolling = false }
        if !importedRolling, let priorContext {
            if let rolling = priorContext.rolling {
                try writeClonedRolling(rolling, chat: staged, log: log, metadata: next,
                    checkpointData: priorContext.data)
            } else {
                try writeContextFile(staged, ContextFile(schemaVersion: 1, ownerID: ownerID,
                    threadID: head.id, data: priorContext.data))
            }
        }
        let revised = NativeChatSyncSnapshot(chat: .init(chatId: head.id, revision: next.revision,
            title: next.title, createdAt: next.createdAtMilliseconds,
            updatedAt: next.updatedAtMilliseconds, pinned: next.pinned,
            archived: next.archived, summary: snapshot.chat.summary), messages: snapshot.messages,
            localSummarySuppressedThrough: snapshot.localSummarySuppressedThrough)
        let portableBytes = try encode(revised)
        guard next.committedBytes <= Self.maximumSyncSnapshotBytes,
              portableBytes.count <= Self.maximumSyncSnapshotBytes else {
            throw NativeChatLibraryError.documentTooLarge
        }
        try IO.durableFile(log)
        try writeMetadata(staged, next)
        try IO.atomic(staged, name: "sync.json", data: portableBytes)
        try IO.sync(staged); try IO.sync(staging)
        try authorize()
        try Self.syncPublication(publication) {
            guard renameatx_np(staging, name, root, head.id.uuidString, UInt32(RENAME_SWAP)) == 0 else {
                throw IO.fail()
            }
        }
        try IO.sync(root); try IO.sync(staging)
        _ = takeIndex(head.id)
        try IO.removeChat(staging, name: name)
    }

    private func copySyncFile(_ source: Int32, into target: Int32, bytes: Int64) throws {
        var offset: Int64 = 0
        while offset < bytes {
            let count = Int(min(1_024 * 1_024, bytes - offset))
            try IO.write(target, IO.read(source, offset: offset, count: count), offset: offset)
            offset += Int64(count)
        }
    }

    private func syncSnapshot(chat: Int32, metadata head: NativeChatFolderMetadata) throws
        -> NativeChatSyncSnapshot {
        guard head.committedBytes <= Self.maximumSyncSnapshotBytes,
              head.messageCount <= Self.maximumSyncSnapshotMessages else {
            throw NativeChatLibraryError.documentTooLarge
        }
        let log = try IO.file(chat, "messages.jsonl"); defer { Darwin.close(log) }
        var before: Int64?
        var pages: [[NativeChatFolderTransaction]] = []
        repeat {
            let page = try readPage(log, metadata: head, before: before, limit: Self.recentRecordLimit)
            pages.append(page.records)
            before = page.nextBefore
        } while before != nil
        let chronological = pages.reversed().flatMap { $0.reversed() }
        var executions: [String: NativeChatExecutionRecord] = [:]
        var responses: [String: NativeChatResponseState] = [:]
        var tools: [String: NativeChatToolRecord] = [:]
        var attachmentDetails: [UUID: [NativeChatSyncAttachment]] = [:]
        for transaction in chronological {
            for execution in transaction.executions { executions[execution.executionID] = execution }
            for response in transaction.responseStates { responses[response.executionID] = response }
            for tool in transaction.toolRecords { tools[tool.id] = tool }
            for (id, attachments) in transaction.syncAttachmentsByMessageID ?? [:] {
                attachmentDetails[id] = attachments
            }
        }
        let unfinished = Set(executions.values.filter { $0.status == .running }.flatMap {
            [$0.userMessageID] + [$0.assistantMessageID].compactMap { $0 }
        })
        var completedAssistant: [UUID: String] = [:]
        for execution in executions.values where execution.status == .complete {
            if let id = execution.assistantMessageID { completedAssistant[id] = execution.executionID }
        }
        let summaries = Dictionary(grouping: tools.values.filter { $0.outcome != nil }, by: \.executionID)
        let sidecar: NativeChatSyncSnapshot?
        if try hasFile(chat, "sync.json") {
            let fd = try IO.file(chat, "sync.json"); defer { Darwin.close(fd) }
            let size = try IO.info(fd).st_size
            guard size <= Self.maximumSyncSnapshotBytes else { throw NativeChatLibraryError.documentTooLarge }
            sidecar = try JSONDecoder().decode(NativeChatSyncSnapshot.self,
                from: IO.read(fd, offset: 0, count: Int(size)))
            try sidecar?.validate()
            guard sidecar?.chat.chatId == head.id else { throw NativeChatLibraryError.corrupt }
        } else { sidecar = nil }
        let extras = Dictionary(uniqueKeysWithValues: (sidecar?.messages ?? []).map { ($0.messageId, $0) })
        var terminalByPrompt: [UUID: [NativeChatExecutionRecord]] = [:]
        for execution in executions.values where [.error, .cancelled, .interrupted].contains(execution.status) &&
            responses[execution.executionID]?.content.isEmpty == false {
            terminalByPrompt[execution.userMessageID, default: []].append(execution)
        }
        let messages = chronological.flatMap(\.messages).filter { !unfinished.contains($0.id) }.flatMap { native
            -> [NativeChatSyncMessage] in
            let extra = extras[native.id]
            let matches = extra?.role == native.role && extra?.createdAt == native.createdAtMilliseconds &&
                extra.map { Data($0.nativeContent.utf8) == Data(native.content.utf8) } == true
            let toolSummary = completedAssistant[native.id].flatMap { summaries[$0] }?.sorted { $0.sequence < $1.sequence }
                .map { "\($0.toolName): \($0.outcome!.status.rawValue)" }
            let citationLabels = native.memoryCitation?.paths.map {
                NativeChatSyncCitation(label: ($0 as NSString).lastPathComponent, url: nil)
            }
            let attachments = attachmentDetails[native.id] ?? (matches ? extra?.attachments : nil)
            let ordinary = NativeChatSyncMessage(chatId: head.id, messageId: native.id,
                createdAt: native.createdAtMilliseconds, role: native.role,
                text: matches ? (extra?.text ?? native.content) : native.content,
                reasoningSummary: matches ? extra?.reasoningSummary : nil,
                citations: matches ? (extra?.citations ?? citationLabels) : citationLabels,
                toolSummaries: matches ? (extra?.toolSummaries ?? toolSummary) : toolSummary,
                attachments: attachments, status: matches ? extra?.status : nil,
                attachmentDetailsUnavailable: native.composerAttachmentsIncluded && attachments == nil ? true : nil)
            guard native.role == .user else { return [ordinary] }
            let partials = (terminalByPrompt[native.id] ?? []).sorted {
                $0.startedAtMilliseconds == $1.startedAtMilliseconds
                    ? $0.executionID < $1.executionID
                    : $0.startedAtMilliseconds < $1.startedAtMilliseconds
            }.compactMap { execution -> NativeChatSyncMessage? in
                guard let response = responses[execution.executionID] else { return nil }
                let id = Self.partialSyncMessageID(chatID: head.id, executionID: execution.executionID)
                let status: NativeChatSyncMessageStatus = execution.status == .error ? .failed : .partial
                return NativeChatSyncMessage(chatId: head.id, messageId: id,
                    createdAt: execution.completedAtMilliseconds ?? execution.startedAtMilliseconds,
                    role: .assistant, text: response.content,
                    toolSummaries: summaries[execution.executionID]?.sorted { $0.sequence < $1.sequence }
                        .map { "\($0.toolName): \($0.outcome!.status.rawValue)" }, status: status)
            }
            return [ordinary] + partials
        }
        let rolling = try contextFile(chat, log: log, metadata: head, forSync: true)?.rolling
        let rollingSummary: NativeChatSyncSummary?
        if let rolling, rolling.createdAtMilliseconds > (sidecar?.localSummarySuppressedThrough ?? -1),
           messages.contains(where: { $0.messageId == rolling.throughMessageID }) {
            rollingSummary = .init(text: rolling.summary, throughMessageId: rolling.throughMessageID,
                createdAt: rolling.createdAtMilliseconds)
        } else { rollingSummary = nil }
        let sidecarSummary = sidecar?.chat.summary
        let summary = (sidecarSummary?.createdAt ?? -1) > (rollingSummary?.createdAt ?? -1)
            ? sidecarSummary : rollingSummary
        let snapshot = NativeChatSyncSnapshot(chat: .init(chatId: head.id, revision: head.revision,
            title: head.title, createdAt: head.createdAtMilliseconds, updatedAt: head.updatedAtMilliseconds,
            pinned: head.pinned, archived: head.archived, summary: summary), messages: messages,
            localSummarySuppressedThrough: sidecar?.localSummarySuppressedThrough)
        try snapshot.validate()
        return snapshot
    }

    private static func partialSyncMessageID(chatID: UUID, executionID: String) -> UUID {
        var digest = Array(SHA256.hash(data: Data("fusion.sync-partial.v1\0\(chatID.uuidString)\0\(executionID)".utf8)).prefix(16))
        digest[6] = (digest[6] & 0x0f) | 0x50
        digest[8] = (digest[8] & 0x3f) | 0x80
        return UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
                           digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
    }

    func syncTrash(threadID: UUID, expectedRevision: UInt64,
                   deletedAt: Int64, verifyTranscript: Bool = false,
                   authorize: @Sendable () throws -> Void = {},
                   publication: NativeMemoryVault.ImportPublication? = nil) throws -> NativeChatSyncTombstone {
        guard deletedAt >= 0, expectedRevision < UInt64.max else { throw NativeChatLibraryError.invalidTimestamp }
        return try withRoot { root in
            let trash = try IO.directory(root, ".sync-trash", create: true); defer { Darwin.close(trash) }
            if try IO.names(trash).contains(threadID.uuidString) {
                let saved = try readSyncTombstone(trash, threadID)
                guard saved.revision == expectedRevision + 1,
                      saved.deletedAt == deletedAt else { throw NativeChatLibraryError.staleThread }
                return saved
            }
            return try withChat(root, threadID) { chat in
                if verifyTranscript {
                    let inspected = try state(chat, threadID, inspectOnly: true).metadata
                    guard inspected.revision == expectedRevision else { throw NativeChatLibraryError.staleThread }
                    _ = try syncSnapshot(chat: chat, metadata: inspected)
                }
                let current = try state(chat, threadID).metadata
                guard current.revision == expectedRevision,
                      try !hasFile(chat, "tombstone.json") else { throw NativeChatLibraryError.staleThread }
                let tombstone = NativeChatSyncTombstone(chatId: threadID,
                    revision: current.revision + 1, deletedAt: deletedAt)
                try authorize()
                try Self.syncPublication(publication) {
                    try IO.atomic(chat, name: "tombstone.json", data: encode(tombstone))
                    try IO.matches(chat, root, threadID.uuidString)
                    guard renameatx_np(root, threadID.uuidString, trash, threadID.uuidString,
                                       UInt32(RENAME_EXCL)) == 0 else { throw IO.fail() }
                }
                try IO.sync(root); try IO.sync(trash)
                _ = takeIndex(threadID)
                return tombstone
            }
        }
    }

    func syncTombstones() throws -> [NativeChatSyncTombstone] {
        try withRoot { root in
            let trash = try IO.directory(root, ".sync-trash", create: true); defer { Darwin.close(trash) }
            return try IO.names(trash).map { name in
                guard let id = UUID(uuidString: name), id.uuidString == name else {
                    throw NativeChatSyncUnexpectedItem(name)
                }
                return try readSyncTombstone(trash, id)
            }
        }
    }

    func localTrash() throws -> [NativeLocalChatTrashEntry] {
        try withRoot { root in
            let trash = try IO.directory(root, ".local-trash", create: true); defer { Darwin.close(trash) }
            return try IO.names(trash).map { name in
                guard let id = UUID(uuidString: name), id.uuidString == name else {
                    throw NativeChatLibraryError.unsafeStorage
                }
                return try withChat(trash, id) { try localTrashEntry($0, id) }
            }.sorted { $0.tombstone.deletedAt > $1.tombstone.deletedAt }
        }
    }

    func restoreLocalTrash(_ entry: NativeLocalChatTrashEntry, now: Date) throws {
        guard entry.canRestore(at: now) else { throw NativeChatLibraryError.staleThread }
        try restoreTrash(threadID: entry.id, expectedRevision: entry.tombstone.revision,
                         localEntry: entry)
    }

    func emptyLocalTrash(_ entries: [NativeLocalChatTrashEntry]) throws {
        guard Set(entries.map(\.id)).count == entries.count else { throw NativeChatLibraryError.staleThread }
        try withRoot { root in
            let trash = try IO.directory(root, ".local-trash", create: true); defer { Darwin.close(trash) }
            let removing = try IO.directory(root, ".trash", create: true); defer { Darwin.close(removing) }
            for entry in entries {
                try withChat(trash, entry.id) { chat in
                    guard try localTrashEntry(chat, entry.id) == entry else {
                        throw NativeChatLibraryError.staleThread
                    }
                }
            }
            for entry in entries {
                let name = UUID().uuidString
                guard renameatx_np(trash, entry.id.uuidString, removing, name, UInt32(RENAME_EXCL)) == 0 else {
                    throw IO.fail()
                }
                try IO.sync(trash); try IO.sync(removing)
                try IO.removeChat(removing, name: name)
            }
        }
    }

    func syncRestore(threadID: UUID, expectedTombstoneRevision: UInt64, verifyTranscript: Bool = false,
                     authorize: @Sendable () throws -> Void = {},
                     publication: NativeMemoryVault.ImportPublication? = nil) throws {
        try restoreTrash(threadID: threadID, expectedRevision: expectedTombstoneRevision,
                         verifyTranscript: verifyTranscript, authorize: authorize, publication: publication)
    }

    private func restoreTrash(threadID: UUID, expectedRevision: UInt64,
                              localEntry: NativeLocalChatTrashEntry? = nil,
                              verifyTranscript: Bool = false,
                              authorize: @Sendable () throws -> Void = {},
                              publication: NativeMemoryVault.ImportPublication? = nil) throws {
        try withRoot { root in
            let trashName = localEntry == nil ? ".sync-trash" : ".local-trash"
            let trash = try IO.directory(root, trashName, create: true); defer { Darwin.close(trash) }
            let chat = try IO.directory(trash, threadID.uuidString); defer { Darwin.close(chat) }
            try IO.matches(chat, trash, threadID.uuidString)
            let tombstone = try readTombstone(chat, threadID, localOnly: localEntry != nil)
            guard tombstone.revision == expectedRevision, tombstone.revision < UInt64.max,
                  localEntry.map({ $0.tombstone == tombstone }) ?? true else {
                throw NativeChatLibraryError.staleThread
            }
            var present = stat()
            guard fstatat(root, threadID.uuidString, &present, AT_SYMLINK_NOFOLLOW) != 0,
                  errno == ENOENT else { throw NativeChatLibraryError.staleThread }
            if verifyTranscript {
                let inspected = try state(chat, threadID, inspectOnly: true).metadata
                _ = try syncSnapshot(chat: chat, metadata: inspected)
            }
            var head = try state(chat, threadID).metadata
            guard localEntry.map({ $0.title == head.title }) ?? true else {
                throw NativeChatLibraryError.staleThread
            }
            guard head.revision <= tombstone.revision + 1 else { throw NativeChatLibraryError.corrupt }
            try authorize()
            try Self.syncPublication(publication) {
                if head.revision <= tombstone.revision {
                    head.revision = tombstone.revision + 1
                    head.updatedAtMilliseconds = max(head.updatedAtMilliseconds, tombstone.deletedAt)
                    try writeMetadata(chat, head)
                }
                guard renameatx_np(trash, threadID.uuidString, root, threadID.uuidString,
                                   UInt32(RENAME_EXCL)) == 0 else { throw IO.fail() }
            }
            try IO.sync(root); try IO.sync(trash)
            guard unlinkat(chat, "tombstone.json", 0) == 0 else { throw IO.fail() }
            try IO.sync(chat)
            _ = takeIndex(threadID)
        }
    }

    private static func syncPublication(_ publication: NativeMemoryVault.ImportPublication?,
                                        _ action: () throws -> Void) throws {
        if let publication { try publication.active(action) }
        else { try action() }
    }

    /// Explicit retention maintenance; never called by startup or ordinary delete.
    func purgeExpiredSyncTrash(now: Int64) throws -> [UUID] {
        guard now >= 30 * 24 * 60 * 60 * 1_000 else { return [] }
        return try withRoot { root in
            let trash = try IO.directory(root, ".sync-trash", create: true); defer { Darwin.close(trash) }
            var purged: [UUID] = []
            for name in try IO.names(trash) {
                guard let id = UUID(uuidString: name), id.uuidString == name else {
                    throw NativeChatSyncUnexpectedItem(name)
                }
                let tombstone = try readSyncTombstone(trash, id)
                if tombstone.deletedAt <= now - 30 * 24 * 60 * 60 * 1_000 {
                    try IO.removeChat(trash, name: name)
                    purged.append(id)
                }
            }
            return purged
        }
    }

    private func readSyncTombstone(_ trash: Int32, _ id: UUID,
                                   localOnly: Bool = false) throws -> NativeChatSyncTombstone {
        try withChat(trash, id) { chat in
            _ = try state(chat, id)
            return try readTombstone(chat, id, localOnly: localOnly)
        }
    }

    private func localTrashEntry(_ chat: Int32, _ id: UUID) throws -> NativeLocalChatTrashEntry {
        let value = try readTombstone(chat, id, localOnly: true)
        let title = try state(chat, id).metadata.title
        return NativeLocalChatTrashEntry(tombstone: value, title: title)
    }

    private func readTombstone(_ chat: Int32, _ id: UUID,
                               localOnly: Bool? = nil) throws -> NativeChatSyncTombstone {
        let file = try IO.file(chat, "tombstone.json"); defer { Darwin.close(file) }
        let size = try IO.info(file).st_size
        guard size <= 4_096 else { throw NativeChatLibraryError.corrupt }
        let value = try JSONDecoder().decode(NativeChatSyncTombstone.self,
            from: IO.read(file, offset: 0, count: Int(size)))
        guard value.kind == "tombstone", value.chatId == id,
              value.revision > 1, value.deletedAt >= 0,
              localOnly.map({ $0 == (value.localOnly == true) }) ?? true else {
            throw NativeChatLibraryError.corrupt
        }
        return value
    }

    func readContextCheckpoints(threadID: UUID) throws -> [NativeChatContextCheckpoint] {
        try withRoot { root in
            try withChat(root, threadID) { chat in
                let metadata = try state(chat, threadID).metadata
                let log = try IO.file(chat, "messages.jsonl"); defer { Darwin.close(log) }
                guard let envelope = try contextFile(chat, log: log, metadata: metadata) else { return [] }
                return try NativeChatFolderCheckpointCodec.decode(envelope.data).checkpoints(for: threadID)
            }
        }
    }

    private func contextFile(_ chat: Int32, log: Int32, metadata: NativeChatFolderMetadata,
                             resetRolling: Bool = false, repair: Bool = true,
                             forSync: Bool = false) throws -> ContextFile? {
        var info = stat()
        if fstatat(chat, "context.json", &info, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw IO.fail() }
            return nil
        }
        let fd = try IO.file(chat, "context.json"); defer { Darwin.close(fd) }
        let size = try IO.info(fd).st_size
        var legacy: ContextFile?
        do {
            guard size <= Self.maximumMetadataBytes else { throw InvalidSavedContext() }
            let bytes = try IO.read(fd, offset: 0, count: Int(size))
            let envelope: ContextFile
            do { envelope = try JSONDecoder().decode(ContextFile.self, from: bytes) }
            catch is DecodingError { throw InvalidSavedContext() }
            guard envelope.schemaVersion == 1 else { throw NativeChatLibraryError.unsupportedSchema }
            guard envelope.ownerID == ownerID else { throw NativeChatLibraryError.wrongOwner }
            guard envelope.threadID == metadata.id else { throw NativeChatLibraryError.corrupt }
            let document: NativeChatFolderCheckpointCodec.Document
            do { document = try NativeChatFolderCheckpointCodec.decode(envelope.data) }
            catch NativeChatLibraryError.corrupt, NativeChatLibraryError.documentTooLarge {
                throw InvalidSavedContext()
            }
            guard document.threads.keys.allSatisfy({ $0 == metadata.id }) else { throw NativeChatLibraryError.corrupt }
            if !document.threads.isEmpty {
                legacy = ContextFile(schemaVersion: 1, ownerID: ownerID, threadID: metadata.id, data: envelope.data)
            }
            guard !envelope.malformedRolling, !resetRolling else { throw InvalidSavedContext() }
            if let saved = envelope.rolling {
                try validateRolling(saved, log: log, metadata: metadata, allowRelocatedLog: forSync)
            }
            return envelope
        } catch is InvalidSavedContext {
            guard repair || forSync else { throw NativeChatContextPlanningError.invalidCheckpoint }
            try validateContextRebuildLog(log, metadata: metadata)
            try Task.checkCancellation()
            if forSync { return legacy }
            // Keep the quarantine inside the chat under a name older versions can delete with it.
            let name = ".meta-context-corrupt-\(UUID().uuidString).tmp"
            try IO.matches(log, chat, "messages.jsonl")
            try IO.matches(fd, chat, "context.json")
            if let legacy {
                // Make the original durable before replacing it with its intact legacy records.
                try IO.atomic(chat, name: name, data: IO.read(fd, offset: 0, count: Int(size)))
                try IO.matches(fd, chat, "context.json")
                try writeContextFile(chat, legacy)
            } else {
                try IO.durableFile(fd)
                guard renameatx_np(chat, "context.json", chat, name, UInt32(RENAME_EXCL)) == 0 else { throw IO.fail() }
                try IO.sync(chat)
            }
            try checkpoint(.contextQuarantined)
            return legacy
        }
    }

    private func validateContextRebuildLog(_ log: Int32, metadata: NativeChatFolderMetadata) throws {
        var offset: Int64 = 0
        var revision: UInt64 = 1
        var messageIDs = Set<UUID>()
        while offset < metadata.committedBytes {
            try Task.checkCancellation()
            let (data, next) = try forwardLine(log, at: offset, end: metadata.committedBytes)
            let row = try decode(data, id: metadata.id)
            let ids = row.transaction.messages.map(\.id)
            guard row.revision > revision, row.revision <= metadata.revision,
                  ids.count <= metadata.messageCount - messageIDs.count,
                  messageIDs.isDisjoint(with: ids) else {
                throw NativeChatLibraryError.corrupt
            }
            messageIDs.formUnion(ids)
            revision = row.revision
            offset = next
        }
        guard messageIDs.count == metadata.messageCount else {
            throw NativeChatLibraryError.corrupt
        }
    }

    func writeContextCheckpoints(threadID: UUID, checkpoints: [NativeChatContextCheckpoint],
                                 expectedRevision: UInt64) throws {
        try withRoot { root in
            try withChat(root, threadID) { chat in
                let metadata = try state(chat, threadID).metadata
                guard metadata.revision == expectedRevision else { throw NativeChatLibraryError.staleThread }
                guard checkpoints.count <= NativeChatFolderCheckpointCodec.maximumCheckpointsPerThread,
                      checkpoints.allSatisfy({ $0.threadID == threadID && $0.sourceThreadRevision <= metadata.revision }),
                      Set(checkpoints.map(\.id)).count == checkpoints.count else { throw NativeChatLibraryError.corrupt }
                let data = try NativeChatFolderCheckpointCodec.encode(.init(threads: [threadID: checkpoints]))
                _ = try NativeChatFolderCheckpointCodec.decode(data)
                let log = try IO.file(chat, "messages.jsonl"); defer { Darwin.close(log) }
                let rolling = try contextFile(chat, log: log, metadata: metadata)?.rolling
                try writeContextFile(chat, ContextFile(schemaVersion: 1, ownerID: ownerID,
                    threadID: threadID, data: data, rolling: rolling))
            }
        }
    }

    private func writeContextFile(_ chat: Int32, _ context: ContextFile) throws {
        let envelope = try encode(context)
        guard envelope.count <= Self.maximumMetadataBytes else { throw NativeChatLibraryError.corrupt }
        try IO.atomic(chat, name: "context.json", data: envelope)
    }

    func rollingCheckpoint(threadID: UUID) throws -> NativeChatFolderRollingCheckpoint? {
        try withRoot { root in
            try withChat(root, threadID) { chat in
                let metadata = try state(chat, threadID).metadata
                let log = try IO.file(chat, "messages.jsonl"); defer { Darwin.close(log) }
                return try contextFile(chat, log: log, metadata: metadata)?.rolling
            }
        }
    }

    func captureContext(threadID: UUID, expectedRevision: UInt64,
                        maximumMessages: Int, maximumUTF8Bytes: Int, readOnly: Bool = false) throws
        -> NativeChatFolderContextCapture {
        try Task.checkCancellation()
        return try withRoot(readOnly: readOnly) { root in
            try withChat(root, threadID) { chat in
                let metadata = try state(chat, threadID, repair: !readOnly).metadata
                guard metadata.revision == expectedRevision else { throw NativeChatLibraryError.staleThread }
                let log = try IO.file(chat, "messages.jsonl"); defer { Darwin.close(log) }
                return try captureContext(chat: chat, log: log, metadata: metadata,
                    maximumMessages: maximumMessages, maximumUTF8Bytes: maximumUTF8Bytes, repair: !readOnly).capture
            }
        }
    }

    func commitContext(capture: NativeChatFolderContextCapture, summary: String,
                       createdAtMilliseconds: Int64) throws -> NativeChatFolderRollingCheckpoint {
        try Task.checkCancellation()
        guard capture.ownerID == ownerID else { throw NativeChatLibraryError.wrongOwner }
        return try withRoot { root in
            try withChat(root, capture.threadID) { chat in
                let metadata = try state(chat, capture.threadID).metadata
                guard metadata.revision == capture.sourceThreadRevision else { throw NativeChatLibraryError.staleThread }
                let log = try IO.file(chat, "messages.jsonl"); defer { Darwin.close(log) }
                let (existing, current) = try captureContext(chat: chat, log: log, metadata: metadata,
                    maximumMessages: capture.maximumMessages, maximumUTF8Bytes: capture.maximumUTF8Bytes)
                guard current == capture else { throw NativeChatLibraryError.staleThread }
                guard let last = capture.messages.last, let anchor = capture.anchor else {
                    throw NativeChatContextPlanningError.invalidCheckpoint
                }
                // Chain only the newly covered text; the durable anchor validates the old boundary.
                var source = Data("fusion.folder-rolling-context.v1".utf8)
                source.append(capture.priorCheckpoint?.sourceDigest ?? Data())
                source.append(try encode(capture.messages))
                source.append(try encode(capture.contextThread.executions))
                source.append(try encode(capture.contextThread.responseStates))
                source.append(try encode(capture.contextThread.inheritedResponseContexts))
                source.append(try encode(capture.contextThread.toolHistory))
                let digest = Data(SHA256.hash(data: source))
                let validated = try NativeChatContextCheckpoint(threadID: capture.threadID,
                    sourceThreadRevision: capture.sourceThreadRevision, throughMessageID: last.id,
                    sourceDigest: digest, summary: summary, createdAtMilliseconds: createdAtMilliseconds)
                var saved = NativeChatFolderRollingCheckpoint(id: validated.id, threadID: capture.threadID,
                    sourceThreadRevision: capture.sourceThreadRevision, throughMessageID: last.id,
                    throughMessageCreatedAtMilliseconds: last.createdAtMilliseconds, sourceDigest: digest,
                    summary: summary, createdAtMilliseconds: createdAtMilliseconds, cursor: capture.endCursor,
                    anchor: anchor, logDevice: capture.logDevice, logInode: capture.logInode)
                saved.integritySHA256 = try rollingIntegrity(saved)
                let data = try existing?.data ?? NativeChatFolderCheckpointCodec.encode(.init(threads: [:]))
                try Task.checkCancellation()
                try writeContextFile(chat, ContextFile(schemaVersion: 1, ownerID: ownerID,
                    threadID: capture.threadID, data: data, rolling: saved))
                try checkpoint(.contextPublished)
                return saved
            }
        }
    }

    private func rollingIntegrity(_ checkpoint: NativeChatFolderRollingCheckpoint) throws -> Data {
        var unsealed = checkpoint
        unsealed.integritySHA256 = Data()
        return Data(SHA256.hash(data: try encode(unsealed)))
    }

    private func validateRolling(_ saved: NativeChatFolderRollingCheckpoint, log: Int32,
                                 metadata: NativeChatFolderMetadata, allowRelocatedLog: Bool = false) throws {
        let info = try IO.info(log)
        guard saved.integritySHA256.count == SHA256.byteCount,
              saved.integritySHA256 == (try rollingIntegrity(saved)),
              saved.threadID == metadata.id, saved.sourceThreadRevision <= metadata.revision,
              saved.cursor.messageCount > 0, saved.cursor.messageCount <= metadata.messageCount,
              saved.anchor.byteOffset >= 0, saved.anchor.byteOffset < saved.anchor.nextByteOffset,
              saved.anchor.nextByteOffset <= metadata.committedBytes,
              saved.cursor.byteOffset >= 0, saved.cursor.byteOffset <= metadata.committedBytes else {
            throw InvalidSavedContext()
        }
        guard saved.logDevice == UInt64(info.st_dev), saved.logInode == UInt64(info.st_ino) else {
            // The checkpoint seals its anchor, but cannot prove the whole prefix
            // of a replacement journal. Sync can safely export the validated transcript.
            if allowRelocatedLog { throw InvalidSavedContext() }
            throw NativeChatLibraryError.corrupt
        }
        do {
            _ = try NativeChatContextCheckpoint(id: saved.id, threadID: saved.threadID,
                sourceThreadRevision: saved.sourceThreadRevision, throughMessageID: saved.throughMessageID,
                sourceDigest: saved.sourceDigest, summary: saved.summary, createdAtMilliseconds: saved.createdAtMilliseconds)
        } catch NativeChatContextPlanningError.invalidCheckpoint { throw InvalidSavedContext() }
        if saved.anchor.byteOffset > 0,
           try IO.read(log, offset: saved.anchor.byteOffset - 1, count: 1).first != 10 {
            throw NativeChatLibraryError.corrupt
        }
        let (data, next) = try forwardLine(log, at: saved.anchor.byteOffset, end: metadata.committedBytes)
        guard next == saved.anchor.nextByteOffset, Data(SHA256.hash(data: data)) == saved.anchor.digest else {
            throw NativeChatLibraryError.corrupt
        }
        let messages = try decode(data, id: metadata.id).transaction.messages
        guard messages.indices.contains(saved.anchor.messageIndex),
              messages[saved.anchor.messageIndex].id == saved.throughMessageID,
              messages[saved.anchor.messageIndex].createdAtMilliseconds == saved.throughMessageCreatedAtMilliseconds else {
            throw InvalidSavedContext()
        }
        let followingIndex = saved.anchor.messageIndex + 1
        guard saved.cursor.byteOffset == (followingIndex == messages.count ? next : saved.anchor.byteOffset),
              saved.cursor.messageIndex == (followingIndex == messages.count ? 0 : followingIndex) else {
            throw InvalidSavedContext()
        }
    }

    private func captureContext(chat: Int32, log: Int32, metadata: NativeChatFolderMetadata,
                                maximumMessages: Int, maximumUTF8Bytes: Int, repair: Bool = true)
        throws -> (existing: ContextFile?, capture: NativeChatFolderContextCapture) {
        let existing = try contextFile(chat, log: log, metadata: metadata, repair: repair)
        do {
            return (existing, try captureContext(log: log, metadata: metadata, prior: existing?.rolling,
                maximumMessages: maximumMessages, maximumUTF8Bytes: maximumUTF8Bytes))
        } catch is InvalidSavedContext {
            let recovered = try contextFile(chat, log: log, metadata: metadata, resetRolling: true, repair: repair)
            return (recovered, try captureContext(log: log, metadata: metadata, prior: nil,
                maximumMessages: maximumMessages, maximumUTF8Bytes: maximumUTF8Bytes))
        }
    }

    private func captureContext(log: Int32, metadata: NativeChatFolderMetadata,
                                prior: NativeChatFolderRollingCheckpoint?, maximumMessages: Int,
                                maximumUTF8Bytes: Int) throws -> NativeChatFolderContextCapture {
        guard (1...NativeChatLibraryLimits.maximumMessagesPerThread).contains(maximumMessages),
              (1...NativeChatContextBudget.maximumUTF8Bytes).contains(maximumUTF8Bytes) else {
            throw NativeChatContextPlanningError.invalidBudget
        }
        let start = prior?.cursor ?? .beginning
        var cursor = start, end = start, messages: [NativeChatMessageRecord] = [], bytes = 0
        var anchor: NativeChatFolderContextAnchor?
        scan: while cursor.byteOffset < metadata.committedBytes {
            try Task.checkCancellation()
            let offset = cursor.byteOffset
            let (data, next) = try forwardLine(log, at: offset, end: metadata.committedBytes)
            let record = try decode(data, id: metadata.id).transaction
            guard cursor.messageIndex <= record.messages.count else { throw NativeChatLibraryError.corrupt }
            for index in cursor.messageIndex..<record.messages.count {
                let message = record.messages[index]
                guard messages.count < maximumMessages, message.content.utf8.count <= maximumUTF8Bytes - bytes else {
                    if messages.isEmpty { throw NativeChatContextPlanningError.contextTooLarge }
                    break scan
                }
                bytes += message.content.utf8.count
                messages.append(message)
                anchor = .init(byteOffset: offset, nextByteOffset: next, messageIndex: index,
                    digest: Data(SHA256.hash(data: data)))
                let complete = index + 1 == record.messages.count
                cursor = .init(byteOffset: complete ? next : offset, messageIndex: complete ? 0 : index + 1,
                    messageCount: cursor.messageCount + 1)
                end = cursor
                if messages.count == maximumMessages, cursor.messageCount < metadata.messageCount { break scan }
            }
            if record.messages.isEmpty {
                cursor = .init(byteOffset: next, messageIndex: 0, messageCount: cursor.messageCount)
            }
        }
        // Counts cannot declare completion before the physical suffix (including receipts) is checked.
        guard cursor.messageCount <= metadata.messageCount,
              cursor.byteOffset < metadata.committedBytes || cursor.messageCount == metadata.messageCount,
              end.messageCount < metadata.messageCount || cursor.byteOffset == metadata.committedBytes else {
            if prior != nil { throw InvalidSavedContext() }
            throw NativeChatLibraryError.corrupt
        }
        let info = try IO.info(log)
        return NativeChatFolderContextCapture(ownerID: ownerID, threadID: metadata.id,
            sourceThreadRevision: metadata.revision, priorCheckpoint: prior, messages: messages,
            contextThread: try contextProjection(log, metadata: metadata, start: start, messages: messages),
            startCursor: start, endCursor: end, totalMessageCount: metadata.messageCount,
            maximumMessages: maximumMessages, maximumUTF8Bytes: maximumUTF8Bytes, anchor: anchor,
            logDevice: UInt64(info.st_dev), logInode: UInt64(info.st_ino))
    }

    /// Read only this chunk and its closing run records. A lookahead assistant
    /// validates tool ownership; the request projector sends only selected IDs.
    private func contextProjection(_ log: Int32, metadata: NativeChatFolderMetadata,
                                   start: NativeChatFolderContextCursor, messages: [NativeChatMessageRecord])
        throws -> NativeChatThreadRecord {
        let messageIDs = Set(messages.map(\.id))
        guard messageIDs.count == messages.count else { throw NativeChatLibraryError.corrupt }
        var evidenceMessages = messages
        var executions: [String: NativeChatExecutionRecord] = [:]
        var states: [String: NativeChatResponseState] = [:]
        var tools: [String: NativeChatToolRecord] = [:]
        var offset = start.byteOffset
        while !messages.isEmpty, offset < metadata.committedBytes {
            try Task.checkCancellation()
            let (data, next) = try forwardLine(log, at: offset, end: metadata.committedBytes)
            let record = try decode(data, id: metadata.id).transaction
            let pending = record.messages.dropFirst(offset == start.byteOffset ? start.messageIndex : 0)
                .first { !messageIDs.contains($0.id) }
            if let pending, pending.role == .assistant, messages.last?.role == .user {
                evidenceMessages.append(pending)
            }
            for execution in record.executions where messageIDs.contains(execution.userMessageID) {
                executions[execution.executionID] = execution
            }
            for state in record.responseStates where executions[state.executionID] != nil {
                states[state.executionID] = state
            }
            for tool in record.toolRecords where executions[tool.executionID] != nil {
                tools[tool.id] = tool
            }
            guard tools.count <= NativeChatToolHistory.maximumRecordsPerThread,
                  states.values.reduce(0, { $0 + $1.content.utf8.count }) <= 8 * 1_024 * 1_024 else {
                throw NativeChatContextPlanningError.contextTooLarge
            }
            if pending != nil { break }
            offset = next
        }
        let order = Dictionary(uniqueKeysWithValues: messages.enumerated().map { ($0.element.id, $0.offset) })
        let orderedExecutions = executions.values.sorted {
            (order[$0.userMessageID] ?? 0, $0.executionID) < (order[$1.userMessageID] ?? 0, $1.executionID)
        }
        return try NativeChatFolderThreadStorage.project(metadata, [
            NativeChatFolderTransaction(messages: evidenceMessages, executions: orderedExecutions,
                responseStates: Array(states.values), toolRecords: Array(tools.values),
                updatedAtMilliseconds: metadata.updatedAtMilliseconds)
        ])
    }

    private func withRoot<T>(prepare: Bool = true, readOnly: Bool = false,
                             _ operation: (Int32) throws -> T) throws -> T {
        guard !readOnly || prepared else { throw NativeChatLibraryError.unavailable }
        let parent = try IO.parent(rootURL, create: !readOnly); defer { Darwin.close(parent) }
        let root = try IO.directory(parent, "chats-v2", create: !readOnly); defer { Darwin.close(root) }
        let lock = try IO.file(root, ".lock", create: !readOnly); defer { Darwin.close(lock) }
        try IO.lock(lock); defer { _ = flock(lock, LOCK_UN) }
        try IO.matches(lock, root, ".lock"); try IO.matches(root, parent, "chats-v2")
        try validateOwner(root, create: !readOnly)
        if let sessionDescriptor {
            _ = try IO.info(sessionDescriptor)
            try IO.matches(sessionDescriptor, root, ".session.lock")
        }
        if prepare && !prepared {
            for container in [".trash", ".staging"] {
                let directory = try IO.directory(root, container, create: true); defer { Darwin.close(directory) }
                for name in try IO.names(directory) {
                    guard let id = UUID(uuidString: name), id.uuidString == name else { throw NativeChatLibraryError.unsafeStorage }
                    try IO.removeChat(directory, name: name)
                }
            }
            for name in try IO.names(root) {
                guard let id = UUID(uuidString: name), id.uuidString == name else { continue }
                let chat = try IO.directory(root, name); defer { Darwin.close(chat) }
                if try hasFile(chat, "tombstone.json") {
                    let tombstone = try readTombstone(chat, id)
                    _ = try state(chat, id)
                    let trashName = tombstone.localOnly == true ? ".local-trash" : ".sync-trash"
                    let trash = try IO.directory(root, trashName, create: true)
                    defer { Darwin.close(trash) }
                    try IO.matches(chat, root, name)
                    guard renameatx_np(root, name, trash, name, UInt32(RENAME_EXCL)) == 0 else {
                        throw IO.fail()
                    }
                    try IO.sync(root); try IO.sync(trash)
                }
            }
            prepared = true
        }
        return try operation(root)
    }

    private func validateOwner(_ root: Int32, create: Bool = true) throws {
        var info = stat()
        if fstatat(root, ".owner.json", &info, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw IO.fail() }
            // An established namespace without its owner marker is never adopted.
            guard create, try IO.names(root).allSatisfy({ $0 == ".lock" || ($0.hasPrefix(".meta-") && $0.hasSuffix(".tmp")) }) else {
                throw NativeChatLibraryError.wrongOwner
            }
            try IO.atomic(root, name: ".owner.json", data: encode(Owner(schemaVersion: 1, ownerID: ownerID)))
        }
        let fd = try IO.file(root, ".owner.json"); defer { Darwin.close(fd) }
        let size = try IO.info(fd).st_size
        guard size <= 4_096 else { throw NativeChatLibraryError.corrupt }
        let owner = try JSONDecoder().decode(Owner.self, from: IO.read(fd, offset: 0, count: Int(size)))
        guard owner.schemaVersion == 1 else { throw NativeChatLibraryError.unsupportedSchema }
        guard owner.ownerID == ownerID else { throw NativeChatLibraryError.wrongOwner }
    }

    private func withChat<T>(_ root: Int32, _ id: UUID, _ operation: (Int32) throws -> T) throws -> T {
        var info = stat()
        if fstatat(root, id.uuidString, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { throw NativeChatLibraryError.threadNotFound }
            throw IO.fail()
        }
        let chat = try IO.directory(root, id.uuidString); defer { Darwin.close(chat) }
        try IO.matches(chat, root, id.uuidString)
        return try operation(chat)
    }

    private func hasFile(_ directory: Int32, _ name: String) throws -> Bool {
        var info = stat()
        if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            let fd = try IO.file(directory, name); Darwin.close(fd)
            return true
        }
        guard errno == ENOENT else { throw IO.fail() }
        return false
    }

    private func validate(_ metadata: NativeChatFolderMetadata) throws {
        guard metadata.schemaVersion == 1 else { throw NativeChatLibraryError.unsupportedSchema }
        guard metadata.ownerID == ownerID else { throw NativeChatLibraryError.wrongOwner }
        guard (metadata.operationID == nil && metadata.operationDigest == nil) ||
                (metadata.operationID != nil && metadata.operationDigest?.count == SHA256.byteCount) else {
            throw NativeChatLibraryError.corrupt
        }
        guard metadata.revision > 0, metadata.messageCount >= 0,
              metadata.messageCount <= Self.maximumMessagesPerChat, metadata.committedBytes >= 0,
              metadata.createdAtMilliseconds >= 0, metadata.updatedAtMilliseconds >= metadata.createdAtMilliseconds else {
            throw NativeChatLibraryError.corrupt
        }
        guard metadata.title.utf8.count <= NativeChatLibraryLimits.maximumHostedTitleBytes else {
            throw NativeChatLibraryError.invalidTitle
        }
    }

    private func validateTitle(_ title: String) throws {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.utf8.count <= NativeChatLibraryLimits.maximumHostedTitleBytes,
              !title.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
              }) else { throw NativeChatLibraryError.invalidTitle }
    }

    private func writeMetadata(_ chat: Int32, _ metadata: NativeChatFolderMetadata) throws {
        try validate(metadata)
        let bytes = try encode(metadata)
        guard bytes.count <= Self.maximumMetadataBytes else { throw NativeChatLibraryError.invalidMessage }
        try IO.atomic(chat, name: "meta.json", data: bytes)
    }

    private func readMetadata(_ chat: Int32, _ id: UUID) throws -> NativeChatFolderMetadata {
        let meta = try IO.file(chat, "meta.json"); defer { Darwin.close(meta) }
        let size = try IO.info(meta).st_size
        guard size <= Self.maximumMetadataBytes else { throw NativeChatLibraryError.corrupt }
        let metadata = try JSONDecoder().decode(NativeChatFolderMetadata.self, from: IO.read(meta, offset: 0, count: Int(size)))
        try validate(metadata)
        guard metadata.id == id else { throw NativeChatLibraryError.corrupt }
        return metadata
    }

    private func readHead(_ chat: Int32, _ id: UUID) throws -> NativeChatFolderMetadata {
        let saved = try readMetadata(chat, id)
        // Keep the physical suffix until first open can preserve the complete original.
        return try state(chat, id, inspectOnly: possibleLegacySideChat(saved) != nil, savedMetadata: saved).metadata
    }

    private func state(_ chat: Int32, _ id: UUID, repair: Bool = true, inspectOnly: Bool = false,
                       savedMetadata: NativeChatFolderMetadata? = nil) throws
        -> (metadata: NativeChatFolderMetadata, end: Int64) {
        var metadata = try savedMetadata ?? readMetadata(chat, id)
        let log = try IO.file(chat, "messages.jsonl"); defer { Darwin.close(log) }
        let physicalSize = Int64(try IO.info(log).st_size)
        let end = try completeEnd(log, size: physicalSize)
        guard metadata.committedBytes <= end else { throw NativeChatLibraryError.corrupt }
        if metadata.committedBytes > 0 {
            guard try IO.read(log, offset: metadata.committedBytes - 1, count: 1).first == 10 else { throw NativeChatLibraryError.corrupt }
        }
        guard repair || metadata.committedBytes == end else { throw NativeChatLibraryError.staleThread }
        let original = metadata.committedBytes
        while metadata.committedBytes < end {
            let (data, next) = try forwardLine(log, at: metadata.committedBytes, end: end)
            let envelope = try decode(data, id: id)
            guard metadata.revision < UInt64.max, envelope.revision == metadata.revision + 1,
                  metadata.messageCount <= Self.maximumMessagesPerChat - envelope.transaction.messages.count else {
                throw NativeChatLibraryError.corrupt
            }
            advance(&metadata, envelope.transaction, bytes: Int(next - metadata.committedBytes))
        }
        // A newline commits the record. Check complete records after the saved
        // metadata boundary before removing an uncommitted suffix.
        if inspectOnly { return (metadata, end) }
        let truncated = repair && end != physicalSize
        if truncated {
            try IO.matches(log, chat, "messages.jsonl")
            guard ftruncate(log, off_t(end)) == 0 else { throw IO.fail() }
        }
        if truncated || original != metadata.committedBytes { try IO.durableFile(log) }
        if original != metadata.committedBytes {
            try writeMetadata(chat, metadata)
            _ = takeIndex(id)
        }
        return (metadata, end)
    }

    private func encoded(_ transaction: NativeChatFolderTransaction, metadata: NativeChatFolderMetadata) throws -> Data {
        try validate(transaction, threadID: metadata.id)
        guard metadata.revision < UInt64.max else { throw NativeChatLibraryError.revisionOverflow }
        guard transaction.updatedAtMilliseconds >= metadata.createdAtMilliseconds else { throw NativeChatLibraryError.invalidTimestamp }
        let data = try encode(Envelope(schemaVersion: 1, ownerID: ownerID, threadID: metadata.id,
                                       revision: metadata.revision + 1, transaction: transaction))
        return try NativeChatMultipartJournal.encode(data, id: transaction.id, maximumRecordBytes: Self.maximumRecordBytes)
    }

    private func validate(_ transaction: NativeChatFolderTransaction, threadID: UUID? = nil) throws {
        if let version = transaction.toolHistoryVersion {
            guard version == 1 || version == 2 else { throw NativeChatLibraryError.unsupportedSchema }
            guard version == 2 || transaction.toolRecords.allSatisfy({ $0.review == nil }) else {
                throw NativeChatLibraryError.corrupt
            }
        }
        if let receipt = transaction.runReceipt {
            guard receipt.mutationID.nonce == transaction.id, receipt.digestSchemaVersion == .currentV4,
                  transaction.runRequestDigest?.count == SHA256.byteCount else { throw NativeChatLibraryError.corrupt }
        } else if transaction.runRequestDigest != nil { throw NativeChatLibraryError.corrupt }
        if let origin = transaction.linkedPhoneOrigin {
            guard let receipt = transaction.runReceipt, let message = transaction.messages.first,
                  transaction.messages.count == 1, receipt.messageID == message.id,
                  let execution = transaction.executions.first,
                  transaction.executions.count == 1, receipt.executionID == execution.executionID,
                  (receipt.kind == .beginExecution && message.role == .user && execution.userMessageID == message.id)
                  || (receipt.kind == .completeExecution && message.role == .assistant && execution.assistantMessageID == message.id) else {
                throw NativeChatLibraryError.invalidMessage
            }
            try origin.validate(ownerID: ownerID, threadID: threadID ?? receipt.threadID)
            guard receipt.threadID == origin.threadID else { throw NativeChatLibraryError.invalidMessage }
        }
        if let title = transaction.automaticTitle { try validateTitle(title) }
        guard transaction.hasValidWideProjection,
              transaction.updatedAtMilliseconds >= 0, transaction.messages.count <= 2,
              transaction.executions.count <= 2, transaction.responseStates.count <= 2,
              transaction.toolRecords.count <= NativeChatToolHistory.maximumRecordsPerThread else {
            throw NativeChatLibraryError.invalidMessage
        }
        guard Set(transaction.messages.map(\.id)).count == transaction.messages.count else {
            throw NativeChatLibraryError.duplicateMessageID
        }
        if let details = transaction.syncAttachmentsByMessageID {
            guard !details.isEmpty, details.count <= transaction.messages.count else {
                throw NativeChatLibraryError.invalidMessage
            }
            for (id, attachments) in details {
                guard let message = transaction.messages.first(where: { $0.id == id }),
                      message.role == .user, message.composerAttachmentsIncluded,
                      !attachments.isEmpty else { throw NativeChatLibraryError.invalidMessage }
                try NativeChatSyncMessage(chatId: UUID(), messageId: id, createdAt: 0,
                    role: .user, text: "Attachment metadata", attachments: attachments).validate()
            }
        }
    }

    private func decode(_ data: Data, id: UUID) throws -> Envelope {
        let value = try JSONDecoder().decode(Envelope.self, from: data)
        guard value.schemaVersion == 1 else { throw NativeChatLibraryError.unsupportedSchema }
        guard value.ownerID == ownerID else { throw NativeChatLibraryError.wrongOwner }
        guard value.threadID == id, value.revision > 1 else { throw NativeChatLibraryError.corrupt }
        try validate(value.transaction, threadID: id)
        return value
    }

    private func admit(_ transaction: NativeChatFolderTransaction, index: Index, count: Int) throws {
        try validate(transaction)
        guard count <= Self.maximumMessagesPerChat - transaction.messages.count else { throw NativeChatLibraryError.messageLimit }
        guard index.records[transaction.id] == nil else { throw NativeChatLibraryError.duplicateMutationReceipt }
        guard index.messages.isDisjoint(with: transaction.messages.map(\.id)) else { throw NativeChatLibraryError.duplicateMessageID }
    }

    private func advance(_ metadata: inout NativeChatFolderMetadata, _ transaction: NativeChatFolderTransaction, bytes: Int) {
        metadata.revision += 1; metadata.messageCount += transaction.messages.count
        if !metadata.titleIsUserDefined, let title = transaction.automaticTitle { metadata.title = title }
        metadata.committedBytes += Int64(bytes)
        metadata.updatedAtMilliseconds = max(metadata.updatedAtMilliseconds, transaction.updatedAtMilliseconds)
    }

    private func takeIndex(_ id: UUID) -> Index? {
        indexUseOrder.removeAll { $0 == id }
        return indexes.removeValue(forKey: id)
    }

    private func cacheIndex(_ index: Index, for id: UUID) {
        indexUseOrder.removeAll { $0 == id }
        indexUseOrder.append(id)
        indexes[id] = index
        while indexUseOrder.count > 2 {
            indexes.removeValue(forKey: indexUseOrder.removeFirst())
        }
    }

    private func loadIndex(_ log: Int32, _ metadata: NativeChatFolderMetadata) throws -> Index {
        let inode = UInt64(try IO.info(log).st_ino)
        var index = takeIndex(metadata.id) ?? Index()
        if index.inode != inode || index.bytes > metadata.committedBytes { index = Index() }
        index.inode = inode
        while index.bytes < metadata.committedBytes {
            let (data, next) = try forwardLine(log, at: index.bytes, end: metadata.committedBytes)
            let envelope = try decode(data, id: metadata.id)
            try admit(envelope.transaction, index: index, count: index.messages.count)
            index.records[envelope.transaction.id] = (try digest(envelope.transaction), index.bytes)
            index.messages.formUnion(envelope.transaction.messages.map(\.id)); index.bytes = next
        }
        guard index.messages.count == metadata.messageCount else { throw NativeChatLibraryError.corrupt }
        return index
    }

    private func digest(_ record: NativeChatFolderTransaction) throws -> Data { Data(SHA256.hash(data: try encode(record))) }
    private func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private func snapshot(_ log: Int32, _ metadata: NativeChatFolderMetadata) throws -> NativeChatFolderSnapshot {
        try NativeChatFolderSnapshot(metadata: metadata, page: readPage(log, metadata: metadata, before: nil, limit: Self.recentRecordLimit))
    }

    /// Read only the retry source and its eligibility from the committed journal.
    /// The caller holds the writer lock at the expected revision; append repeats
    /// this proof before publishing, so a paged tail never supplies authority.
    private func archivedRetryPrompt(_ log: Int32, metadata: NativeChatFolderMetadata,
                                     promptID: UUID) throws -> NativeChatMessageRecord {
        var cursor: Int64 = 0
        var prompt: NativeChatMessageRecord?
        var followingMessage: NativeChatMessageRecord?
        var execution: NativeChatExecutionRecord?
        var assistantIDsAfterPrompt = Set<UUID>()
        while cursor < metadata.committedBytes {
            try Task.checkCancellation()
            let (data, next) = try forwardLine(log, at: cursor, end: metadata.committedBytes)
            let record = try decode(data, id: metadata.id).transaction
            cursor = next
            for candidate in record.executions {
                if candidate.userMessageID == promptID {
                    guard execution == nil || execution?.executionID == candidate.executionID else {
                        throw NativeChatLibraryError.invalidExecution
                    }
                    execution = candidate
                } else if candidate.executionID == execution?.executionID {
                    throw NativeChatLibraryError.invalidExecution
                }
            }
            for message in record.messages {
                guard message.retryPredecessorID != promptID else { throw NativeChatLibraryError.invalidExecution }
                if message.id == promptID {
                    guard prompt == nil, message.role == .user, !message.composerAttachmentsIncluded else {
                        throw NativeChatLibraryError.invalidExecution
                    }
                    prompt = message
                } else if prompt != nil {
                    if followingMessage == nil { followingMessage = message }
                    if message.role == .assistant { assistantIDsAfterPrompt.insert(message.id) }
                }
            }
        }
        guard let prompt else { throw NativeChatLibraryError.invalidExecution }
        if let execution {
            guard execution.status != .running, execution.failureCode != .providerFailedWithoutReplayableContext,
                  execution.startedAtMilliseconds >= prompt.createdAtMilliseconds,
                  execution.startedAtMilliseconds <= metadata.updatedAtMilliseconds,
                  execution.completedAtMilliseconds.map({ $0 <= metadata.updatedAtMilliseconds }) ?? true,
                  execution.assistantMessageID.map(assistantIDsAfterPrompt.contains) ?? true else {
                throw NativeChatLibraryError.invalidExecution
            }
        } else {
            guard followingMessage?.role == .assistant ||
                    metadata.inheritedResponseContexts.contains(where: { $0.userMessageID == promptID }) else {
                throw NativeChatLibraryError.invalidExecution
            }
        }
        return prompt
    }

    private func readPage(_ log: Int32, metadata: NativeChatFolderMetadata, before: Int64?, limit: Int,
                          maximumScanBytes: Int64? = nil) throws -> NativeChatFolderPage {
        guard (1...Self.recentRecordLimit).contains(limit) else { throw NativeChatLibraryError.invalidMessage }
        var cursor = before ?? metadata.committedBytes
        guard cursor >= 0, cursor <= metadata.committedBytes else { throw NativeChatLibraryError.staleThread }
        if cursor > 0 {
            guard try IO.read(log, offset: cursor - 1, count: 1).first == 10 else { throw NativeChatLibraryError.staleThread }
        }
        let initialCursor = cursor
        var records: [NativeChatFolderTransaction] = []
        var scanned = 0
        var requiredUsers = Set<UUID>()
        var requiredExecutions = Set<String>()
        var messages = Set<UUID>()
        var executions = Set<String>()
        var states = Set<String>()
        var tools = Set<String>()
        while cursor > 0, scanned < limit || !requiredUsers.isEmpty || !requiredExecutions.isEmpty {
            let start = try previousStart(log, end: cursor)
            if let maximumScanBytes, scanned >= 128 || initialCursor - start > maximumScanBytes {
                guard scanned > 0, requiredUsers.isEmpty, requiredExecutions.isEmpty else {
                    throw NativeChatLibraryError.documentTooLarge
                }
                break
            }
            let (data, next) = try forwardLine(log, at: start, end: cursor)
            guard next == cursor else { throw NativeChatLibraryError.corrupt }
            let record = try decode(data, id: metadata.id).transaction
            let retainedExecutions = record.executions.filter { executions.insert($0.executionID).inserted }
            for execution in retainedExecutions where !messages.contains(execution.userMessageID) {
                requiredUsers.insert(execution.userMessageID)
            }
            let retainedTools = record.toolRecords.filter { tools.insert($0.id).inserted }
            let retainedStates = record.responseStates.filter { states.insert($0.executionID).inserted }
            for id in retainedTools.map(\.executionID) + retainedStates.map(\.executionID) where !executions.contains(id) {
                requiredExecutions.insert(id)
            }
            requiredExecutions.subtract(record.executions.map(\.executionID))
            messages.formUnion(record.messages.map(\.id))
            requiredUsers.subtract(record.messages.map(\.id))
            if !record.messages.isEmpty || !retainedExecutions.isEmpty || !retainedTools.isEmpty || !retainedStates.isEmpty {
                records.append(.init(id: record.id, messages: record.messages, executions: retainedExecutions,
                    responseStates: retainedStates, toolRecords: retainedTools,
                    updatedAtMilliseconds: record.updatedAtMilliseconds, automaticTitle: record.automaticTitle,
                    runReceipt: record.runReceipt, runRequestDigest: record.runRequestDigest,
                    toolHistoryVersion: record.toolHistoryVersion,
                    syncAttachmentsByMessageID: record.syncAttachmentsByMessageID,
                    linkedPhoneOrigin: record.linkedPhoneOrigin))
            }
            guard tools.count <= NativeChatToolHistory.maximumRecordsPerThread,
                  messages.count <= NativeChatLibraryLimits.maximumMessagesPerThread else {
                throw NativeChatLibraryError.corrupt
            }
            scanned += 1
            cursor = start
        }
        guard requiredUsers.isEmpty, requiredExecutions.isEmpty else { throw NativeChatLibraryError.corrupt }
        return NativeChatFolderPage(records: records, nextBefore: cursor == 0 ? nil : cursor)
    }

    private func completeEnd(_ log: Int32, size: Int64) throws -> Int64 {
        try NativeChatMultipartJournal.completeEnd(log, size: size, maximumRecordBytes: Self.maximumRecordBytes)
    }

    private func previousStart(_ log: Int32, end: Int64) throws -> Int64 {
        try NativeChatMultipartJournal.previousStart(log, end: end, maximumRecordBytes: Self.maximumRecordBytes)
    }

    private func forwardLine(_ log: Int32, at offset: Int64, end: Int64) throws -> (Data, Int64) {
        try NativeChatMultipartJournal.forward(log, at: offset, end: end, maximumRecordBytes: Self.maximumRecordBytes)
    }
}

extension NativeChatFolderStore {
    /// Check older kept Side Chats on first open, before handing any changed
    /// journal offsets to the presentation cache.
    func presentationSnapshot(threadID: UUID, expected: NativeChatFolderMetadata,
                              acceptingNewerHead: Bool = false) throws -> NativeChatFolderSnapshot {
        try withRoot { root in
            try withChat(root, threadID) { chat in
                let saved = try readMetadata(chat, threadID)
                let log = try IO.file(chat, "messages.jsonl"); defer { Darwin.close(log) }
                if let repair = unacknowledgedRepairs[threadID], repair.after == saved,
                   expected == repair.before || expected == repair.after {
                    let current = try state(chat, threadID, inspectOnly: true, savedMetadata: saved).metadata
                    guard current == repair.after else { throw NativeChatLibraryError.staleThread }
                    let staging = try IO.directory(root, ".staging"); defer { Darwin.close(staging) }
                    try IO.sync(root); try IO.sync(staging)
                    let snapshot = try snapshot(log, current)
                    try retireAcknowledgedBranchStage(root: root, staging: staging,
                        id: threadID, repair: repair)
                    unacknowledgedRepairs.removeValue(forKey: threadID)
                    return snapshot
                }
                let lineage = possibleLegacySideChat(saved)
                let current = try state(chat, threadID, inspectOnly: lineage != nil, savedMetadata: saved).metadata
                guard current == expected || (acceptingNewerHead && current.revision > expected.revision &&
                    current.ownerID == expected.ownerID && current.id == expected.id &&
                    current.createdAtMilliseconds == expected.createdAtMilliseconds) else {
                    throw NativeChatLibraryError.staleThread
                }
                if let lineage, let reviews = try legacySideChatReviews(log, metadata: current, lineage: lineage) {
                    return try repairLegacySideChat(root: root, chat: chat, original: log,
                        metadata: current, reviews: reviews)
                }
                return try snapshot(log, current)
            }
        }
    }

    private func possibleLegacySideChat(_ head: NativeChatFolderMetadata) -> NativeChatThreadLineage? {
        guard let lineage = head.lineage, lineage.kind == .edit, lineage.parentThreadID != head.id,
              head.operationID == head.id else { return nil }
        return lineage
    }

    /// 526 and 528 copied the full original history but dropped its mutation
    /// receipts. A review from this exact parent never authorizes a child.
    private func legacySideChatReviews(_ log: Int32, metadata: NativeChatFolderMetadata,
                                       lineage: NativeChatThreadLineage) throws -> [String: UUID]? {
        var foreign = [String: UUID]()
        var local = Set<String>()
        var foundBoundary = false
        var pastCopiedHistory = false
        var offset: Int64 = 0
        while offset < metadata.committedBytes {
            try Task.checkCancellation()
            let (payload, next) = try forwardLine(log, at: offset, end: metadata.committedBytes)
            let record = try decode(payload, id: metadata.id).transaction
            if !record.messages.isEmpty {
                if foundBoundary { pastCopiedHistory = true }
                if record.messages.contains(where: { $0.id == lineage.parentMessageID }) {
                    guard !foundBoundary, record.messages.last?.id == lineage.parentMessageID else { return nil }
                    foundBoundary = true
                }
            }
            for tool in record.toolRecords {
                guard let review = tool.review else { continue }
                if review.binding.threadID == metadata.id {
                    local.insert(tool.id)
                    continue
                }
                guard !pastCopiedHistory, review.binding.threadID == lineage.parentThreadID,
                      review.binding.profileID == ownerID, record.runReceipt == nil,
                      record.linkedPhoneOrigin == nil,
                      foreign[tool.id].map({ $0 == review.id }) ?? true else { return nil }
                foreign[tool.id] = review.id
            }
            offset = next
        }
        guard foundBoundary, !foreign.isEmpty, local.isDisjoint(with: foreign.keys) else { return nil }
        return foreign
    }

    private func repairLegacySideChat(root: Int32, chat: Int32, original: Int32,
                                      metadata: NativeChatFolderMetadata, reviews: [String: UUID]) throws
        -> NativeChatFolderSnapshot {
        let names = try IO.names(chat).sorted()
        guard Set(names).isSubset(of: ["meta.json", "messages.jsonl", "context.json", "sync.json"]),
              names.contains("meta.json"), names.contains("messages.jsonl") else {
            throw NativeChatLibraryError.invalidExecution
        }
        let originalFingerprint = try branchBackupFingerprint(chat, names: names)
        let staging = try IO.directory(root, ".staging", create: true); defer { Darwin.close(staging) }
        let name = UUID().uuidString
        guard mkdirat(staging, name, 0o700) == 0 else { throw IO.fail() }
        let replacement = try IO.directory(staging, name); defer { Darwin.close(replacement) }
        var swapped = false
        var swapIsDurable = false
        defer {
            if (!swapped || swapIsDurable), (try? IO.matches(swapped ? chat : replacement, staging, name)) != nil {
                try? IO.removeChat(staging, name: name)
            }
        }
        let log = try IO.file(replacement, "messages.jsonl", create: true); defer { Darwin.close(log) }
        var repaired = metadata
        repaired.committedBytes = 0
        var offset: Int64 = 0
        var revision: UInt64 = 1
        var transactions = Set<UUID>()
        while offset < metadata.committedBytes {
            try Task.checkCancellation()
            let (payload, next) = try forwardLine(original, at: offset, end: metadata.committedBytes)
            let envelope = try decode(payload, id: metadata.id)
            let record = envelope.transaction
            guard envelope.revision > revision, envelope.revision <= metadata.revision,
                  record.updatedAtMilliseconds <= metadata.updatedAtMilliseconds,
                  transactions.insert(record.id).inserted else { throw NativeChatLibraryError.corrupt }
            revision = envelope.revision
            let bytes: Data
            if record.toolRecords.contains(where: {
                guard let review = $0.review else { return false }
                return reviews[$0.id] == review.id
            }) {
                bytes = try removingLegacyReviewFields(payload, record: record, reviews: reviews)
            } else {
                bytes = try IO.read(original, offset: offset, count: Int(next - offset))
            }
            try IO.write(log, bytes, offset: repaired.committedBytes)
            repaired.committedBytes += Int64(bytes.count)
            offset = next
        }
        let validated = try validateCompleteBranch(log, metadata: repaired)
        if names.contains("context.json") {
            if let prior = try contextFile(chat, log: original, metadata: metadata, repair: false),
               let rolling = prior.rolling {
                try writeClonedRolling(rolling, chat: replacement, log: log, metadata: repaired,
                    checkpointData: prior.data)
            } else {
                try copySyncNamedFile("context.json", from: chat, into: replacement)
            }
        }
        if names.contains("sync.json") {
            try copySyncNamedFile("sync.json", from: chat, into: replacement)
        }
        try IO.durableFile(log)
        try writeMetadata(replacement, repaired)
        try IO.sync(replacement); try IO.sync(staging)
        try backUpLegacySideChat(root: root, chat: chat, staging: staging, id: metadata.id,
            names: names, fingerprint: originalFingerprint)
        try checkpoint(.stagingSynced)
        try Task.checkCancellation()
        try IO.matches(chat, root, metadata.id.uuidString)
        try IO.matches(original, chat, "messages.jsonl")
        guard try IO.names(chat).sorted() == names,
              try branchBackupFingerprint(chat, names: names) == originalFingerprint else {
            throw NativeChatLibraryError.staleThread
        }
        try IO.matches(replacement, staging, name)
        guard renameatx_np(staging, name, root, metadata.id.uuidString, UInt32(RENAME_SWAP)) == 0 else {
            throw IO.fail()
        }
        swapped = true
        _ = takeIndex(metadata.id)
        do {
            try checkpoint(.branchRepairSwapped)
            try IO.sync(root); try IO.sync(staging)
            swapIsDurable = true
            try checkpoint(.chatPublished)
        } catch {
            unacknowledgedRepairs[metadata.id] = UnacknowledgedBranchRepair(
                before: metadata, after: repaired, stagedName: name,
                originalNames: names, originalFingerprint: originalFingerprint)
            throw error
        }
        return validated
    }

    private func retireAcknowledgedBranchStage(root: Int32, staging: Int32, id: UUID,
                                               repair: UnacknowledgedBranchRepair) throws {
        let profile = try IO.parent(rootURL, create: false); defer { Darwin.close(profile) }
        try IO.matches(root, profile, "chats-v2")
        let backups = try IO.directory(profile, "chat-branch-recovery"); defer { Darwin.close(backups) }
        let key = id.uuidString + "-" + repair.originalFingerprint
        let backup = try IO.directory(backups, key); defer { Darwin.close(backup) }
        guard try IO.names(backup).sorted() == repair.originalNames,
              try branchBackupFingerprint(backup, names: repair.originalNames) == repair.originalFingerprint else {
            throw NativeChatLibraryError.unsafeStorage
        }
        try IO.sync(backups); try IO.sync(profile)

        var info = stat()
        if fstatat(staging, repair.stagedName, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw IO.fail() }
            return // A post-fsync checkpoint may have already retired it.
        }
        let original = try IO.directory(staging, repair.stagedName); defer { Darwin.close(original) }
        try IO.matches(original, staging, repair.stagedName)
        let remaining = try IO.names(original).sorted()
        guard Set(remaining).isSubset(of: repair.originalNames),
              try branchBackupFingerprint(original, names: remaining) == branchBackupFingerprint(backup, names: remaining) else {
            throw NativeChatLibraryError.unsafeStorage
        }
        try IO.removeChat(staging, name: repair.stagedName)
    }

    /// Leave old envelope keys and payload fields in place, including fields
    /// this version does not project. Unaffected envelopes are copied verbatim.
    private func removingLegacyReviewFields(_ payload: Data, record: NativeChatFolderTransaction,
                                            reviews: [String: UUID]) throws -> Data {
        guard var envelope = try JSONSerialization.jsonObject(with: payload) as? [String: Any],
              var transaction = envelope["transaction"] as? [String: Any],
              var tools = transaction["toolRecords"] as? [[String: Any]],
              tools.count == record.toolRecords.count else { throw NativeChatLibraryError.corrupt }
        for (index, tool) in record.toolRecords.enumerated() {
            if let review = tool.review, reviews[tool.id] == review.id {
                guard tools[index].removeValue(forKey: "review") != nil else { throw NativeChatLibraryError.corrupt }
            }
        }
        transaction["toolRecords"] = tools
        envelope["transaction"] = transaction
        let repaired = try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys, .withoutEscapingSlashes])
        return try NativeChatMultipartJournal.encode(repaired, id: record.id, maximumRecordBytes: Self.maximumRecordBytes)
    }

    /// The backup is outside chats-v2 so old readers and Chat Sync still see
    /// their original namespace. A restart may reuse an identical durable copy.
    private func backUpLegacySideChat(root: Int32, chat: Int32, staging: Int32, id: UUID,
                                     names: [String], fingerprint: String) throws {
        let profile = try IO.parent(rootURL, create: false); defer { Darwin.close(profile) }
        try IO.matches(root, profile, "chats-v2")
        let backups = try IO.directory(profile, "chat-branch-recovery", create: true); defer { Darwin.close(backups) }
        let key = id.uuidString + "-" + fingerprint
        var info = stat()
        if fstatat(backups, key, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            let backup = try IO.directory(backups, key); defer { Darwin.close(backup) }
            guard try IO.names(backup).sorted() == names,
                  try branchBackupFingerprint(backup, names: names) == fingerprint else {
                throw NativeChatLibraryError.unsafeStorage
            }
            try IO.sync(backups); try IO.sync(profile)
            return
        }
        guard errno == ENOENT else { throw IO.fail() }
        let temporary = UUID().uuidString
        guard mkdirat(staging, temporary, 0o700) == 0 else { throw IO.fail() }
        let copy = try IO.directory(staging, temporary); defer { Darwin.close(copy) }
        defer {
            if (try? IO.matches(copy, staging, temporary)) != nil {
                try? IO.removeChat(staging, name: temporary)
            }
        }
        for name in names { try copySyncNamedFile(name, from: chat, into: copy) }
        guard try branchBackupFingerprint(copy, names: names) == fingerprint else {
            throw NativeChatLibraryError.staleThread
        }
        try IO.sync(copy); try IO.sync(staging)
        try IO.matches(copy, staging, temporary)
        try IO.matches(backups, profile, "chat-branch-recovery")
        guard renameatx_np(staging, temporary, backups, key, UInt32(RENAME_EXCL)) == 0 else { throw IO.fail() }
        try IO.sync(backups); try IO.sync(profile); try IO.sync(staging)
    }

    private func branchBackupFingerprint(_ directory: Int32, names: [String]) throws -> String {
        var combined = SHA256()
        for name in names {
            let file = try IO.file(directory, name); defer { Darwin.close(file) }
            let length = try IO.info(file).st_size
            var digest = SHA256()
            var offset: Int64 = 0
            while offset < length {
                try Task.checkCancellation()
                let count = Int(min(length - offset, 1_048_576))
                digest.update(data: try IO.read(file, offset: offset, count: count))
                offset += Int64(count)
            }
            combined.update(data: Data(name.utf8))
            combined.update(data: Data(digest.finalize()))
        }
        return combined.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
