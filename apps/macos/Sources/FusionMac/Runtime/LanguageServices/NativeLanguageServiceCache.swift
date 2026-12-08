import Darwin
import Foundation

/// A launch resource has one successful claimant. Only that owner may finish
/// it, after launch work, child processes, pipes and public validations settle.
protocol NativeLanguageServiceLaunchResource: Sendable {
    func claim() throws
    func revalidate() throws
    func finishAfterDrain() async -> NativeLanguageServiceResourceDisposition
}
enum NativeLanguageServiceResourceDisposition: String, Sendable { case removed, retained }

/// Fresh native-only scratch, never a project/model supplied path. Recursive
/// cleanup uses retained directory FDs, refuses links/special files/mounts and
/// has bounded work. Same-user check/unlink races are not atomic protection.
final class NativeLanguageServiceCache: NativeLanguageServiceLaunchResource, @unchecked Sendable {
    enum Failure: Error, Equatable { case allocation, changed, alreadyClaimed, limit }
    struct Limits: Sendable {
        var entries = 4096
        var depth = 16
        var nameBytes = 1_048_576
        var cleanupTime: Duration = .seconds(2)
        static let production = Self()
        var valid: Bool {
            (1...4096).contains(entries) && (0...16).contains(depth) &&
            (1...1_048_576).contains(nameBytes) && cleanupTime > .zero && cleanupTime <= .seconds(2)
        }
    }
    let root: URL
    private let leaf: String, identity: Identity
    private let budget: ProjectResourceBudget, reservation: ProjectResourceBudget.Reservation, limits: Limits
    private let lock = NSLock()
    private var parentFD: Int32, rootFD: Int32
    private var claimed = false
    private var cleanup: Task<NativeLanguageServiceResourceDisposition, Never>?
    private var disposition: NativeLanguageServiceResourceDisposition?
    var descriptor: Int32 { lock.withLock { cleanup == nil && disposition == nil ? rootFD : -1 } }
    var cleanupDisposition: NativeLanguageServiceResourceDisposition? { lock.withLock { disposition } }

