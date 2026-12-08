import Darwin
import Foundation

/// Owns one fresh directory and its descriptor. The session actor is the sole
/// mutable owner after launch; no view or model can trigger filesystem cleanup.
final class NativeTerminalHome: @unchecked Sendable {
    enum Disposition: String, Sendable { case inUse, removedEmpty, retained }
    enum Failure: Error { case invalidRoot, inaccessible(Int32) }
    static var applicationRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Fusion/TerminalHomes", isDirectory: true)
    }
    let url: URL
    let descriptor: Int32
    private let parent: Int32
    private let leaf: String
    private let device: dev_t
    private let inode: ino_t
    private var disposition: Disposition = .inUse

    static func create(in root: URL = applicationRoot) throws -> NativeTerminalHome {
        guard root.isFileURL, root.path.hasPrefix("/"), !root.path.utf8.contains(0) else { throw Failure.invalidRoot }
        var current = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard current >= 0 else { throw Failure.inaccessible(errno) }
        do {
            for component in root.pathComponents.dropFirst() {
                guard !component.isEmpty, component != ".", component != ".." else { throw Failure.invalidRoot }
                var next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if next < 0, errno == ENOENT {
                    guard mkdirat(current, component, 0o700) == 0 || errno == EEXIST else { throw Failure.inaccessible(errno) }
                    next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard next >= 0 else { throw Failure.inaccessible(errno) }
                close(current); current = next
            }
            var rootInfo = stat()
            guard fstat(current, &rootInfo) == 0, rootInfo.st_uid == getuid(), rootInfo.st_mode & 0o022 == 0 else {
                throw Failure.invalidRoot
            }
            let leaf = UUID().uuidString
            guard mkdirat(current, leaf, 0o700) == 0 else { throw Failure.inaccessible(errno) }
            let home = openat(current, leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard home >= 0 else {
                _ = unlinkat(current, leaf, AT_REMOVEDIR)
                throw Failure.inaccessible(errno)
            }
            var info = stat()
            guard fstat(home, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o777 == 0o700 else {
                close(home)
                _ = unlinkat(current, leaf, AT_REMOVEDIR)
                throw Failure.invalidRoot
            }
            // Use the actual descriptor path, not Foundation standardization,
            // which can rewrite existing /private/tmp paths through /tmp.
            var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(home, F_GETPATH, &bytes) == 0 else {
                close(home)
                _ = unlinkat(current, leaf, AT_REMOVEDIR)
                throw Failure.inaccessible(errno)
            }
            return NativeTerminalHome(url: URL(fileURLWithPath: String(cString: bytes), isDirectory: true),
                                      descriptor: home, parent: current, leaf: leaf, info: info)
        } catch { close(current); throw error }
    }

    private init(url: URL, descriptor: Int32, parent: Int32, leaf: String, info: stat) {
        self.url = url; self.descriptor = descriptor; self.parent = parent; self.leaf = leaf
        device = info.st_dev; inode = info.st_ino
    }
    deinit { close(descriptor); close(parent) }

    /// Call only after no child was spawned, or after actual session settlement.
    /// Never recursively erase user files. A changed entry is retained. The
    /// final unlink is directory-only and succeeds only while it remains empty.
    /// Identity check and unlink are not atomic: a same-user rename race can
    /// remove a replacement empty directory, never its files or a nonempty tree.
    @discardableResult
    func removeIfEmptyAfterSettlement() -> Disposition {
        guard disposition == .inUse else { return disposition }
        var entry = stat()
        guard fstatat(parent, leaf, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              entry.st_mode & S_IFMT == S_IFDIR, entry.st_dev == device, entry.st_ino == inode else {
            disposition = .retained; return disposition
        }
        disposition = unlinkat(parent, leaf, AT_REMOVEDIR) == 0 ? .removedEmpty : .retained
        return disposition
    }
}
