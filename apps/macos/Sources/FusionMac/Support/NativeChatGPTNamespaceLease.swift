import Darwin
import Foundation

enum NativeChatGPTNamespaceError: Error, Equatable {
    case unavailable, busy, changed, cleanupIncomplete
}

/// One cooperating process owns the SIWC namespace before touching its protected records.
final class NativeChatGPTNamespaceLease: @unchecked Sendable {
    let rootURL: URL
    private let lock = NSLock()
    private var root: Int32?
    private let lease: NativeClaudeStateLease
    private let rootIdentity: stat
    private let lockIdentity: stat
    private var released: NativeRuntimeCleanupState?
    private var uncertain = false
    private let closeDescriptor: @Sendable (Int32) -> Int32

    init(rootURL: URL, createRoot: Bool = true, closeDescriptor: @escaping @Sendable (Int32) -> Int32 = { Darwin.close($0) }) throws {
        let directory = try Self.openRoot(rootURL, create: createRoot, close: closeDescriptor)
        var file: Int32 = -1
        do {
            var rootIdentity = stat(), lockIdentity = stat()
            guard fstat(directory, &rootIdentity) == 0 else { throw NativeChatGPTNamespaceError.unavailable }
            file = openat(directory, ".siwc-owner", O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            if file < 0, errno == ENOENT, createRoot {
                file = openat(directory, ".siwc-owner", O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                if file < 0, errno == EEXIST {
                    file = openat(directory, ".siwc-owner", O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
                }
            }
            guard file >= 0, fstat(file, &lockIdentity) == 0,
                  lockIdentity.st_mode & S_IFMT == S_IFREG, lockIdentity.st_mode & 0o777 == 0o600,
                  lockIdentity.st_uid == geteuid(), lockIdentity.st_nlink == 1, lockIdentity.st_size == 0 else {
                throw NativeChatGPTNamespaceError.unavailable
            }
            guard flock(file, LOCK_EX | LOCK_NB) == 0 else { throw NativeChatGPTNamespaceError.busy }
            self.rootURL = rootURL; root = directory; lease = NativeClaudeStateLease(file, close: closeDescriptor)
            self.closeDescriptor = closeDescriptor
            self.rootIdentity = rootIdentity; self.lockIdentity = lockIdentity
        } catch {
            let fileClosed = file < 0 || closeDescriptor(file) == 0
            let rootClosed = closeDescriptor(directory) == 0
            guard fileClosed, rootClosed else { throw NativeChatGPTNamespaceError.cleanupIncomplete }
            throw error
        }
        do { try checkCurrent() }
        catch {
            guard releaseAfterOwnedDrain() == .settled else { throw NativeChatGPTNamespaceError.cleanupIncomplete }
            throw error
        }
    }

    /// A renamed/replaced root or lock cannot authorize a write to a newly discovered account.
    func checkCurrent() throws { try withCurrentRoot { _ in () } }

    func checkSameNamespace(as original: NativeChatGPTNamespaceLease) throws {
        try checkCurrent()
        guard Self.same(rootIdentity, original.rootIdentity), Self.same(lockIdentity, original.lockIdentity) else {
            throw NativeChatGPTNamespaceError.changed
        }
    }

    /// Serialized with release and other metadata users of this exact lease.
    func withCurrentRoot<T>(_ body: (Int32) throws -> T) throws -> T {
        try lock.withLock {
            guard !uncertain else { throw NativeChatGPTNamespaceError.cleanupIncomplete }
            do {
                try checkCurrentLocked()
                guard let root else { throw NativeChatGPTNamespaceError.changed }
                let result = try body(root)
                try checkCurrentLocked()
                return result
            } catch {
                if error as? NativeChatGPTNamespaceError == .cleanupIncomplete { uncertain = true }
                throw error
            }
        }
    }

    private func checkCurrentLocked() throws {
        guard let root, released == nil, lease.isHeld else { throw NativeChatGPTNamespaceError.changed }
        let namedRoot = try Self.openRoot(rootURL, create: false, close: closeDescriptor)
        var named = stat(), held = stat(), namedLock = stat()
        let valid = fstat(namedRoot, &named) == 0 && fstat(root, &held) == 0 &&
            Self.same(named, rootIdentity) && Self.same(held, rootIdentity) &&
            fstatat(root, ".siwc-owner", &namedLock, AT_SYMLINK_NOFOLLOW) == 0 &&
            Self.same(namedLock, lockIdentity) && namedLock.st_mode & S_IFMT == S_IFREG &&
            namedLock.st_mode & 0o777 == 0o600 && namedLock.st_uid == geteuid() &&
            namedLock.st_nlink == 1 && namedLock.st_size == 0
        guard closeDescriptor(namedRoot) == 0 else { throw NativeChatGPTNamespaceError.cleanupIncomplete }
        guard valid else { throw NativeChatGPTNamespaceError.changed }
    }

    /// Only the owner that joined its listener, HTTP work and children may release this lease.
    @discardableResult
    func releaseAfterOwnedDrain() -> NativeRuntimeCleanupState {
        lock.withLock {
            if let released { return released }
            let original = root; root = nil
            let lockState = lease.releaseAfterOwnedDrain()
            let rootClosed = original.map { closeDescriptor($0) == 0 } ?? true
            let result: NativeRuntimeCleanupState = !uncertain && lockState == .settled && rootClosed ? .settled : .ownershipUnknown
            released = result
            return result
        }
    }

    deinit { _ = releaseAfterOwnedDrain() }

    private static func same(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino &&
            lhs.st_birthtimespec.tv_sec == rhs.st_birthtimespec.tv_sec &&
            lhs.st_birthtimespec.tv_nsec == rhs.st_birthtimespec.tv_nsec
    }

    private static func openRoot(_ url: URL, create: Bool, close: (Int32) -> Int32) throws -> Int32 {
        guard url.isFileURL, url.host == nil || url.host == "", url.query == nil, url.fragment == nil,
              url.path.hasPrefix("/"), url.path.utf8.count <= 2048, !url.path.contains("\0") else {
            throw NativeChatGPTNamespaceError.unavailable
        }
        let components = url.path.split(separator: "/").map(String.init)
        guard components.count >= 2, !components.contains("."), !components.contains("..") else {
            throw NativeChatGPTNamespaceError.unavailable
        }
        var directory = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw NativeChatGPTNamespaceError.unavailable }
        do {
            for component in components {
                var next = openat(directory, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if next < 0, errno == ENOENT, create {
                    guard mkdirat(directory, component, 0o700) == 0 || errno == EEXIST else {
                        throw NativeChatGPTNamespaceError.unavailable
                    }
                    next = openat(directory, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard next >= 0 else { throw NativeChatGPTNamespaceError.unavailable }
                let previous = directory; directory = next
                guard close(previous) == 0 else { throw NativeChatGPTNamespaceError.cleanupIncomplete }
            }
            var info = stat()
            guard fstat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
                throw NativeChatGPTNamespaceError.unavailable
            }
            return directory
        } catch {
            guard close(directory) == 0 else { throw NativeChatGPTNamespaceError.cleanupIncomplete }
            throw error
        }
    }
}
