import CryptoKit
import Darwin
import Foundation
import FusionCore

/// Inert file data. Project access and filesystem mutation belong to the caller.
struct NativeProjectCheckpointFile: Equatable, Sendable {
    let path: ProjectRelativePath
    let data: Data?
    let mode: UInt16?
    let groupID: UInt32?
    let provenance: Data?
    let isDirectory: Bool

    init(path: ProjectRelativePath, data: Data?, mode: UInt16?,
         groupID: UInt32? = nil, provenance: Data? = nil, isDirectory: Bool = false) {
        self.path = path
        self.data = data
        self.mode = mode
        self.groupID = groupID
        self.provenance = provenance
        self.isDirectory = isDirectory
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.path == rhs.path && lhs.mode == rhs.mode && lhs.groupID == rhs.groupID && lhs.hasSameContents(as: rhs)
    }

    func hasSameContents(as other: Self) -> Bool {
        guard isDirectory == other.isDirectory else { return false }
        if data == other.data { return true }
        guard isDirectory, let data, let otherData = other.data else { return false }
        return NativeProjectCheckpointTree.hasSameContents(data, otherData)
    }
}

/// An app-private ledger, not a project access lease. Every operation gets its
/// own preimage before the first project mutation; an uncertain operation keeps
/// its pending record instead of publishing an assumed postimage.
actor NativeProjectCheckpointStore {
    static let defaultRootURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("com.obsidian-raven.fusion.mac.dev", isDirectory: true)
        .appendingPathComponent("project-checkpoints", isDirectory: true)
    static let shared = NativeProjectCheckpointStore()
    static let defaultTrashStagingURL = defaultRootURL.appendingPathExtension("trash-staging")

    enum Failure: Error, Equatable, LocalizedError {
        case invalidInput, tooLarge, storageFull, unsafeStorage, corrupt, missing
        case wrongProject, alreadyVerified, durabilityUncertain, unavailable, pendingRecovery

        var errorDescription: String? {
            switch self {
            case .tooLarge: return "The checkpoint exceeds the 4 MiB per-file or 16 MiB per-image size limit."
            case .storageFull: return "Checkpoint storage is full. Remove old checkpoints and retry."
            case .unsafeStorage, .corrupt: return "Checkpoint storage failed validation and was preserved."
            case .durabilityUncertain: return "The checkpoint write may have completed. Review stored checkpoints before retrying."
            case .missing: return "The checkpoint is no longer available."
            case .wrongProject: return "This checkpoint belongs to a different project."
            case .alreadyVerified: return "This checkpoint already has a verified result."
            case .pendingRecovery: return "Finish the reviewed bundle recovery before removing its journal."
            default: return "The checkpoint could not be saved."
            }
        }
    }

    struct ProjectKey: Hashable, Sendable {
        let profileID: LocalProfileID
        let rootIdentity: ProjectFileIdentity
    }

    struct Entry: Equatable, Sendable {
        let before: NativeProjectCheckpointFile
        let plannedAfter: NativeProjectCheckpointFile
        let expectedAfter: NativeProjectCheckpointFile?
    }

    struct Checkpoint: Sendable {
        let id: UUID
        let project: ProjectKey
        let createdAt: Date
        let chatID: String?
        let turnID: String?
        let files: [Entry]
        var isReviewedBundle: Bool = false
        var bundleStagesPending: Bool = false
        var bundlePublicationStarted: Bool = false
        var isVerified: Bool { files.allSatisfy { $0.expectedAfter != nil } }
    }

    struct Summary: Identifiable, Sendable {
        let id: UUID
        let createdAt: Date
        let chatID: String?
        let turnID: String?
        let paths: [ProjectRelativePath]
        let isVerified: Bool
        var isReviewedBundle: Bool = false
    }

    static let maximumFileCount = 128
    static let maximumCheckpointBytes = 16 * 1_048_576
    static let maximumRetainedBytes = 128 * 1_048_576
    private static let maximumRecordBytes = ((2 * maximumCheckpointBytes + 2) / 3) * 4 + 1_048_576
    private static let maximumEntries = 512
    private static let magic = Data("FUSCP001".utf8)

    private let rootURL: URL
    private let trashStagingURL: URL
    private let budget: ProjectResourceBudget

    init(rootURL: URL? = nil, budget: ProjectResourceBudget = ProjectResourceBudget()) {
        self.rootURL = rootURL ?? Self.defaultRootURL
        trashStagingURL = rootURL?.appendingPathExtension("trash-staging") ?? Self.defaultTrashStagingURL
        self.budget = budget
    }

    func prepareTrashStaging() throws -> URL {
        try ProjectFileWriteRecoveryBootstrap(appRoot: trashStagingURL, budget: budget).prepare()
    }

    func create(project: ProjectKey, files: [NativeProjectCheckpointFile],
                plannedAfter: [NativeProjectCheckpointFile],
                chatID: String? = nil, turnID: String? = nil,
                createdAt: Date = .now, reviewedBundle: Bool = false) throws -> Checkpoint {
        try create(project: project, files: files, plannedAfter: plannedAfter,
                   chatID: chatID, turnID: turnID, createdAt: createdAt,
                   reviewedBundle: reviewedBundle, durablyVerifyPublication: false)
    }

    /// Git Discard must retain its preimage on the recovery volume before the
    /// project-local publication. This opts into device synchronization and a
    /// named byte readback; a failure preserves any published pending record.
    func createDurablyVerified(project: ProjectKey, files: [NativeProjectCheckpointFile],
                               plannedAfter: [NativeProjectCheckpointFile],
                               chatID: String? = nil, turnID: String? = nil,
                               deletionCallID: String? = nil, createdAt: Date = .now) throws -> Checkpoint {
        try create(project: project, files: files, plannedAfter: plannedAfter,
                   chatID: chatID, turnID: turnID, createdAt: createdAt,
                   reviewedBundle: false, durablyVerifyPublication: true, deletionCallID: deletionCallID)
    }

    /// Resolve only a local checkpoint bound to this exact tool invocation.
    func lookupDeletion(project: ProjectKey, chatID: String, turnID: String, callID: String) throws -> Checkpoint? {
        let id = Self.deletionID(project: project, chatID: chatID, turnID: turnID, callID: callID)
        let checkpoint: Checkpoint
        do { checkpoint = try load(id: id, project: project) }
        catch Failure.missing { return nil }
        guard checkpoint.chatID == chatID, checkpoint.turnID == turnID,
              checkpoint.files.count == 1, let file = checkpoint.files.first,
              file.before.data != nil, (file.expectedAfter ?? file.plannedAfter).data == nil else { return nil }
        return checkpoint
    }

    private static func deletionID(project: ProjectKey, chatID: String, turnID: String, callID: String) -> UUID {
        let parts = [project.profileID.rawValue.uuidString, project.rootIdentity.bytes.base64EncodedString(),
                     chatID, turnID, callID]
        let input = parts.map { "\($0.utf8.count):\($0)" }.joined()
        let bytes = Array(SHA256.hash(data: Data(input.utf8)).prefix(16))
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    private func create(project: ProjectKey, files: [NativeProjectCheckpointFile],
                        plannedAfter: [NativeProjectCheckpointFile], chatID: String?,
                        turnID: String?, createdAt: Date, reviewedBundle: Bool,
                        durablyVerifyPublication: Bool, deletionCallID: String? = nil) throws -> Checkpoint {
        guard validLink(chatID), validLink(turnID), validLink(deletionCallID), createdAt.timeIntervalSince1970.isFinite,
              !files.isEmpty, files.count <= Self.maximumFileCount,
              Set(files.map(\.path)).count == files.count,
              plannedAfter.count == files.count,
              Set(plannedAfter.map(\.path)) == Set(files.map(\.path)),
              Set(plannedAfter.map(\.path)).count == plannedAfter.count,
              files.allSatisfy({ valid($0, observed: true) }), plannedAfter.allSatisfy({ valid($0) }) else {
            throw Failure.invalidInput
        }
        guard (files + plannedAfter).allSatisfy({ ($0.data?.count ?? 0) <= 4 * 1_048_576 }),
              byteCount(files) <= Self.maximumCheckpointBytes,
              byteCount(plannedAfter) <= Self.maximumCheckpointBytes else { throw Failure.tooLarge }
        let planned = Dictionary(uniqueKeysWithValues: plannedAfter.map { ($0.path, $0) })
        let id: UUID
        if let deletionCallID {
            guard let chatID, let turnID, durablyVerifyPublication, !reviewedBundle,
                  files.count == 1, files.first?.data != nil, plannedAfter.first?.data == nil else {
                throw Failure.invalidInput
            }
            id = Self.deletionID(project: project, chatID: chatID, turnID: turnID, callID: deletionCallID)
        } else {
            id = UUID()
        }
        let checkpoint = Checkpoint(id: id, project: project, createdAt: createdAt,
                                    chatID: chatID, turnID: turnID,
                                    files: files.map { Entry(before: $0, plannedAfter: planned[$0.path]!, expectedAfter: nil) },
                                    isReviewedBundle: reviewedBundle, bundleStagesPending: reviewedBundle)
        let bytes = try encode(checkpoint)
        try withLockedRoot { root in
            if reviewedBundle { try pruneReviewedBundles(project: project, in: root) }
            let records = try scan(root)
            guard records.count < Self.maximumEntries else { throw Failure.storageFull }
            let used = records.reduce(0) { $0 + $1.size }
            guard used <= Self.maximumRetainedBytes - bytes.count else { throw Failure.storageFull }
            try publish(bytes, named: checkpoint.id.uuidString.lowercased(), in: root, replacing: false,
                        durablyVerifyPublication: durablyVerifyPublication)
        }
        return checkpoint
    }

    func markVerified(id: UUID, project: ProjectKey,
                      expectedAfter: [NativeProjectCheckpointFile]) throws -> Checkpoint {
        try withLockedRoot { root in
            let existing = try read(id, from: root)
            guard existing.project == project else { throw Failure.wrongProject }
            guard !existing.isVerified else { throw Failure.alreadyVerified }
            guard !existing.isReviewedBundle || existing.bundlePublicationStarted else { throw Failure.invalidInput }
            guard expectedAfter.count == existing.files.count,
                  Set(expectedAfter.map(\.path)).count == expectedAfter.count,
                  expectedAfter.allSatisfy({ valid($0, observed: true) }),
                  Set(expectedAfter.map(\.path)) == Set(existing.files.map { $0.before.path }) else {
                throw Failure.invalidInput
            }
            let observed = Dictionary(uniqueKeysWithValues: expectedAfter.map { ($0.path, $0) })
            guard existing.files.allSatisfy({ entry in
                guard let actual = observed[entry.before.path] else { return false }
                return matches(plan: entry.plannedAfter, actual: actual)
            }) else {
                throw Failure.invalidInput
            }
            let updated = Checkpoint(id: existing.id, project: project, createdAt: existing.createdAt,
                                     chatID: existing.chatID, turnID: existing.turnID,
                                     files: existing.files.map { Entry(before: $0.before, plannedAfter: $0.plannedAfter,
                                                                      expectedAfter: observed[$0.before.path]) },
                                     isReviewedBundle: existing.isReviewedBundle, bundleStagesPending: existing.bundleStagesPending,
                                     bundlePublicationStarted: existing.bundlePublicationStarted)
            let bytes = try encode(updated)
            let records = try scan(root)
            let oldSize = records.first { $0.id == id }?.size ?? 0
            let used = records.reduce(0) { $0 + $1.size } - oldSize
            guard used <= Self.maximumRetainedBytes - bytes.count else { throw Failure.storageFull }
            try publish(bytes, named: id.uuidString.lowercased(), in: root, replacing: true)
            return updated
        }
    }

    func load(id: UUID, project: ProjectKey) throws -> Checkpoint {
        try withLockedRoot { root in
            let checkpoint = try read(id, from: root)
            guard checkpoint.project == project else { throw Failure.wrongProject }
            return checkpoint
        }
    }

    /// The Git writer calls this only when it has not attempted a file replacement.
    /// Retire only the unchanged pending record from that operation.
    func retireUnpublishedDiscard(_ backup: Checkpoint) throws {
        guard !backup.isReviewedBundle, !backup.isVerified else { throw Failure.invalidInput }
        let bytes = try encode(backup)
        let name = backup.id.uuidString.lowercased()
        try withLockedRoot { root in
            guard try readFile(name, from: root) == bytes else { throw Failure.unsafeStorage }
            guard unlinkat(root, name, 0) == 0, fsync(root) == 0 else { throw Failure.durabilityUncertain }
        }
    }

    func acquireReviewedBundleLease() throws -> ReviewedBundleLease {
        try withLockedRoot { root in
            let descriptor = fcntl(root, F_DUPFD_CLOEXEC, 0)
            guard descriptor >= 0 else { throw Failure.unsafeStorage }
            do {
                guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw Failure.unavailable }
                return ReviewedBundleLease(descriptor)
            } catch { Darwin.close(descriptor); throw error }
        }
    }

    final class ReviewedBundleLease: @unchecked Sendable {
        private let lock = NSLock()
        private var descriptor: Int32
        fileprivate init(_ descriptor: Int32) { self.descriptor = descriptor }
        func release() {
            lock.lock(); defer { lock.unlock() }
            guard descriptor >= 0 else { return }
            _ = flock(descriptor, LOCK_UN)
            Darwin.close(descriptor); descriptor = -1
        }
        deinit { release() }
    }

    func markReviewedBundlePublicationStarted(id: UUID, project: ProjectKey,
                                             stagedAfter: [NativeProjectCheckpointFile]) throws {
        try withLockedRoot { root in
            let saved = try read(id, from: root)
            guard saved.project == project else { throw Failure.wrongProject }
            guard saved.isReviewedBundle, !saved.isVerified, !saved.bundlePublicationStarted,
                  stagedAfter.count == saved.files.count,
                  Set(stagedAfter.map(\.path)).count == stagedAfter.count,
                  stagedAfter.allSatisfy({ valid($0, observed: true) }) else { throw Failure.invalidInput }
            let staged = Dictionary(uniqueKeysWithValues: stagedAfter.map { ($0.path, $0) })
            let entries = try saved.files.map { entry -> Entry in
                guard let actual = staged[entry.before.path], actual == entry.plannedAfter else {
                    throw Failure.invalidInput
                }
                return Entry(before: entry.before, plannedAfter: actual, expectedAfter: nil)
            }
            let updated = Checkpoint(id: saved.id, project: saved.project, createdAt: saved.createdAt,
                chatID: saved.chatID, turnID: saved.turnID, files: entries, isReviewedBundle: true,
                bundleStagesPending: true, bundlePublicationStarted: true)
            let bytes = try encode(updated)
            let records = try scan(root)
            let used = records.reduce(0) { $0 + ($1.id == id ? 0 : $1.size) }
            guard used <= Self.maximumRetainedBytes - bytes.count else { throw Failure.storageFull }
            try publish(bytes, named: id.uuidString.lowercased(), in: root, replacing: true)
        }
    }

    func markReviewedBundleClean(id: UUID, project: ProjectKey) throws {
        try withLockedRoot { root in
            var saved = try read(id, from: root)
            guard saved.project == project, saved.isReviewedBundle, saved.isVerified else { throw Failure.invalidInput }
            saved.bundleStagesPending = false
            try publish(encode(saved), named: id.uuidString.lowercased(), in: root, replacing: true)
            try pruneReviewedBundles(project: project, in: root)
        }
    }

    func reviewedBundles(project: ProjectKey) throws -> [Checkpoint] {
        try withLockedRoot { root in
            try scan(root).map(\.checkpoint).filter { $0.project == project && $0.isReviewedBundle && (!$0.isVerified || $0.bundleStagesPending) }
                .sorted { $0.createdAt < $1.createdAt }
        }
    }

    func list(project: ProjectKey) throws -> [Summary] {
        try withLockedRoot { root in
            try scan(root).filter { $0.checkpoint.project == project }
                .sorted { newer($0.checkpoint, $1.checkpoint) }
                .map { record in
                    let item = record.checkpoint
                    return Summary(id: item.id, createdAt: item.createdAt, chatID: item.chatID,
                                   turnID: item.turnID, paths: item.files.map { $0.before.path },
                                   isVerified: item.isVerified, isReviewedBundle: item.isReviewedBundle)
                }
        }
    }

    /// Retention deletes oldest verified records only. Pending records may be
    /// the sole evidence for an uncertain write and are never reaped here.
    func prune(project: ProjectKey? = nil, keepingAtMost countPerProject: Int = 20) throws {
        guard countPerProject >= 1 else { throw Failure.invalidInput }
        try withLockedRoot { root in
            let records = try scan(root).filter { project == nil || $0.checkpoint.project == project }
            let groups = Dictionary(grouping: records, by: { $0.checkpoint.project })
            for (_, values) in groups {
                let sorted = values.sorted { newer($0.checkpoint, $1.checkpoint) }
                let retained = Set(sorted.prefix(countPerProject).map(\.id))
                for candidate in sorted where !retained.contains(candidate.id) && candidate.checkpoint.isVerified && !candidate.checkpoint.bundleStagesPending {
                    guard unlinkat(root, candidate.id.uuidString.lowercased(), 0) == 0,
                          fsync(root) == 0 else { throw Failure.durabilityUncertain }
                }
            }
        }
    }

    /// Explicit deletion is for a user-requested checkpoint removal or QA cleanup.
    func remove(id: UUID, project: ProjectKey) throws {
        try withLockedRoot { root in
            let all = try scan(root)
            guard let selected = all.first(where: { $0.id == id }) else { throw Failure.missing }
            guard selected.checkpoint.project == project else { throw Failure.wrongProject }
            guard !needsBundleRecovery(selected.checkpoint) else { throw Failure.pendingRecovery }
            guard unlinkat(root, id.uuidString.lowercased(), 0) == 0,
                  fsync(root) == 0 else { throw Failure.durabilityUncertain }
        }
    }

    /// Explicit project-scoped cleanup, for example after deleting a disposable
    /// QA project. Ordinary retention uses prune and keeps its newest record.
    func removeAll(project: ProjectKey) throws {
        try withLockedRoot { root in
            let matches = try scan(root).filter { $0.checkpoint.project == project }
            guard !matches.contains(where: { needsBundleRecovery($0.checkpoint) }) else { throw Failure.pendingRecovery }
            for item in matches {
                guard unlinkat(root, item.id.uuidString.lowercased(), 0) == 0 else {
                    throw Failure.durabilityUncertain
                }
            }
            if !matches.isEmpty && fsync(root) != 0 { throw Failure.durabilityUncertain }
        }
    }

    /// Only the transaction's completed rollback path retires an unfinished bundle.
    func retireRolledBackReviewedBundle(id: UUID, project: ProjectKey) throws {
        try withLockedRoot { root in
            let saved = try read(id, from: root)
            guard saved.project == project else { throw Failure.wrongProject }
            guard saved.isReviewedBundle, !saved.isVerified else { throw Failure.invalidInput }
            guard unlinkat(root, id.uuidString.lowercased(), 0) == 0,
                  fsync(root) == 0 else { throw Failure.durabilityUncertain }
        }
    }

    /// Only settled reviewed transactions count against the Undo window.
    private func pruneReviewedBundles(project: ProjectKey, in root: Int32) throws {
        let settled = try scan(root).filter {
            $0.checkpoint.project == project && $0.checkpoint.isReviewedBundle &&
                $0.checkpoint.isVerified && !$0.checkpoint.bundleStagesPending
        }.sorted { newer($0.checkpoint, $1.checkpoint) }
        for record in settled.dropFirst(50) {
            guard unlinkat(root, record.id.uuidString.lowercased(), 0) == 0,
                  fsync(root) == 0 else { throw Failure.durabilityUncertain }
        }
    }

    private func needsBundleRecovery(_ checkpoint: Checkpoint) -> Bool {
        checkpoint.isReviewedBundle && (!checkpoint.isVerified || checkpoint.bundleStagesPending)
    }

    private func validLink(_ value: String?) -> Bool {
        guard let value else { return true }
        return !value.isEmpty && value.utf8.count <= 256 && !value.unicodeScalars.contains { $0.value < 32 }
    }

    private func matches(plan: NativeProjectCheckpointFile, actual: NativeProjectCheckpointFile) -> Bool {
        plan.hasSameContents(as: actual) && plan.mode == actual.mode &&
            (plan.groupID == nil || plan.groupID == actual.groupID)
    }

    private func valid(_ file: NativeProjectCheckpointFile, observed: Bool = false) -> Bool {
        guard !file.path.components.isEmpty,
              !file.path.components.contains(where: { $0.bytes == Data(".git".utf8) }) else { return false }
        if file.isDirectory {
            guard let data = file.data, let mode = file.mode, mode & ~UInt16(0o777) == 0,
                  !observed || file.groupID != nil, (file.provenance?.count ?? 0) <= 256,
                  (try? NativeProjectCheckpointFiles.validate(file.path)) != nil else { return false }
            return NativeProjectCheckpointTree.valid(data)
        }
        switch (file.data, file.mode) {
        case (nil, nil): return file.groupID == nil && file.provenance == nil
        case (.some, .some(let mode)):
            return mode & ~UInt16(0o7777) == 0 && (file.provenance?.count ?? 0) <= 256
        default: return false
        }
    }

    private func byteCount(_ files: [NativeProjectCheckpointFile]) -> Int {
        files.reduce(0) { $0 + ($1.data?.count ?? 0) }
    }

    private func encode(_ checkpoint: Checkpoint) throws -> Data {
        guard byteCount(checkpoint.files.map(\.before)) <= Self.maximumCheckpointBytes,
              byteCount(checkpoint.files.map(\.plannedAfter)) <= Self.maximumCheckpointBytes else {
            throw Failure.tooLarge
        }
        let wire = Wire(checkpoint)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let body = try encoder.encode(wire)
        var data = Self.magic
        data.append(contentsOf: SHA256.hash(data: body))
        data.append(body)
        guard data.count <= Self.maximumRecordBytes else { throw Failure.tooLarge }
        return data
    }

    private func decode(_ data: Data) throws -> Checkpoint {
        guard data.count >= Self.magic.count + 32,
              data.count <= Self.maximumRecordBytes,
              data.prefix(Self.magic.count) == Self.magic else { throw Failure.corrupt }
        let digestStart = Self.magic.count
        let body = data.dropFirst(digestStart + 32)
        guard Data(data[digestStart..<(digestStart + 32)]) == Data(SHA256.hash(data: body)),
              let wire = try? JSONDecoder().decode(Wire.self, from: body),
              wire.version == 1 || wire.version == 2,
              let root = try? ProjectFileIdentity(bytes: wire.rootIdentity),
              !wire.files.isEmpty, wire.files.count <= Self.maximumFileCount else { throw Failure.corrupt }
        let project = ProjectKey(profileID: LocalProfileID(wire.profileID), rootIdentity: root)
        var entries: [Entry] = []
        for item in wire.files {
            guard let components = try? item.path.map({ try ProjectRawName(bytes: $0) }),
                  let path = try? ProjectRelativePath(components: components),
                  item.verified || (item.actualGroupID == nil && item.actualProvenance == nil) else { throw Failure.corrupt }
            let before = NativeProjectCheckpointFile(path: path, data: item.beforeData, mode: item.beforeMode,
                                                     groupID: item.beforeGroupID, provenance: item.beforeProvenance,
                                                     isDirectory: item.beforeIsDirectory ?? false)
            let planned = NativeProjectCheckpointFile(path: path, data: item.afterData, mode: item.afterMode,
                                                      groupID: item.plannedGroupID, provenance: item.plannedProvenance,
                                                      isDirectory: item.afterIsDirectory ?? false)
            let after = item.verified ? NativeProjectCheckpointFile(path: path, data: item.afterData,
                                                                    mode: item.afterMode, groupID: item.actualGroupID,
                                                                    provenance: item.actualProvenance,
                                                                    isDirectory: item.afterIsDirectory ?? false) : nil
            guard valid(before, observed: true), valid(planned),
                  after.map({ valid($0, observed: true) && matches(plan: planned, actual: $0) }) ?? true,
                  (before.data?.count ?? 0) <= 4 * 1_048_576,
                  (planned.data?.count ?? 0) <= 4 * 1_048_576 else { throw Failure.corrupt }
            entries.append(Entry(before: before, plannedAfter: planned, expectedAfter: after))
        }
        guard (wire.version == 2) == entries.contains(where: { $0.before.isDirectory || $0.plannedAfter.isDirectory }),
              Set(entries.map { $0.before.path }).count == entries.count,
              Set(entries.map { $0.expectedAfter != nil }).count == 1,
              wire.bundleStagesPending != true || wire.reviewedBundle == true,
              wire.bundlePublicationStarted != true || wire.reviewedBundle == true,
              validLink(wire.chatID), validLink(wire.turnID),
              wire.createdAt.timeIntervalSince1970.isFinite,
              wire.padding == String(repeating: "x", count: wire.files[0].verified ? 0 : wire.files.count * 512),
              byteCount(entries.map(\.before)) <= Self.maximumCheckpointBytes,
              byteCount(entries.map(\.plannedAfter)) <= Self.maximumCheckpointBytes
        else { throw Failure.corrupt }
        return Checkpoint(id: wire.id, project: project, createdAt: wire.createdAt,
                          chatID: wire.chatID, turnID: wire.turnID, files: entries, isReviewedBundle: wire.reviewedBundle ?? false, bundleStagesPending: wire.bundleStagesPending ?? false,
                          bundlePublicationStarted: wire.bundlePublicationStarted ?? (wire.reviewedBundle == true))
    }

    private struct Wire: Codable {
        struct Item: Codable {
            let path: [Data]
            let beforeData: Data?
            let beforeMode: UInt16?
            let beforeGroupID: UInt32?
            let beforeProvenance: Data?
            let beforeIsDirectory: Bool?
            let verified: Bool
            let afterData: Data?
            let afterMode: UInt16?
            let afterIsDirectory: Bool?
            let plannedGroupID: UInt32?
            let plannedProvenance: Data?
            let actualGroupID: UInt32?
            let actualProvenance: Data?
        }
        let version: Int
        let id: UUID
        let profileID: UUID
        let rootIdentity: Data
        let createdAt: Date
        let chatID: String?
        let turnID: String?
        let files: [Item]
        let padding: String
        let reviewedBundle: Bool?
        let bundleStagesPending: Bool?
        let bundlePublicationStarted: Bool?

        init(_ checkpoint: Checkpoint) {
            version = checkpoint.files.contains { $0.before.isDirectory || $0.plannedAfter.isDirectory } ? 2 : 1
            id = checkpoint.id
            reviewedBundle = checkpoint.isReviewedBundle ? true : nil
            bundleStagesPending = checkpoint.bundleStagesPending ? true : nil
            bundlePublicationStarted = checkpoint.isReviewedBundle ? checkpoint.bundlePublicationStarted : nil
            profileID = checkpoint.project.profileID.rawValue
            rootIdentity = checkpoint.project.rootIdentity.bytes
            createdAt = checkpoint.createdAt
            chatID = checkpoint.chatID; turnID = checkpoint.turnID
            padding = String(repeating: "x", count: checkpoint.isVerified ? 0 : checkpoint.files.count * 512)
            files = checkpoint.files.map { entry in
                Item(path: entry.before.path.components.map(\.bytes), beforeData: entry.before.data,
                     beforeMode: entry.before.mode, beforeGroupID: entry.before.groupID,
                     beforeProvenance: entry.before.provenance, beforeIsDirectory: entry.before.isDirectory ? true : nil,
                     verified: entry.expectedAfter != nil,
                     afterData: entry.plannedAfter.data, afterMode: entry.plannedAfter.mode,
                     afterIsDirectory: entry.plannedAfter.isDirectory ? true : nil,
                     plannedGroupID: entry.plannedAfter.groupID, plannedProvenance: entry.plannedAfter.provenance,
                     actualGroupID: entry.expectedAfter?.groupID,
                     actualProvenance: entry.expectedAfter?.provenance)
            }
        }
    }

    private struct Stored {
        let id: UUID
        let size: Int
        let checkpoint: Checkpoint
    }

    private func newer(_ a: Checkpoint, _ b: Checkpoint) -> Bool {
        a.createdAt != b.createdAt ? a.createdAt > b.createdAt : a.id.uuidString > b.id.uuidString
    }

    private func scan(_ root: Int32) throws -> [Stored] {
        let duplicate = openat(root, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard duplicate >= 0, let stream = fdopendir(duplicate) else {
            if duplicate >= 0 { Darwin.close(duplicate) }
            throw Failure.unavailable
        }
        defer { closedir(stream) }
        var records: [Stored] = []
        var total = 0
        var temporaryNames: [String] = []
        errno = 0
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." || name == ".checkpoint.lock" { continue }
            // A crash can leave an unpublished temporary. It has no checkpoint
            // authority. Retire it under the gate only after validating its type.
            if name.hasPrefix(".pending-") && name.hasSuffix(".tmp") {
                let token = String(name.dropFirst(9).dropLast(4))
                guard let id = UUID(uuidString: token), id.uuidString.lowercased() == token else {
                    throw Failure.unsafeStorage
                }
                temporaryNames.append(name)
                guard temporaryNames.count <= Self.maximumEntries else { throw Failure.unsafeStorage }
                errno = 0
                continue
            }
            guard let id = UUID(uuidString: name), id.uuidString.lowercased() == name,
                  records.count < Self.maximumEntries else { throw Failure.unsafeStorage }
            let bytes = try readFile(name, from: root)
            total += bytes.count
            guard total <= Self.maximumRetainedBytes else { throw Failure.storageFull }
            let checkpoint = try decode(bytes)
            guard checkpoint.id == id else { throw Failure.corrupt }
            records.append(Stored(id: id, size: bytes.count, checkpoint: checkpoint))
            errno = 0
        }
        guard errno == 0 else { throw Failure.unavailable }
        for name in temporaryNames {
            let fd = openat(root, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw Failure.unsafeStorage }
            do { try validateFile(fd) }
            catch { Darwin.close(fd); throw error }
            Darwin.close(fd)
            guard unlinkat(root, name, 0) == 0 else { throw Failure.durabilityUncertain }
        }
        if !temporaryNames.isEmpty && fsync(root) != 0 { throw Failure.durabilityUncertain }
        return records
    }

    private func read(_ id: UUID, from root: Int32) throws -> Checkpoint {
        let bytes = try readFile(id.uuidString.lowercased(), from: root)
        let checkpoint = try decode(bytes)
        guard checkpoint.id == id else { throw Failure.corrupt }
        return checkpoint
    }

    private func readFile(_ name: String, from root: Int32) throws -> Data {
        let fd = openat(root, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { if errno == ENOENT { throw Failure.missing }; throw Failure.unsafeStorage }
        defer { Darwin.close(fd) }
        try validateFile(fd)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size <= Self.maximumRecordBytes else { throw Failure.corrupt }
        var linked = stat()
        guard fstatat(root, name, &linked, AT_SYMLINK_NOFOLLOW) == 0,
              linked.st_dev == info.st_dev, linked.st_ino == info.st_ino,
              linked.st_gen == info.st_gen else { throw Failure.unsafeStorage }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw Failure.unavailable }
            if count == 0 { break }
            guard result.count <= Self.maximumRecordBytes - count else { throw Failure.corrupt }
            result.append(contentsOf: buffer.prefix(count))
        }
        var after = stat()
        guard fstat(fd, &after) == 0, after.st_dev == info.st_dev, after.st_ino == info.st_ino,
              after.st_size == info.st_size, after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else { throw Failure.unsafeStorage }
        return result
    }

    private func publish(_ bytes: Data, named name: String, in root: Int32, replacing: Bool,
                         durablyVerifyPublication: Bool = false) throws {
        var existing = stat()
        if !replacing && fstatat(root, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 { throw Failure.unsafeStorage }
        let temp = ".pending-\(UUID().uuidString.lowercased()).tmp"
        let fd = openat(root, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw Failure.unavailable }
        defer { Darwin.close(fd); _ = unlinkat(root, temp, 0) }
        try validateFile(fd)
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Failure.unavailable }
                offset += count
            }
        }
        guard fsync(fd) == 0 else { throw Failure.unavailable }
        if replacing {
            guard fstatat(root, name, &existing, AT_SYMLINK_NOFOLLOW) == 0,
                  existing.st_mode & S_IFMT == S_IFREG,
                  existing.st_uid == geteuid(), existing.st_nlink == 1,
                  existing.st_mode & 0o7777 == 0o600 else { throw Failure.unsafeStorage }
        }
        guard renameat(root, temp, root, name) == 0 else { throw Failure.unavailable }
        guard fsync(root) == 0 else { throw Failure.durabilityUncertain }
        if durablyVerifyPublication {
            // Flush the published file after its directory synchronization so
            // the recovery volume completes both before project mutation.
            guard fcntl(fd, F_FULLFSYNC) == 0 else { throw Failure.durabilityUncertain }
            do {
                try verifyNamedRoot(root)
                try verifyNamedFile(fd, named: name, in: root)
                guard try readFile(name, from: root) == bytes else { throw Failure.corrupt }
                try verifyNamedFile(fd, named: name, in: root)
                try verifyNamedRoot(root)
            } catch {
                // Publication already happened. Keep the pending record even
                // when readback or storage identity cannot be established.
                throw Failure.durabilityUncertain
            }
        }
    }

    private func verifyNamedRoot(_ root: Int32) throws {
        let named = try openRootNoFollow()
        defer { Darwin.close(named) }
        var held = stat(), current = stat()
        guard fstat(root, &held) == 0, fstat(named, &current) == 0,
              held.st_dev == current.st_dev, held.st_ino == current.st_ino,
              held.st_gen == current.st_gen else { throw Failure.unsafeStorage }
    }

    private func verifyNamedFile(_ file: Int32, named name: String, in root: Int32) throws {
        var held = stat(), current = stat()
        try validateFile(file)
        guard fstat(file, &held) == 0,
              fstatat(root, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              held.st_dev == current.st_dev, held.st_ino == current.st_ino,
              held.st_gen == current.st_gen else { throw Failure.unsafeStorage }
    }

    private func validateFile(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & 0o7777 == 0o600, info.st_size >= 0 else { throw Failure.unsafeStorage }
    }

    private func withLockedRoot<T>(_ body: (Int32) throws -> T) throws -> T {
        _ = try ProjectFileWriteRecoveryBootstrap(appRoot: rootURL, budget: budget).prepare()
        let root = try openRootNoFollow()
        defer { Darwin.close(root) }
        var info = stat()
        guard fstat(root, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else { throw Failure.unsafeStorage }
        let gate = openat(root, ".checkpoint.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard gate >= 0 else { throw Failure.unsafeStorage }
        defer { Darwin.close(gate) }
        try validateFile(gate)
        guard flock(gate, LOCK_EX | LOCK_NB) == 0 else { throw Failure.unavailable }
        defer { _ = flock(gate, LOCK_UN) }
        return try body(root)
    }

    private func openRootNoFollow() throws -> Int32 {
        var parent = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw Failure.unsafeStorage }
        for component in rootURL.path.split(separator: "/") {
            let next = openat(parent, String(component), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            Darwin.close(parent)
            guard next >= 0 else { throw Failure.unsafeStorage }
            parent = next
        }
        return parent
    }
}
