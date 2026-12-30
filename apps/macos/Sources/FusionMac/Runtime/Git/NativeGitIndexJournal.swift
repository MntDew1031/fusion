import CryptoKit
import Darwin
import Foundation
import FusionCore
import FusionNativeFileSupport

/// Serial native storage owner, constructed before filesystem work. The caller
/// retains it and its workers through actual drain. This writes app-private
/// recovery data only; decoded records never grant repository access.
final class NativeGitIndexJournal {
    enum Failure: Error, Equatable { case invalidState, unsafeStorage, differentRepositoryVolume, io, busy, quota, recoveryRequired, changed }
    enum Phase: Equatable { case new, allocating, allocated, prepared, committed, aborted, failed, closed }
    enum Boundary: Equatable { case directoryCreated, fileCreated(String), fileWritten(String), fileSynced(String), directorySynced(String), fullSynced(String) }
    struct PreparedHandle: Sendable {
        let operationID: UUID
        let recordSHA256: Data
        fileprivate let ownerID: UUID
        fileprivate let lock: NativeGitIndexLock.Prepared
    }
    static let maximumRetainedBytes = 512 * 1_048_576
    static let maximumAttempts = 64
    private static let metadataCharge = 3 * NativeGitIndexJournalCodec.maximumRecordBytes
    private static let gateName = ".writer.lock"
    private let id = UUID()
    let intent: NativeGitIndexJournalRecord.Intent
    private let encodedIntent: Data
    private let rootURL: URL
    private let budget: ProjectResourceBudget
    private let checkpoint: (Boundary) throws -> Void
    private let opener = ProjectSelectedRootOpener()
    private var root: ProjectOpenedRoot?
    private var gate: Descriptor?
    private var directory: Descriptor?
    private var directoryIdentity: ProjectDescriptorIdentity?
    private var prepared: PreparedHandle?
    private(set) var phase: Phase = .new
    private(set) var createdAttempt = false
    private var directoryName: String { intent.operationID.uuidString.lowercased() }

    /// rootURL is application-selected nonsynchronized private storage, never a
    /// model-supplied path. Production composition chooses its app-support root.
    init(intent: NativeGitIndexJournalRecord.Intent, rootURL: URL,
         budget: ProjectResourceBudget, checkpoint: @escaping (Boundary) throws -> Void = { _ in }) throws {
        self.intent = intent; encodedIntent = try NativeGitIndexJournalCodec.encode(.intent(intent))
        self.rootURL = rootURL; self.budget = budget; self.checkpoint = checkpoint
    }

    /// Opens one cross-process advisory writer gate and keeps it through drain.
    /// Retained quota is charged from complete intent bounds, including partial
    /// attempts; no unresolved evidence is automatically evicted.
    func allocate(original: Data?, candidate: Data, check: () throws -> Void) throws {
        guard phase == .new else { throw Failure.invalidState }
        phase = .allocating
        do {
            try match(candidate, payload: intent.candidate, check: check)
            if let expected = intent.original {
                guard let original else { throw Failure.changed }
                try match(original, payload: expected.payload, check: check)
            } else if original != nil { throw Failure.changed }
            try check()
            let url = try ProjectFileWriteRecoveryBootstrap(appRoot: rootURL, budget: budget).prepare()
            root = try opener.open(url, budget: budget)
            let fd = try rootDescriptor()
            // The location resolver places external recovery on the project volume.
            // Keep the descriptor-level device check at allocation.
            guard root!.identity.fileIdentity.bytes.dropFirst().prefix(4) == intent.gitIdentity.dropFirst().prefix(4) else {
                throw Failure.differentRepositoryVolume
            }
            gate = try Descriptor(parent: fd, name: Self.gateName, flags: O_RDWR | O_CREAT | O_NONBLOCK, budget: budget)
            try validateFile(gate!.fd, parent: fd, name: Self.gateName, maximum: 0)
            guard fusion_git_journal_try_lock(gate!.fd) == 0 else {
                if errno == EWOULDBLOCK { throw Failure.busy }; throw Failure.io
            }
            try check(); try admitQuota(parent: fd, check: check)
            guard mkdirat(fd, directoryName, 0o700) == 0 else {
                if errno == EEXIST { throw Failure.recoveryRequired }; throw Failure.io
            }
            createdAttempt = true
            try checkpoint(.directoryCreated)
            directory = try Descriptor(parent: fd, name: directoryName, flags: O_RDONLY | O_DIRECTORY, budget: budget)
            directoryIdentity = try privateDirectory(directory!.fd)
            guard fsync(fd) == 0 else { throw Failure.io }
            try write(.intent(intent), check: check)
            if let original { try writeFile(name: "original.index", bytes: original, maximum: GitIndexValidation.maximumBytes, check: check) }
            try writeFile(name: "candidate.index", bytes: candidate, maximum: GitIndexValidation.maximumBytes, check: check)
            phase = .allocated
        } catch { phase = .failed; throw error }
    }

