import CryptoKit
import Darwin
import Foundation
import FusionCore
import FusionNativeFileSupport

/// Inert inventory of app-private recovery data. It never grants project access
/// or proves what is currently in a repository's index.
struct NativeGitIndexRecoverySnapshot: Equatable, Sendable {
    struct File: Equatable, Sendable {
        let metadata: ProjectContentMetadata
        let sha256: Data
    }
    struct Entry: Identifiable, Equatable, Sendable {
        enum State: Equatable, Sendable { case completed, aborted, unresolved, unrecognized }
        let name: Data
        var id: Data { name }
        let directoryIdentity: ProjectDescriptorIdentity?
        let graph: NativeGitIndexJournalGraph.Inspection?
        let state: State
        let files: [String: File]
        let retainedBytes: Int
        var canRemove: Bool { state == .completed || state == .aborted }
    }
    struct Cleanup: Identifiable, Equatable, Sendable {
        let operationID: UUID
        var id: UUID { operationID }
        let path: Data
        let manifestFile: File
        let remainingFiles: [String: File]
        let attemptDirectoryMetadata: ProjectContentMetadata?
        var retainedBytes: Int {
            Int(manifestFile.metadata.byteCount) + remainingFiles.values.reduce(0) { $0 + Int($1.metadata.byteCount) }
        }
    }
    struct Preparation: Identifiable, Equatable, Sendable {
        let name: String
        var id: String { name }
        let directoryIdentity: ProjectDescriptorIdentity
        let file: File
    }
    let rootIdentity: ProjectDescriptorIdentity
    let entries: [Entry]
    let cleanups: [Cleanup]
    let preparations: [Preparation]
    init(rootIdentity: ProjectDescriptorIdentity, entries: [Entry], cleanups: [Cleanup] = [], preparations: [Preparation] = []) {
        self.rootIdentity = rootIdentity; self.entries = entries; self.cleanups = cleanups; self.preparations = preparations
    }
    var removableCount: Int { entries.filter(\.canRemove).count }
}

/// One serial storage worker. Construct and retain before dispatch; close only
/// after the worker has returned. Inspection creates only the private container
/// and its fixed gate if missing, then reads a bounded inventory under the same
/// advisory lock used by index publication. It neither deletes nor repairs data.
final class NativeGitIndexRecoveryStore {
    enum Failure: Error, Equatable { case invalidState, unsafeStorage, busy, changed, limit, io }
    enum Boundary: Equatable {
        case opened, entryOpened(String), fileRead(String), inspected
        case retentionCreated, pendingCreated, pendingWritten, pendingSynced
        case manifestPublished, manifestSynced, cleanupPrefixSynced, beforeRemoval(String), fileRemoved(String), removalSynced(String)
        case attemptRemoved, rootSynced, manifestRemoved, retentionSynced
    }
    private let rootURL: URL
    private let budget: ProjectResourceBudget
    private let checkpoint: (Boundary) throws -> Void
    private let opener = ProjectSelectedRootOpener()
    private var root: ProjectOpenedRoot?
    private var gate: Descriptor?
    private var inspected = false
    private var closed = false
    static let gateName = ".writer.lock"
    // Leaves room for future cleanup receipts alongside the 64 ordinary attempts.
    static let maximumRootEntries = NativeGitIndexJournal.maximumAttempts * 2 + 1
    private static let recordNames: Set<String> = ["intent.bin", "prepared.bin", "committed.bin", "aborted.bin"]

    init(rootURL: URL, budget: ProjectResourceBudget, checkpoint: @escaping (Boundary) throws -> Void = { _ in }) {
        self.rootURL = rootURL; self.budget = budget; self.checkpoint = checkpoint
    }

