import Darwin
import Foundation

/// Moves WebKit's complete download out of a hidden stage. A replacement keeps
/// the former file as a backup; no existing destination is unlinked to satisfy WKDownload.
enum BrowserDownloadFinalizer {
    static func prepareStage(in override: URL?) throws -> URL {
        guard let directory = override ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else {
            throw AgentWorkspaceFailure.unavailable
        }
        let parent = try AgentWorkspaceRoot.openAbsoluteDirectory(directory.path)
        guard faccessat(parent.value, ".", W_OK, 0) == 0 else { throw AgentWorkspaceFailure.unavailable }
        let stage = directory.appendingPathComponent(".fusion-browser-download-\(UUID().uuidString.lowercased()).tmp")
        guard !FileManager.default.fileExists(atPath: stage.path) else { throw AgentWorkspaceFailure.unavailable }
        return stage
    }
    struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: time_t
        let modifiedNanoseconds: Int
        let changedSeconds: time_t
        let changedNanoseconds: Int

        init(_ value: stat) {
            device = value.st_dev
            inode = value.st_ino
            size = value.st_size
            modifiedSeconds = value.st_mtimespec.tv_sec
            modifiedNanoseconds = value.st_mtimespec.tv_nsec
            changedSeconds = value.st_ctimespec.tv_sec
            changedNanoseconds = value.st_ctimespec.tv_nsec
        }
    }

    enum Outcome: Equatable, Sendable {
        case saved
        case replaced(backup: URL)
        case destinationExists
        case changed
        case unavailable
    }

    static func inspectTarget(_ target: URL) -> Identity? {
        guard let parent = try? AgentWorkspaceRoot.openAbsoluteDirectory(target.deletingLastPathComponent().path),
              safeLeaf(target.lastPathComponent) else { return nil }
        var value = stat()
        guard fstatat(parent.value, target.lastPathComponent, &value, AT_SYMLINK_NOFOLLOW) == 0,
              value.st_mode & S_IFMT == S_IFREG else { return nil }
        return Identity(value)
    }

    static func discardStage(_ stage: URL, matching expected: Identity?) -> Bool {
        let name = stage.lastPathComponent
        guard isStageName(name) else { return false }
        let directory = stage.deletingLastPathComponent()
        guard let parent = try? AgentWorkspaceRoot.openAbsoluteDirectory(directory.path) else {
            var value = stat()
            return lstat(directory.path, &value) != 0 && errno == ENOENT
        }
        var value = stat()
        guard fstatat(parent.value, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
        // After a replacement, the staging path can hold the previous destination.
        if let expected, value.st_dev != expected.device || value.st_ino != expected.inode { return true }
        guard value.st_mode & S_IFMT == S_IFREG, value.st_nlink == 1 else { return false }
        return unlinkat(parent.value, name, 0) == 0 || errno == ENOENT
    }

    static func retainedStagingBytes(in directory: URL, excluding activePaths: Set<String>, limit: Int64) throws -> Int64 {
        let parent = try AgentWorkspaceRoot.openAbsoluteDirectory(directory.path)
        var total: Int64 = 0
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) where isStageName(name) {
            guard !activePaths.contains(directory.appendingPathComponent(name).path) else { continue }
            var file = stat()
            guard fstatat(parent.value, name, &file, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                throw AgentWorkspaceFailure.unavailable
            }
            guard file.st_mode & S_IFMT == S_IFREG else { continue }
            let bytes = max(file.st_size, 1024 * 1024)
            if bytes >= limit - total { return limit }
            total += bytes
        }
        return total
    }

    private static func isStageName(_ name: String) -> Bool {
        let prefix = ".fusion-browser-download-"
        return name.hasPrefix(prefix) && name.hasSuffix(".tmp") &&
            UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(4))) != nil
    }

    static func finalize(stage: URL, target: URL, replacing expected: Identity?,
                         stagedAs expectedStage: Identity? = nil, authorize: @Sendable () -> Bool = { true }) -> Outcome {
        guard authorize(), stage.deletingLastPathComponent() == target.deletingLastPathComponent(),
              safeLeaf(stage.lastPathComponent), safeLeaf(target.lastPathComponent),
              stage.lastPathComponent != target.lastPathComponent,
              let parent = try? AgentWorkspaceRoot.openAbsoluteDirectory(stage.deletingLastPathComponent().path) else {
            return .unavailable
        }

        let source = openat(parent.value, stage.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard source >= 0 else { return .changed }
        defer { _ = close(source) }
        var staged = stat()
        guard fstat(source, &staged) == 0, staged.st_mode & S_IFMT == S_IFREG, staged.st_nlink == 1,
              expectedStage == nil || Identity(staged) == expectedStage else { return .changed }
        var namedStage = stat()
        guard fstatat(parent.value, stage.lastPathComponent, &namedStage, AT_SYMLINK_NOFOLLOW) == 0,
              Identity(namedStage) == Identity(staged) else { return .changed }

        var existing = stat()
        let targetExists = fstatat(parent.value, target.lastPathComponent, &existing, AT_SYMLINK_NOFOLLOW) == 0
        if targetExists {
            guard existing.st_mode & S_IFMT == S_IFREG else { return .changed }
            guard let expected else { return .destinationExists }
            guard Identity(existing) == expected else { return .changed }
        } else {
            guard errno == ENOENT else { return .unavailable }
            guard expected == nil else { return .changed }
        }

        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var outcome: Outcome = .unavailable
        coordinator.coordinate(writingItemAt: target, options: targetExists ? .forReplacing : [],
                               writingItemAt: stage, options: .forMoving, error: &coordinationError) { _, _ in
            guard authorize() else { outcome = .changed; return }
            var currentStage = stat(), currentTarget = stat()
            guard fstatat(parent.value, stage.lastPathComponent, &currentStage, AT_SYMLINK_NOFOLLOW) == 0,
                  Identity(currentStage) == Identity(staged) else { outcome = .changed; return }
            let currentlyExists = fstatat(parent.value, target.lastPathComponent, &currentTarget, AT_SYMLINK_NOFOLLOW) == 0
            guard currentlyExists == targetExists,
                  !currentlyExists || (currentTarget.st_mode & S_IFMT == S_IFREG && Identity(currentTarget) == expected) else {
                outcome = .changed; return
            }
            if !currentlyExists {
                if renameatx_np(parent.value, stage.lastPathComponent, parent.value, target.lastPathComponent,
                                UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)) != 0 {
                    outcome = errno == EEXIST ? .destinationExists : .unavailable
                    return
                }
                outcome = .saved
            } else {
                let backup = ".fusion-browser-replaced-\(UUID().uuidString.lowercased()).backup"
                guard renameatx_np(parent.value, stage.lastPathComponent, parent.value, target.lastPathComponent,
                                   UInt32(RENAME_SWAP | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)) == 0 else {
                    outcome = .unavailable; return
                }
                var newTarget = stat(), oldTarget = stat()
                guard fstatat(parent.value, target.lastPathComponent, &newTarget, AT_SYMLINK_NOFOLLOW) == 0,
                      fstatat(parent.value, stage.lastPathComponent, &oldTarget, AT_SYMLINK_NOFOLLOW) == 0,
                      sameContentsAfterRename(newTarget, as: Identity(staged)),
                      sameContentsAfterRename(oldTarget, as: expected) else {
                    // Both files are retained; an external writer raced the reviewed replacement.
                    outcome = .changed; return
                }
                guard renameatx_np(parent.value, stage.lastPathComponent, parent.value, backup,
                                   UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)) == 0 else {
                    outcome = .changed; return
                }
                outcome = .replaced(backup: target.deletingLastPathComponent().appendingPathComponent(backup))
            }
            if fsync(parent.value) != 0 { outcome = .changed }
        }
        return coordinationError == nil ? outcome : .unavailable
    }

    private static func safeLeaf(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    private static func sameContentsAfterRename(_ current: stat, as expected: Identity?) -> Bool {
        guard let expected else { return false }
        // This process's rename changes ctime. Verify identity and content
        // modification time after the swap; full ctime was checked before it.
        return current.st_dev == expected.device && current.st_ino == expected.inode &&
            current.st_size == expected.size &&
            current.st_mtimespec.tv_sec == expected.modifiedSeconds &&
            current.st_mtimespec.tv_nsec == expected.modifiedNanoseconds
    }
}