    func prepare(lock: NativeGitIndexLock.Prepared,
                 verifiedBlob: NativeGitIndexJournalRecord.VerifiedBlob?,
                 check: () throws -> Void) throws -> PreparedHandle {
        guard phase == .allocated else { throw Failure.invalidState }
        do {
            guard lock.parentIdentity.fileIdentity.bytes == intent.gitIdentity,
                  lock.byteCount == intent.candidate.byteCount, lock.sha256 == intent.candidate.sha256 else { throw Failure.changed }
            let value = NativeGitIndexJournalRecord.prepared(.init(operationID: intent.operationID,
                intentSHA256: NativeGitIndexJournalCodec.digest(encodedIntent), lockIdentity: lock.identity.fileIdentity.bytes,
                verifiedBlob: verifiedBlob))
            let bytes = try NativeGitIndexJournalCodec.encode(value)
            _ = try NativeGitIndexJournalGraph.inspect(records: ["intent.bin":encodedIntent,"prepared.bin":bytes])
            // Payloads are immutable but must still be present/exact before a
            // durable prepared handle can reach the native publication gate.
            try verifyPayloads(check: check)
            try writeFile(name: "prepared.bin", bytes: bytes, maximum: NativeGitIndexJournalCodec.maximumRecordBytes, check: check)
            let result = PreparedHandle(operationID: intent.operationID,
                recordSHA256: NativeGitIndexJournalCodec.digest(bytes), ownerID: id, lock: lock)
            prepared = result; phase = .prepared; return result
        } catch { phase = .failed; throw error }
    }

    /// Only a successful native rename can create Published. Later storage
    /// failure remains a committed repository receipt held by the operation.
    func recordCommitted(_ handle: PreparedHandle, publication: NativeGitIndexLock.Published,
                         namespaceSynchronized: Bool, check: () throws -> Void) throws {
        try require(handle)
        do {
            guard publication.candidate == handle.lock else { throw Failure.changed }
            try write(.committed(.init(operationID: intent.operationID, preparedSHA256: handle.recordSHA256,
                installedIdentity: publication.candidate.identity.fileIdentity.bytes,
                namespaceSynchronized: namespaceSynchronized)), check: check)
            phase = .committed
        } catch { phase = .failed; throw error }
    }

    /// Native coordinator invokes only after proving no rename was attempted
    /// and all precommit cleanup completed. No restart inspection calls this.
    func recordAbortedBeforePreparation(check: () throws -> Void) throws {
        guard phase == .allocated else { throw Failure.invalidState }
        do {
            // A normal busy/cancelled repository operation can terminate after
            // durable allocation but before preparing a lock. Partial/failed
            // storage cannot enter this path or infer safety from current bytes.
            try verifyPayloads(check: check)
            try write(.aborted(.init(operationID: intent.operationID,
                intentSHA256: NativeGitIndexJournalCodec.digest(encodedIntent),
                preparedSHA256: nil, cleanupCompleted: true)), check: check)
            phase = .aborted
        } catch { phase = .failed; throw error }
    }

    /// Same live no-publication/cleanup obligation as the preprepared path.
    func recordAborted(_ handle: PreparedHandle, check: () throws -> Void) throws {
        try require(handle)
        do {
            try write(.aborted(.init(operationID: intent.operationID,
                intentSHA256: NativeGitIndexJournalCodec.digest(encodedIntent),
                preparedSHA256: handle.recordSHA256, cleanupCompleted: true)), check: check)
            phase = .aborted
        } catch { phase = .failed; throw error }
    }

    /// Revalidate the named durable copy before admitting the repository rename.
    func verifyPreparedCopy(_ handle: PreparedHandle, check: () throws -> Void) throws {
        try require(handle)
        try verifyPayloads(check: check)
        let parent = try attemptDescriptor()
        let bytes = try read(name: "prepared.bin", parent: parent,
                             maximum: NativeGitIndexJournalCodec.maximumRecordBytes, check: check)
        guard NativeGitIndexJournalCodec.digest(bytes) == handle.recordSHA256 else { throw Failure.changed }
    }

