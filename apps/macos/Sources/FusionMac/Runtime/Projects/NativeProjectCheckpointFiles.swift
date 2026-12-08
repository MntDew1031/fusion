import Darwin
import Foundation
import FusionCore

/// A synchronous leaf behind the caller's live project/editor write admission.
/// Saved paths are data, never authority: every call requires the selected root.
enum NativeProjectCheckpointFiles {
    static let maximumFileBytes = 4 * 1024 * 1024

    enum Failure: Error, Equatable {
        case invalidSnapshot, reservedPath, unsupportedMetadata, tooLarge, changed, unavailable
        case diskFull, permissionDenied
        case publicationUnknown(recoveryPath: ProjectRelativePath)
        case stagingPreserved(recoveryPath: ProjectRelativePath, reason: String)
    }

    struct RestoreResult: Equatable, Sendable {
        /// Non-nil only when an operation leaves recovery evidence.
        let recoveryPath: ProjectRelativePath?
        let published: NativeProjectCheckpointFile
    }

    static func capture(root: Int32, expectedRoot: ProjectFileIdentity, path: ProjectRelativePath,
                        expectedFileIdentity: ProjectFileIdentity? = nil,
                        stripPickerMarker: Bool = false,
                        check: () throws -> Void = {}) throws -> NativeProjectCheckpointFile {
        try validate(path)
        let parent = try Parent(root: root, expectedRoot: expectedRoot, path: path, check: check)
        let observation = try observe(parent: parent.fd, name: path.components.last!.bytes, path: path,
                                      stripPickerMarker: stripPickerMarker) {
            try parent.validate(check: check)
        }
        try parent.validate(check: check)
        guard expectedFileIdentity == nil || observation.metadata?.identity.fileIdentity == expectedFileIdentity else { throw Failure.changed }
        return observation.file
    }

    static func parentIdentity(root: Int32, expectedRoot: ProjectFileIdentity, path: ProjectRelativePath,
                               check: () throws -> Void) throws -> ProjectFileIdentity {
        try validate(path)
        let parent = try Parent(root: root, expectedRoot: expectedRoot, path: path, check: check)
        try parent.validate(check: check)
        return try fileSystem.metadata(of: parent.fd).identity.fileIdentity
    }

    static func syncParent(root: Int32, expectedRoot: ProjectFileIdentity, path: ProjectRelativePath,
                           check: () throws -> Void) throws {
        let parent = try Parent(root: root, expectedRoot: expectedRoot, path: path, check: check)
        try parent.validate(check: check)
        guard fsync(parent.fd) == 0 else { throw systemFailure() }
    }

    static func entryIdentity(root: Int32, expectedRoot: ProjectFileIdentity, path: ProjectRelativePath,
                              check: () throws -> Void) throws -> ProjectFileIdentity {
        try validate(path)
        let parent = try Parent(root: root, expectedRoot: expectedRoot, path: path, check: check)
        let identity = try fileSystem.metadata(at: path.components.last!.bytes, in: parent.fd).identity.fileIdentity
        try parent.validate(check: check)
        return identity
    }