    func inspect(check: () throws -> Void) throws -> NativeGitIndexRecoverySnapshot {
        let parent = try openForWork(check: check)
        let before = try ProjectContentPOSIXFileSystem().metadata(of: parent)
        let names = try entries(parent: parent, maximum: Self.maximumRootEntries, check: check)
        let retention = try inspectRetentionIfPresent(parent: parent, names: names, check: check)
        var result = retention.unknown, charged = retention.retainedBytes
        for rawName in names.sorted(by: { $0.lexicographicallyPrecedes($1) })
            where rawName != Data(Self.gateName.utf8) && rawName != Data(Self.retentionName.utf8) {
            try check()
            // A named cleanup manifest owns classification of its attempt. Even
            // an invalid manifest must not offer a second ordinary removal path.
            if retention.attemptNames.contains(rawName) { continue }
            guard let name = String(data: rawName, encoding: .utf8), let uuid = UUID(uuidString: name),
                  uuid.uuidString.lowercased() == name else {
                result.append(.init(name: rawName, directoryIdentity: nil, graph: nil, state: .unrecognized, files: [:], retainedBytes: 0))
                continue
            }
            do {
                result.append(try inspectAttempt(name: name, uuid: uuid, parent: parent, charged: &charged, check: check))
            } catch {
                // Cancellation/deadline must terminate the worker, not become a
                // normal entry classification followed by more filesystem work.
                try check()
                if error as? Failure == .limit || error as? Failure == .changed { throw error }
                result.append(.init(name: rawName, directoryIdentity: nil, graph: nil, state: .unrecognized, files: [:], retainedBytes: 0))
            }
        }
        try checkpoint(.inspected); try check()
        _ = try rootDescriptor()
        guard try ProjectContentPOSIXFileSystem().metadata(of: parent) == before,
              try entries(parent: parent, maximum: Self.maximumRootEntries, check: check) == names else { throw Failure.changed }
        for entry in result where entry.graph != nil {
            try check()
            guard let name = String(data: entry.name, encoding: .utf8), let identity = entry.directoryIdentity else { throw Failure.changed }
            let directory = try Descriptor(parent: parent, name: name, flags: O_RDONLY | O_DIRECTORY, budget: budget)
            defer { directory.close() }
            try requireLinkedDirectory(directory.fd, parent: parent, name: name, identity: identity)
            guard try entries(parent: directory.fd, maximum: 5, check: check) == Set(entry.files.keys.map { Data($0.utf8) }) else { throw Failure.changed }
            for (fileName, file) in entry.files {
                guard try ProjectContentPOSIXFileSystem().metadata(at: Data(fileName.utf8), in: directory.fd) == file.metadata else { throw Failure.changed }
            }
        }
        guard try inspectRetentionIfPresent(parent: parent, names: names, check: check) == retention else {
            throw Failure.changed
        }
        guard try ProjectContentPOSIXFileSystem().metadata(of: parent) == before,
              try entries(parent: parent, maximum: Self.maximumRootEntries, check: check) == names else { throw Failure.changed }
        try check(); _ = try rootDescriptor()
        return .init(rootIdentity: root!.identity, entries: result, cleanups: retention.cleanups, preparations: retention.preparations)
    }

    func verifyFolder(identity: ProjectDescriptorIdentity, check: () throws -> Void) throws {
        _ = try openForWork(check: check)
        guard root?.identity == identity else { throw Failure.changed }
        try check()
        _ = try rootDescriptor()
    }

    private func openForWork(check: () throws -> Void) throws -> Int32 {
        guard !closed, !inspected else { throw Failure.invalidState }
        inspected = true
        try check()
        let url = try ProjectFileWriteRecoveryBootstrap(appRoot: rootURL, budget: budget).prepare()
        root = try opener.open(url, budget: budget)
        let parent = try rootDescriptor()
        gate = try Descriptor(parent: parent, name: Self.gateName, flags: O_RDWR | O_CREAT | O_NONBLOCK, budget: budget)
        _ = try fileMetadata(gate!.fd, parent: parent, name: Self.gateName, maximum: 0)
        guard fusion_git_journal_try_lock(gate!.fd) == 0 else {
            if errno == EWOULDBLOCK { throw Failure.busy }; throw Failure.io
        }
        try checkpoint(.opened); try check()
        return parent
    }

