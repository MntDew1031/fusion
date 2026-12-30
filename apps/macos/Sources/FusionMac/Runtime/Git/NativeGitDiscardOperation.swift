import CryptoKit
import Darwin
import Foundation
import FusionCore

/// Synchronous leaf for a separately admitted `.discard` repository write lease.
/// The caller retains the claimed lease and revalidates status, controls,
/// preview binding, and index before this call. `check` enforces live admission
/// and deadline while the temporary file exists. No Git process
/// writes the worktree, and this worker never opens or changes `.git/index`.
enum NativeGitDiscardOperation {
    enum Failure: Error, Equatable {
        case staleSelection, unsupportedEntry, wrongBlob, changed, unavailable
        case publicationUnknown(temporaryName: String)
    }

    /// Shared with the checkpoint plan so the recorded postimage uses exactly
    /// the permissions that publication applies. Git records owner-execute only.
    static func stagedPermissions(existingMode: mode_t?, indexMode: UInt32) -> mode_t {
        (existingMode ?? 0o600) & 0o677 | (indexMode == 0o100755 ? 0o100 : 0)
    }

    static func restore(root: Int32, expectedRoot: ProjectFileIdentity, path: Data,
                        expectedFile: NativeGitSelectedFileObservation.Snapshot,
                        indexBytes: Data, blobBytes: Data, budget: ProjectResourceBudget,
                        check: () throws -> Void,
                        admitPublication: (() -> Int32) throws -> Int32 = { $0() }) throws {
        guard path == expectedFile.path, expectedRoot == expectedFile.root,
              blobBytes.count <= NativeGitSelectedFileObservation.maximumBytes,
              (expectedFile.file == nil && expectedFile.bytes == nil) ||
                (expectedFile.file != nil && expectedFile.bytes != nil) else { throw Failure.staleSelection }
        let names = try components(path)
        let projected = try GitIndexValidation.project(indexBytes, check: check)
        let matches = projected.entries.filter { $0.rawPath == path }
        guard matches.count == 1, let entry = matches.first, entry.stage == 0,
              !entry.assumeValid, !entry.intentToAdd,
              entry.mode == 0o100644 || entry.mode == 0o100755 else { throw Failure.unsupportedEntry }
        var hash = Insecure.SHA1()
        hash.update(data: Data("blob \(blobBytes.count)\0".utf8))
        hash.update(data: blobBytes)
        guard Data(hash.finalize()) == entry.objectID else { throw Failure.wrongBlob }

        let observer = NativeGitSelectedFileObservation(budget: budget)
        try observer.revalidate(expectedFile, root: root, check: check)
        guard expectedFile.missingComponent == nil || expectedFile.missingComponent == names.count - 1 else {
            // Recreating an absent parent would grant authority over new names.
            throw Failure.unsupportedEntry
        }
        let reservation = try budget.reserve([.init(.fileDescriptor, names.count + 2)])
        defer { reservation.release() }
        let fileSystem = ProjectContentPOSIXFileSystem()
        let parent = try Parent(root: root, expected: expectedFile, names: names, check: check)
        defer { parent.close() }
        let temporaryName = Data(".fusion-discard-\(UUID().uuidString)".utf8)
        let fd = try withName(temporaryName) {
            openat(parent.fd, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else { throw Failure.unavailable }
        defer { Darwin.close(fd) }
        let created = try ProjectContentMetadata.read(fd)
        var temporaryExists = true
        defer {
            if temporaryExists,
               (try? fileSystem.metadata(at: temporaryName, in: parent.fd))?.identity.fileIdentity == created.identity.fileIdentity {
                _ = try? withName(temporaryName) { unlinkat(parent.fd, $0, 0) }
            }
        }
        guard created.identity.fileType == mode_t(S_IFREG), created.linkCount == 1,
              created.identity.device == expectedFile.chain[0].identity.device else { throw Failure.unavailable }
        try write(blobBytes, to: fd, check: check)
        if let original = expectedFile.file {
            let source = try withName(names.last!) { openat(parent.fd, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
            guard source >= 0 else { throw Failure.changed }
            defer { Darwin.close(source) }
            guard try ProjectContentMetadata.read(source) == original,
                  fcopyfile(source, fd, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0,
                  try ProjectContentMetadata.read(source) == original else { throw Failure.changed }
        }
        // Git records owner-execute only. Preserve all other rwx bits
        // on existing files and use owner-only access when recreating a file.
        let permissions = stagedPermissions(existingMode: expectedFile.file?.mode, indexMode: entry.mode)
        guard fchmod(fd, permissions) == 0,
              fsync(fd) == 0, fcntl(fd, F_FULLFSYNC) == 0 else { throw Failure.unavailable }
        try check()
        try parent.revalidate(check: check)
        let staged = try fileSystem.metadata(at: temporaryName, in: parent.fd)
        guard staged.identity.fileIdentity == created.identity.fileIdentity,
              staged.byteCount == Int64(blobBytes.count),
              staged.mode & 0o777 == permissions,
              try read(parent: parent.fd, name: temporaryName, expected: blobBytes, check: check) else {
            throw Failure.changed
        }
        let destination = names.last!
        if let expected = expectedFile.file {
            guard try fileSystem.metadata(at: destination, in: parent.fd) == expected,
                  try read(parent: parent.fd, name: destination, expected: expectedFile.bytes!, check: check) else {
                throw Failure.changed
            }
        } else {
            guard try fileSystem.metadataIfPresent(at: destination, in: parent.fd) == nil else { throw Failure.changed }
        }
        try check()
        let moveFlags = UInt32(RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)
        if expectedFile.file == nil {
            let result = try admitPublication {
                (try? withName(temporaryName) { source in
                    try withName(destination) { target in
                        renameatx_np(parent.fd, source, parent.fd, target, moveFlags | UInt32(RENAME_EXCL))
                    }
                }) ?? -1
            }
            guard result == 0 else { throw errno == EEXIST ? Failure.changed : Failure.unavailable }
            temporaryExists = false
            let published = try? fileSystem.metadata(at: destination, in: parent.fd)
            guard published?.identity.fileIdentity == created.identity.fileIdentity,
                  (try? read(parent: parent.fd, name: destination, expected: blobBytes, check: check)) == true,
                  fsync(parent.fd) == 0 else {
                throw Failure.publicationUnknown(temporaryName: String(decoding: destination, as: UTF8.self))
            }
        } else {
            let result = try admitPublication {
                (try? withName(temporaryName) { source in
                    try withName(destination) { target in
                        renameatx_np(parent.fd, source, parent.fd, target, moveFlags | UInt32(RENAME_SWAP))
                    }
                }) ?? -1
            }
            guard result == 0 else { throw Failure.changed }
            // A second swap could itself displace a newer replacement. Keep
            // the first displaced file under our private name for inspection.
            let displaced = try? fileSystem.metadata(at: temporaryName, in: parent.fd)
            let published = try? fileSystem.metadata(at: destination, in: parent.fd)
            let same = displaced?.identity.fileIdentity == expectedFile.file?.identity.fileIdentity &&
                displaced?.byteCount == expectedFile.file?.byteCount &&
                displaced?.mode == expectedFile.file?.mode &&
                displaced?.flags == expectedFile.file?.flags &&
                (try? read(parent: parent.fd, name: temporaryName, expected: expectedFile.bytes!, check: check)) == true &&
                published?.identity.fileIdentity == created.identity.fileIdentity &&
                (try? read(parent: parent.fd, name: destination, expected: blobBytes, check: check)) == true
            guard same else {
                temporaryExists = false // Preserve displaced data for inspection.
                throw Failure.publicationUnknown(temporaryName: String(decoding: temporaryName, as: UTF8.self))
            }
            guard fsync(parent.fd) == 0 else {
                temporaryExists = false
                throw Failure.publicationUnknown(temporaryName: String(decoding: temporaryName, as: UTF8.self))
            }
            guard try withName(temporaryName, { unlinkat(parent.fd, $0, 0) }) == 0 else {
                temporaryExists = false
                throw Failure.publicationUnknown(temporaryName: String(decoding: temporaryName, as: UTF8.self))
            }
            temporaryExists = false
        }
    }

    private static func components(_ path: Data) throws -> [Data] {
        guard !path.isEmpty, path.count <= 4096, !path.contains(0), path.first != 47 else { throw Failure.staleSelection }
        let names = path.split(separator: 47, omittingEmptySubsequences: false).map { Data($0) }
        do {
            let raw = try names.map { try ProjectRawName(bytes: $0) }
            _ = try ProjectRelativePath(components: raw)
        } catch { throw Failure.staleSelection }
        guard !names.contains(where: { component in
            Data(component.map { (65...90).contains($0) ? $0 + 32 : $0 }) == Data(".git".utf8)
        }) else { throw Failure.staleSelection }
        return names
    }

    private static func withName<T>(_ name: Data, _ body: (UnsafePointer<CChar>) throws -> T) throws -> T {
        guard !name.isEmpty, !name.contains(0) else { throw Failure.staleSelection }
        return try (name + Data([0])).withUnsafeBytes {
            try body($0.baseAddress!.assumingMemoryBound(to: CChar.self))
        }
    }

    private static func write(_ bytes: Data, to fd: Int32, check: () throws -> Void) throws {
        var offset = 0
        while offset < bytes.count {
            try check()
            let amount = bytes.withUnsafeBytes { raw in
                pwrite(fd, raw.baseAddress!.advanced(by: offset), min(16_384, bytes.count - offset), off_t(offset))
            }
            guard amount > 0 else { throw Failure.unavailable }
            offset += amount
        }
    }

    private static func read(parent: Int32, name: Data, expected: Data, check: () throws -> Void) throws -> Bool {
        let fd = try withName(name) { openat(parent, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard fd >= 0 else { throw Failure.changed }
        defer { Darwin.close(fd) }
        var result = Data()
        while result.count <= expected.count {
            try check()
            var chunk = [UInt8](repeating: 0, count: min(16_384, expected.count + 1 - result.count))
            let amount = pread(fd, &chunk, chunk.count, off_t(result.count))
            guard amount >= 0 else { throw Failure.changed }
            if amount == 0 { break }
            result.append(contentsOf: chunk.prefix(amount))
        }
        return result == expected
    }

    private final class Parent {
        let fd: Int32
        private let root: Int32
        private let owned: [Int32]
        private let expected: NativeGitSelectedFileObservation.Snapshot
        private let names: [Data]
        private let fileSystem = ProjectContentPOSIXFileSystem()
        init(root: Int32, expected: NativeGitSelectedFileObservation.Snapshot, names: [Data],
             check: () throws -> Void) throws {
            self.root = root; self.expected = expected; self.names = names
            var current = root, descriptors: [Int32] = []
            do {
                for (index, name) in names.dropLast().enumerated() {
                    try check()
                    let next = try fileSystem.openDirectory(at: name, in: current)
                    descriptors.append(next)
                    guard try fileSystem.metadata(of: next) == expected.chain[index + 1] else { throw Failure.changed }
                    current = next
                }
                fd = current; owned = descriptors
            } catch {
                descriptors.forEach { _ = Darwin.close($0) }
                throw error
            }
        }
        func revalidate(check: () throws -> Void) throws {
            try check()
            let base = try fileSystem.metadata(of: root), originalBase = expected.chain[0]
            guard base.identity == originalBase.identity, base.mode == originalBase.mode,
                  base.flags == originalBase.flags else { throw Failure.changed }
            var current = root
            for (index, name) in names.dropLast().enumerated() {
                let observed = try fileSystem.metadata(at: name, in: current)
                let original = expected.chain[index + 1]
                guard observed.identity == original.identity, observed.mode == original.mode,
                      observed.flags == original.flags else { throw Failure.changed }
                current = owned[index]
                guard try fileSystem.metadata(of: current).identity == original.identity else { throw Failure.changed }
            }
        }
        func close() { owned.forEach { _ = Darwin.close($0) } }
    }
}

private extension ProjectContentMetadata {
    static func read(_ fd: Int32) throws -> Self { try ProjectContentPOSIXFileSystem().metadata(of: fd) }
}
