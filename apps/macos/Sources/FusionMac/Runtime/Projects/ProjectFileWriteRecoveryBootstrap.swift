import Darwin
import Foundation
import FusionCore

/// Prepares only the app-owned, nonsynchronized recovery location. The returned
/// URL carries no write authority; the recovery store independently opens and
/// authenticates its private graph for each operation.
struct ProjectFileWriteRecoveryBootstrap: Sendable {
    let appRoot: URL
    private let ownedSuffixCount: Int
    private let budget: ProjectResourceBudget

    init(appRoot: URL? = nil, budget: ProjectResourceBudget) {
        self.appRoot = appRoot ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.obsidian-raven.fusion.mac.dev", isDirectory: true)
            .appendingPathComponent("source-saving", isDirectory: true)
        ownedSuffixCount = appRoot == nil ? 2 : 1
        self.budget = budget
    }

    func prepare() throws -> URL {
        guard appRoot.isFileURL, appRoot.host == nil || appRoot.host == "",
              appRoot.query == nil, appRoot.fragment == nil, appRoot.path.hasPrefix("/"),
              appRoot.path.utf8.count <= ProjectLimits.maximumRelativePathBytes else {
            throw ProjectGrantStorageError.unsafeMetadata
        }
        let components = appRoot.path.split(separator: "/").map(String.init)
        guard components.count >= ownedSuffixCount,
              components.count <= ProjectLimits.maximumPathDepth,
              components.allSatisfy({ $0 != "." && $0 != ".." && !$0.contains("\0") }) else {
            throw ProjectGrantStorageError.unsafeMetadata
        }
        var parent = try Descriptor(parent: AT_FDCWD, name: "/", budget: budget)
        defer { parent.close() }
        for (index, component) in components.enumerated() {
            try Task.checkCancellation()
            let owned = index >= components.count - ownedSuffixCount
            let next: Descriptor
            do { next = try Descriptor(parent: parent.fd, name: component, budget: budget) }
            catch BootstrapOpenError.missing where owned {
                guard mkdirat(parent.fd, component, mode_t(0o700)) == 0 || errno == EEXIST else {
                    throw ProjectGrantStorageError.unavailable
                }
                next = try Descriptor(parent: parent.fd, name: component, budget: budget)
                guard fsync(parent.fd) == 0 else { next.close(); throw ProjectGrantStorageError.unavailable }
            }
            do {
                var metadata = stat(), endpoint = stat()
                guard fstat(next.fd, &metadata) == 0,
                      fstatat(parent.fd, component, &endpoint, AT_SYMLINK_NOFOLLOW) == 0,
                      metadata.st_dev == endpoint.st_dev, metadata.st_ino == endpoint.st_ino,
                      metadata.st_gen == endpoint.st_gen,
                      metadata.st_mode & S_IFMT == S_IFDIR else { throw ProjectGrantStorageError.unsafeMetadata }
                if owned {
                    guard metadata.st_uid == geteuid(), metadata.st_mode & 0o7777 == 0o700 else {
                        throw ProjectGrantStorageError.unsafeMetadata
                    }
                    guard fsync(next.fd) == 0 else { throw ProjectGrantStorageError.unavailable }
                }
            } catch { next.close(); throw error }
            parent.close(); parent = next
        }
        var volume = statfs()
        guard fstatfs(parent.fd, &volume) == 0 else { throw ProjectGrantStorageError.unavailable }
        let type = withUnsafeBytes(of: volume.f_fstypename) { Data($0.prefix { $0 != 0 }) }
        guard type == Data("apfs".utf8), volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw ProjectGrantStorageError.unsafeMetadata
        }
        return appRoot
    }

    private final class Descriptor {
        let fd: Int32
        private let reservation: ProjectResourceBudget.Reservation
        private var closed = false
        init(parent: Int32, name: String, budget: ProjectResourceBudget) throws {
            let reservation = try budget.reserve([.init(.fileDescriptor)])
            let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                let failure = errno; reservation.release()
                if failure == ENOENT { throw BootstrapOpenError.missing }
                throw ProjectGrantStorageError.unsafeMetadata
            }
            self.fd = fd; self.reservation = reservation
        }
        func close() { guard !closed else { return }; closed = true; Darwin.close(fd); reservation.release() }
        deinit { close() }
    }
}
private enum BootstrapOpenError: Error { case missing }