    private func inspectAttempt(name: String, uuid: UUID, parent: Int32, charged: inout Int,
                                check: () throws -> Void) throws -> NativeGitIndexRecoverySnapshot.Entry {
        let directory = try Descriptor(parent: parent, name: name, flags: O_RDONLY | O_DIRECTORY, budget: budget)
        defer { directory.close() }
        let identity = try privateDirectory(directory.fd)
        guard identity.device == root?.identity.device else { throw Failure.unsafeStorage }
        try requireLinkedDirectory(directory.fd, parent: parent, name: name, identity: identity)
        let before = try ProjectContentPOSIXFileSystem().metadata(of: directory.fd)
        try checkpoint(.entryOpened(name)); try check()
        let rawNames = try entries(parent: directory.fd, maximum: 5, check: check)
        var names = Set<String>()
        for raw in rawNames {
            guard let value = String(data: raw, encoding: .utf8), Data(value.utf8) == raw else { throw Failure.unsafeStorage }
            names.insert(value)
        }
        var records: [String: Data] = [:], files: [String: NativeGitIndexRecoverySnapshot.File] = [:]
        for recordName in names.intersection(Self.recordNames).sorted() {
            let capture = try readFile(name: recordName, parent: directory.fd,
                                      maximum: NativeGitIndexJournalCodec.maximumRecordBytes, capture: true, check: check)
            records[recordName] = capture.bytes; files[recordName] = capture.file
        }
        let graph = try NativeGitIndexJournalGraph.inspect(records: records)
        guard graph.intent.operationID == uuid,
              names.isSubset(of: Set(records.keys).union(graph.payloadNames)) else { throw Failure.unsafeStorage }
        let logicalBytes = graph.intent.candidate.byteCount + (graph.intent.original?.payload.byteCount ?? 0)
        charged += logicalBytes + 3 * NativeGitIndexJournalCodec.maximumRecordBytes
        guard charged <= NativeGitIndexJournal.maximumRetainedBytes else { throw Failure.limit }
        var complete = true
        for payloadName in graph.payloadNames.sorted() {
            let expected = payloadName == "candidate.index" ? graph.intent.candidate : graph.intent.original!.payload
            guard names.contains(payloadName) else { complete = false; continue }
            let capture = try readFile(name: payloadName, parent: directory.fd, maximum: expected.byteCount, capture: false, check: check)
            files[payloadName] = capture.file
            if capture.file.metadata.byteCount != expected.byteCount || capture.file.sha256 != expected.sha256 { complete = false }
        }
        try check()
        try requireLinkedDirectory(directory.fd, parent: parent, name: name, identity: identity)
        guard try ProjectContentPOSIXFileSystem().metadata(of: directory.fd) == before,
              try entries(parent: directory.fd, maximum: 5, check: check) == rawNames else { throw Failure.changed }
        // A payload may have changed after its stream completed while a later
        // file was inspected. Bind every observed endpoint again before return.
        for (fileName, capture) in files {
            guard try ProjectContentPOSIXFileSystem().metadata(at: Data(fileName.utf8), in: directory.fd) == capture.metadata else { throw Failure.changed }
        }
        let state: NativeGitIndexRecoverySnapshot.Entry.State
        if complete, graph.state == .aborted { state = .aborted }
        else if complete, graph.state == .committed(namespaceSynchronized: true) { state = .completed }
        else { state = .unresolved }
        return .init(name: Data(name.utf8), directoryIdentity: identity, graph: graph, state: state, files: files,
                     retainedBytes: files.values.reduce(0) { $0 + Int($1.metadata.byteCount) })
    }