    init(budget: ProjectResourceBudget, limits: Limits = .production) throws {
        guard limits.valid else { throw Failure.limit }
        self.budget = budget; self.limits = limits
        reservation = try budget.reserve([.init(.fileDescriptor, 2)])
        let base = open("/private", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard base >= 0 else { throw Failure.allocation }
        let parent = openat(base, "tmp", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        Darwin.close(base)
        guard parent >= 0 else { throw Failure.allocation }
        leaf = "FusionLanguageService-" + UUID().uuidString
        root = URL(fileURLWithPath: "/private/tmp/" + leaf, isDirectory: true)
        guard mkdirat(parent, leaf, 0o700) == 0 else { Darwin.close(parent); throw Failure.allocation }
        let fd = openat(parent, leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            _ = unlinkat(parent, leaf, AT_REMOVEDIR); Darwin.close(parent); throw Failure.allocation
        }
        do {
            let held = try Self.read(fd)
            guard held.owner == getuid(), held.mode & 0o077 == 0,
                  try Self.read(parent: parent, name: leaf) == held else { throw Failure.changed }
            identity = held; parentFD = parent; rootFD = fd
        } catch {
            // Empty-only rollback cannot recursively erase a replaced name.
            Darwin.close(fd); _ = unlinkat(parent, leaf, AT_REMOVEDIR); Darwin.close(parent); throw error
        }
    }
    func claim() throws {
        try lock.withLock {
            guard !claimed, cleanup == nil, disposition == nil else { throw Failure.alreadyClaimed }
            try validateLocked(); claimed = true
        }
    }
    func revalidate() throws {
        try lock.withLock {
            guard cleanup == nil, disposition == nil else { throw Failure.changed }
            try validateLocked()
        }
    }
    private func validateLocked() throws {
        guard parentFD >= 0, rootFD >= 0,
              try Self.read(rootFD) == identity, try Self.read(parent: parentFD, name: leaf) == identity else { throw Failure.changed }
        // Bind the retained parent to the fixed published path too.
        var named = stat(), held = stat()
        guard lstat("/private/tmp", &named) == 0, fstat(parentFD, &held) == 0,
              named.st_mode & S_IFMT == S_IFDIR, named.st_dev == held.st_dev, named.st_ino == held.st_ino else { throw Failure.changed }
    }
    func finishAfterDrain() async -> NativeLanguageServiceResourceDisposition {
        let task = lock.withLock { () -> Task<NativeLanguageServiceResourceDisposition, Never> in
            if let cleanup { return cleanup }
            // Unclaimed resources have no authorized child. This supports
            // explicit cleanup when preparation fails before owner construction.
            let task = Task { [self] in
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async { [self] in
                        let result = removeTree()
                        lock.withLock {
                            Darwin.close(rootFD); rootFD = -1
                            Darwin.close(parentFD); parentFD = -1
                            reservation.release(); disposition = result
                        }
                        continuation.resume(returning: result)
                    }
                }
            }
            cleanup = task
            return task
        }
        return await task.value
    }
    private func removeTree() -> NativeLanguageServiceResourceDisposition {
        do {
            // Reserve traversal capacity until all physical directory work ends.
            let work = try budget.reserve([.init(.fileDescriptor, limits.depth + 3), .init(.retainedNameByte, limits.nameBytes)])
            defer { work.release() }
            try validateLocked()
            var remaining = limits.entries, nameBytes = limits.nameBytes
            let deadline = ContinuousClock.now.advanced(by: limits.cleanupTime)
            try clear(rootFD, depth: 0, remaining: &remaining, nameBytes: &nameBytes, deadline: deadline)
            guard try Self.read(parent: parentFD, name: leaf) == identity,
                  unlinkat(parentFD, leaf, AT_REMOVEDIR) == 0 else { throw Failure.changed }
            return .removed
        } catch { return .retained }
    }
    private func clear(_ fd: Int32, depth: Int, remaining: inout Int, nameBytes: inout Int,
                       deadline: ContinuousClock.Instant) throws {
        guard depth <= limits.depth, ContinuousClock.now < deadline else { throw Failure.limit }
        let names = try entries(fd, remaining: &remaining, nameBytes: &nameBytes, deadline: deadline)
        for name in names {
            guard ContinuousClock.now < deadline else { throw Failure.limit }
            let named = try Self.read(parent: fd, name: name)
            guard named.device == identity.device, named.owner == getuid() else { throw Failure.changed }
            if named.mode & S_IFMT == S_IFDIR {
                let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw Failure.changed }
                defer { Darwin.close(child) }
                guard try Self.read(child) == named else { throw Failure.changed }
                try clear(child, depth: depth + 1, remaining: &remaining, nameBytes: &nameBytes, deadline: deadline)
                guard try Self.read(parent: fd, name: name) == named,
                      unlinkat(fd, name, AT_REMOVEDIR) == 0 else { throw Failure.changed }
            } else {
                guard named.mode & S_IFMT == S_IFREG, named.links == 1,
                      try Self.read(parent: fd, name: name) == named, unlinkat(fd, name, 0) == 0 else { throw Failure.changed }
            }
        }
    }
    private func entries(_ fd: Int32, remaining: inout Int, nameBytes: inout Int,
                         deadline: ContinuousClock.Instant) throws -> [String] {
        let duplicate = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard duplicate >= 0 else { throw Failure.changed }
        guard let stream = fdopendir(duplicate) else { Darwin.close(duplicate); throw Failure.changed }
        defer { closedir(stream) }
        var result: [String] = []
        while true {
            guard ContinuousClock.now < deadline else { throw Failure.limit }
            errno = 0
            guard let entry = readdir(stream) else { guard errno == 0 else { throw Failure.changed }; break }
            let bytes = withUnsafeBytes(of: entry.pointee.d_name) { Data($0.prefix(Int(entry.pointee.d_namlen))) }
            guard let name = String(data: bytes, encoding: .utf8), Data(name.utf8) == bytes,
                  !bytes.contains(0), !bytes.contains(47) else { throw Failure.changed }
            if name == "." || name == ".." { continue }
            guard !bytes.isEmpty, remaining > 0, nameBytes >= bytes.count else { throw Failure.limit }
            remaining -= 1; nameBytes -= bytes.count; result.append(name)
        }
        return result
    }
    private struct Identity: Equatable {
        let device: dev_t, inode: ino_t, generation: UInt32, owner: uid_t, mode: mode_t, links: nlink_t
        init(_ value: stat) {
            device = value.st_dev; inode = value.st_ino; generation = value.st_gen
            owner = value.st_uid; mode = value.st_mode; links = value.st_nlink
        }
        // Directory link counts change as generated subdirectories are removed.
        static func == (a: Self, b: Self) -> Bool {
            a.device == b.device && a.inode == b.inode && a.generation == b.generation &&
            a.owner == b.owner && a.mode == b.mode && (a.mode & S_IFMT == S_IFDIR || a.links == b.links)
        }
    }
    private static func read(_ fd: Int32) throws -> Identity {
        var value = stat()
        guard fstat(fd, &value) == 0 else { throw Failure.changed }
        return Identity(value)
    }
    private static func read(parent: Int32, name: String) throws -> Identity {
        var value = stat()
        guard fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else { throw Failure.changed }
        return Identity(value)
    }
    deinit {
        // No recursive work from deinit. Abandoned populated caches are retained.
        if rootFD >= 0 { Darwin.close(rootFD) }
        if parentFD >= 0 {
            if (try? Self.read(parent: parentFD, name: leaf)) == identity { _ = unlinkat(parentFD, leaf, AT_REMOVEDIR) }
            Darwin.close(parentFD)
        }
        reservation.release()
    }
}