    static func restore(root: Int32, expectedRoot: ProjectFileIdentity,
                        target: NativeProjectCheckpointFile, expectedCurrent: NativeProjectCheckpointFile,
                        retainNewProvenance: Bool = false,
                        check: () throws -> Void = {},
                        admitPublication: (() -> Int32) throws -> Int32 = { $0() }) throws -> RestoreResult {
        try validate(target); try validate(expectedCurrent)
        guard target.path == expectedCurrent.path else { throw Failure.invalidSnapshot }
        let path = target.path, name = path.components.last!.bytes
        let parent = try Parent(root: root, expectedRoot: expectedRoot, path: path, check: check)
        let before = try observe(parent: parent.fd, name: name, path: path, check: check)
        guard before.file == expectedCurrent else { throw Failure.changed }
        if target == expectedCurrent {
            try parent.validate(check: check)
            return .init(recoveryPath: nil, published: target)
        }

        let recoveryName = try ProjectRawName(bytes: Data(".fusion-checkpoint-recovery-\(UUID().uuidString.lowercased())".utf8))
        let recoveryPath = try ProjectRelativePath.root.appending(recoveryName)
        var stageIdentity: ProjectFileIdentity?
        var expectedPublication = target
        var preserveRecovery = false
        defer {
            if !preserveRecovery, let stageIdentity,
               (try? fileSystem.metadata(at: recoveryName.bytes, in: root))?.identity.fileIdentity == stageIdentity {
                _ = try? withName(recoveryName.bytes) { discard(root, $0, directory: target.isDirectory) }
            }
        }
        do {
            if let bytes = target.data, let mode = target.mode, let groupID = target.groupID {
                try parent.validate(check: check)
                let stage = try withName(recoveryName.bytes) { name in
                    if target.isDirectory {
                        guard mkdirat(root, name, 0o700) == 0 else { throw systemFailure() }
                        return openat(root, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    }
                    return openat(root, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                }
                guard stage >= 0 else { throw systemFailure() }
                defer { Darwin.close(stage) }
                stageIdentity = try fileSystem.metadata(of: stage).identity.fileIdentity
                func checkStage() throws {
                    try parent.validate(check: check)
                    guard try fileSystem.metadata(at: recoveryName.bytes, in: root).identity.fileIdentity == stageIdentity,
                          try fileSystem.metadata(of: stage).identity.fileIdentity == stageIdentity else { throw Failure.changed }
                }
                if target.isDirectory {
                    try NativeProjectCheckpointTree.populate(bytes, directory: stage, check: checkStage)
                } else {
                    try write(bytes, descriptor: stage, check: checkStage)
                }
                try checkStage()
                guard fchown(stage, geteuid(), gid_t(groupID)) == 0,
                      fchmod(stage, mode_t(mode)) == 0 else { throw systemFailure() }
                if retainNewProvenance && expectedCurrent.data == nil && target.provenance == nil {
                    // macOS can stamp a newly allocated inode with app provenance.
                    let provenance = try NativeAgentFileMetadata.requirePlainMetadata(stage)
                    expectedPublication = .init(path: path, data: bytes, mode: mode, groupID: groupID,
                                                provenance: provenance, isDirectory: target.isDirectory)
                } else {
                    try NativeAgentFileMetadata.preserveProvenance(target.provenance, on: stage)
                }
                guard fsync(stage) == 0 else { throw systemFailure() }
                let staged = try observe(parent: root, name: recoveryName.bytes, path: path, check: check)
                guard staged.file == expectedPublication,
                      staged.metadata?.identity.fileIdentity == stageIdentity else { throw Failure.changed }
            }
            try parent.validate(check: check)
            let current = try observe(parent: parent.fd, name: name, path: path, check: check)
            guard current.file == expectedCurrent, current.metadata == before.metadata else { throw Failure.changed }
            try check()
            let result = try admitPublication {
                if target.data == nil {
                    return rename(from: root, path, to: root, recoveryPath, options: UInt32(RENAME_EXCL))
                }
                return rename(from: root, recoveryPath, to: root, path,
                              options: UInt32(expectedCurrent.data == nil ? RENAME_EXCL : RENAME_SWAP))
            }
            guard result == 0 else { throw systemFailure(otherwise: .changed) }
        } catch {
            if target.isDirectory, let staged = stageIdentity,
               (try? fileSystem.metadata(at: recoveryName.bytes, in: root))?.identity.fileIdentity == staged,
               (try? withName(recoveryName.bytes, { discard(root, $0, directory: true) })) != 0 {
                preserveRecovery = true
                let reason: String
                switch error as? Failure {
                case .diskFull: reason = "The disk ran out of space."
                case .permissionDenied: reason = "A filesystem permission prevented the copy."
                default: reason = "The reviewed folder changed or could not be written."
                }
                throw Failure.stagingPreserved(recoveryPath: recoveryPath, reason: reason)
            }
            throw error
        }
        // No second rename: it could displace a newer writer. Retain the first result.
        preserveRecovery = true
        do {
            try parent.validate(check: check)
            let published = try observe(parent: parent.fd, name: name, path: path, check: check)
            guard published.file == expectedPublication,
                  target.data == nil || published.metadata?.identity.fileIdentity == stageIdentity else { throw Failure.changed }
            if expectedCurrent.data != nil {
                let displaced = try observe(parent: root, name: recoveryName.bytes, path: path, check: check)
                guard displaced.file == expectedCurrent,
                      displaced.metadata?.identity.fileIdentity == before.metadata?.identity.fileIdentity else { throw Failure.changed }
            }
            guard fsync(parent.fd) == 0, fsync(root) == 0 else { throw Failure.unavailable }
            if expectedCurrent.data != nil {
                try parent.validate(check: check)
                let displaced = try observe(parent: root, name: recoveryName.bytes, path: path, check: check)
                guard displaced.file == expectedCurrent,
                      displaced.metadata?.identity.fileIdentity == before.metadata?.identity.fileIdentity else {
                    throw Failure.changed
                }
                if try withName(recoveryName.bytes, { discard(root, $0, directory: expectedCurrent.isDirectory) }) != 0 {
                    if expectedCurrent.isDirectory && (errno == ENOTEMPTY || errno == EEXIST) {
                        return .init(recoveryPath: recoveryPath, published: expectedPublication)
                    }
                    throw Failure.changed
                }
                guard fsync(root) == 0 else { throw Failure.unavailable }
            }
        } catch {
            throw Failure.publicationUnknown(recoveryPath: expectedCurrent.data == nil ? path : recoveryPath)
        }
        return .init(recoveryPath: nil, published: expectedPublication)
    }

    private static let fileSystem = ProjectContentPOSIXFileSystem()

    /// Resolve both paths from their approved roots at the namespace syscall,
    /// even when a previously inspected parent has been moved out of the root.
    static func rename(from source: Int32, _ path: ProjectRelativePath, to destination: Int32,
                       _ target: ProjectRelativePath, options: UInt32 = UInt32(RENAME_EXCL)) -> Int32 {
        let flags = options | UInt32(RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)
        func terminated(_ path: ProjectRelativePath) -> Data {
            Data(path.components.map(\.bytes).joined(separator: Data([47]))) + Data([0])
        }
        return terminated(path).withUnsafeBytes { original in
            terminated(target).withUnsafeBytes { replacement in
                renameatx_np(source, original.baseAddress!.assumingMemoryBound(to: CChar.self),
                    destination, replacement.baseAddress!.assumingMemoryBound(to: CChar.self), flags)
            }
        }
    }

    static func systemFailure(otherwise: Failure = .unavailable) -> Failure {
        switch errno {
        case ENOSPC, EDQUOT: .diskFull
        case EACCES, EPERM, EROFS: .permissionDenied
        default: otherwise
        }
    }

    private static func discard(_ descriptor: Int32, _ name: UnsafePointer<CChar>, directory: Bool) -> Int32 {
        unlinkat(descriptor, name, directory ? AT_REMOVEDIR : 0)
    }

    private static func validate(_ file: NativeProjectCheckpointFile) throws {
        try validate(file.path)
        guard (file.data == nil) == (file.mode == nil), (file.data == nil) == (file.groupID == nil),
              file.data != nil || file.provenance == nil, (file.provenance?.count ?? 0) <= 256,
              (file.mode ?? 0) & ~0o777 == 0 else { throw Failure.invalidSnapshot }
        guard (file.data?.count ?? 0) <= maximumFileBytes else { throw Failure.tooLarge }
        if file.isDirectory {
            guard let data = file.data, NativeProjectCheckpointTree.valid(data) else { throw Failure.invalidSnapshot }
        }
    }

    static func validate(_ path: ProjectRelativePath) throws {
        guard !path.components.isEmpty else { throw Failure.invalidSnapshot }
        for component in path.components {
            let folded = Data(component.bytes.map { (65...90).contains($0) ? $0 + 32 : $0 })
            guard folded != Data(".git".utf8), !folded.starts(with: Data(".fusion-".utf8)) else { throw Failure.reservedPath }
        }
    }

    private struct Observation {
        let file: NativeProjectCheckpointFile
        let metadata: ProjectContentMetadata?
    }

    private static func observe(parent: Int32, name: Data, path: ProjectRelativePath,
                                stripPickerMarker: Bool = false,
                                check: () throws -> Void) throws -> Observation {
        try check()
        guard let named = try fileSystem.metadataIfPresent(at: name, in: parent) else {
            return .init(file: .init(path: path, data: nil, mode: nil), metadata: nil)
        }
        let directory = named.identity.fileType == mode_t(S_IFDIR)
        guard (directory || (named.identity.fileType == mode_t(S_IFREG) && named.linkCount == 1)),
              named.identity.device == (try fileSystem.metadata(of: parent)).identity.device else { throw Failure.unsupportedMetadata }
        guard named.byteCount >= 0, named.byteCount <= maximumFileBytes else { throw Failure.tooLarge }
        let descriptor = try directory ? fileSystem.openDirectory(at: name, in: parent) : fileSystem.openFile(at: name, in: parent)
        defer { fileSystem.close(descriptor) }
        guard try fileSystem.metadata(of: descriptor) == named else { throw Failure.changed }
        let provenance = try NativeAgentFileMetadata.requirePlainMetadata(descriptor, stripPickerMarker: stripPickerMarker)
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0 else { throw Failure.unavailable }
        let groupID = UInt32(attributes.st_gid)
        var bytes = Data()
        if directory {
            bytes = try NativeProjectCheckpointTree.capture(directory: descriptor, stripRootPickerMarker: stripPickerMarker, check: check)
        } else {
            while bytes.count <= Int(named.byteCount) {
                try check()
                let chunk = try fileSystem.read(descriptor, offset: bytes.count, count: min(16_384, Int(named.byteCount) + 1 - bytes.count))
                if chunk.isEmpty { break }
                bytes.append(chunk)
            }
        }
        guard try NativeAgentFileMetadata.requirePlainMetadata(descriptor, stripPickerMarker: stripPickerMarker) == provenance,
              fstat(descriptor, &attributes) == 0, UInt32(attributes.st_gid) == groupID else { throw Failure.changed }
        guard directory || bytes.count == Int(named.byteCount), try fileSystem.metadata(of: descriptor) == named,
              try fileSystem.metadata(at: name, in: parent) == named else { throw Failure.changed }
        return .init(file: .init(path: path, data: bytes, mode: UInt16(named.mode & 0o777), groupID: groupID,
                                 provenance: provenance, isDirectory: directory), metadata: named)
    }

    static func write(_ bytes: Data, descriptor: Int32, check: () throws -> Void) throws {
        var offset = 0
        while offset < bytes.count {
            try check()
            let amount = bytes.withUnsafeBytes {
                pwrite(descriptor, $0.baseAddress!.advanced(by: offset), min(16_384, bytes.count - offset), off_t(offset))
            }
            if amount < 0 && errno == EINTR { continue }
            guard amount > 0 else { throw systemFailure() }
            offset += amount
        }
    }

    static func withName<T>(_ name: Data, _ body: (UnsafePointer<CChar>) throws -> T) throws -> T {
        _ = try ProjectRawName(bytes: name)
        return try (name + Data([0])).withUnsafeBytes { try body($0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
    }

    private final class Parent {
        let fd: Int32
        let root: Int32
        let path: ProjectRelativePath
        let chain: [ProjectContentMetadata]
        let owned: [Int32]

        init(root: Int32, expectedRoot: ProjectFileIdentity, path: ProjectRelativePath, check: () throws -> Void) throws {
            try check()
            let base = try fileSystem.metadata(of: root)
            guard base.identity.fileIdentity == expectedRoot, base.identity.fileType == mode_t(S_IFDIR),
                  try fileSystem.isLocalAPFS(root) else { throw Failure.changed }
            var current = root, descriptors: [Int32] = [], metadata = [base]
            do {
                for name in path.components.dropLast() {
                    try check()
                    let named = try fileSystem.metadata(at: name.bytes, in: current)
                    guard named.identity.fileType == mode_t(S_IFDIR), named.identity.device == base.identity.device else { throw Failure.changed }
                    let next = try fileSystem.openDirectory(at: name.bytes, in: current)
                    descriptors.append(next)
                    guard try fileSystem.metadata(of: next) == named else { throw Failure.changed }
                    metadata.append(named); current = next
                }
            } catch {
                descriptors.forEach { fileSystem.close($0) }
                throw error
            }
            self.root = root; self.path = path; chain = metadata; owned = descriptors; fd = current
        }

        deinit { owned.forEach { fileSystem.close($0) } }

        func validate(check: () throws -> Void) throws {
            try check()
            guard sameDirectory(try fileSystem.metadata(of: root), chain[0]) else { throw Failure.changed }
            var current = root
            for (index, name) in path.components.dropLast().enumerated() {
                guard sameDirectory(try fileSystem.metadata(at: name.bytes, in: current), chain[index + 1]),
                      sameDirectory(try fileSystem.metadata(of: owned[index]), chain[index + 1]) else { throw Failure.changed }
                current = owned[index]
            }
        }

        private func sameDirectory(_ lhs: ProjectContentMetadata, _ rhs: ProjectContentMetadata) -> Bool {
            lhs.identity == rhs.identity && lhs.mode == rhs.mode && lhs.flags == rhs.flags
        }
    }
}

extension NativeProjectCheckpointFiles {
    /// Keeps each old inode beside its target until the private bundle journal is settled.
    final class ReviewedBundle {
        let id: UUID
        let before: [NativeProjectCheckpointFile]
        private(set) var after: [NativeProjectCheckpointFile]
        private var incompleteStaging: Bool
        private let root: Int32
        private let parents: [Parent]
        private let stages: [ProjectRelativePath]
        private let check: () throws -> Void
        private var publications: [Int: (active: ProjectFileIdentity?, displaced: ProjectFileIdentity?)] = [:]

        init(id: UUID, root: Int32, expectedRoot: ProjectFileIdentity,
             before: [NativeProjectCheckpointFile], after: [NativeProjectCheckpointFile],
             publicationStarted: Bool = false, check: @escaping () throws -> Void) throws {
            guard !before.isEmpty, before.count == after.count,
                  Set(before.map(\.path)).count == before.count else { throw Failure.invalidSnapshot }
            for (old, new) in zip(before, after) {
                try validate(old); try validate(new)
                guard old.path == new.path, !old.isDirectory, !new.isDirectory else { throw Failure.invalidSnapshot }
            }
            self.id = id; self.root = root; self.before = before; self.after = after; self.check = check
            incompleteStaging = !publicationStarted
            parents = try before.map { try Parent(root: root, expectedRoot: expectedRoot, path: $0.path, check: check) }
            stages = try before.enumerated().map { index, file in
                try file.path.parent!.appending(ProjectRawName(bytes:
                    Data(".fusion-checkpoint-recovery-bundle-\(id.uuidString.lowercased())-\(index)".utf8)))
            }
        }

        func validateParents() throws {
            for parent in parents { try parent.validate(check: check) }
        }

        private func renameInParent(_ index: Int, from source: ProjectRelativePath,
                                    to target: ProjectRelativePath, options: UInt32 = UInt32(RENAME_EXCL)) -> Int32 {
            let sourceName = source.components.last!.bytes + Data([0])
            let targetName = target.components.last!.bytes + Data([0])
            return sourceName.withUnsafeBytes { original in
                targetName.withUnsafeBytes { replacement in
                    renameatx_np(parents[index].fd, original.baseAddress!.assumingMemoryBound(to: CChar.self),
                        parents[index].fd, replacement.baseAddress!.assumingMemoryBound(to: CChar.self),
                        options | UInt32(RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH))
                }
            }
        }

        func validateBefore() throws {
            for index in before.indices {
                guard try current(index) == before[index] else { throw Failure.changed }
            }
        }

        func stage() throws {
            try validateBefore()
            for index in after.indices {
                try validateParents()
                guard let bytes = after[index].data else { continue }
                let parent = parents[index], target = after[index], name = stages[index].components.last!.bytes
                try parent.validate(check: check)
                let descriptor = try withName(name) {
                    openat(parent.fd, $0, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                }
                guard descriptor >= 0 else { throw systemFailure() }
                defer { Darwin.close(descriptor) }
                let identity = try fileSystem.metadata(of: descriptor).identity
                do {
                    try write(bytes, descriptor: descriptor) { try parent.validate(check: self.check) }
                    guard fchown(descriptor, geteuid(), gid_t(target.groupID!)) == 0,
                          fchmod(descriptor, mode_t(target.mode!)) == 0 else { throw systemFailure() }
                    if before[index].data == nil, target.provenance == nil {
                        let provenance = try NativeAgentFileMetadata.requirePlainMetadata(descriptor)
                        after[index] = .init(path: target.path, data: target.data, mode: target.mode,
                                             groupID: target.groupID, provenance: provenance)
                    } else {
                        try NativeAgentFileMetadata.preserveProvenance(target.provenance, on: descriptor)
                    }
                    guard fsync(descriptor) == 0, fsync(parent.fd) == 0 else { throw systemFailure() }
                    guard try staged(index) == after[index] else { throw Failure.changed }
                } catch {
                    if (try? parent.validate(check: check)) != nil,
                       (try? fileSystem.metadata(at: name, in: parent.fd).identity) == identity {
                        _ = try? withName(name) { unlinkat(parent.fd, $0, 0) }
                        _ = fsync(parent.fd)
                    }
                    throw error
                }
            }
            incompleteStaging = false
        }

        func publish(_ index: Int, admit: (() -> Int32) throws -> Int32) throws {
            incompleteStaging = false
            let original = try observation(index, path: before[index].path)
            let replacement = try observation(index, path: stages[index])
            guard original.file == before[index], replacement.file == after[index] else { throw Failure.changed }
            let result = try admit {
                if self.after[index].data == nil {
                    return self.renameInParent(index, from: self.before[index].path, to: self.stages[index])
                }
                return self.renameInParent(index, from: self.stages[index], to: self.before[index].path,
                              options: UInt32(self.before[index].data == nil ? RENAME_EXCL : RENAME_SWAP))
            }
            guard result == 0 else { throw systemFailure(otherwise: .changed) }
            try validateParents()
            guard fsync(parents[index].fd) == 0 else { throw systemFailure() }
            let active = try observation(index, path: before[index].path)
            let displaced = try observation(index, path: stages[index])
            let ownsActive = same(active, replacement)
            guard ownsActive, same(displaced, original) else {
                if ownsActive, before[index].data != nil, displaced.file.data != nil {
                    try restoreDisplaced(index, active: active, displaced: displaced)
                }
                throw Failure.changed
            }
            publications[index] = (active.metadata?.identity.fileIdentity, displaced.metadata?.identity.fileIdentity)
        }

        func validatePublished() throws {
            guard publications.count == before.count else { throw Failure.changed }
            for index in before.indices {
                let active = try observation(index, path: before[index].path)
                let displaced = try observation(index, path: stages[index])
                guard active.file == after[index], displaced.file == before[index],
                      active.metadata?.identity.fileIdentity == publications[index]?.active,
                      displaced.metadata?.identity.fileIdentity == publications[index]?.displaced else { throw Failure.changed }
            }
        }

        private func restoreDisplaced(_ index: Int, active: Observation, displaced: Observation) throws {
            // A stale preimage belongs back at its active name, but only while
            // both names still identify the exact pair observed after our swap.
            guard same(try observation(index, path: before[index].path), active),
                  same(try observation(index, path: stages[index]), displaced) else { throw Failure.changed }
            let result = renameInParent(index, from: stages[index], to: before[index].path,
                                options: UInt32(active.file.data == nil ? RENAME_EXCL : RENAME_SWAP))
            guard result == 0, fsync(parents[index].fd) == 0 else { throw systemFailure() }
            try validateParents()
            guard same(try observation(index, path: before[index].path), displaced),
                  same(try observation(index, path: stages[index]), active) else { throw Failure.changed }
        }

        private func same(_ lhs: Observation, _ rhs: Observation) -> Bool {
            lhs.file == rhs.file && lhs.metadata?.identity.fileIdentity == rhs.metadata?.identity.fileIdentity
        }

        func rollback(admit: (Int, () -> Int32) throws -> Int32 = { _, operation in operation() }) throws {
            // Restore unaffected targets even if another writer changed one;
            // preserve that target and the journal for explicit recovery.
            var failure: Error?
            for index in before.indices.reversed() {
                try validateParents()
                do {
                    let actual = try observation(index, path: before[index].path)
                    if actual.file == before[index] { continue }
                    guard !incompleteStaging, actual.file == after[index] else { throw Failure.changed }
                    let retained = try observation(index, path: stages[index])
                    guard retained.file == before[index] else { throw Failure.changed }
                    let result = try admit(index) {
                        if self.before[index].data == nil {
                            return self.renameInParent(index, from: self.before[index].path, to: self.stages[index])
                        }
                        return self.renameInParent(index, from: self.stages[index], to: self.before[index].path,
                                      options: UInt32(self.after[index].data == nil ? RENAME_EXCL : RENAME_SWAP))
                    }
                    guard result == 0, fsync(parents[index].fd) == 0 else { throw systemFailure() }
                    try validateParents()
                    let active = try observation(index, path: before[index].path)
                    let displaced = try observation(index, path: stages[index])
                    guard same(active, retained), same(displaced, actual) else {
                        if same(active, retained), displaced.file.data != nil {
                            try restoreDisplaced(index, active: active, displaced: displaced)
                        }
                        throw Failure.changed
                    }
                } catch { if failure == nil { failure = error } }
            }
            if let failure { throw failure }
            try validateBefore()
            try cleanup()
        }

        func cleanup() throws {
            for index in before.indices {
                try validateParents()
                func ownedStage(_ image: NativeProjectCheckpointFile) -> Bool {
                    if image == before[index] || image == after[index] { return true }
                    // Only a journal that never reached publication can own an incomplete stage.
                    guard incompleteStaging, !image.isDirectory, let data = image.data,
                          let intended = after[index].data else { return false }
                    return intended.starts(with: data) && (image.mode == 0o600 || image.mode == after[index].mode)
                }
                let garbage = try ProjectRelativePath.root.appending(ProjectRawName(bytes:
                    Data(".fusion-checkpoint-recovery-bundle-cleanup-\(id.uuidString.lowercased())-\(index)".utf8)))
                func discardGarbage() throws {
                    let retained = try observe(parent: root, name: garbage.components.last!.bytes,
                                               path: before[index].path, check: check).file
                    guard retained.data != nil else { return }
                    guard ownedStage(retained) else { throw Failure.changed }
                    try check()
                    guard try withName(garbage.components.last!.bytes, { unlinkat(root, $0, 0) }) == 0,
                          fsync(root) == 0 else { throw systemFailure() }
                }
                try discardGarbage()
                let image = try staged(index)
                guard image.data != nil else { continue }
                guard ownedStage(image) else { throw Failure.changed }
                try parents[index].validate(check: check)
                let stageName = try ProjectRelativePath.root.appending(stages[index].components.last!)
                guard rename(from: parents[index].fd, stageName, to: root, garbage) == 0 else { throw Failure.changed }
                try validateParents()
                guard fsync(root) == 0, fsync(parents[index].fd) == 0 else { throw systemFailure() }
                try discardGarbage()
            }
        }

        func current(_ index: Int) throws -> NativeProjectCheckpointFile {
            try image(index, path: before[index].path)
        }

        private func staged(_ index: Int) throws -> NativeProjectCheckpointFile {
            try image(index, path: stages[index])
        }

        private func image(_ index: Int, path: ProjectRelativePath) throws -> NativeProjectCheckpointFile {
            try observation(index, path: path).file
        }

        private func observation(_ index: Int, path: ProjectRelativePath) throws -> Observation {
            let parent = parents[index]
            try parent.validate(check: check)
            return try observe(parent: parent.fd, name: path.components.last!.bytes,
                               path: before[index].path) { try parent.validate(check: self.check) }
        }
    }
}