    private func rootDescriptor() throws -> Int32 {
        guard !closed, let root else { throw Failure.invalidState }
        try opener.validate(rootURL, opened: root, budget: budget)
        guard try privateDirectory(root.descriptor) == root.identity else { throw Failure.changed }
        if let gate { _ = try fileMetadata(gate.fd, parent: root.descriptor, name: Self.gateName, maximum: 0) }
        return root.descriptor
    }
    private func privateDirectory(_ fd: Int32) throws -> ProjectDescriptorIdentity {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o7777 == 0o700, info.st_uid == geteuid(), info.st_flags == 0 else { throw Failure.unsafeStorage }
        return try ProjectDescriptorIdentity(metadata: info)
    }
    private func requireLinkedDirectory(_ fd: Int32, parent: Int32, name: String, identity: ProjectDescriptorIdentity) throws {
        var linked = stat()
        guard try privateDirectory(fd) == identity, fstatat(parent, name, &linked, AT_SYMLINK_NOFOLLOW) == 0,
              try ProjectDescriptorIdentity(metadata: linked) == identity else { throw Failure.changed }
    }
    private func fileMetadata(_ fd: Int32, parent: Int32, name: String, maximum: Int) throws -> ProjectContentMetadata {
        var info = stat(), linked = stat()
        guard fstat(fd, &info) == 0, fstatat(parent, name, &linked, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o7777 == 0o600,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_flags == 0,
              info.st_size >= 0, info.st_size <= maximum,
              try ProjectContentMetadata(info) == ProjectContentMetadata(linked) else { throw Failure.unsafeStorage }
        return try ProjectContentMetadata(info)
    }
    private func readFile(name: String, parent: Int32, maximum: Int, capture: Bool,
                          check: () throws -> Void) throws -> (bytes: Data, file: NativeGitIndexRecoverySnapshot.File) {
        let file = try Descriptor(parent: parent, name: name, flags: O_RDONLY | O_NONBLOCK, budget: budget)
        defer { file.close() }
        let before = try fileMetadata(file.fd, parent: parent, name: name, maximum: maximum)
        var bytes = Data(), hash = SHA256(), offset = 0
        while offset < before.byteCount {
            try check()
            let chunk = try ProjectContentPOSIXFileSystem().read(file.fd, offset: offset, count: min(16_384, Int(before.byteCount) - offset))
            guard !chunk.isEmpty, chunk.count <= min(16_384, Int(before.byteCount) - offset) else { throw Failure.io }
            offset += chunk.count; hash.update(data: chunk)
            if capture { bytes.append(chunk) }
        }
        try checkpoint(.fileRead(name)); try check()
        guard try fileMetadata(file.fd, parent: parent, name: name, maximum: maximum) == before else { throw Failure.changed }
        return (bytes, .init(metadata: before, sha256: Data(hash.finalize())))
    }
    private func entries(parent: Int32, maximum: Int, check: () throws -> Void) throws -> Set<Data> {
        let slot = try budget.reserve([.init(.fileDescriptor)])
        let fd = openat(parent, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { slot.release(); throw Failure.io }
        guard let stream = fdopendir(fd) else { Darwin.close(fd); slot.release(); throw Failure.io }
        defer { closedir(stream); slot.release() }
        var result = Set<Data>()
        while true {
            try check(); errno = 0
            guard let item = readdir(stream) else { guard errno == 0 else { throw Failure.io }; break }
            let name = withUnsafeBytes(of: item.pointee.d_name) { Data($0.prefix(Int(item.pointee.d_namlen))) }
            if name == Data(".".utf8) || name == Data("..".utf8) { continue }
            guard result.insert(name).inserted, result.count <= maximum else { throw Failure.limit }
        }
        return result
    }
    func closeAfterDrain() {
        guard !closed else { return }; closed = true
        gate?.close(); gate = nil; root?.close(); root = nil
    }
    deinit { closeAfterDrain() }
    private final class Descriptor {
        let fd: Int32
        private var slot: ProjectResourceBudget.Reservation?
        init(parent: Int32, name: String, flags: Int32, budget: ProjectResourceBudget) throws {
            let slot = try budget.reserve([.init(.fileDescriptor)])
            let fd = openat(parent, name, flags | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { slot.release(); throw Failure.io }
            self.fd = fd; self.slot = slot
        }
        func close() { guard let slot else { return }; Darwin.close(fd); self.slot = nil; slot.release() }
        deinit { close() }
    }
}

extension NativeGitIndexRecoveryStore {
    private static var retentionName: String { ".retention" }

    private struct RetentionInspection: Equatable {
        var directoryMetadata: ProjectContentMetadata?
        var names = Set<Data>()
        var files: [String: NativeGitIndexRecoverySnapshot.File] = [:]
        var cleanups: [NativeGitIndexRecoverySnapshot.Cleanup] = []
        var preparations: [NativeGitIndexRecoverySnapshot.Preparation] = []
        var unknown: [NativeGitIndexRecoverySnapshot.Entry] = []
        var attemptNames = Set<Data>()
        var retainedBytes = 0
    }

    /// Inspect external manifests before ordinary attempts. Read-only inventory
    /// never synchronizes or advances a deletion prefix; resume owns that work.
    private func inspectRetentionIfPresent(parent: Int32, names: Set<Data>,
                                            check: () throws -> Void) throws -> RetentionInspection {
        guard names.contains(Data(Self.retentionName.utf8)) else { return RetentionInspection() }
        func unknown(_ name: Data) -> NativeGitIndexRecoverySnapshot.Entry {
            .init(name: name, directoryIdentity: nil, graph: nil, state: .unrecognized, files: [:], retainedBytes: 0)
        }
        let directory: Descriptor
        do { directory = try retentionDirectory(create: false, check: check) }
        catch {
            try check()
            if error as? Failure == .limit || error as? Failure == .changed { throw error }
            return RetentionInspection(unknown: [unknown(Data(Self.retentionName.utf8))])
        }
        defer { directory.close() }
        let identity = try privateDirectory(directory.fd)
        var inventory = RetentionInspection(directoryMetadata: try ProjectContentPOSIXFileSystem().metadata(of: directory.fd))
        inventory.names = try entries(parent: directory.fd, maximum: NativeGitIndexJournal.maximumAttempts * 2 + 1, check: check)
        for rawName in inventory.names.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            try check()
            let displayName = Data((Self.retentionName + "/").utf8) + rawName
            if let name = String(data: rawName, encoding: .utf8), name.hasSuffix(".pending"),
               let id = UUID(uuidString: String(name.dropLast(8))), id.uuidString.lowercased() + ".pending" == name {
                do {
                    let capture = try readFile(name: name, parent: directory.fd,
                        maximum: NativeGitIndexRetentionCodec.maximumBytes, capture: false, check: check)
                    inventory.retainedBytes += Int(capture.file.metadata.byteCount)
                    guard inventory.retainedBytes <= NativeGitIndexJournal.maximumRetainedBytes else { throw Failure.limit }
                    inventory.files[name] = capture.file
                    inventory.preparations.append(.init(name: name, directoryIdentity: identity, file: capture.file))
                } catch {
                    try check()
                    if error as? Failure == .limit || error as? Failure == .changed { throw error }
                    inventory.unknown.append(unknown(displayName))
                }
                continue
            }
            guard let name = String(data: rawName, encoding: .utf8), name.hasSuffix(".bin"),
                  let id = UUID(uuidString: String(name.dropLast(4))), id.uuidString.lowercased() + ".bin" == name else {
                inventory.unknown.append(unknown(displayName)); continue
            }
            inventory.attemptNames.insert(Data(id.uuidString.lowercased().utf8))
            do {
                let captured = try readFile(name: name, parent: directory.fd,
                    maximum: NativeGitIndexRetentionCodec.maximumBytes, capture: true, check: check)
                inventory.files[name] = captured.file
                inventory.retainedBytes += Int(captured.file.metadata.byteCount)
                guard inventory.retainedBytes <= NativeGitIndexJournal.maximumRetainedBytes else { throw Failure.limit }
                let manifest = try NativeGitIndexRetentionCodec.decode(captured.bytes)
                guard manifest.operationID == id, manifest.rootIdentity == root?.identity.fileIdentity.bytes else { throw Failure.unsafeStorage }
                let remaining = try inspectCleanupAttempt(manifest, parent: parent, charged: &inventory.retainedBytes, check: check)
                let graph = try NativeGitIndexJournalGraph.inspect(records: manifest.records)
                inventory.cleanups.append(.init(operationID: id, path: graph.intent.rawPath,
                    manifestFile: captured.file, remainingFiles: remaining.files, attemptDirectoryMetadata: remaining.directory))
            } catch {
                try check()
                if error as? Failure == .limit || error as? Failure == .changed { throw error }
                inventory.unknown.append(unknown(displayName))
            }
        }
        try requireRetention(directory.fd, identity: identity)
        guard try ProjectContentPOSIXFileSystem().metadata(of: directory.fd) == inventory.directoryMetadata,
              try entries(parent: directory.fd, maximum: NativeGitIndexJournal.maximumAttempts * 2 + 1, check: check) == inventory.names else {
            throw Failure.changed
        }
        for (name, file) in inventory.files {
            guard try ProjectContentPOSIXFileSystem().metadata(at: Data(name.utf8), in: directory.fd) == file.metadata else { throw Failure.changed }
        }
        return inventory
    }

    private func inspectCleanupAttempt(_ manifest: NativeGitIndexRetentionManifest, parent: Int32,
                                       charged: inout Int, check: () throws -> Void) throws
        -> (files: [String: NativeGitIndexRecoverySnapshot.File], directory: ProjectContentMetadata?) {
        let name = manifest.operationID.uuidString.lowercased(), fs = ProjectContentPOSIXFileSystem()
        guard let linked = try fs.metadataIfPresent(at: Data(name.utf8), in: parent) else { return ([:], nil) }
        guard linked.identity.fileIdentity.bytes == manifest.attemptIdentity else { throw Failure.unsafeStorage }
        let directory = try Descriptor(parent: parent, name: name, flags: O_RDONLY | O_DIRECTORY, budget: budget)
        defer { directory.close() }
        let identity = try privateDirectory(directory.fd)
        guard identity.fileIdentity.bytes == manifest.attemptIdentity else { throw Failure.unsafeStorage }
        try requireLinkedDirectory(directory.fd, parent: parent, name: name, identity: identity)
        let before = try fs.metadata(of: directory.fd)
        let rawNames = try entries(parent: directory.fd, maximum: 5, check: check)
        var names = Set<String>()
        for raw in rawNames {
            guard let value = String(data: raw, encoding: .utf8), Data(value.utf8) == raw else { throw Failure.unsafeStorage }
            names.insert(value)
        }
        let removed = try manifest.remainingPrefix(names: names)
        var files: [String: NativeGitIndexRecoverySnapshot.File] = [:]
        for name in manifest.removalOrder.dropFirst(removed) {
            guard let expected = manifest.files[name] else { throw Failure.unsafeStorage }
            charged += expected.byteCount
            guard charged <= NativeGitIndexJournal.maximumRetainedBytes else { throw Failure.limit }
            let captured = try readFile(name: name, parent: directory.fd, maximum: expected.byteCount, capture: false, check: check)
            guard expected.matches(captured.file) else { throw Failure.unsafeStorage }
            files[name] = captured.file
        }
        try requireLinkedDirectory(directory.fd, parent: parent, name: name, identity: identity)
        guard try fs.metadata(of: directory.fd) == before,
              try entries(parent: directory.fd, maximum: 5, check: check) == rawNames else { throw Failure.changed }
        return (files, before)
    }

    /// A fresh owner independently rescans under the writer lock. The expected
    /// snapshot is data, never a reusable deletion permit. Any failure preserves
    /// remaining files and, once published, the manifest for explicit resumption.
    func removeTerminal(_ expected: NativeGitIndexRecoverySnapshot.Entry,
                        rootIdentity: ProjectDescriptorIdentity, check: () throws -> Void) throws {
        let current = try inspect(check: check)
        guard current.rootIdentity == rootIdentity, expected.canRemove,
              current.entries.first(where: { $0.id == expected.id }) == expected,
              let graph = expected.graph, let attemptIdentity = expected.directoryIdentity,
              let attemptName = String(data: expected.name, encoding: .utf8) else { throw Failure.changed }
        let parent = try rootDescriptor()
        let attempt = try Descriptor(parent: parent, name: attemptName, flags: O_RDONLY | O_DIRECTORY, budget: budget)
        defer { attempt.close() }
        try requireLinkedDirectory(attempt.fd, parent: parent, name: attemptName, identity: attemptIdentity)
        var records: [String: Data] = [:]
        for name in expected.files.keys.sorted() where Self.recordNames.contains(name) {
            let record = try readFile(name: name, parent: attempt.fd,
                maximum: NativeGitIndexJournalCodec.maximumRecordBytes, capture: true, check: check)
            guard record.file == expected.files[name] else { throw Failure.changed }
            records[name] = record.bytes
        }
        let manifest = NativeGitIndexRetentionManifest(version: 1, operationID: graph.intent.operationID,
            rootIdentity: rootIdentity.fileIdentity.bytes, attemptIdentity: attemptIdentity.fileIdentity.bytes,
            records: records, files: expected.files.mapValues(NativeGitIndexRetentionManifest.File.init))
        let bytes = try NativeGitIndexRetentionCodec.encode(manifest)
        let metadata = try retentionDirectory(create: true, check: check)
        defer { metadata.close() }
        let metadataIdentity = try privateDirectory(metadata.fd)
        let name = graph.intent.operationID.uuidString.lowercased() + ".bin"
        let temporary = UUID().uuidString.lowercased() + ".pending"
        // Limit metadata before adding another exclusive preparation artifact.
        guard try entries(parent: metadata.fd, maximum: Self.maximumRootEntries, check: check).count < Self.maximumRootEntries else { throw Failure.limit }
        let pending = try Descriptor(parent: metadata.fd, name: temporary, flags: O_RDWR | O_CREAT | O_EXCL, budget: budget)
        defer { pending.close() }
        try checkpoint(.pendingCreated)
        guard fchmod(pending.fd, 0o600) == 0 else { throw Failure.io }
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                try check()
                let count = min(16_384, buffer.count - offset)
                let written = pwrite(pending.fd, buffer.baseAddress!.advanced(by: offset), count, off_t(offset))
                guard written > 0, written <= count else { throw Failure.io }; offset += written
            }
        }
        try checkpoint(.pendingWritten); try check()
        let written = try fileMetadata(pending.fd, parent: metadata.fd, name: temporary, maximum: NativeGitIndexRetentionCodec.maximumBytes)
        guard fsync(pending.fd) == 0, fsync(metadata.fd) == 0, fcntl(pending.fd, F_FULLFSYNC) == 0 else { throw Failure.io }
        try checkpoint(.pendingSynced); try check()
        try requireRetention(metadata.fd, identity: metadataIdentity)
        let verified = try readFile(name: temporary, parent: metadata.fd, maximum: NativeGitIndexRetentionCodec.maximumBytes,
                                    capture: true, check: check)
        guard verified.bytes == bytes, verified.file.metadata == written else { throw Failure.changed }
        // Exclusive publication preserves an earlier cleanup manifest, even if
        // it describes the same operation. Resume it through separate admission.
        guard Darwin.renameatx_np(metadata.fd, temporary, metadata.fd, name, UInt32(RENAME_EXCL)) == 0 else { throw Failure.changed }
        try checkpoint(.manifestPublished)
        guard fsync(metadata.fd) == 0, fcntl(pending.fd, F_FULLFSYNC) == 0 else { throw Failure.io }
        try checkpoint(.manifestSynced); try check()
        try requireRetention(metadata.fd, identity: metadataIdentity)
        let published = try readFile(name: name, parent: metadata.fd, maximum: NativeGitIndexRetentionCodec.maximumBytes,
                                     capture: true, check: check)
        guard published.bytes == bytes, published.file.metadata.identity == written.identity else { throw Failure.changed }
        try finishRemoval(manifest: manifest, binding: published.file, metadata: metadata.fd,
                          metadataIdentity: metadataIdentity, check: check)
    }

