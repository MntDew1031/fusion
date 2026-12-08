import Darwin
import Foundation
import FusionCore

/// Native citation evidence belongs to the local profile, not the transcript.
/// The catalog tracks only message identifiers and settings, so it can explain
/// a missing receipt even after the entire evidence file has been removed.
actor NativeLocalCitationStore {
    enum Retention: Int, Codable, CaseIterable, Identifiable, Sendable {
        case sevenDays = 7, thirtyDays = 30, ninetyDays = 90
        var id: Self { self }
    }

    enum Failure: Error, Equatable, Sendable {
        case unsafeStorage, unavailable, busy, limit, staleReview, confirmationRequired
    }

    struct Key: Codable, Hashable, Sendable {
        let threadID: UUID
        let messageID: UUID
    }

    struct Snapshot: Sendable {
        let retention: Retention
        let epoch: UUID
        let sequence: UInt64
        fileprivate let known: Set<Key>
        fileprivate let records: [Key: Record]
        let nextExpiry: Date?

        var count: Int { records.count }
        func presentation(for key: Key, at instant: Date? = nil) -> Presentation {
            if let record = records[key] {
                if let instant, record.expiry(retention) <= instant { return .removed }
                return .receipt(record.receipt)
            }
            return known.contains(key) ? .removed : .none
        }
    }

    enum Presentation: Equatable, Sendable {
        case receipt(NativeMemoryCitationReceipt), removed, notKept, none

        var receipt: NativeMemoryCitationReceipt? {
            guard case .receipt(let receipt) = self else { return nil }
            return receipt
        }
    }

    fileprivate struct Record: Codable, Equatable, Sendable {
        let key: Key
        let createdAt: Date
        let receipt: NativeMemoryCitationReceipt

        func expiry(_ retention: Retention) -> Date {
            createdAt.addingTimeInterval(Double(retention.rawValue) * 86_400)
        }
    }

    private struct Catalog: Codable {
        var version = 1
        let owner: LocalProfileID
        var epoch = UUID()
        var retention = Retention.thirtyDays
        var known: Set<Key> = []
        var live: Set<Key> = []
        // Optional for catalogs written by 374/375; older readers ignore this field.
        var forgetAfter: [Key: Date]? = [:]
        var legacyForgetAfter: Date?
    }

    private struct Evidence: Codable {
        var version = 1
        let owner: LocalProfileID
        let epoch: UUID
        let records: [Record]
    }

    private enum File: String {
        case catalog = "catalog.json", evidence = "receipts.json", lock = ".writer.lock"
        var sizeLimit: Int { self == .lock ? 0 : 8 * 1024 * 1024 }
        var stage: String { "." + rawValue + ".pending" }
    }

    static let deleteConfirmation = "DELETE ALL LOCAL CITATIONS"
    private static let recordLimit = 2_048
    private static let identifierLimit = 65_536
    private let rootURL: URL
    private let owner: LocalProfileID
    private let now: @Sendable () -> Date
    private var sequence: UInt64 = 0

    init(appRoot: URL, owner: LocalProfileID, failureMarkers: Bool = false,
         now: @escaping @Sendable () -> Date = { Date() }) {
        let prefix = failureMarkers ? "local-citation-status-" : "local-citations-"
        rootURL = appRoot.appendingPathComponent(prefix + owner.rawValue.uuidString.lowercased(),
                                                 isDirectory: true)
        self.owner = owner
        self.now = now
    }

    func load() throws -> Snapshot {
        try withLockedRoot { root in
            let (catalog, records) = try readState(root)
            return snapshot(catalog, records)
        }
    }

    func record(_ receipt: NativeMemoryCitationReceipt, for key: Key, createdAt: Date,
                expectedEpoch: UUID, fence: NativeWorkspacePublicationFence? = nil) throws -> Snapshot {
        try withLockedRoot { root in
            var (catalog, records) = try readState(root)
            guard catalog.epoch == expectedEpoch else { throw Failure.staleReview }
            if let current = records[key] {
                guard current.receipt == receipt else { throw Failure.staleReview }
                return snapshot(catalog, records)
            }
            // Replaying an expired/deleted completion never recreates evidence.
            guard !catalog.known.contains(key) else { return snapshot(catalog, records) }
            guard catalog.known.count + records.count < Self.identifierLimit else { throw Failure.limit }
            let record = Record(key: key, createdAt: createdAt, receipt: receipt)
            if record.expiry(catalog.retention) > now() {
                records[key] = record
                let oldest = records.values.sorted {
                    if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                    return $0.key.messageID.uuidString < $1.key.messageID.uuidString
                }
                var index = 0
                var bytes = try encodeEvidenceBytes(records, catalog)
                while records.count > Self.recordLimit || bytes.count > File.evidence.sizeLimit {
                    let evicted = oldest[index]
                    records.removeValue(forKey: evicted.key)
                    catalog.live.remove(evicted.key)
                    remember(evicted.key, expiry: evicted.expiry(catalog.retention), in: &catalog)
                    index += 1
                    bytes = try encodeEvidenceBytes(records, catalog)
                }
                if records[key] != nil { catalog.live.insert(key) }
                try write(JSONEncoder().encode(catalog), as: .catalog, root: root)
                try write(bytes, as: .evidence, root: root, fence: fence)
            } else {
                remember(key, expiry: record.expiry(catalog.retention), in: &catalog)
                try write(JSONEncoder().encode(catalog), as: .catalog, root: root)
            }
            return snapshot(catalog, records)
        }
    }

    func discardUnpublished(_ key: Key, expectedEpoch: UUID) throws -> Snapshot {
        try withLockedRoot { root in
            var (catalog, records) = try readState(root)
            guard catalog.epoch == expectedEpoch, records.removeValue(forKey: key) != nil else {
                return snapshot(catalog, records)
            }
            catalog.live.remove(key)
            remember(key, expiry: now(), in: &catalog)
            try write(JSONEncoder().encode(catalog), as: .catalog, root: root)
            if records.isEmpty { try remove(.evidence, root: root) }
            else { try write(encodeEvidence(records, catalog), as: .evidence, root: root) }
            return snapshot(catalog, records)
        }
    }

    func setRetention(_ retention: Retention) throws -> Snapshot {
        try withLockedRoot { root in
            var (catalog, records) = try readState(root)
            catalog.retention = retention
            // Persist the stricter deadline first; loading completes an
            // interrupted cleanup under that setting.
            try write(JSONEncoder().encode(catalog), as: .catalog, root: root)
            try expire(&records, &catalog, root)
            return snapshot(catalog, records)
        }
    }

    func deleteAll(confirmation: String, reviewedEpoch: UUID) throws -> Snapshot {
        guard confirmation == Self.deleteConfirmation else { throw Failure.confirmationRequired }
        return try withLockedRoot { root in
            var (catalog, records) = try readState(root)
            guard catalog.epoch == reviewedEpoch else { throw Failure.staleReview }
            for record in records.values {
                remember(record.key, expiry: record.expiry(catalog.retention), in: &catalog)
            }
            catalog.live.removeAll()
            catalog.epoch = UUID()
            // The old evidence becomes unreadable to the app before unlink.
            // A restart after this publication completes the unlink.
            try write(JSONEncoder().encode(catalog), as: .catalog, root: root)
            try remove(.evidence, root: root)
            return snapshot(catalog, [:])
        }
    }

    private func readState(_ root: AgentWorkspaceDescriptor) throws -> (Catalog, [Key: Record]) {
        var catalog: Catalog
        if let bytes = try read(.catalog, root: root) {
            catalog = try JSONDecoder().decode(Catalog.self, from: bytes)
            guard catalog.version == 1, catalog.owner == owner,
                  catalog.live.isDisjoint(with: catalog.known),
                  catalog.live.count <= Self.recordLimit,
                  catalog.known.count + catalog.live.count <= Self.identifierLimit else { throw Failure.unsafeStorage }
        } else {
            guard try openPrivate(.evidence, root: root) == nil else { throw Failure.unsafeStorage }
            catalog = Catalog(owner: owner)
            try write(JSONEncoder().encode(catalog), as: .catalog, root: root)
        }
        guard let bytes = try read(.evidence, root: root) else {
            try rememberMissing(&catalog, present: [], root: root)
            try pruneTombstones(&catalog, root: root)
            return (catalog, [:])
        }
        let evidence = try JSONDecoder().decode(Evidence.self, from: bytes)
        guard evidence.version == 1, evidence.owner == owner,
              evidence.records.count <= Self.recordLimit else { throw Failure.unsafeStorage }
        guard evidence.epoch == catalog.epoch else {
            try remove(.evidence, root: root)
            try rememberMissing(&catalog, present: [], root: root)
            try pruneTombstones(&catalog, root: root)
            return (catalog, [:])
        }
        var records: [Key: Record] = [:]
        for record in evidence.records {
            guard record.createdAt.timeIntervalSince1970.isFinite,
                  records.updateValue(record, forKey: record.key) == nil else { throw Failure.unsafeStorage }
        }
        guard records.keys.allSatisfy({ catalog.live.contains($0) || catalog.known.contains($0) }) else {
            throw Failure.unsafeStorage
        }
        try rememberMissing(&catalog, present: Set(records.keys), root: root)
        try expire(&records, &catalog, root)
        try pruneTombstones(&catalog, root: root)
        return (catalog, records)
    }

    private func rememberMissing(_ catalog: inout Catalog, present: Set<Key>,
                                 root: AgentWorkspaceDescriptor) throws {
        let missing = catalog.live.subtracting(present)
        guard !missing.isEmpty else { return }
        catalog.live.subtract(missing)
        for key in missing { remember(key, expiry: now(), in: &catalog) }
        try write(JSONEncoder().encode(catalog), as: .catalog, root: root)
    }

    private func expire(_ records: inout [Key: Record], _ catalog: inout Catalog,
                        _ root: AgentWorkspaceDescriptor) throws {
        let instant = now()
        let expired = records.values.filter {
            catalog.known.contains($0.key) || $0.expiry(catalog.retention) <= instant
        }
        guard !expired.isEmpty else { return }
        let kept = records.filter { !catalog.known.contains($0.key) && $0.value.expiry(catalog.retention) > instant }
        // Persist identifier-only tombstones before pruning receipt content.
        // Loading completes an interruption between the two atomic writes.
        catalog.live.subtract(expired.lazy.map(\.key))
        for record in expired {
            remember(record.key, expiry: record.expiry(catalog.retention), in: &catalog)
        }
        try write(JSONEncoder().encode(catalog), as: .catalog, root: root)
        if kept.isEmpty {
            try remove(.evidence, root: root)
        } else {
            try write(encodeEvidence(kept, catalog), as: .evidence, root: root)
        }
        records = kept
    }

    /// Only call with a durably deleted thread, never an absent page or unreadable archive.
    func forgetDeletedThread(_ threadID: UUID) throws -> Snapshot {
        try withLockedRoot { root in
            var (catalog, records) = try readState(root)
            let removed = Set(catalog.known.union(catalog.live).filter { $0.threadID == threadID })
            guard !removed.isEmpty else { return snapshot(catalog, records) }
            for key in removed {
                records.removeValue(forKey: key)
                catalog.live.remove(key)
                remember(key, expiry: now(), in: &catalog)
            }
            // First suppress evidence, then remove it, then forget its identifiers.
            try write(JSONEncoder().encode(catalog), as: .catalog, root: root)
            if records.isEmpty { try remove(.evidence, root: root) }
            else { try write(encodeEvidence(records, catalog), as: .evidence, root: root) }
            catalog.known.subtract(removed)
            for key in removed { catalog.forgetAfter?.removeValue(forKey: key) }
            try write(JSONEncoder().encode(catalog), as: .catalog, root: root)
            return snapshot(catalog, records)
        }
    }

    /// Used in an independent private directory so broken evidence cannot block this marker.
    func rememberNotKept(_ key: Key) throws -> Snapshot {
        try withLockedRoot { root in
            var (catalog, records) = try readState(root)
            guard catalog.known.count < Self.identifierLimit else { throw Failure.limit }
            remember(key, expiry: now().addingTimeInterval(30 * 86_400), in: &catalog)
            try write(JSONEncoder().encode(catalog), as: .catalog, root: root)
            return snapshot(catalog, records)
        }
    }

    private func remember(_ key: Key, expiry: Date, in catalog: inout Catalog) {
        catalog.known.insert(key)
        if catalog.forgetAfter == nil { catalog.forgetAfter = [:] }
        if catalog.forgetAfter?[key] == nil {
            catalog.forgetAfter?[key] = expiry.addingTimeInterval(90 * 86_400)
        }
    }

    private func pruneTombstones(_ catalog: inout Catalog, root: AgentWorkspaceDescriptor) throws {
        let original = catalog.forgetAfter, originalLegacy = catalog.legacyForgetAfter
        if catalog.legacyForgetAfter == nil, catalog.known.contains(where: { catalog.forgetAfter?[$0] == nil }) {
            // Old catalogs lack deadlines; one conservative deadline avoids doubling a full catalog.
            catalog.legacyForgetAfter = now().addingTimeInterval(90 * 86_400)
        }
        let expired = catalog.known.filter {
            (catalog.forgetAfter?[$0] ?? catalog.legacyForgetAfter ?? .distantFuture) < now()
        }
        catalog.known.subtract(expired)
        catalog.forgetAfter = catalog.forgetAfter?.filter { catalog.known.contains($0.key) }
        if !catalog.known.contains(where: { catalog.forgetAfter?[$0] == nil }) { catalog.legacyForgetAfter = nil }
        if catalog.forgetAfter != original || catalog.legacyForgetAfter != originalLegacy {
            // Receipt removal has already finished; forgetting can never resurrect it.
            try write(JSONEncoder().encode(catalog), as: .catalog, root: root)
        }
    }

    private func snapshot(_ catalog: Catalog, _ records: [Key: Record]) -> Snapshot {
        sequence += 1
        return Snapshot(retention: catalog.retention, epoch: catalog.epoch, sequence: sequence,
                        known: catalog.known, records: records,
                        nextExpiry: (records.values.map { $0.expiry(catalog.retention) } +
                            (catalog.forgetAfter?.values.map { $0.addingTimeInterval(1) } ?? []) +
                            [catalog.legacyForgetAfter?.addingTimeInterval(1)].compactMap { $0 }).min())
    }

    private func encodeEvidence(_ records: [Key: Record], _ catalog: Catalog) throws -> Data {
        let data = try encodeEvidenceBytes(records, catalog)
        guard data.count <= File.evidence.sizeLimit else { throw Failure.limit }
        return data
    }

    private func encodeEvidenceBytes(_ records: [Key: Record], _ catalog: Catalog) throws -> Data {
        try JSONEncoder().encode(Evidence(owner: owner, epoch: catalog.epoch, records: Array(records.values)))
    }

    private func withLockedRoot<T>(_ operation: (AgentWorkspaceDescriptor) throws -> T) throws -> T {
        let prepared = try ProjectFileWriteRecoveryBootstrap(appRoot: rootURL, budget: ProjectResourceBudget()).prepare()
        let root = try AgentWorkspaceRoot.openAbsoluteDirectory(prepared.path)
        defer { root.close() }
        try validateRoot(root)
        let lock = try AgentWorkspaceDescriptor(openat(root.value, File.lock.rawValue,
            O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600))
        defer { lock.close() }
        guard flock(lock.value, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
        defer { _ = flock(lock.value, LOCK_UN) }
        _ = try privateFile(lock, name: File.lock.rawValue, maximum: 0, root: root)
        // Staging names are fixed for this private locked store. A crash may
        // leave either stage; never recover pre-publication bytes as evidence.
        try remove(.catalog, staging: true, root: root)
        try remove(.evidence, staging: true, root: root)
        return try operation(root)
    }

    private func validateRoot(_ root: AgentWorkspaceDescriptor) throws {
        let reopened = try AgentWorkspaceRoot.openAbsoluteDirectory(rootURL.path)
        defer { reopened.close() }
        var entry = stat()
        guard fstat(root.value, &entry) == 0, entry.st_uid == geteuid(),
              entry.st_mode & 0o7777 == 0o700, entry.st_flags == 0,
              try root.metadata() == reopened.metadata() else { throw Failure.unsafeStorage }
        _ = try NativeAgentFileMetadata.requirePlainMetadata(root.value)
    }

    private func privateFile(_ file: AgentWorkspaceDescriptor, name: String, maximum: Int,
                             root: AgentWorkspaceDescriptor) throws -> ProjectContentMetadata {
        var entry = stat(), linked = stat()
        guard fstat(file.value, &entry) == 0, fstatat(root.value, name, &linked, AT_SYMLINK_NOFOLLOW) == 0,
              entry.st_mode & S_IFMT == S_IFREG, entry.st_uid == geteuid(), entry.st_mode & 0o7777 == 0o600,
              entry.st_nlink == 1, entry.st_flags == 0, entry.st_size >= 0, entry.st_size <= maximum,
              try ProjectContentMetadata(entry) == ProjectContentMetadata(linked) else { throw Failure.unsafeStorage }
        _ = try NativeAgentFileMetadata.requirePlainMetadata(file.value)
        return try ProjectContentMetadata(entry)
    }

    private func openPrivate(_ role: File, staging: Bool = false, root: AgentWorkspaceDescriptor)
        throws -> (AgentWorkspaceDescriptor, ProjectContentMetadata)? {
        let name = staging ? role.stage : role.rawValue
        let raw = openat(root.value, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if raw < 0, errno == ENOENT { return nil }
        guard raw >= 0 else { throw Failure.unsafeStorage }
        let file = try AgentWorkspaceDescriptor(raw)
        return (file, try privateFile(file, name: name, maximum: role.sizeLimit, root: root))
    }

    private func read(_ role: File, root: AgentWorkspaceDescriptor) throws -> Data? {
        guard let (file, before) = try openPrivate(role, root: root) else { return nil }
        defer { file.close() }
        var data = Data()
        let io = ProjectContentPOSIXFileSystem()
        while data.count < before.byteCount {
            let chunk = try io.read(file.value, offset: data.count,
                                    count: min(16_384, Int(before.byteCount) - data.count))
            guard !chunk.isEmpty else { throw Failure.unsafeStorage }
            data.append(chunk)
        }
        guard try privateFile(file, name: role.rawValue, maximum: role.sizeLimit, root: root) == before else {
            throw Failure.unsafeStorage
        }
        return data
    }

    private func write(_ bytes: Data, as role: File, root: AgentWorkspaceDescriptor,
                       fence: NativeWorkspacePublicationFence? = nil) throws {
        guard bytes.count <= role.sizeLimit else { throw Failure.limit }
        let stage = try AgentWorkspaceDescriptor(openat(root.value, role.stage,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600))
        defer { stage.close() }
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(stage.value, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw Failure.unavailable }
                offset += count
            }
        }
        guard fsync(stage.value) == 0 else { throw Failure.unavailable }
        try validateRoot(root)
        _ = try privateFile(stage, name: role.stage, maximum: role.sizeLimit, root: root)
        let existing = try openPrivate(role, root: root)
        defer { existing?.0.close() }
        let flags = UInt32(RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH) |
            (existing == nil ? UInt32(RENAME_EXCL) : 0)
        func publish() throws {
            guard renameatx_np(root.value, role.stage, root.value, role.rawValue, flags) == 0 else {
                throw Failure.unavailable
            }
        }
        if let fence { try fence.performAuthorized(grantID: fence.grantID, operation: publish) }
        else { try publish() }
        guard fsync(root.value) == 0 else { throw Failure.unavailable }
    }

    private func remove(_ role: File, staging: Bool = false, root: AgentWorkspaceDescriptor) throws {
        guard let (file, _) = try openPrivate(role, staging: staging, root: root) else { return }
        defer { file.close() }
        try validateRoot(root)
        let name = staging ? role.stage : role.rawValue
        _ = try privateFile(file, name: name, maximum: role.sizeLimit, root: root)
        guard unlinkat(root.value, name, 0) == 0, fsync(root.value) == 0 else { throw Failure.unavailable }
    }
}