    /// Releases only handles, never persisted evidence. Call after all workers
    /// stop using them. Closing a partial owner preserves its journal for review.
    func closeAfterDrain() {
        guard phase != .closed else { return }
        directory?.close(); directory = nil
        gate?.close(); gate = nil // close releases the advisory lock; never unlink it.
        root?.close(); root = nil
        phase = .closed
    }
    deinit { closeAfterDrain() }

    private func require(_ handle: PreparedHandle) throws {
        guard phase == .prepared, handle.ownerID == id, prepared?.recordSHA256 == handle.recordSHA256,
              handle.operationID == intent.operationID else { throw Failure.invalidState }
    }

    /// Bounded in-memory binding check for the synchronous publication gate.
    /// Disk readback and synchronization already completed during prepare().
    func validatePublication(_ handle: PreparedHandle, lock: NativeGitIndexLock.Prepared) throws {
        try require(handle)
        guard handle.lock == lock else { throw Failure.changed }
    }
    private func rootDescriptor() throws -> Int32 {
        guard let root else { throw Failure.invalidState }
        try opener.validate(rootURL, opened: root, budget: budget)
        guard try privateDirectory(root.descriptor) == root.identity else { throw Failure.changed }
        if let gate { try validateFile(gate.fd, parent: root.descriptor, name: Self.gateName, maximum: 0) }
        return root.descriptor
    }
    private func attemptDescriptor() throws -> Int32 {
        let parent = try rootDescriptor()
        guard let directory, let directoryIdentity, try privateDirectory(directory.fd) == directoryIdentity else { throw Failure.changed }
        var linked = stat()
        guard fstatat(parent, directoryName, &linked, AT_SYMLINK_NOFOLLOW) == 0,
              try ProjectDescriptorIdentity(metadata: linked) == directoryIdentity else { throw Failure.changed }
        return directory.fd
    }
    private func privateDirectory(_ fd: Int32) throws -> ProjectDescriptorIdentity {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o7777 == 0o700, info.st_uid == geteuid(), info.st_flags == 0 else { throw Failure.unsafeStorage }
        return try ProjectDescriptorIdentity(metadata: info)
    }
    private func validateFile(_ fd: Int32, parent: Int32, name: String, maximum: Int) throws {
        var info = stat(), linked = stat()
        guard fstat(fd, &info) == 0, fstatat(parent, name, &linked, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o7777 == 0o600,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_flags == 0,
              info.st_size >= 0, info.st_size <= maximum,
              try ProjectContentMetadata(info) == ProjectContentMetadata(linked) else { throw Failure.unsafeStorage }
    }
    private func write(_ record: NativeGitIndexJournalRecord, check: () throws -> Void) throws {
        try writeFile(name: record.filename, bytes: NativeGitIndexJournalCodec.encode(record), maximum: NativeGitIndexJournalCodec.maximumRecordBytes, check: check)
    }
    private func writeFile(name: String, bytes: Data, maximum: Int, check: () throws -> Void) throws {
        guard bytes.count <= maximum else { throw Failure.quota }
        try check(); let parent = try attemptDescriptor()
        let file = try Descriptor(parent: parent, name: name, flags: O_RDWR | O_CREAT | O_EXCL, budget: budget)
        defer { file.close() }
        try checkpoint(.fileCreated(name))
        guard fchmod(file.fd, 0o600) == 0 else { throw Failure.io }
        var offset = 0
        try bytes.withUnsafeBytes { buffer in
            while offset < buffer.count {
                try check()
                let count = min(16_384, buffer.count - offset)
                let written = pwrite(file.fd, buffer.baseAddress!.advanced(by: offset), count, off_t(offset))
                guard written > 0, written <= count else { throw Failure.io }; offset += written
            }
        }
        try checkpoint(.fileWritten(name))
        try validateFile(file.fd, parent: parent, name: name, maximum: maximum)
        try verifyFile(name: name, parent: parent, payload: .init(byteCount: bytes.count,
            sha256: dataDigest(bytes, check: check)), check: check)
        let written = try ProjectContentPOSIXFileSystem().metadata(of: file.fd)
        try check(); guard fsync(file.fd) == 0 else { throw Failure.io }
        try checkpoint(.fileSynced(name))
        _ = try attemptDescriptor()
        guard fsync(parent) == 0 else { throw Failure.io }
        try checkpoint(.directorySynced(name))
        guard fcntl(file.fd, F_FULLFSYNC) == 0 else { throw Failure.io }
        try checkpoint(.fullSynced(name)); try check()
        _ = try attemptDescriptor()
        try validateFile(file.fd, parent: parent, name: name, maximum: maximum)
        guard try ProjectContentPOSIXFileSystem().metadata(of: file.fd) == written else { throw Failure.changed }
    }
    private func read(name: String, parent: Int32, maximum: Int, check: () throws -> Void) throws -> Data {
        let file = try Descriptor(parent: parent, name: name, flags: O_RDONLY | O_NONBLOCK, budget: budget)
        defer { file.close() }
        try validateFile(file.fd, parent: parent, name: name, maximum: maximum)
        let before = try ProjectContentPOSIXFileSystem().metadata(of: file.fd)
        var bytes = Data(); bytes.reserveCapacity(Int(before.byteCount))
        while bytes.count < before.byteCount {
            try check()
            let count = min(16_384, Int(before.byteCount) - bytes.count)
            let chunk = try ProjectContentPOSIXFileSystem().read(file.fd, offset: bytes.count, count: count)
            guard !chunk.isEmpty, chunk.count <= count else { throw Failure.io }; bytes.append(chunk)
        }
        try validateFile(file.fd, parent: parent, name: name, maximum: maximum)
        guard try ProjectContentPOSIXFileSystem().metadata(of: file.fd) == before else { throw Failure.changed }
        return bytes
    }
    private func match(_ bytes: Data, payload: NativeGitIndexJournalRecord.Payload, check: () throws -> Void) throws {
        guard bytes.count == payload.byteCount, bytes.count <= GitIndexValidation.maximumBytes else { throw Failure.changed }
        guard try dataDigest(bytes, check: check) == payload.sha256 else { throw Failure.changed }
    }
    private func dataDigest(_ bytes: Data, check: () throws -> Void) throws -> Data {
        var hash = SHA256()
        try bytes.withUnsafeBytes { buffer in
            for offset in stride(from: 0, to: buffer.count, by: 16_384) {
                try check(); hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[offset..<min(buffer.count, offset + 16_384)]))
            }
        }
        return Data(hash.finalize())
    }
    private func verifyFile(name: String, parent: Int32, payload: NativeGitIndexJournalRecord.Payload,
                            check: () throws -> Void) throws {
        let file = try Descriptor(parent: parent, name: name, flags: O_RDONLY | O_NONBLOCK, budget: budget)
        defer { file.close() }
        try validateFile(file.fd, parent: parent, name: name, maximum: payload.byteCount)
        let reader = ProjectContentPOSIXFileSystem(), before = try ProjectContentPOSIXFileSystem().metadata(of: file.fd)
        guard before.byteCount == payload.byteCount else { throw Failure.changed }
        var hash = SHA256(), offset = 0
        while offset < payload.byteCount {
            try check()
            let count = min(16_384, payload.byteCount - offset)
            let bytes = try reader.read(file.fd, offset: offset, count: count)
            guard !bytes.isEmpty, bytes.count <= count else { throw Failure.io }
            hash.update(data: bytes); offset += bytes.count
        }
        try validateFile(file.fd, parent: parent, name: name, maximum: payload.byteCount)
        guard try reader.metadata(of: file.fd) == before, Data(hash.finalize()) == payload.sha256 else { throw Failure.changed }
    }
    private func verifyPayloads(check: () throws -> Void) throws {
        let parent = try attemptDescriptor()
        guard try read(name: "intent.bin", parent: parent, maximum: NativeGitIndexJournalCodec.maximumRecordBytes, check: check) == encodedIntent else { throw Failure.changed }
        try verifyFile(name: "candidate.index", parent: parent, payload: intent.candidate, check: check)
        if let original = intent.original {
            try verifyFile(name: "original.index", parent: parent, payload: original.payload, check: check)
        }
    }

    private func admitQuota(parent: Int32, check: () throws -> Void) throws {
        let names = try entries(parent: parent, maximum: Self.maximumAttempts + 2)
        var charged = intent.candidate.byteCount + (intent.original?.payload.byteCount ?? 0) + Self.metadataCharge
        var attempts = 0
        for name in names where name != Self.gateName {
            try check()
            if name == ".retention" {
                let metadata = try Descriptor(parent: parent, name: name, flags: O_RDONLY | O_DIRECTORY, budget: budget)
                defer { metadata.close() }
                guard try privateDirectory(metadata.fd).device == ProjectDescriptorIdentity.read(parent).device,
                      try entries(parent: metadata.fd, maximum: Self.maximumAttempts * 2 + 1).isEmpty else { throw Failure.recoveryRequired }
                continue
            }
            guard let uuid = UUID(uuidString: name), uuid.uuidString.lowercased() == name else { throw Failure.recoveryRequired }
            attempts += 1
            let old = try Descriptor(parent: parent, name: name, flags: O_RDONLY | O_DIRECTORY, budget: budget)
            defer { old.close() }
            _ = try privateDirectory(old.fd)
            let files = try entries(parent: old.fd, maximum: 5)
            var records: [String: Data] = [:]
            for file in files where file.hasSuffix(".bin") {
                records[file] = try read(name: file, parent: old.fd, maximum: NativeGitIndexJournalCodec.maximumRecordBytes, check: check)
            }
            let graph = try NativeGitIndexJournalGraph.inspect(records: records)
            guard graph.intent.operationID == uuid, files.isSubset(of: Set(records.keys).union(graph.payloadNames)) else { throw Failure.recoveryRequired }
            let requiresPayloads = records["prepared.bin"] != nil || records["committed.bin"] != nil
            for payloadName in graph.payloadNames {
                let payload = payloadName == "candidate.index" ? graph.intent.candidate : graph.intent.original!.payload
                if files.contains(payloadName) {
                    if requiresPayloads { try verifyFile(name: payloadName, parent: old.fd, payload: payload, check: check) }
                    else {
                        let partial = try Descriptor(parent: old.fd, name: payloadName, flags: O_RDONLY | O_NONBLOCK, budget: budget)
                        defer { partial.close() }
                        try validateFile(partial.fd, parent: old.fd, name: payloadName, maximum: payload.byteCount)
                    }
                } else if requiresPayloads { throw Failure.recoveryRequired }
            }
            if graph.intent.rootIdentity == intent.rootIdentity, graph.intent.gitIdentity == intent.gitIdentity {
                switch graph.state {
                case .allocated, .preparedUnknown, .committed(namespaceSynchronized: false): throw Failure.recoveryRequired
                case .aborted, .committed(namespaceSynchronized: true): break
                }
            }
            charged += graph.intent.candidate.byteCount + (graph.intent.original?.payload.byteCount ?? 0) + Self.metadataCharge
            guard charged <= Self.maximumRetainedBytes else { throw Failure.quota }
        }
        guard attempts < Self.maximumAttempts, charged <= Self.maximumRetainedBytes else { throw Failure.quota }
    }
    private func entries(parent: Int32, maximum: Int) throws -> Set<String> {
        let slot = try budget.reserve([.init(.fileDescriptor)])
        let fd = openat(parent, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { slot.release(); throw Failure.io }
        guard let stream = fdopendir(fd) else { Darwin.close(fd); slot.release(); throw Failure.io }
        defer { closedir(stream); slot.release() }
        var result = Set<String>()
        while true {
            errno = 0
            guard let item = readdir(stream) else { guard errno == 0 else { throw Failure.io }; break }
            let raw = withUnsafeBytes(of: item.pointee.d_name) { Data($0.prefix(Int(item.pointee.d_namlen))) }
            guard let name = String(data: raw, encoding: .utf8), Data(name.utf8) == raw else { throw Failure.recoveryRequired }
            if name == "." || name == ".." { continue }
            guard result.insert(name).inserted, result.count <= maximum else { throw Failure.quota }
        }
        return result
    }
    private final class Descriptor {
        let fd: Int32
        private var slot: ProjectResourceBudget.Reservation?
        init(parent: Int32, name: String, flags: Int32, budget: ProjectResourceBudget) throws {
            let slot = try budget.reserve([.init(.fileDescriptor)])
            let fd = openat(parent, name, flags | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { slot.release(); throw Failure.io }
            self.fd = fd; self.slot = slot
        }
        func close() { guard let slot else { return }; self.slot = nil; Darwin.close(fd); slot.release() }
        deinit { close() }
    }
}