    /// Explicit restart path. A persisted record grants no repository rights:
    /// the owner checks private storage and only removes its bound terminal copy.
    /// The digest must come from the displayed manifest, not a guessed UUID.
    func resumeRemoval(operationID: UUID, manifestSHA256: Data, check: () throws -> Void) throws {
        _ = try openForWork(check: check)
        let metadata = try retentionDirectory(create: false, check: check)
        defer { metadata.close() }
        let identity = try privateDirectory(metadata.fd)
        let name = operationID.uuidString.lowercased() + ".bin"
        let capture = try readFile(name: name, parent: metadata.fd, maximum: NativeGitIndexRetentionCodec.maximumBytes,
                                   capture: true, check: check)
        guard capture.file.sha256 == manifestSHA256 else { throw Failure.changed }
        let manifest = try NativeGitIndexRetentionCodec.decode(capture.bytes)
        guard manifest.operationID == operationID, manifest.rootIdentity == root?.identity.fileIdentity.bytes else { throw Failure.changed }
        // Publication may have been interrupted before its namespace flush.
        // A restart stabilizes the exact manifest before permitting any unlink.
        let stable = try Descriptor(parent: metadata.fd, name: name, flags: O_RDWR | O_NONBLOCK, budget: budget)
        defer { stable.close() }
        guard try fileMetadata(stable.fd, parent: metadata.fd, name: name, maximum: NativeGitIndexRetentionCodec.maximumBytes) == capture.file.metadata,
              fsync(stable.fd) == 0, fsync(metadata.fd) == 0, fsync(try rootDescriptor()) == 0,
              fcntl(stable.fd, F_FULLFSYNC) == 0 else { throw Failure.changed }
        try checkpoint(.manifestSynced); try check()
        try finishRemoval(manifest: manifest, binding: capture.file, metadata: metadata.fd,
                          metadataIdentity: identity, check: check)
    }

    /// An unpublished preparation is inert, even when its bytes decode as a
    /// complete manifest. This action removes only that exact fixed-name file;
    /// it never interprets its contents as permission to remove an attempt.
    func removePreparation(_ expected: NativeGitIndexRecoverySnapshot.Preparation,
                           rootIdentity: ProjectDescriptorIdentity, check: () throws -> Void) throws {
        let current = try inspect(check: check)
        guard current.rootIdentity == rootIdentity, current.preparations.contains(expected) else { throw Failure.changed }
        let directory = try retentionDirectory(create: false, check: check)
        defer { directory.close() }
        func validate() throws {
            try check()
            try requireRetention(directory.fd, identity: expected.directoryIdentity)
            let captured = try readFile(name: expected.name, parent: directory.fd,
                maximum: NativeGitIndexRetentionCodec.maximumBytes, capture: false, check: check)
            guard captured.file == expected.file else { throw Failure.changed }
        }
        try validate()
        let label = Self.retentionName + "/" + expected.name
        try checkpoint(.beforeRemoval(label))
        try validate()
        guard unlinkat(directory.fd, expected.name, 0) == 0 else { throw Failure.io }
        try checkpoint(.fileRemoved(label))
        guard fsync(directory.fd) == 0 else { throw Failure.io }
        try checkpoint(.removalSynced(label)); try check()
        try requireRetention(directory.fd, identity: expected.directoryIdentity)
        guard try ProjectContentPOSIXFileSystem().metadataIfPresent(at: Data(expected.name.utf8), in: directory.fd) == nil else {
            throw Failure.changed
        }
    }

    private func retentionDirectory(create: Bool, check: () throws -> Void) throws -> Descriptor {
        try check(); let parent = try rootDescriptor()
        if create {
            if mkdirat(parent, Self.retentionName, 0o700) != 0, errno != EEXIST { throw Failure.io }
            guard fsync(parent) == 0 else { throw Failure.io }
            try checkpoint(.retentionCreated)
        }
        let directory = try Descriptor(parent: parent, name: Self.retentionName, flags: O_RDONLY | O_DIRECTORY, budget: budget)
        do {
            let identity = try privateDirectory(directory.fd)
            guard identity.device == root?.identity.device else { throw Failure.unsafeStorage }
            try requireRetention(directory.fd, identity: identity)
            return directory
        } catch { directory.close(); throw error }
    }
    private func requireRetention(_ fd: Int32, identity: ProjectDescriptorIdentity) throws {
        try requireLinkedDirectory(fd, parent: rootDescriptor(), name: Self.retentionName, identity: identity)
    }

    private func finishRemoval(manifest: NativeGitIndexRetentionManifest, binding: NativeGitIndexRecoverySnapshot.File,
                               metadata: Int32, metadataIdentity: ProjectDescriptorIdentity,
                               check: () throws -> Void) throws {
        let name = manifest.operationID.uuidString.lowercased(), manifestName = name + ".bin"
        func validateManifest() throws {
            try check(); try requireRetention(metadata, identity: metadataIdentity)
            let current = try readFile(name: manifestName, parent: metadata, maximum: NativeGitIndexRetentionCodec.maximumBytes,
                                       capture: true, check: check)
            guard current.file == binding, try NativeGitIndexRetentionCodec.decode(current.bytes) == manifest else { throw Failure.changed }
        }
        try validateManifest()
        let parent = try rootDescriptor()
        let fs = ProjectContentPOSIXFileSystem()
        if let linked = try fs.metadataIfPresent(at: Data(name.utf8), in: parent) {
            guard linked.identity.fileIdentity.bytes == manifest.attemptIdentity else { throw Failure.changed }
            let attempt = try Descriptor(parent: parent, name: name, flags: O_RDONLY | O_DIRECTORY, budget: budget)
            defer { attempt.close() }
            let attemptIdentity = try privateDirectory(attempt.fd)
            guard attemptIdentity.fileIdentity.bytes == manifest.attemptIdentity else { throw Failure.changed }
            func remaining() throws -> [String] {
                try validateManifest()
                try requireLinkedDirectory(attempt.fd, parent: rootDescriptor(), name: name, identity: attemptIdentity)
                let rawNames = try entries(parent: attempt.fd, maximum: 5, check: check)
                var names = Set<String>()
                for raw in rawNames {
                    guard let value = String(data: raw, encoding: .utf8), Data(value.utf8) == raw else { throw Failure.changed }
                    names.insert(value)
                }
                let removed = try manifest.remainingPrefix(names: names)
                let values = Array(manifest.removalOrder.dropFirst(removed))
                for fileName in values {
                    guard let expected = manifest.files[fileName] else { throw Failure.changed }
                    let captured = try readFile(name: fileName, parent: attempt.fd, maximum: expected.byteCount,
                                                capture: false, check: check)
                    guard expected.matches(captured.file) else { throw Failure.changed }
                }
                return values
            }
            _ = try remaining()
            // A prior unlink may have returned before its directory sync. Make
            // the observed legal prefix durable before advancing it on resume.
            guard fsync(attempt.fd) == 0 else { throw Failure.io }
            try checkpoint(.cleanupPrefixSynced)
            while let next = try remaining().first {
                try checkpoint(.beforeRemoval(next))
                // Revalidate after the checkpoint and immediately before unlink.
                guard try remaining().first == next else { throw Failure.changed }
                try check()
                guard unlinkat(attempt.fd, next, 0) == 0 else { throw Failure.io }
                try checkpoint(.fileRemoved(next))
                guard fsync(attempt.fd) == 0 else { throw Failure.io }
                try checkpoint(.removalSynced(next))
            }
            try validateManifest()
            try requireLinkedDirectory(attempt.fd, parent: rootDescriptor(), name: name, identity: attemptIdentity)
            guard try entries(parent: attempt.fd, maximum: 5, check: check).isEmpty else { throw Failure.changed }
            try check(); guard unlinkat(parent, name, AT_REMOVEDIR) == 0 else { throw Failure.io }
            try checkpoint(.attemptRemoved)
        }
        // An absent target is accepted only with this verified external manifest.
        // An ordinary empty/absent UUID never grants cleanup authority.
        guard fsync(parent) == 0 else { throw Failure.io }
        try checkpoint(.rootSynced)
        try validateManifest()
        guard try fs.metadataIfPresent(at: Data(name.utf8), in: rootDescriptor()) == nil else { throw Failure.changed }
        try check(); guard unlinkat(metadata, manifestName, 0) == 0 else { throw Failure.io }
        try checkpoint(.manifestRemoved)
        guard fsync(metadata) == 0 else { throw Failure.io }
        try checkpoint(.retentionSynced); try check()
        try requireRetention(metadata, identity: metadataIdentity)
        guard try fs.metadataIfPresent(at: Data(name.utf8), in: rootDescriptor()) == nil,
              try fs.metadataIfPresent(at: Data(manifestName.utf8), in: metadata) == nil else { throw Failure.changed }
    }
}
